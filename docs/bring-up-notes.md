# Bring-up notes

What it took to get Ubuntu 26.04 running on this box, and what to know when something breaks.

## State that was verified on hardware

| Item | Result |
|---|---|
| OS | Ubuntu 26.04 LTS armhf, lean (about 170 packages, about 650 MB on disk, about 250 MB RAM idle) |
| Kernel | Ubuntu 7.0 kernel source plus the Draco patch series |
| Bootloader | mainline U-Boot with Draco patches, on the microSD card |
| WiFi | brcmfmac with the vendor firmware, 5 GHz, DHCP, `wpa_supplicant@wlan0` |
| HDMI | sun4i-drm + sun8i-dw-hdmi, 1920x1080, framebuffer console |
| CPUs / RAM | A7 cluster (4 cores), 3.5 GiB |

### 1080p display check

| Check | Result |
|---|---|
| EDID | native 1920x1080@60 (148.5 MHz), basic audio, CEC physical address read |
| Clocks | TCON1 (`lcd1`) and `hdmi` at exactly 148.5 MHz |
| KMS page flip (`modetest -v`) | steady 60.00 Hz |
| HDMI audio (`speaker-test` on the HDMI card) | stream runs, no xruns or DMA errors |
| CEC (`cec-ctl --playback`) | adapter claims a logical address; a plain PC monitor does not acknowledge (no CEC in it) |

`modetest -v` over a non-interactive ssh session exits after one flip because it watches stdin. Pipe
`sleep N |` into it to keep it running.

### 4 GiB

`mem=3584M@0x20000000 mem=512M@0x100000000 cma=128M@0x20000000-0x100000000` exposes about 4 GiB with CMA below
4 GiB, but WiFi then loses roughly 60% of pings (0% with 3.5 GiB). The default therefore stays at 3.5 GiB. A
`mem4g` boot entry exists for later investigation.

## Root causes found on the way

1. **Hard reset about 0.5 s after udev starts loading drivers: the AR100 firmware.** The AR100 coprocessor
   firmware (`sun9i-a80-arisc.bin`) started at that moment and the whole board reset. With the firmware absent
   the board is stable, also with normal parallel module loading. The root filesystem therefore does not ship
   it. It is only needed for A15 cluster and DVFS work.

2. **No `wlan0`: `CONFIG_RESET_GPIO`.** In Linux 7.0 the reset core routes a single `reset-gpios` property of
   `mmc-pwrseq-simple` to the `reset-gpio` auxiliary driver whenever `CONFIG_RESET_GPIO` is enabled (`=m` or `=y`).
   That driver only accepts `#gpio-cells = 2`; sunxi GPIOs have 3 cells, so it returns `-ENOENT` and
   `pwrseq_simple` then fails hard (`reset control not ready`). The kernel config therefore sets
   `# CONFIG_RESET_GPIO is not set`, and pwrseq falls back to the plain GPIO.

3. **"SD card ignored" was a symptom.** Any failure after the SPL ended in a watchdog or panic reset. After such a
   reset the boot ROM could not talk to the warm SD card and fell back to the eMMC (stock Linaro). If the box
   suddenly boots the old system, power-cycle it and look at the journal of the failed boot.

4. **WiFi power save made the box unreachable for about 90 s.** With power save on, brcmfmac sleeps through
   broadcasts and ARP while still associated. A udev rule
   (`/usr/lib/udev/rules.d/70-draco-wifi-powersave.rules`, shipped by `draco-aw80-support`) runs `iw dev <name> set power_save off` when the interface
   appears.

5. **uutils coreutils.** Ubuntu 26.04 ships Rust uutils coreutils as the default. Its `dd` has no
   `iflag=direct` (the GNU `dd` is available under another name). Scripts here use only portable `dd` options.

6. **ext4 orphan cleanup writes on a read-only mount.** Mounting a stock ext4 root with `-o ro,noload` still ran
   orphan-inode cleanup and deleted two inodes: `ro` and `noload` do not make the device read-only. Attach the
   image or device read-only first (`losetup -r`, `blockdev --setro`) when it must stay byte-identical.
   `firmware/extract-vendor-firmware.sh --image` does this.

7. **Image tooling and ownership.** `rsync -a` from a user-owned tree once made `/` and `/etc` of a card owned
   by uid 1000. The overlay installer copies files only (`install -o root -g root`), never directories, and
   `build-image.sh` fails if anything outside `/home` is owned by uid/gid 1000.

## Debugging without a serial console

(The board has a UART on internal pads, ttyS0 at 115200; everything below works without one.)

- The journal is persistent (`Storage=persistent`, 64 MB cap). After a failed boot, put the card in another Linux
  machine, mount partition 1 read-only and read it:
  `journalctl --directory=/mnt/var/log/journal -b -1`. If the filesystem was not cleanly unmounted use a
  read-only loop device (see point 6) or a tool that does not replay the ext4 journal.
- To find a driver that resets the board, disable udev's automatic module loading and load modules one by one,
  syncing the journal to disk before each one: the last "loading X" line in the journal names the culprit.
  A drop-in `udev` rule file `80-drivers.rules` (empty rule, overriding the stock one) plus a small oneshot service
  that calls `journalctl --sync; sync` around every `modprobe` is enough.
- `draco.once` on a boot entry's command line (see [updating.md](updating.md)) makes a test boot one-shot.
- `panic=10` is on the command line, and the systemd watchdog is on: a hung system resets instead of stalling.

## Open items

- Audio: `sun4i-i2s ... Could not register PCM` (probe ordering, harmless so far).
- 4 GiB: the last 512 MiB breaks WiFi reliability; cause not found.
- A15 cluster: off (`maxcpus=4 a15=off`); sustained load on the A15s hard-resets the board in other people's
  reports. Root cause open; DVFS depends on the AR100 firmware.
- eMMC reads at 1-16 MB/s depending on the region: 16 MB/s at offset 0 (8-bit, 24 MHz), ~1 MB/s in
  worn areas; DDR52 vs plain HS made no difference and every request completes by interrupt, so it
  is the aging flash. Keep the root filesystem on the SD card (or USB storage).
- 4K@30 over HDMI is not implemented yet, see [gpu-and-video.md](gpu-and-video.md).
