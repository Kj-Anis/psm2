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
