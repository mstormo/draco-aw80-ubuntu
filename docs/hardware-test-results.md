# Hardware test results

Real-board runs of the update and boot-safety path on a Tronsmart Draco AW80 (SD boot,
Ubuntu 26.04, `draco-aw80-support` 0.2.6, U-Boot 2026.10+draco1).

## 2026-12-03 — U-Boot update

- `apt install u-boot-draco-aw80`, then `draco-update-uboot --yes …/u-boot-sunxi-with-spl.bin`:
  written to the SD at 8 KiB and verified by read-back.
- First boot: the env was invalid (the previous U-Boot never saved one); the new U-Boot saved its
  defaults and restarted once. From Linux afterwards: `draco_env=1`, `bootlimit=3`,
  `altbootcmd=… extlinux-fallback.conf …`.

## 2026-12-03 — kernel update, healthy trial

CI-built `linux-image-7.0.14-46-draco1` (Ubuntu-7.0.0-46.46) from the GitHub apt repository:

1. `apt install linux-image-draco` → hook: trial armed (`upgrade_available=1 bootcount=0`), new
   kernel is the main-menu default, fallback = `7.0.14-draco`, `/run/reboot-required` written,
   both kernels in `02draco-keep-kernels`.
2. Reboot → U-Boot counted the boot (`bootcount=1`), the trial kernel came up with WiFi; the boot
   snapshot recorded running = menu default, unconfirmed, armed, vmlinuz/DTB hashes.
3. `draco-boot-confirm`: healthy (baseline: default route, no failed units) → `7.0.14-46-draco1`
   known-good, `7.0.14-draco` previous known-good, counter cleared, reboot flag removed.

## 2026-12-03 — forced fallback

A local `7.0.14-46-draco2` build installed as the trial, plus a test unit that fails only on that
kernel (`ConditionKernelVersion=7.0.14-46-draco2`, `ExecStart=/bin/false`):

| Boot | Kernel | bootcount | Result |
|---|---|---|---|
| 1 | draco2 (trial) | 1 | new failed unit vs baseline → reboot after 300 s |
| 2 | draco2 | 2 | same |
| 3 | draco2 | 3 | same |
| 4 | draco1 via `extlinux-fallback.conf` | 4 > 3 | `altbootcmd`; draco2 recorded failed; counter cleared; both menus → draco1 |

18 minutes from the first trial boot to recovery, unattended. Removing the draco2 package
afterwards ran the removal hooks cleanly (DTB removed, failed mark dropped, menus unchanged).

## 2026-12-05 — nightly unattended kernel update

The first fully automatic run, with no one logged in. CI had published `7.0.14-46-draco2`
(adds patch 0034, DRC pass-through) the evening before.

1. 02:40 UTC, `apt-daily-upgrade`: unattended-upgrades upgraded `draco-aw80-support` 0.2.6 → 0.2.7
   and `linux-image-draco` to draco2 (installing `linux-image-7.0.14-46-draco2`); the hook armed
   the trial.
2. 04:00 UTC: automatic reboot (reboot required, inside the reboot window); the hardware watchdog
   stayed armed through shutdown.
3. 04:01 UTC: draco2 booted with WiFi, `draco-boot-confirm` found it healthy → draco2 known-good,
   draco1 previous known-good, counter cleared, no failed units, `/run/reboot-required` gone.
4. The DRC came up in pass-through mode (`GNECTL=0x001`): correct colours after a cold kernel
   boot, without the live register poke.

## Not yet exercised on hardware

- A kernel that panics or hangs before userspace (panic → `panic=10` reboot is expected to count
  like the boots above; a silent hang is not recovered, see [updating.md](updating.md)).
- Boot from eMMC.
