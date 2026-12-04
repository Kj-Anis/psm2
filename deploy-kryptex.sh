#!/usr/bin/env bash
# ============================================================================
#  Kryptex XMR (Monero / RandomX) CPU miner - one-shot installer
#
#  Target : Debian/Ubuntu x86_64 VPS, normal user (root also works)
#  Does   : installs XMRig static build, verifies SHA-256, writes config,
#           sets up auto-restart (systemd --user + cron @reboot fallback),
#           applies a CPU limit, starts mining and verifies hashrate.
#
#  Usage:
#     bash deploy-kryptex.sh
#     CPU_PERCENT=20 bash deploy-kryptex.sh
#     WORKER=rig2 bash deploy-kryptex.sh
#
#  Env overrides:
#     WALLET=...      Kryptex wallet or account username (default below)
#     WORKER=...      worker name (default: sanitized hostname)
#     POOL=host:port  (default xmr.kryptex.network:7029)
#     CPU_PERCENT=... target CPU share of the whole machine, 1-100 (default 35)
#     XMRIG_VER=...   (default 6.27.0)
#     BASE=...        install dir (default $HOME/kryptex-miner)
#     API_PORT=...    local read-only API (default 18080)
#     WAIT_SHARES=... seconds to wait for first accepted share (default 120)
#     DRY_RUN=1       install/config only, do not start or enable
# ============================================================================
set -euo pipefail

WALLET="${WALLET:-krxX28ZGR4}"
WORKER="${WORKER:-$(hostname -s 2>/dev/null || echo rig1)}"
WORKER="$(printf '%s' "$WORKER" | tr -cd 'A-Za-z0-9_-' | cut -c1-32)"
[ -n "$WORKER" ] || WORKER="rig1"
POOL="${POOL:-xmr.kryptex.network:7029}"
XMRIG_VER="${XMRIG_VER:-6.27.0}"
BASE="${BASE:-$HOME/kryptex-miner}"
API_PORT="${API_PORT:-18080}"
WAIT_SHARES="${WAIT_SHARES:-120}"
DRY_RUN="${DRY_RUN:-0}"
CPU_PERCENT="${CPU_PERCENT:-35}"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

# --- sanity checks -----------------------------------------------------------
[ "$(uname -s)" = "Linux" ] || die "Linux only"
[ "$(uname -m)" = "x86_64" ] || die "this build is x86_64 only (found $(uname -m)); XMRig has no official static arm64 Linux build"
case "$WALLET" in
    ""|*[!A-Za-z0-9._@-]*) die "WALLET contains unsupported characters: '$WALLET'" ;;
esac
case "$POOL" in
    *[!A-Za-z0-9.:_-]*) die "POOL contains unsupported characters: '$POOL'" ;;
esac
case "$CPU_PERCENT" in
    ''|*[!0-9]*) die "CPU_PERCENT must be an integer between 1 and 100" ;;
esac
CPU_PERCENT=$((10#$CPU_PERCENT))
(( CPU_PERCENT >= 1 && CPU_PERCENT <= 100 )) || die "CPU_PERCENT must be between 1 and 100"

MEM_MB="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)"
CORES="$(nproc 2>/dev/null || echo 1)"
[ "$MEM_MB" -ge 900 ] || die "need at least ~1 GB RAM (found ${MEM_MB} MB)"

QUOTA=$((CPU_PERCENT * CORES))

RX_MODE="auto"
if [ "$MEM_MB" -lt 2600 ]; then
    RX_MODE="light"
    warn "only ${MEM_MB} MB RAM: using RandomX light mode (works, but slower)"
fi

# --- downloader --------------------------------------------------------------
DL=""
if command -v curl >/dev/null 2>&1; then DL="curl"
elif command -v wget >/dev/null 2>&1; then DL="wget"
else die "need curl or wget"
fi
fetch() {
    case "$DL" in
        curl) curl -fsSL --retry 3 --connect-timeout 15 -o "$2" "$1" ;;
        wget) wget -q -T 30 -O "$2" "$1" ;;
    esac
}
api_get() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 5 "http://127.0.0.1:${API_PORT}/2/summary"
    else
        wget -q -T 5 -O - "http://127.0.0.1:${API_PORT}/2/summary"
    fi
}

