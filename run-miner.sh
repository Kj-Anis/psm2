#!/usr/bin/env bash
# Supervisor: renders the runtime config, runs XMRig and restarts it if it
# exits. Singleton via flock.
#
# CPU target comes from, in order of precedence:
#   1. KRYPTEX_CPU_PERCENT exported by the caller
#   2. KRYPTEX_CPU_PERCENT in $DIR/cpu.env (written by set-cpu.sh)
#   3. 35 percent
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
. "$SELF_DIR/common.sh"

DIR="$(kryptex_install_dir)"
LOG="$DIR/logs/xmrig.log"
CONSOLE="$DIR/logs/xmrig.console.log"
SUPLOG="$DIR/logs/supervisor.log"
PIDFILE="$DIR/run.pid"
LOCK="$DIR/.miner.lock"
CPIDFILE="$(kryptex_cpulimit_pidfile "$DIR")"

mkdir -p "$DIR/logs" "$DIR/config"
cd "$DIR" || exit 1

# Singleton lock: only one supervisor may run.
exec 9>"$LOCK"
if ! flock -n 9; then
    echo "[supervisor] another instance is already running; exiting" >>"$SUPLOG"
    exit 0
fi

# An explicitly exported percentage wins over cpu.env.
ENV_PCT="${KRYPTEX_CPU_PERCENT:-}"

# shellcheck disable=SC1091
source "$DIR/wallet.env"

if [[ -z "${KRYPTEX_WALLET:-}" || "${KRYPTEX_WALLET}" == *PLACEHOLDER* ]]; then
    echo "[supervisor] ERROR: KRYPTEX_WALLET is empty in $DIR/wallet.env" >>"$SUPLOG"
    echo "[supervisor] Set it to your Kryptex XMR wallet address or Kryptex account username." >>"$SUPLOG"
    exit 78
fi

if [ -f "$DIR/cpu.env" ]; then
    # shellcheck disable=SC1091
    source "$DIR/cpu.env"
fi
if [ -n "$ENV_PCT" ]; then
    KRYPTEX_CPU_PERCENT="$ENV_PCT"
fi

PCT="$(kryptex_cpu_percent "${KRYPTEX_CPU_PERCENT:-35}")"
# Use the core count recorded when the target was set. The service cgroup can
# expose a smaller affinity mask than the machine, which would otherwise
# change the thread count behind the user's back.
CORES="${KRYPTEX_CPU_CORES:-}"
case "$CORES" in
    ''|*[!0-9]*) CORES="$(nproc 2>/dev/null || echo 1)" ;;
esac
case "$CORES" in ''|*[!0-9]*) CORES=1 ;; esac
(( CORES < 1 )) && CORES=1
QUOTA="$(kryptex_cpu_quota "$PCT" "$CORES")"
THREADS="$(kryptex_thread_count "$PCT" "$CORES")"
QUOTA_MODE="${KRYPTEX_QUOTA_MODE:-}"
# Older units may not export KRYPTEX_QUOTA_MODE; detect the cgroup instead.
if [ -z "$QUOTA_MODE" ] && grep -q 'kryptex-miner.service' /proc/self/cgroup 2>/dev/null; then
    QUOTA_MODE="systemd"
fi

LOGIN="${KRYPTEX_WALLET}/${KRYPTEX_WORKER:-rig1}"
RUNTIME="$(kryptex_runtime_path "$DIR")"

if ! command -v python3 >/dev/null 2>&1; then
    echo "[supervisor] ERROR: python3 is required to render the config" >>"$SUPLOG"
    exit 1
fi

TPL="$(kryptex_template_path "$DIR")" || {
    echo "[supervisor] ERROR: no config template in $DIR (looked for config/config.template.json and config.template.json)" >>"$SUPLOG"
    exit 1
}
RENDER="$(kryptex_renderer "$DIR")" || {
    echo "[supervisor] ERROR: render-config.py not found next to $DIR or these scripts" >>"$SUPLOG"
    exit 1
}

rm -f "$RUNTIME"
if ! python3 "$RENDER" "$TPL" "$RUNTIME" "$LOGIN" "${KRYPTEX_PASS:-x}" "$PCT" "$CORES" >/dev/null 2>>"$SUPLOG"; then
    echo "[supervisor] ERROR: failed to render runtime config from $TPL" >>"$SUPLOG"
    exit 1
fi
if [ ! -s "$RUNTIME" ]; then
    echo "[supervisor] ERROR: rendered runtime config is empty" >>"$SUPLOG"
    exit 1
fi
chmod 600 "$RUNTIME"

echo "[supervisor] cpu target=${PCT}% of ${CORES} cores -> ${THREADS} thread(s), quota ${QUOTA}%" >>"$SUPLOG"

echo $$ >"$PIDFILE"
echo "[supervisor] starting pid=$$ login=$LOGIN" >>"$SUPLOG"

child=""
STOP=0
stop_children() {
    STOP=1
    kryptex_stop_cpulimit "$DIR"
    if [[ -n "$child" ]] && kill -0 "$child" 2>/dev/null; then
        kill -TERM "$child" 2>/dev/null
    fi
}
trap stop_children TERM INT
cleanup() {
    kryptex_stop_cpulimit "$DIR"
    rm -f "$PIDFILE"
    echo "[supervisor] stopped" >>"$SUPLOG"
}
trap cleanup EXIT

# Attach a hard CPU cap to the XMRig process when systemd is not doing it.
# cpulimit's limit unit is "percent of one CPU", same as systemd's CPUQuota,
# so the target share of the whole machine is percent * cores.
apply_cpulimit() {
    local pid="$1"
    [ "$QUOTA_MODE" = "systemd" ] && return 0
    (( PCT >= 100 )) && return 0
    command -v cpulimit >/dev/null 2>&1 || return 0
    kryptex_stop_cpulimit "$DIR"
    cpulimit -l "$QUOTA" -p "$pid" >/dev/null 2>&1 &
    echo $! >"$CPIDFILE"
}

while (( STOP == 0 )); do
    # Keep the console capture from growing without bound.
    if [[ -f "$CONSOLE" ]] && (( $(stat -c%s "$CONSOLE") > 10485760 )); then
        : >"$CONSOLE"
    fi

    echo "[supervisor] $(date -Is) launching xmrig" >>"$SUPLOG"
    "$DIR/bin/xmrig" --config "$RUNTIME" --no-color >>"$CONSOLE" 2>&1 &
    child=$!
    apply_cpulimit "$child"
    wait "$child"
    rc=$?
    child=""
    kryptex_stop_cpulimit "$DIR"

    (( STOP == 1 )) && break
    echo "[supervisor] $(date -Is) xmrig exited rc=$rc; restarting in 10s" >>"$SUPLOG"
    sleep 10 &
    wait $!
done
