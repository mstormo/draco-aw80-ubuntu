# Ubuntu 26.04 for the Tronsmart Draco AW80

Ubuntu 26.04 LTS (resolute, armhf) on the Tronsmart Draco AW80 "Telos" TV box (Allwinner A80), running a
mainline-based kernel built from Ubuntu's own kernel source plus a small patch series, a mainline U-Boot,
and a lean root filesystem. It boots from a microSD card; the eMMC with the stock Linaro system stays untouched,
so pulling the card gets you the old system back.

This repository contains the build scripts, the packaging and the documentation. It does not contain vendor
firmware (see [firmware/README.md](firmware/README.md)).

## Status

| Area | State |
|---|---|
| Boot from microSD (mainline U-Boot, extlinux) | works |
| WiFi (AP6335 / BCM4339, 5 GHz) with vendor firmware | works |
| HDMI 1920x1080@60, console, audio, CEC adapter | works |
| Ethernet (GMAC, RTL8211E) driver | works (driver verified; link depends on your cable/switch) |
| USB | works |
| RAM | 3.5 GiB usable |
| Safe kernel updates (apt repo, boot counter fallback) | works, see [docs/updating.md](docs/updating.md) |
| Cortex-A15 cluster | off: runs on the 4 Cortex-A7 cores (`maxcpus=4 a15=off`); the AR100 coprocessor firmware is not used |
| Last 512 MiB of the 4 GiB | not used: mapping it makes WiFi unreliable (heavy packet loss) |
| GPU (PowerVR G6230) | no driver, see [docs/gpu-and-video.md](docs/gpu-and-video.md) |
| Hardware video decode | no (no mainline support for the A80 video engine) |
| eMMC | works, but the 2014 flash reads at 1-16 MB/s depending on the region (not a driver issue); boot from SD |

## Quick start

You need an amd64 Debian/Ubuntu build host (Ubuntu 26.04 recommended) with `sudo`, a microSD card (8 GB or
more), the Draco AW80, and the three vendor WiFi firmware files from your own device (they cannot be
redistributed; see [firmware/README.md](firmware/README.md)). All commands run from the repository root.
Nothing here writes to a disk until the final `flash-sd.sh ... --yes` step.

If a prebuilt image is published in the project's releases you can write that instead
([docs/flashing.md](docs/flashing.md)); it cannot contain the vendor firmware, your ssh key or your WiFi
credentials, so that page also shows how to add them. Building your own image bakes them in:

### 0. Dependencies

```sh
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
    $(grep -v '^#' kernel/deps.txt) \
    ca-certificates git build-essential bc bison flex gcc-arm-linux-gnueabihf libssl-dev libgnutls28-dev \
    uuid-dev python3 python3-dev python3-setuptools python3-pyelftools swig dpkg-dev debhelper \
    mmdebstrap ubuntu-keyring qemu-user-binfmt e2fsprogs fdisk zstd openssh-client gnupg
```

`kernel/deps.txt` lists the cross toolchain and kernel build dependencies. The next three lines are what
U-Boot's CI workflow installs (U-Boot build) plus the packaging tools for `draco-aw80-support`; the last line is
for the rootfs and the image. `qemu-arm` must be registered with binfmt (`ls /proc/sys/fs/binfmt_misc/qemu-arm`).

### 1. Vendor firmware

Pick the source that fits (`--ssh user@host` for a running stock box, `--root DIR` for a mounted stock root,
`--image FILE` for a stock eMMC image):

```sh
firmware/extract-vendor-firmware.sh --ssh user@stock-box --out build/firmware
```

### 2. Build the kernel, U-Boot and the support package

```sh
# kernel: build/kernel/ gets linux-image-<version>-draco_*.deb and the linux-image-draco metapackage
# (takes a long time; --jobs defaults to nproc)
kernel/build.sh --tag "$(kernel/latest-tag.sh)" --out build/kernel

# U-Boot: build/u-boot/u-boot-sunxi-with-spl.bin
u-boot/build.sh

# boot integration package: build/packaging/draco-aw80-support_*_all.deb
packaging/build.sh
```