log "Kryptex miner install -> $BASE"
log "login: ${WALLET}/${WORKER}  pool: ${POOL}  cores: ${CORES}  ram: ${MEM_MB} MB  randomx: ${RX_MODE}  cpu: ${CPU_PERCENT}%"

mkdir -p "$BASE/bin" "$BASE/config" "$BASE/logs"

# --- fetch XMRig + verify checksum ------------------------------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REL="https://github.com/xmrig/xmrig/releases/download/v${XMRIG_VER}"
TARBALL="xmrig-${XMRIG_VER}-linux-static-x64.tar.gz"

log "downloading XMRig ${XMRIG_VER} ..."
fetch "$REL/$TARBALL" "$TMP/$TARBALL"
fetch "$REL/SHA256SUMS" "$TMP/SHA256SUMS"

EXPECTED="$(awk -v f="$TARBALL" '{n=$2; sub(/^\*/,"",n); if (n==f) {print $1; exit}}' "$TMP/SHA256SUMS")"
[ -n "$EXPECTED" ] || die "could not find checksum for $TARBALL"
ACTUAL="$(sha256sum "$TMP/$TARBALL" | awk '{print $1}')"
[ "$EXPECTED" = "$ACTUAL" ] || die "SHA-256 mismatch (expected $EXPECTED, got $ACTUAL)"
log "checksum OK"

tar -xzf "$TMP/$TARBALL" -C "$TMP"
install -m 755 "$TMP/xmrig-${XMRIG_VER}/xmrig" "$BASE/bin/xmrig"
[ "$("$BASE/bin/xmrig" --version 2>/dev/null | head -1)" ] || die "xmrig binary failed to run"
log "xmrig installed: $("$BASE/bin/xmrig" --version 2>/dev/null | head -1)"

# --- credentials -------------------------------------------------------------
umask 077
cat > "$BASE/wallet.env" <<EOF
KRYPTEX_WALLET="$WALLET"
KRYPTEX_WORKER="$WORKER"
KRYPTEX_PASS="x"
EOF
chmod 600 "$BASE/wallet.env"

cat > "$BASE/cpu.env" <<EOF
# Managed by deploy-kryptex.sh / set-cpu.sh.
KRYPTEX_CPU_PERCENT="$CPU_PERCENT"
KRYPTEX_CPU_CORES="$CORES"
EOF

# --- config template ---------------------------------------------------------
cat > "$BASE/config.template.json" <<'JSON'
{
    "api": { "id": null, "worker-id": null },
    "http": {
        "enabled": true,
        "host": "127.0.0.1",
        "port": __API_PORT__,
        "access-token": null,
        "restricted": true
    },
    "autosave": false,
    "background": false,
    "colors": false,
    "title": true,
    "randomx": {
        "init": -1,
        "init-avx2": -1,
        "mode": "__RX_MODE__",
        "1gb-pages": false,
        "rdmsr": true,
        "wrmsr": true,
        "cache_qos": false,
        "numa": true,
        "scratchpad_prefetch_mode": 1
    },
    "cpu": {
        "enabled": true,
        "huge-pages": true,
        "huge-pages-jit": false,
        "hw-aes": null,
        "priority": null,
        "memory-pool": false,
        "yield": true,
        "max-threads-hint": 35,
        "asm": true,
        "argon2-impl": null,
        "cn/0": false,
        "cn-lite/0": false
    },
    "donate-level": 1,
    "donate-over-proxy": 1,
    "log-file": "logs/xmrig.log",
    "pools": [
        {
            "algo": null,
            "coin": "XMR",
            "url": "__POOL__",
            "user": "__LOGIN__",
            "pass": "__PASS__",
            "rig-id": null,
            "nicehash": false,
            "keepalive": true,
            "enabled": true,
            "tls": false,
            "tls-fingerprint": null,
            "daemon": false,
            "socks5": null,
            "self-select": null,
            "submit-to-origin": false
        }
    ],
    "print-time": 60,
    "health-print-time": 60,
    "dmi": true,
    "retries": 5,
    "retry-pause": 5,
    "syslog": false,
    "tls": {
        "enabled": false,
        "protocols": null,
        "cert": null,
        "cert_key": null,
        "ciphers": null,
        "ciphersuites": null,
        "dhparam": null
    },
    "dns": { "ipv6": false, "ttl": 30 },
    "user-agent": null,
    "verbose": 0,
    "watch": true,
    "pause-on-battery": false,
    "pause-on-active": false
}
JSON

