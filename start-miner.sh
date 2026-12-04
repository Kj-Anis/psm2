#!/usr/bin/env bash
# Start the miner supervisor detached (own session/process group).
#
# If a kryptex-miner.service unit for this install exists, it is started
# through systemd so the CPUQuota hard cap stays in effect.
#
# The CPU target is read from cpu.env. It can also be overridden for this
# start only:  KRYPTEX_CPU_PERCENT=20 ./start-miner.sh
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
. "$SELF_DIR/common.sh"

DIR="$(kryptex_install_dir)"
mkdir -p "$DIR/logs"

UNIT="$(kryptex_unit_for_dir "$DIR" 2>/dev/null || true)"
if [ -n "$UNIT" ]; then
    if systemctl --user is-active "$UNIT" >/dev/null 2>&1; then
        echo "miner already running ($UNIT)"
        exit 0
    fi
    if systemctl --user start "$UNIT" >/dev/null 2>&1; then
        for _ in 1 2 3 4 5; do
            systemctl --user is-active "$UNIT" >/dev/null 2>&1 && break
            sleep 1
        done
        if systemctl --user is-active "$UNIT" >/dev/null 2>&1; then
            echo "miner started ($UNIT)"
            exit 0
        fi
    fi
    echo "error: could not start $UNIT" >&2
    echo "       see: journalctl --user -u $UNIT -n 20" >&2
    exit 1
fi

if [[ -f "$DIR/run.pid" ]] && kill -0 "$(cat "$DIR/run.pid")" 2>/dev/null; then
    echo "miner already running (pid $(cat "$DIR/run.pid"))"
    exit 0
fi

cd "$DIR" || exit 1
setsid nohup "$DIR/run-miner.sh" >>"$DIR/logs/supervisor.log" 2>&1 &
sleep 1

if [[ -f "$DIR/run.pid" ]] && kill -0 "$(cat "$DIR/run.pid")" 2>/dev/null; then
    echo "miner started (pid $(cat "$DIR/run.pid"))"
else
    echo "miner did not start; see $DIR/logs/supervisor.log"
    tail -n 5 "$DIR/logs/supervisor.log" 2>/dev/null
    exit 1
fi
