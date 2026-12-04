# psm — Kryptex XMRig CPU miner

RandomX (Monero) CPU miner for a Debian/Ubuntu x86_64 VPS. Installs a pinned
XMRig build, verifies its SHA-256, writes the pool config, keeps the miner
running, and limits CPU usage to a percentage you choose.

## Requirements

- Linux x86_64, Debian/Ubuntu, ~1 GB RAM (2.6 GB+ for RandomX fast mode)
- `python3` (config rendering), `curl` or `wget`, `util-linux` (`flock`)
- Builds on `kryptex-miner.service` (systemd user unit)
- Optional: `cpulimit` for an exact cap when running without systemd

## Install

```bash
bash deploy-kryptex.sh
```

Overrides (environment variables):

```bash
CPU_PERCENT=20 WORKER=rig2 bash deploy-kryptex.sh
WALLET=krx... BASE=$HOME/mining bash deploy-kryptex.sh
DRY_RUN=1 bash deploy-kryptex.sh        # install only, do not start
```

`CPU_PERCENT` is the share of the **whole machine** (all logical CPUs), 1–100.
The installer saves it to `cpu.env`, renders the runtime config with it, and
writes a matching systemd `CPUQuota`.

## Changing the CPU percentage

Before the first start, or any time later:

```bash
./set-cpu.sh 20     # save + apply 20% of the machine
./set-cpu.sh        # show the current setting
```

`./set-cpu.sh` works while the miner is running. It persists the value in
`cpu.env`, re-renders `config/runtime.json` (XMRig reloads it through
`"watch": true`), and updates the hard cap. For one start only, without
changing the saved value:

```bash
KRYPTEX_CPU_PERCENT=20 ./start-miner.sh
```

Precedence: exported `KRYPTEX_CPU_PERCENT` > `cpu.env` > 35. The core count is
saved alongside the percentage, so the thread count and quota stay the same
even if the service sees a different CPU affinity mask.

### How it is enforced

XMRig itself only limits by thread count, so the percentage is applied in two
layers:

1. **Thread count** — the nearest whole number of threads for the target share
   is written as an explicit RandomX profile (`cpu.rx`) in
   `config/runtime.json`. `max-threads-hint` is set to the same percentage for
   visibility, but the explicit profile is what XMRig uses.
2. **Hard cap** — the target is also applied as `CPUQuota` on
   `kryptex-miner.service` (`CPUQuota = percent × cores`), or as
   `cpulimit -l percent×cores` when the miner runs detached without systemd.
   Both count 100% as one CPU core, so the multiplication gives the share of
   the whole machine.

`CPUQuota` is exact even when the thread rounding is coarse. If neither systemd
nor `cpulimit` is available, only the thread count applies. Because the minimum
is one thread, a very small percentage on a machine with few CPUs can still
use one full core (1 thread on 2 vCPUs ≈ 50%). Install `cpulimit` for the
detached path:

```bash
sudo apt-get install -y cpulimit
```

RandomX dataset initialization briefly uses a full core regardless of the
target; the configured limit applies once mining starts.

## Managing the miner

```bash
./start-miner.sh      # start the supervisor detached
./stop-miner.sh       # stop supervisor, XMRig and the cpulimit guard
./status.sh           # process, saved/live CPU target, hard cap, pool, hashrate, shares
./set-credential.sh 'wallet-or-account'   # change the pool login (restarts if running)
```

Under the systemd unit, prefer the usual commands:

```bash
systemctl --user status kryptex-miner
systemctl --user restart kryptex-miner
journalctl --user -u kryptex-miner -f
```

## Layout

The repo uses `config/config.template.json`; `deploy-kryptex.sh` installs a
flat layout with `config.template.json` in the install root. All scripts find
either one through `common.sh`. `KRYPTEX_DIR=/path` forces the install
directory.

| File | Purpose |
|---|---|
| `common.sh` | install-dir/template/CPU helpers shared by every script |
| `render-config.py` | renders `config/runtime.json` with credentials + CPU target |
| `cpu.env` | persisted `KRYPTEX_CPU_PERCENT` plus the core count used when it was set |
| `set-cpu.sh` | set/show the target, before or after start |
| `set-credential.sh` | change the wallet/account login |
| `start-miner.sh` / `stop-miner.sh` / `status.sh` | process control and status |
| `run-miner.sh` | supervisor: render config, run XMRig, restart on exit, cpulimit |
| `config/config.template.json` | XMRig template (repo layout) |
| `config/runtime.json` | generated config XMRig actually runs (do not edit) |

Editing the template does not affect a running miner and is overwritten on
start; use `./set-cpu.sh` and `./set-credential.sh` instead.

## Troubleshooting

**Changing `max-threads-hint` does nothing.** XMRig reads
`config/runtime.json`, not the template, and the hint is only a thread-count
hint (percent of logical CPUs, rounded, minimum 1). Use `./set-cpu.sh N`, which
rewrites both the explicit `cpu.rx` profile and the hard cap.

**CPU is still higher than the target.** Check `./status.sh`:

- `hard cap : none` → install `cpulimit` or run through the systemd unit.
- `hard cap : cpulimit ...` but the process was restarted → run
  `./set-cpu.sh N` again, or start via the service.
- `live` shows the old thread count → the miner was started with an older
  script; restart it.

**Pool/login changed but the miner still uses the old one.** The login is
baked into `runtime.json` at supervisor start; `./set-credential.sh` restarts
the miner for you, or run `./stop-miner.sh && ./start-miner.sh`.