sed -e "s|__POOL__|${POOL}|g" \
    -e "s|__RX_MODE__|${RX_MODE}|g" \
    -e "s|__API_PORT__|${API_PORT}|g" \
    "$BASE/config.template.json" > "$BASE/config.template.json.tmp"
mv "$BASE/config.template.json.tmp" "$BASE/config.template.json"
chmod 644 "$BASE/config.template.json"

# --- shared shell helpers ----------------------------------------------------
# NOTE: the heredocs below are the standalone-install fallbacks. When this
# script runs from a checkout, the repo copies next to it overwrite them, so
# the two can only drift for a curl|bash install.
cat > "$BASE/common.sh" <<'COMMON'
#!/usr/bin/env bash
# Shared helpers for the Kryptex/XMRig scripts.
#
# Everything here is POSIX-ish bash 4 and has no dependency on the current
# working directory, so the same file works for the repo layout and for the
# self-contained install written by deploy-kryptex.sh.

# Locate the install directory (the one that holds bin/xmrig, wallet.env and
# the config template). KRYPTEX_DIR always wins when set.
kryptex_install_dir() {
    if [ -n "${KRYPTEX_DIR:-}" ]; then
        printf '%s\n' "$KRYPTEX_DIR"
        return 0
    fi

    local self d
    self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

    # A real install next to these scripts (deploy-kryptex.sh layout) wins.
    if [ -x "$self/bin/xmrig" ]; then
        printf '%s\n' "$self"
        return 0
    fi

    for d in "$HOME/kryptex-miner" "$HOME/mining"; do
        if [ -x "$d/bin/xmrig" ] || [ -f "$d/config/config.template.json" ] || [ -f "$d/config.template.json" ]; then
            printf '%s\n' "$d"
            return 0
        fi
    done

    # Last resort: the directory these scripts live in.
    printf '%s\n' "$self"
}

# The template can live in config/config.template.json (repo layout) or in
# config.template.json (deploy-kryptex.sh layout).
kryptex_template_path() {
    if [ -f "$1/config/config.template.json" ]; then
        printf '%s\n' "$1/config/config.template.json"
    elif [ -f "$1/config.template.json" ]; then
        printf '%s\n' "$1/config.template.json"
    else
        return 1
    fi
}

# Runtime config path is the same for both layouts.
kryptex_runtime_path() {
    printf '%s\n' "$1/config/runtime.json"
}

