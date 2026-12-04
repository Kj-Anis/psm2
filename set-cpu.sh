#!/usr/bin/env bash
# Set how much CPU the miner may use, as a percentage of the whole machine.
#
#   ./set-cpu.sh 20     # about 20% of all logical CPUs
#   ./set-cpu.sh        # show the current setting
#
# Can be used before the miner starts and while it is running. The value is
# saved in cpu.env (survives restarts) and the live runtime config is
# re-rendered, which XMRig picks up through "watch": true.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
. "$SELF_DIR/common.sh"

DIR="$(kryptex_install_dir)"
RUNTIME="$(kryptex_runtime_path "$DIR")"
CORES="$(nproc 2>/dev/null || echo 1)"
case "$CORES" in ''|*[!0-9]*) CORES=1 ;; esac
(( CORES < 1 )) && CORES=1

usage() {
    cat >&2 <<EOF
usage: $(basename "$0") <percent 1-100>

  $(basename "$0") 20     use about 20% of the machine
  $(basename "$0") 100    use every CPU
  $(basename "$0")        show the current setting
EOF
}

show_current() {
    local pct="?" cores="$CORES"
    if [ -f "$DIR/cpu.env" ]; then
        # shellcheck disable=SC1091
        . "$DIR/cpu.env"
        pct="${KRYPTEX_CPU_PERCENT:-?}"
        case "${KRYPTEX_CPU_CORES:-}" in
            ''|*[!0-9]*) ;;
            *) cores="$KRYPTEX_CPU_CORES" ;;
        esac
    fi
    echo "install dir : $DIR"
    echo "cpu target  : ${pct}% of ${cores} logical CPUs"
    if [ -f "$RUNTIME" ] && command -v python3 >/dev/null 2>&1; then
        python3 - "$RUNTIME" <<'PY'
import json
import sys

try:
    cfg = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as exc:
    print("runtime     : unreadable (%s)" % exc)
    raise SystemExit(0)

cpu = cfg.get("cpu") or {}
rx = cpu.get("rx")
print("xmrig       : %s thread(s)" % (len(rx) if isinstance(rx, list) else "auto"))
print("hint        : %s" % cpu.get("max-threads-hint", "not set"))
PY
    fi
    local unit dropin
    dropin="$HOME/.config/systemd/user/kryptex-miner.service.d/cpu.conf"
    if unit="$(kryptex_unit_for_dir "$DIR" 2>/dev/null)"; then
        if [ -f "$dropin" ]; then
            echo "hard cap    : $(grep -oE 'CPUQuota=[0-9]+%' "$dropin" || echo systemd)"
        else
            echo "hard cap    : systemd (no quota drop-in)"
        fi
    elif [ -f "$(kryptex_cpulimit_pidfile "$DIR")" ] &&
         kill -0 "$(cat "$(kryptex_cpulimit_pidfile "$DIR")")" 2>/dev/null; then
        echo "hard cap    : cpulimit pid $(cat "$(kryptex_cpulimit_pidfile "$DIR")")"
    else
        echo "hard cap    : none (thread count only)"
    fi
}

if [ $# -eq 0 ]; then
    show_current
    exit 0
fi

pct="${1:-}"
case "$pct" in
    ''|*[!0-9]*) usage; exit 2 ;;
esac
pct=$((10#$pct))
if (( pct < 1 || pct > 100 )); then
    usage
    exit 2
fi

threads="$(kryptex_thread_count "$pct" "$CORES")"
quota="$(kryptex_cpu_quota "$pct" "$CORES")"

TPL="$(kryptex_template_path "$DIR")" || {
    echo "error: no config template found under $DIR" >&2
    exit 1
}
RENDER="$(kryptex_renderer "$DIR")" || {
    echo "error: render-config.py not found next to $DIR or these scripts" >&2
    exit 1
}
if [ ! -f "$DIR/wallet.env" ]; then
    echo "error: $DIR/wallet.env is missing" >&2
    exit 1
fi

# shellcheck disable=SC1091
. "$DIR/wallet.env"
login="${KRYPTEX_WALLET}/${KRYPTEX_WORKER:-rig1}"

mkdir -p "$DIR/config"

# Persist first so a restart keeps the new value.
cat > "$DIR/cpu.env.tmp" <<EOF
# Managed by set-cpu.sh.
KRYPTEX_CPU_PERCENT="$pct"
KRYPTEX_CPU_CORES="$CORES"
EOF
mv "$DIR/cpu.env.tmp" "$DIR/cpu.env"

python3 "$RENDER" "$TPL" "$RUNTIME" "$login" "${KRYPTEX_PASS:-x}" "$pct" "$CORES" >/dev/null
chmod 600 "$RUNTIME"

write_dropin() {
    local dropin="$HOME/.config/systemd/user/kryptex-miner.service.d/cpu.conf"
    mkdir -p "$(dirname "$dropin")"
    {
        echo "[Service]"
        echo "# Managed by set-cpu.sh"
        echo "CPUQuota=${quota}%"
    } >"$dropin"
}

systemd_quota() {
    local unit
    unit="$(kryptex_unit_for_dir "$DIR" 2>/dev/null)" || return 1
    write_dropin
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    if systemctl --user is-active "$unit" >/dev/null 2>&1; then
        systemctl --user set-property --runtime "$unit" "CPUQuota=${quota}%" >/dev/null 2>&1 ||
            systemctl --user restart "$unit" >/dev/null 2>&1 || true
    fi
    MODE="systemd CPUQuota=${quota}%"
}

cpulimit_quota() {
    kryptex_stop_cpulimit "$DIR"
    if (( pct >= 100 )); then
        MODE="none"
        return 0
    fi
    if ! command -v cpulimit >/dev/null 2>&1; then
        MODE="thread count only (install cpulimit or use the systemd service for an exact cap)"
        return 0
    fi
    local xpid
    xpid="$(pgrep -f "$DIR/bin/xmrig" 2>/dev/null | head -1 || true)"
    if [ -z "$xpid" ]; then
        MODE="thread count only until the miner starts (cpulimit attaches on start)"
        return 0
    fi
    cpulimit -l "$quota" -p "$xpid" >/dev/null 2>&1 &
    if kill -0 $! 2>/dev/null; then
        echo $! >"$(kryptex_cpulimit_pidfile "$DIR")"
        MODE="cpulimit limit=${quota}% (pid $xpid)"
    else
        MODE="thread count only (cpulimit failed; limit ${quota}% may be out of range)"
    fi
}

MODE=""
xpid="$(pgrep -f "$DIR/bin/xmrig" 2>/dev/null | head -1 || true)"
if [ -n "$xpid" ] && grep -q 'kryptex-miner.service' "/proc/$xpid/cgroup" 2>/dev/null; then
    if ! systemd_quota; then
        cpulimit_quota
    fi
elif [ -z "$xpid" ] && kryptex_unit_for_dir "$DIR" >/dev/null 2>&1; then
    if ! systemd_quota; then
        cpulimit_quota
    fi
else
    cpulimit_quota
fi

echo "install dir : $DIR"
echo "cpu target  : ${pct}% of ${CORES} logical CPUs"
echo "xmrig       : ${threads} thread(s) (explicit rx profile)"
echo "hard cap    : $MODE"
echo "runtime     : $RUNTIME"
