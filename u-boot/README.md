# U-Boot for the Tronsmart Draco AW80

Upstream U-Boot plus a small patch series and one defconfig for the Draco AW80 (Allwinner A80, sun9i).
The image boots `/boot/extlinux/extlinux.conf` from the SD card (then the eMMC), keeps its
environment on the device it was loaded from, and falls back to a known-good kernel after three
failed boots of a new one.

The six patches in `patches/` are by Tiago Águeda, from
[github.com/tiagoagueda/a80](https://github.com/tiagoagueda/a80). Note: patch 0004's commit message
says the watchdog stays armed into the kernel; on this board both watchdogs are measured inactive
once Linux runs, and nothing in this repository relies on a watchdog before userspace.

## Build

```sh
u-boot/build.sh                       # v2026.10 into build/u-boot/
u-boot/build.sh --ref v2026.10 --out /tmp/uboot
```

Needs `git`, `make`, `arm-linux-gnueabihf-gcc`, and U-Boot's usual host build dependencies
(`bison`, `flex`, `libssl-dev`, `python3`, `swig`). The clone and the object tree are cached in
`build/cache/u-boot/`. Output:

| File | What |
|---|---|
| `u-boot-sunxi-with-spl.bin` | SPL + U-Boot, written at byte offset 8192 of the boot device. The build fails if it is 760 KiB or larger, because it would then reach the environment at 0xC0000. |
| `default-env.txt` | The built-in default environment, one variable per line (from `scripts/get_default_envs.sh`). |
| `u-boot.cfg` | The fully resolved configuration. |
| `SHA256SUMS` | Checksums of the above. |

The build also fails if a key option (DRAM clock and impedance, environment in MMC at 0xC0000,
boot counter, watchdogs, `sysboot`) did not survive Kconfig, or if the default environment lacks
`bootlimit=3`, `altbootcmd`, or the `draco_env` schema guard in `bootcmd`.

`u-boot/test-bootcmd.sh` builds a host-run (sandbox) U-Boot from the same patched tree, with the
same old hush parser and this `bootcmd` compiled in, and runs `bootcmd`/`altbootcmd` for: FEL boot,
blank env, old schema, current schema, an *older saved* `bootcmd` with and without `draco_env`
(the update path), and the fallback chain. The sandbox has no MMC, so its `saveenv` fails and the
test exercises the "saveenv failed" branch.

On the board, install it with `draco-update-uboot` from the `draco-aw80-support` package.
It writes only to the device the running system booted from and verifies what it wrote.

## Patches (`patches/series`, applied with `git am` in this order)

1. `sunxi: dram_sun9i: report the full DRAM size` (4 GiB fitted, 3.5 GiB addressable)
2. `sunxi: add Tronsmart Draco AW80 Telos board support` (device tree and base defconfigs)
3. `sunxi: arm a watchdog in SPL`
4. `sunxi: draco: enable the U-Boot availability options`
5. `sunxi: draco: use this board's own DRAM clock and impedance`
6. `sunxi: draco: enable CMD_MEMTEST to validate the 3.5 GiB geometry`

The board patch adds `draco-extlinux_defconfig`, and patches 4 to 6 edit it. That file is not
used. The build copies `configs/draco_aw80_defconfig` from this directory into the tree instead.

## `configs/draco_aw80_defconfig`

- DRAM: `DRAM_CLK=600`, `DRAM_ZQ=3881915` (the values in the board's own `script.bin`).
- Availability: SPL watchdog, `WATCHDOG_AUTOSTART` (16 s; covers SPL and U-Boot itself),
  `BOOT_RETRY`/`RETRY_BOOTCMD` (an idle prompt reruns `bootcmd` after 60 s). On the board, both
  watchdogs are `inactive` by the time Linux starts. No watchdog covers the kernel until systemd
  opens `watchdog0` (`RuntimeWatchdogSec`).
- Environment: raw MMC, offset `0xC0000`, size `0x10000`, not redundant. sunxi's
  `mmc_get_env_dev()` uses the device SPL was loaded from: SD -> mmc 0, eMMC -> mmc 1.
  The environment is never written to the other device.
- Load addresses: kernel `0x22000000` (up to 128 MiB), fdt `0x2a000000`, script `0x2a100000`,
  ramdisk `0x2b000000`.
- `SUN7I_GMAC` is off (sun7i-only code that does not build on sun9i). U-Boot has no network on this
  board.
- Boot counter: `BOOTCOUNT_LIMIT`, `BOOTCOUNT_ENV`, `BOOTCOUNT_BOOTLIMIT=3`, `BOOTCOUNT_ALTBOOTCMD`.

### `bootcmd`

```
if test -n "${mmc_bootdev}"; then
  if test "${draco_env}" != "1"; then              # 1 = environment schema of this U-Boot
    echo draco: environment schema [${draco_env}] is not 1, resetting it ...
    env default -a; setenv draco_env 1
    if saveenv; then echo draco: environment saved, restarting; reset; fi
    echo draco: saveenv failed, booting with the defaults
    run bootcmd                                    # the new (default) bootcmd
    echo draco: boot failed, restarting in 10 s; sleep 10; reset
  fi
fi
setenv kernel_addr_r 0x22000000; setenv fdt_addr_r 0x2a000000
setenv scriptaddr 0x2a100000; setenv ramdisk_addr_r 0x2b000000
sysboot mmc 0:1 any ${scriptaddr} /boot/extlinux/extlinux.conf
sysboot mmc 1:1 any ${scriptaddr} /boot/extlinux/extlinux.conf
echo no bootable extlinux.conf on SD or eMMC
```

- `mmc_bootdev` is set at runtime by `misc_init_r()` only when SPL came from SD (`0`) or eMMC (`1`).
  It is unset after a FEL/USB boot, so a FEL-loaded U-Boot never writes anything. `saveenv` writes
  only to the env area of the device SPL was loaded from.
- `draco_env` is **not** in the default environment. It marks a saved environment as initialised.
  U-Boot always runs the **saved** `bootcmd`, which compares `draco_env` with *its own* literal
  (`1`). Writing a new U-Boot binary therefore changes nothing by itself: the old saved
  `bootcmd`/`altbootcmd` stay in effect.
- **What makes an update apply:** after a verified write, `draco-update-uboot` deletes `draco_env`
  from the saved environment (`fw_setenv draco_env`). On the next boot the saved `bootcmd` sees the
  mismatch and runs `env default -a`, which loads the defaults compiled into the **new** binary.
  It then saves them and restarts once. If an update was interrupted between the write and the
  environment change, running `draco-update-uboot --yes` again with the same image only deletes
  `draco_env`. It knows from `/var/lib/draco-aw80/uboot-update-pending`, written before the image
  write and removed after the deletion. A rerun after a completed update changes nothing. If you write U-Boot some other way, run `fw_setenv draco_env` on Linux
  afterwards. Changing the literal in `CONFIG_BOOTCOMMAND` (the `!= "1"` test, the message,
  and `setenv draco_env 1`) is not needed for updates.
- The reset branch never returns to the rest of the script. With the hush parser, `bootcmd` runs
  directly from the environment's copy of the string, and `env default -a` frees that copy. So the
  branch ends in `reset`, or runs the *new* `bootcmd` and then resets. After `env default -a`,
  `mmc_bootdev` is gone, so the inner `run bootcmd` does not enter the branch again.
- `env default -a` also drops the counter state (`upgrade_available`, `bootcount`) and any manual
  settings. `draco-update-uboot` therefore refuses to write while a kernel trial is pending, unless
  `--force` is given.
- `sysboot` only reads.

### `altbootcmd` (runs instead of `bootcmd` once the boot limit is exceeded)

```
echo draco: boot limit exceeded, booting extlinux-fallback.conf
setenv kernel_addr_r 0x22000000; setenv fdt_addr_r 0x2a000000
setenv scriptaddr 0x2a100000; setenv ramdisk_addr_r 0x2b000000
sysboot mmc 0:1 any ${scriptaddr} /boot/extlinux/extlinux-fallback.conf
sysboot mmc 1:1 any ${scriptaddr} /boot/extlinux/extlinux-fallback.conf
echo draco: no bootable extlinux-fallback.conf, trying the normal menu; run bootcmd
```

## What happens at boot

U-Boot's `BOOTCOUNT_ENV` backend reads and writes `bootcount` only while `upgrade_available` is
non-zero. In that case every boot increments `bootcount` and saves the whole environment. When
`bootcount > bootlimit`, `altbootcmd` runs instead of `bootcmd`. Linux (`draco-aw80-support`)
sets and clears `upgrade_available` with `fw_setenv`.

**(a) First boot with a blank or invalid environment** (new card, or garbage at 0xC0000), or
the first boot after `draco-update-uboot` (which deleted `draco_env`).
For an invalid environment, the CRC check fails and U-Boot prints
`*** Warning - bad CRC, using default environment`. The built-in defaults have `bootlimit=3` and
`altbootcmd`, and no `draco_env` or `upgrade_available`. After an update, the saved env has no
`draco_env`, and its (old) `bootcmd` runs. `bootcount_inc()` does nothing unless `upgrade_available` is set. `bootcmd`
sees `mmc_bootdev` set and `draco_env` != 1, runs `env default -a`, sets `draco_env=1`, runs
`saveenv` once (SD: mmc 0 at 0xC0000) and **restarts**. The restarted U-Boot loads the saved env and
does a normal boot (b). If `saveenv` fails, this boot continues with the defaults (`run bootcmd`),
and the next boot tries the save again. There is no loop within one boot.

**(b) Normal boot** (valid saved environment, `upgrade_available` unset or `0`).
`draco_env=1` matches, so nothing is reset or saved. `bootcount_inc()` neither reads nor writes
anything. `bootcmd` boots the `default` entry of `extlinux.conf`. Nothing is written to any
device.

**(c) Trial kernel, `upgrade_available=1`, the new kernel fails three times.**
`draco-update-boot` installed a new kernel as the `extlinux.conf` default, kept the known-good
kernel as the default of `extlinux-fallback.conf`, and ran `fw_setenv upgrade_available 1 bootcount 0`.

| Boot | `bootcount` after increment (saved) | `bootcount > 3`? | Runs |
|---|---|---|---|
| 1 | 1 | no | `bootcmd`: trial kernel fails: a kernel panic reboots via `panic=10`; a hang in userspace is reset by systemd's watchdog (`RuntimeWatchdogSec=15s`); a kernel that reaches userspace but is worse than the known-good kernel is rebooted by `draco-boot-confirm` after 300 s. |
| 2 | 2 | no | `bootcmd`: trial kernel, fails |
| 3 | 3 | no | `bootcmd`: trial kernel, fails |
| 4 | 4 | yes | `altbootcmd`: `extlinux-fallback.conf`, which boots the known-good kernel |

On the known-good kernel, `draco-boot-confirm.service` passes its health check, records the trial
kernel as failed (so it is no longer the default), runs `fw_setenv upgrade_available 0 bootcount 0`,
and regenerates both menus. The next boot is a normal boot (b). If the trial kernel boots and passes
the health check on any of boots 1 to 3, the service promotes it to known-good and clears the counter
the same way. Every boot while `upgrade_available=1` writes the environment once. That is the only
write U-Boot makes outside case (a).

**Not recovered automatically:** a kernel that hangs *silently* before userspace (no panic, before
systemd opens the watchdog). No watchdog is running at that point, so the board stays hung until it
is power-cycled. The next boot counts towards `bootlimit` as usual.

## Caveat: environment saved by a U-Boot without the schema guard

The schema guard lives in `bootcmd`, so it only works if the *saved* `bootcmd` has it. If the card
holds a valid environment saved by an earlier U-Boot whose `bootcmd` does not mention `draco_env`,
that old `bootcmd` stays in effect after an update. `draco-update-uboot` warns about this case, and
`draco-update-boot` refuses to arm the counter if `bootlimit`/`altbootcmd` are missing. To fix it
from Linux, run `sudo draco-update-uboot --reset-env --yes`. It checks the same things as the
image write: root disk only, `eGON.BT0` present, no partition overlapping 0xC0000..0xD0000, and no
pending kernel trial unless `--force`. It then zeroes the 64 KiB environment area and reads it
back. The next boot finds no valid environment, starts from the running U-Boot's compiled
defaults, saves them once and restarts (case (a)).

## Limitation: boot device

Linux finds the U-Boot environment through the disk that holds the root filesystem
(`/usr/libexec/draco-aw80/boot-device`, which also requires U-Boot's `eGON.BT0` header at 8 KiB on
that disk). Loading U-Boot from the SD card with the root filesystem on the eMMC, or the reverse,
is not supported. In that case the boot counter is never armed, and `fw_env.config` is not written.
