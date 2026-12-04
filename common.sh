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