# Validate a percentage. Falls back to $KRYPTEX_CPU_DEFAULT (or 35).
kryptex_cpu_percent() {
    local pct="${1:-${KRYPTEX_CPU_PERCENT:-${KRYPTEX_CPU_DEFAULT:-35}}}"
    case "$pct" in
        ''|*[!0-9]*) pct="${KRYPTEX_CPU_DEFAULT:-35}" ;;
    esac
    pct=$((10#$pct))
    if (( pct < 1 || pct > 100 )); then
        pct="${KRYPTEX_CPU_DEFAULT:-35}"
    fi
    printf '%s\n' "$pct"
}

# Nearest whole number of mining threads for a target share of the machine.
# XMRig can only limit by thread count; the exact percentage is enforced by
# the cgroup/cpulimit layer added by set-cpu.sh when available.
kryptex_thread_count() {
    local pct="$1" cores="$2" n
    if (( pct >= 100 )); then
        printf '%s\n' "$cores"
        return 0
    fi
    n=$(( (cores * pct + 50) / 100 ))
    (( n < 1 )) && n=1
    (( n > cores )) && n="$cores"
    printf '%s\n' "$n"
}

# CPU quota in systemd/cpulimit units (100% == one logical CPU).
kryptex_cpu_quota() {
    printf '%s\n' "$(( $1 * $2 ))"
}

# Find render-config.py next to the install dir or next to these scripts.
kryptex_renderer() {
    local dir="$1" self
    if [ -f "$dir/render-config.py" ]; then
        printf '%s\n' "$dir/render-config.py"
        return 0
    fi
    self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    if [ -f "$self/render-config.py" ]; then
        printf '%s\n' "$self/render-config.py"
        return 0
    fi
    return 1
}

# Path of the PID file used by the optional cpulimit guard.
kryptex_cpulimit_pidfile() {
    printf '%s\n' "$1/cpulimit.pid"
}

# Print the systemd unit name when kryptex-miner.service actually points at
# install dir $1. Guards against a stale unit left by an older install.
kryptex_unit_for_dir() {
    local dir="$1"
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl --user cat kryptex-miner.service 2>/dev/null |
        grep -qF "ExecStart=$dir/run-miner.sh" || return 1
    printf '%s\n' "kryptex-miner.service"
}

kryptex_stop_cpulimit() {
    local pidfile
    pidfile="$(kryptex_cpulimit_pidfile "$1")"
    if [ -f "$pidfile" ]; then
        kill "$(cat "$pidfile")" 2>/dev/null || true
        rm -f "$pidfile"
    fi
}
COMMON

# --- runtime config renderer -------------------------------------------------
cat > "$BASE/render-config.py" <<'PYFILE'
#!/usr/bin/env python3
"""Render a runtime XMRig config with credentials and a CPU target.

Usage:
    render-config.py TEMPLATE OUTPUT LOGIN PASSWORD PERCENT [CORES]

PERCENT is the target share of the whole machine (1-100). XMRig only knows
how to limit by thread count, so the nearest whole number of threads is
written as an explicit RandomX profile (cpu["rx"]). The percentage is also
stored in cpu["max-threads-hint"] so it stays visible in the rendered config.

Prints the number of threads that were configured.
"""

import json
import os
import sys


def main():
    if len(sys.argv) not in (6, 7):
        sys.stderr.write(__doc__)
        return 2

    template, output, login, password, percent = sys.argv[1:6]
    cores = int(sys.argv[6]) if len(sys.argv) == 7 else (os.cpu_count() or 1)
    pct = int(percent)

    if not 1 <= pct <= 100:
        sys.stderr.write("cpu percent must be between 1 and 100\n")
        return 2
    if cores < 1:
        cores = 1

    threads = cores if pct >= 100 else max(1, (cores * pct + 50) // 100)

    with open(template, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)

    pools = cfg.setdefault("pools", [{}])
    if not pools:
        pools.append({})
    pools[0]["user"] = login
    pools[0]["pass"] = password

    cpu = cfg.setdefault("cpu", {})
    cpu["max-threads-hint"] = pct
    # -1 means "no fixed affinity", so the config stays valid on any machine
    # (including containers whose CPU IDs do not start at 0).
    cpu["rx"] = [-1] * threads

    tmp = output + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(cfg, fh, indent=4)
        fh.write("\n")
    os.replace(tmp, output)

    try:
        os.chmod(output, 0o600)
    except OSError:
        pass

    print(threads)
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYFILE

# --- supervisor --------------------------------------------------------------
cat > "$BASE/run-miner.sh" <<'EOS'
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
EOS

# --- live CPU setter ---------------------------------------------------------
cat > "$BASE/set-cpu.sh" <<'EOS'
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
EOS

# --- start / stop / status ---------------------------------------------------
cat > "$BASE/start-miner.sh" <<'EOS'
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
EOS

cat > "$BASE/stop-miner.sh" <<'EOS'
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
EOS

cat > "$BASE/status.sh" <<'EOS'
#!/usr/bin/env bash
# Show miner status: process, CPU target, pool connection, hashrate, shares.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
. "$SELF_DIR/common.sh"

DIR="$(kryptex_install_dir)"
RUNTIME="$(kryptex_runtime_path "$DIR")"

echo "== process =="
if [[ -f "$DIR/run.pid" ]] && kill -0 "$(cat "$DIR/run.pid")" 2>/dev/null; then
    echo "supervisor running (pid $(cat "$DIR/run.pid"))"
else
    echo "supervisor NOT running"
fi
pgrep -af "$DIR/bin/xmrig" || echo "xmrig process not found"

echo
echo "== cpu =="
PCT="not set"
if [ -f "$DIR/cpu.env" ]; then
    # shellcheck disable=SC1091
    . "$DIR/cpu.env"
    PCT="${KRYPTEX_CPU_PERCENT:-?}"
fi
CORES="$(nproc 2>/dev/null || echo 1)"
case "$CORES" in ''|*[!0-9]*) CORES=1 ;; esac
case "${KRYPTEX_CPU_CORES:-}" in
    ''|*[!0-9]*) ;;
    *) CORES="$KRYPTEX_CPU_CORES" ;;
