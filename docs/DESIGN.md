# Design contract

This file fixes the interfaces between the parts of this repository. Change it first, then the code.

## Target

- Board: Tronsmart Draco AW80 (Telos), Allwinner A80 (sun9i), boots from microSD (eMMC optional later).
- OS: Ubuntu 26.04 LTS (resolute), armhf, from `ports.ubuntu.com`.
- CPU policy: A7 cluster only (`maxcpus=4 a15=off`); the AR100 firmware is not shipped/enabled
  (starting it hard-resets the board — see docs/bring-up-notes.md).

## Layout

| Path | Owner | Contents |
|---|---|---|
| `kernel/` | kernel | `patches/` (git format-patch series), `config/draco.config` (fragment on top of Ubuntu's armhf generic config), `build.sh` |
| `u-boot/` | boot | `patches/`, `configs/draco_aw80_defconfig`, `build.sh` |
| `packaging/draco-aw80-support/` | boot | Debian source package (native) for the on-box integration |
| `rootfs/` | image | `build-rootfs.sh`, `overlay/` |
| `image/` | image | `build-image.sh` (SD card image), `flash-sd.sh` |
| `firmware/` | image | `extract-vendor-firmware.sh` — vendor blobs are **never** committed |
| `apt/` | ci | `publish.sh`, `draco-aw80.asc` (public signing key) |
| `.github/workflows/` | ci | build + publish workflows |
| `docs/` | all | user documentation |

## Kernel

- Source: Ubuntu kernel git `https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute`,
  tags `Ubuntu-<ver>-<abi>.<upload>` (e.g. `Ubuntu-7.0.0-44.44`).
- Config: Ubuntu's own armhf `generic` config for that tag (`debian.master/config` annotations,
  or the published `linux-modules-<ver>-<abi>-generic` armhf package's `/boot/config-*`), then
  `kernel/config/draco.config` merged with `scripts/kconfig/merge_config.sh`, then `olddefconfig`,
  then a verify step that fails the build if any fragment symbol did not stick.
  Must include `# CONFIG_RESET_GPIO is not set` (3-cell sunxi GPIOs; pwrseq must fall back to GPIO).
- Build: cross `ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-`, `make bindeb-pkg`, no debug info,
  no headers package required.
- **KERNELRELEASE** = `<makefile-version>-<abi>-draco<N>`, e.g. `7.0.14-46-draco1`
  (`LOCALVERSION=-<abi>-draco<N>`). Unique per build — a rebuild with only our patches/config
  changed is a new release — so old and new kernels coexist and every new binary goes through a
  trial. The on-box logic additionally keys "known-good" on the vmlinuz/DTB sha256.
- **Package version** = `<makefile-version>-<abi>.<upload>+draco<N>`, e.g. `7.0.14-46.46+draco1`
  (`KDEB_PKGVERSION`). `N` bumps when only our patches/config change.
- Binary packages: `linux-image-<KERNELRELEASE>` (from bindeb-pkg) and a metapackage
  **`linux-image-draco`** (Depends: the newest `linux-image-<KERNELRELEASE>`), built separately.
- Device tree: `sun9i-a80-tronsmart-draco.dtb` is installed by the package under
  `/usr/lib/linux-image-<KERNELRELEASE>/`.

## Boot flow and safe kernel updates

U-Boot (SD, env on the SD at 0xC0000/64 KiB) runs `sysboot` on `/boot/extlinux/extlinux.conf`.

`draco-aw80-support` provides:

- `/etc/kernel/postinst.d/zz-draco-aw80` and `/etc/kernel/postrm.d/zz-draco-aw80` → call
  `/usr/sbin/draco-update-boot`.
- `draco-update-boot`: copies DTBs to `/boot/dtbs/<KERNELRELEASE>/`, writes
  `/boot/extlinux/extlinux-fallback.conf` (default = last known-good kernel), then arms the U-Boot
  boot counter (`fw_setenv upgrade_available 1 bootcount 0`) for a new kernel, then writes
  `/boot/extlinux/extlinux.conf` (default = the new kernel, "trial"). A new kernel becomes the
  default **only if the counter was armed**; otherwise the known-good kernel stays default and the new
  one is a non-default entry. If a step fails after arming, the previous state is restored. Kernel command line comes from `/etc/default/draco-aw80` (`DRACO_CMDLINE=`, default includes
  `maxcpus=4 a15=off panic=10`).
- U-Boot: `bootlimit=3`, `altbootcmd` = `sysboot` on `extlinux-fallback.conf`; while
  `upgrade_available=1` U-Boot increments `bootcount` (saved to the SD env) and after 3 failed
  boots uses the fallback.
- `draco-boot-confirm.service`: polls health = no regression against the known-good baseline
  (recorded at each confirm: failed units, default route). A trial kernel is healthy when uptime
  ≥ 60 s, multi-user reached, systemd not starting, no failed unit that is not in the baseline,
  and a default route if the baseline had one. Healthy → marks
  the running kernel known-good (`/var/lib/draco-aw80/good-kernel`), clears the counter
  (`upgrade_available 0 bootcount 0`), regenerates both configs. A **trial** kernel that is not
  healthy within `DRACO_CONFIRM_TIMEOUT` (300 s) is rebooted so `bootcount` advances; known-good,
  fallback and `draco.once` boots are never rebooted. Settings in `/etc/default/draco-aw80`.
- Failures before userspace: kernel panics reboot (`panic=10`) and count towards `bootlimit`. A
  silent kernel hang before userspace is **not** recovered automatically: U-Boot hands over with
  both watchdogs stopped (observed on the board), and only systemd opens `watchdog0`.
- U-Boot initialises its own environment: when `draco_env` does not match the schema in the saved
  `bootcmd` (blank env, or `draco_env` cleared by `draco-update-uboot` after writing a new U-Boot),
  `bootcmd` runs `env default -a`, saves and resets once, so a new U-Boot's defaults take effect.
  Linux never writes a fresh env image (`fw_setenv -f /nonexistent`, valid env only).
- `/etc/fw_env.config` points at the boot device's env (SD: `/dev/mmcblk0 0xC0000 0x10000`).
- systemd `RuntimeWatchdogSec=15s`, `RebootWatchdogSec=15s` (sunxi watchdog maximum is 16 s).
- WiFi power save off (udev rule), and the `draco.once` one-shot test-boot mechanism.
- `draco-update-uboot` (on-box, guarded) to write a new `u-boot-sunxi-with-spl.bin` to the boot
  device's 8 KiB offset, refusing anything that is not the device the system booted from.

## APT repository

- Flat repository served from the GitHub release with tag **`apt`** of the public repo:
  `deb [signed-by=/usr/share/keyrings/draco-aw80.gpg] https://github.com/mstormo/draco-aw80-ubuntu/releases/download/apt ./`
- Files in that release: `*.deb`, `Packages`, `Packages.gz`, `Release`, `Release.gpg`, `InRelease`.
- Signed with a dedicated key; private part only in the Actions secret `APT_SIGNING_KEY`.
- `draco-aw80-support` installs the keyring and the sources entry.

## Automatic updates

`draco-aw80-support` depends on `unattended-upgrades` and enables `apt-daily*.timer`:
nightly (lists 01:30, upgrade 02:30, each +≤30 min) Ubuntu `${distro_codename}-security` plus
everything from the Draco repo; Ubuntu's own `50unattended-upgrades` origins (release pocket, ESM)
stay in effect too
(`origin=draco-aw80-ubuntu`), automatic reboot at 04:00 only when `/run/reboot-required` exists
(`draco-update-boot` creates it when it arms a trial kernel). `02draco-keep-kernels` keeps the
known-good, previous known-good and trial kernels out of autoremove. Opt-out: `/etc/apt/apt.conf.d/99draco-local`.

## Firmware

Not redistributable here. `firmware/extract-vendor-firmware.sh` pulls from a running stock
Linaro system, a mounted stock eMMC root, or the Tronsmart Ubuntu release image, and installs:
`brcm/brcmfmac4339-sdio.bin` (vendor `fw_bcm4339a0_ag.bin`), `brcm/brcmfmac4339-sdio.txt`
(+ `.tronsmart,draco-aw80.txt`), `brcm/BCM4335C0.hcd`.
