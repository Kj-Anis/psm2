#!/usr/bin/env bash
# Stop the miner supervisor and its XMRig child, including the cpulimit guard.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
. "$SELF_DIR/common.sh"

DIR="$(kryptex_install_dir)"
kryptex_stop_cpulimit "$DIR"

UNIT="$(kryptex_unit_for_dir "$DIR" 2>/dev/null || true)"
if [ -n "$UNIT" ] && systemctl --user is-active "$UNIT" >/dev/null 2>&1; then
    systemctl --user stop "$UNIT" || true
    kryptex_stop_cpulimit "$DIR"
    echo "miner stopped ($UNIT)"
    exit 0
fi

if [[ ! -f "$DIR/run.pid" ]]; then
    pkill -f "$DIR/bin/xmrig" 2>/dev/null
    echo "not running"
    exit 0
fi

pid="$(cat "$DIR/run.pid")"
if kill -0 "$pid" 2>/dev/null; then
    # Supervisor is its own process-group leader (started via setsid).
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
    done
    kill -KILL -- "-$pid" 2>/dev/null || true
    echo "miner stopped"
else
    echo "stale pidfile"
fi
rm -f "$DIR/run.pid"
pkill -f "$DIR/bin/xmrig" 2>/dev/null || true
kryptex_stop_cpulimit "$DIR"
exit 0