esac
echo "saved    : ${PCT}% of ${CORES} logical CPUs"
if [ -f "$RUNTIME" ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$RUNTIME" <<'PY'
import json
import sys

try:
    cfg = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as exc:
    print("runtime  : unreadable (%s)" % exc)
    raise SystemExit(0)

cpu = cfg.get("cpu") or {}
rx = cpu.get("rx")
print("live     : %s%% target, %s thread(s) in the rx profile"
      % (cpu.get("max-threads-hint", "?"),
         len(rx) if isinstance(rx, list) else "auto"))
PY
fi
XPID="$(pgrep -f "$DIR/bin/xmrig" 2>/dev/null | head -1 || true)"
UNIT="$(kryptex_unit_for_dir "$DIR" 2>/dev/null || true)"
DROPIN="$HOME/.config/systemd/user/kryptex-miner.service.d/cpu.conf"
CPIDFILE="$(kryptex_cpulimit_pidfile "$DIR")"
if [ -n "$XPID" ] && grep -q 'kryptex-miner.service' "/proc/$XPID/cgroup" 2>/dev/null; then
    if [ -f "$DROPIN" ]; then
        echo "hard cap : $(grep -oE 'CPUQuota=[0-9]+%' "$DROPIN" || echo systemd)"
    else
        echo "hard cap : systemd (no quota drop-in)"
    fi
elif [ -f "$CPIDFILE" ] && kill -0 "$(cat "$CPIDFILE")" 2>/dev/null; then
    echo "hard cap : cpulimit pid $(cat "$CPIDFILE")"
elif [ -n "$UNIT" ] && systemctl --user is-active "$UNIT" >/dev/null 2>&1; then
    echo "hard cap : systemd ($(grep -oE 'CPUQuota=[0-9]+%' "$DROPIN" 2>/dev/null || echo active)), waiting for xmrig"
elif [ -n "$UNIT" ] && [ -f "$DROPIN" ]; then
    echo "hard cap : configured $(grep -oE 'CPUQuota=[0-9]+%' "$DROPIN" || echo systemd) (applies when the service starts)"
else
    echo "hard cap : none (thread count only)"
fi

echo
echo "== pool / hashrate / shares =="
API_PORT=18080
if [ -f "$RUNTIME" ] && command -v python3 >/dev/null 2>&1; then
    API_PORT="$(python3 - "$RUNTIME" <<'PY'
import json
import sys

try:
    cfg = json.load(open(sys.argv[1], encoding="utf-8"))
    print((cfg.get("http") or {}).get("port") or 18080)
except Exception:
    print(18080)
PY
)"
fi
API="http://127.0.0.1:${API_PORT}/2/summary"

BODY=""
if command -v curl >/dev/null 2>&1; then
    BODY="$(curl -fsS --max-time 5 "$API" 2>/dev/null || true)"
