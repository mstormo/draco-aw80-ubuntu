# Flashing the SD card

## Image layout

| Offset | Content |
|---|---|
| 0 | MBR partition table |
| 8 KiB | `u-boot-sunxi-with-spl.bin` (SPL + U-Boot) |
| 768 KiB | U-Boot environment (64 KiB, created by U-Boot itself on first boot) |
| 16 MiB | partition 1: ext4, `LABEL=draco-root`, root filesystem, `/boot/extlinux/extlinux.conf` |

The A80 boot ROM tries the microSD slot before the eMMC, so a card with this layout boots without touching the
stock system. Remove the card to go back to it.

The image is 3 GiB by default. On first boot `draco-growroot.service` extends partition 1 to the end of the card
with `sfdisk` and grows the mounted ext4 with `resize2fs`. (`systemd-repart` would be the usual tool, but it only
handles GPT; the boot ROM layout here is MBR.) The service runs once and records `/var/lib/draco-growroot.done`.

## Writing the image

```
image/flash-sd.sh draco-aw80.img /dev/mmcblk0          # shows model and size, writes nothing
image/flash-sd.sh draco-aw80.img /dev/mmcblk0 --yes    # writes, then reads back and compares sha256
```

Compressed images (`.img.zst`) work too. `flash-sd.sh` refuses anything that is not a whole SD card or removable
disk, anything with mounted partitions, the disk holding your running root filesystem, internal eMMC, and cards
smaller than the image. Run `lsblk` first and check the model and size it prints. Any other tool
(`dd`, a graphical imager) also works; note that on systems with uutils coreutils (Ubuntu 26.04) `dd` has no
`iflag=direct`.

## Building an image with your own settings

`rootfs/build-rootfs.sh` bakes in everything personal; nothing is read from the repository.

| Option | Meaning |
|---|---|
| `--hostname NAME` | hostname (default `draco-aw80`) |
| `--user NAME` | login user, uid 1000 (default `ubuntu`), passwordless sudo |
| `--ssh-key FILE` | public key for key-only ssh (required) |
| `--wifi-ssid SSID`, `--wifi-psk-file FILE` | generate the wpa_supplicant config (passphrase 8..63 chars or 64 hex) and enable `wpa_supplicant@wlan0` |
| `--wpa-conf FILE` | use your own complete wpa_supplicant config instead |
| `--console-password-file FILE` | password that works on the console only; ssh stays key-only |
| `--firmware-dir DIR` | output of `firmware/extract-vendor-firmware.sh` (required) |
| `--extra-debs DIR` | install local `.deb` files; must contain `draco-aw80-support` unless `--apt-repo` is used |
| `--apt-repo` | install `linux-image-draco` and `draco-aw80-support` from the Draco apt repository |
| `--with-tools` | also install `alsa-utils`, `v4l-utils`, `libdrm-tests`, `usbutils`, `ethtool` |

What `network-online.target` waits for depends on the variant:

| Image | `wlan0` | `eth0` |
|---|---|---|
| WiFi configured | required (default) | optional (`RequiredForOnline=no`), a missing cable does not stall boot |
| No WiFi (Ethernet-only) | optional; no wpa_supplicant config is installed and `wpa_supplicant@wlan0` is disabled | required (`RequiredForOnline=yes`) |

The per-image setting lives in `/etc/systemd/network/20-{eth0,wlan0}.network.d/10-online.conf`. An Ethernet-only
image therefore waits for a cable and DHCP at boot; without a cable, `systemd-networkd-wait-online` times out.

Secrets end up only inside the tarball (WiFi config mode 0600, `authorized_keys` mode 0600) and are never printed.

## Customising a prebuilt image

A published image contains no vendor firmware, key or WiFi credentials. Mount partition 1 of the written card on a
Linux machine (as root) and add them:

```
mount /dev/mmcblk0p1 /mnt
install -D -m0644 -o0 -g0 build/firmware/brcmfmac4339-sdio.bin                       /mnt/usr/lib/firmware/brcm/
install -D -m0644 -o0 -g0 build/firmware/brcmfmac4339-sdio.txt                       /mnt/usr/lib/firmware/brcm/
install -D -m0644 -o0 -g0 'build/firmware/brcmfmac4339-sdio.tronsmart,draco-aw80.txt' /mnt/usr/lib/firmware/brcm/
install -D -m0644 -o0 -g0 build/firmware/BCM4335C0.hcd                               /mnt/usr/lib/firmware/brcm/
install -D -m0600 -o0 -g0 my-wpa.conf  /mnt/etc/wpa_supplicant/wpa_supplicant-wlan0.conf
install -D -m0600 -o1000 -g1000 ~/.ssh/id_ed25519.pub /mnt/home/ubuntu/.ssh/authorized_keys
umount /mnt
```

Do not copy files with `rsync -a` or `cp -a` from a user-owned directory into the card: that would give `/` and
`/etc` to your own uid. Use `install` for single files as above.

## Updating U-Boot later

`draco-update-uboot` (from the support package) writes a new `u-boot-sunxi-with-spl.bin` to the 8 KiB offset of the
device the system booted from, and refuses any other device.
