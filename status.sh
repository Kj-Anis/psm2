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