elif command -v wget >/dev/null 2>&1; then
    BODY="$(wget -q -T 5 -O - "$API" 2>/dev/null || true)"
fi

if [ -z "$BODY" ]; then
    echo "API unavailable ($API)"
elif command -v python3 >/dev/null 2>&1; then
    printf '%s' "$BODY" | python3 -c '
import json
import sys

d = json.load(sys.stdin)
r = d.get("results") or {}
c = d.get("connection") or {}
h = (d.get("hashrate") or {}).get("total") or [0, 0, 0]
h = (list(h) + [0, 0, 0])[:3]
good = r.get("shares_good") or 0
total = r.get("shares_total") or 0
print("pool     :", c.get("pool"))
print("algo     :", c.get("algo"))
print("uptime   :", d.get("uptime"), "s")
print("hashrate :", round((h[0] or 0) / 1000, 1), "kH/s (10s),",
      round((h[1] or 0) / 1000, 1), "kH/s (60s),",
      round((h[2] or 0) / 1000, 1), "kH/s (15m)")
print("shares   :", good, "accepted /", total, "total /", total - good, "rejected")
errs = r.get("error_log") or []
print("last err :", errs[-1] if errs else "none")
'
else
    printf '%s\n' "$BODY"
fi

echo
echo "== last log lines =="
tail -n 12 "$DIR/logs/xmrig.log" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'
EOS

cat > "$BASE/set-credential.sh" <<'EOS'
#!/usr/bin/env bash
# Set the Kryptex login, then start the miner and show status.
# Usage: ./set-credential.sh 'wallet-or-username'
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
. "$SELF_DIR/common.sh"

DIR="$(kryptex_install_dir)"

cred="${1:-}"
if [[ -z "$cred" ]]; then
    read -r -p "Kryptex XMR wallet address or account username: " cred
fi

# Pool login is "<credential>/<worker>", so the credential itself must not
# contain a slash or whitespace.
if [[ -z "$cred" ]]; then
    echo "error: empty credential" >&2
    exit 1