To skip the kernel build and use the published packages instead, see
[Variant: use the published apt repository](#variant-use-the-published-apt-repository).

### 3. Root filesystem

`--extra-debs` takes a directory; every `*.deb` in it is installed. `build/packaging/` contains only the
support package. (Do not point it at a directory holding `linux-libc-dev`; the kernel goes in at step 4.)

```sh
printf '%s\n' 'my wifi passphrase' > build/wifi-psk     # WPA2 passphrase, 8..63 characters
chmod 600 build/wifi-psk

rootfs/build-rootfs.sh --hostname draco --ssh-key ~/.ssh/id_ed25519.pub \
    --wifi-ssid MyNetwork --wifi-psk-file build/wifi-psk \
    --firmware-dir build/firmware --extra-debs build/packaging \
    --out build/rootfs/rootfs.tar
```

`--ssh-key` is a public key file. The build refuses to run unless the support package is provided (in
`--extra-debs`, or via `--apt-repo`). Without `--wifi-ssid`/`--wpa-conf` the box uses Ethernet only. `--user NAME`,
`--console-password-file FILE`, `--wpa-conf FILE` and `--with-tools` are described in
[docs/flashing.md](docs/flashing.md).

### 4. SD card image

Pick exactly one kernel package and the metapackage by name; do not use a bare glob that could match several
kernels:

```sh
KDEB=$(ls build/kernel/linux-image-*-draco_*_armhf.deb | grep -v '/linux-image-draco_' | sort -V | tail -1)
META=$(ls build/kernel/linux-image-draco_*_armhf.deb | sort -V | tail -1)
echo "$KDEB" "$META"

image/build-image.sh --rootfs build/rootfs/rootfs.tar \
    --uboot build/u-boot/u-boot-sunxi-with-spl.bin \
    --kernel-deb "$KDEB" --kernel-deb "$META" \
    --size 3G --out build/image/draco-aw80.img --zst
```

The result is `build/image/draco-aw80.img` (and `.img.zst`).

### 5. Flash

```sh
lsblk                                                  # find your card, check model and size
image/flash-sd.sh build/image/draco-aw80.img /dev/mmcblkN          # dry run: shows the target
image/flash-sd.sh build/image/draco-aw80.img /dev/mmcblkN --yes    # writes and verifies
```

Replace `/dev/mmcblkN` with your card (a card reader may show up as `/dev/sdX`). The script refuses internal
disks, mounted disks and anything that is not an SD card or removable disk.

### 6. First boot

Put the card in the Draco and power it on. The first boot grows the root filesystem to the card
(`draco-growroot.service`). Log in over ssh as the user you chose (default `ubuntu`) with your key; ssh password
login is disabled, and a console password exists only if you passed `--console-password-file`. WiFi comes up as
`wlan0` if you gave credentials at build time (without them the image is Ethernet-only and
`wpa_supplicant@wlan0` stays disabled). The board has a UART (ttyS0, 115200) on internal pads; this guide does not
assume one is connected. The journal is persistent (`/var/log/journal`), see [docs/bring-up-notes.md](docs/bring-up-notes.md).

### 7. Updates

`draco-aw80-support` configures the project's apt repository on the box and enables nightly unattended updates
(see [Updating](#updating)). To update by hand:

```sh
sudo apt update && sudo apt full-upgrade
```

New kernels are tried first and fall back automatically, see [docs/updating.md](docs/updating.md). The repository
entry, for a system that lacks the support package, is in the same page.

### Variant: use the published apt repository

Once the repository is published you can skip the kernel and support-package builds. `--apt-repo` installs
`linux-image-draco` and `draco-aw80-support` into the root filesystem from the repository (it needs the repo
signing key, `apt/draco-aw80.asc`, which is in this repository, and `gpg` on the build host):

```sh
firmware/extract-vendor-firmware.sh --ssh user@stock-box --out build/firmware     # step 1
u-boot/build.sh                                                                   # step 2, U-Boot only

rootfs/build-rootfs.sh --hostname draco --ssh-key ~/.ssh/id_ed25519.pub \
    --wifi-ssid MyNetwork --wifi-psk-file build/wifi-psk \
    --firmware-dir build/firmware --apt-repo --out build/rootfs/rootfs.tar

image/build-image.sh --rootfs build/rootfs/rootfs.tar \
    --uboot build/u-boot/u-boot-sunxi-with-spl.bin --size 3G --out build/image/draco-aw80.img --zst
```

The kernel is already inside that root filesystem, so `build-image.sh` needs no `--kernel-deb`. Then continue
with steps 5 to 7. (The repository also carries the `u-boot-draco-aw80` package, if you prefer not to build U-Boot.)

For the box itself, the interfaces between the parts (kernel, U-Boot, support package, repository) are in
[docs/DESIGN.md](docs/DESIGN.md).

## Updating

Images install updates unattended: every night Ubuntu security updates and the Draco apt repository (kernels, the
support package, U-Boot package) are applied by `unattended-upgrades`. When an update needs a reboot (a new kernel
or a core library), the box reboots at 04:00; otherwise it does not reboot. A new kernel then boots as a trial:
U-Boot boots the known-good kernel after 3 failed boots, and a trial kernel that is not healthy within about
5 minutes reboots. A silent hang before userspace is not recovered automatically. See
[docs/updating.md](docs/updating.md) for what is and is not covered and how to turn automatic updates off.

## Documentation

- [docs/hardware.md](docs/hardware.md) hardware inventory
- [docs/flashing.md](docs/flashing.md) writing and customising the SD card
- [docs/updating.md](docs/updating.md) apt repository and safe kernel fallback
- [docs/bring-up-notes.md](docs/bring-up-notes.md) what was hard and why
- [docs/gpu-and-video.md](docs/gpu-and-video.md) display, GPU and video decode
- [docs/DESIGN.md](docs/DESIGN.md) interfaces between the repository parts

See [docs/hardware-test-results.md](docs/hardware-test-results.md) for the update and fallback tests
run on a real board.

## Credits

- [github.com/tiagoagueda/a80](https://github.com/tiagoagueda/a80): the mainline Allwinner A80 work for this
  exact board (device tree, HDMI, WiFi, Ethernet, USB, DMA and more). The kernel and U-Boot patches here are
  Tiago Águeda's work from that project.
- [linux-sunxi](https://linux-sunxi.org) community and the mainline Linux and U-Boot maintainers.
- The Ubuntu kernel team, whose kernel source and configuration this builds on.

## License

Scripts, packaging and documentation: MIT, see [LICENSE](LICENSE). The kernel patches (`kernel/patches/`) and
U-Boot patches (`u-boot/patches/`) are GPL-2.0, like the projects they modify. Vendor firmware is not included
and keeps its own terms.