fi
if [[ "$cred" == */* || "$cred" =~ [[:space:]] ]]; then
    echo "error: credential must not contain '/' or whitespace" >&2
    exit 1
fi

if [ ! -f "$DIR/wallet.env" ]; then
    echo "error: $DIR/wallet.env is missing" >&2
    exit 1
fi

python3 - "$DIR/wallet.env" "$cred" <<'PY'
import re, sys
path, cred = sys.argv[1], sys.argv[2]
text = open(path).read()
line = 'KRYPTEX_WALLET="%s"' % cred.replace('\\', '\\\\').replace('"', '\\"')
if re.search(r'^KRYPTEX_WALLET=.*$', text, re.M):
    text = re.sub(r'^KRYPTEX_WALLET=.*$', line, text, count=1, flags=re.M)
else:
    text += line + "\n"
open(path, 'w').write(text)
PY
chmod 600 "$DIR/wallet.env"
echo "credential saved to $DIR/wallet.env"

if [[ -f "$DIR/run.pid" ]] && kill -0 "$(cat "$DIR/run.pid")" 2>/dev/null; then
    # The pool login is baked into runtime.json when the supervisor starts, so
    # restart to pick up the new credential.
    "$DIR/stop-miner.sh"
fi

"$DIR/start-miner.sh"
sleep 20
"$DIR/status.sh"
EOS

chmod 755 "$BASE/run-miner.sh" "$BASE/start-miner.sh" "$BASE/stop-miner.sh" \
          "$BASE/status.sh" "$BASE/set-cpu.sh" "$BASE/render-config.py" \
          "$BASE/set-credential.sh"
chmod 644 "$BASE/common.sh"

# When the installer runs from a checkout, prefer the repo copies of the
# scripts over the embedded fallbacks so the two can never drift apart.
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
if [ "$SRC_DIR" != "$BASE" ]; then
    for f in common.sh render-config.py run-miner.sh set-cpu.sh \
             start-miner.sh stop-miner.sh status.sh set-credential.sh; do
        [ -f "$SRC_DIR/$f" ] && install -m 755 "$SRC_DIR/$f" "$BASE/$f"
    done
    chmod 644 "$BASE/common.sh"
fi

# --- autostart: systemd user unit (preferred) + cron fallback ----------------
UNIT_DIR="$HOME/.config/systemd/user"
UNIT="$UNIT_DIR/kryptex-miner.service"
mkdir -p "$UNIT_DIR"
cat > "$UNIT" <<EOF
[Unit]
Description=Kryptex XMRig CPU miner (Monero/RandomX)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$BASE
ExecStart=$BASE/run-miner.sh
Restart=on-failure
RestartSec=10
RestartPreventExitStatus=78
Nice=5
Environment=KRYPTEX_QUOTA_MODE=systemd

[Install]
WantedBy=default.target
EOF

# Hard CPU cap. systemd's CPUQuota is in "percent of one CPU" units, so a
# target share of the whole machine is CPU_PERCENT * CORES.
mkdir -p "$UNIT_DIR/kryptex-miner.service.d"
cat > "$UNIT_DIR/kryptex-miner.service.d/cpu.conf" <<EOF
[Service]
# Managed by set-cpu.sh
CPUQuota=${QUOTA}%
EOF

SYSTEMD_OK=0
if command -v systemctl >/dev/null 2>&1; then
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    if systemctl --user show-environment >/dev/null 2>&1; then
        SYSTEMD_OK=1
    fi
fi

if [ "$DRY_RUN" != "1" ]; then
    if [ "$SYSTEMD_OK" = "1" ]; then
        log "installing systemd user service"
        systemctl --user daemon-reload || true
        systemctl --user enable kryptex-miner.service || warn "could not enable service"
        systemctl --user restart kryptex-miner.service || warn "could not start service"
        loginctl enable-linger "$(id -un)" >/dev/null 2>&1 \
            || warn "enable-linger failed; the service starts when you log in and after reboot only with linger enabled"
    else
        log "systemd --user unavailable, using cron + detached process"
        if command -v crontab >/dev/null 2>&1; then
            ( crontab -l 2>/dev/null | grep -vF "$BASE/start-miner.sh"; \
              echo "@reboot $BASE/start-miner.sh" ) | crontab - 2>/dev/null \
              || warn "could not install @reboot cron entry"
        fi
        if ! command -v cpulimit >/dev/null 2>&1 && [ "$CPU_PERCENT" -lt 100 ]; then
            warn "cpulimit is not installed; only the thread count will limit CPU"
            warn "install it with: sudo apt-get install -y cpulimit"
        fi
        "$BASE/start-miner.sh"
    fi
else
    log "DRY_RUN=1: skipping service start, enable, and crontab changes"
fi

# --- verification ------------------------------------------------------------
if [ "$DRY_RUN" != "1" ]; then
    log "waiting for miner to come up ..."
    for _ in $(seq 1 30); do
        sleep 5
        if api_get >/dev/null 2>&1; then break; fi
    done

    "$BASE/status.sh" || true

    if [ "$WAIT_SHARES" -gt 0 ]; then
        log "waiting up to ${WAIT_SHARES}s for an accepted share (pool vardiff may take a while) ..."
        deadline=$((SECONDS + WAIT_SHARES))
        while [ "$SECONDS" -lt "$deadline" ]; do
            if api_get 2>/dev/null | grep -Eq '"shares_good": *[1-9]'; then
                log "accepted share observed"
                break
            fi
            sleep 10 &
            wait $!
        done
    fi

    log "done. commands:"
    printf '    %s/status.sh\n    %s/set-cpu.sh 20\n    %s/stop-miner.sh\n    %s/start-miner.sh\n' "$BASE" "$BASE" "$BASE" "$BASE"
    printf '    API: http://127.0.0.1:%s/2/summary\n' "$API_PORT"
else
    log "DRY_RUN complete. files written to $BASE"
fi
