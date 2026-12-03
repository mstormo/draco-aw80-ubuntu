# Vendor firmware

The Tronsmart Draco AW80 uses an AP6335 WiFi/Bluetooth module (a Broadcom BCM4339 die on SDIO).
It needs three vendor files that are **not in this repository**:

| Vendor file (stock `/lib/firmware/ap6335/`) | Installed as | Purpose |
|---|---|---|
| `fw_bcm4339a0_ag.bin` | `brcmfmac4339-sdio.bin` | WiFi firmware |
| `nvram_ap6335.txt` | `brcmfmac4339-sdio.txt` and `brcmfmac4339-sdio.tronsmart,draco-aw80.txt` | board calibration / NVRAM |
| `bcm4339a0.hcd` | `BCM4335C0.hcd` | Bluetooth patch RAM |

## Why they are not here

They are proprietary files from the module vendor and the board maker. Their licence does not allow
redistribution, so this repository (and the published packages and images) never contains them. Every
user extracts them from their own device. The `.gitignore` blocks them from being committed by accident.

## Why linux-firmware is not enough

Ubuntu's `linux-firmware` ships a Cypress build of the 4339 firmware under the same
`brcmfmac4339-sdio.*` name. On this module it does not bring `wlan0` up. The vendor firmware and its
matching NVRAM are required; the root filesystem is therefore built **without** the `linux-firmware`
package, and `build-rootfs.sh` installs the three files above.

## Extracting them

```
# (a) from a running stock Linaro box
firmware/extract-vendor-firmware.sh --ssh user@stock-box --out build/firmware

# (b) from a mounted or unpacked stock root filesystem
firmware/extract-vendor-firmware.sh --root /mnt/stock-root --out build/firmware

# (c) from a stock eMMC/SD image file (needs sudo for the loop device)
firmware/extract-vendor-firmware.sh --image stock-emmc.img --out build/firmware
```

The output directory holds the four final names plus `SHA256SUMS`. The script compares the firmware
and NVRAM with the known-good MD5s (`cc6d6a34941ae8b631956f863054832e`,
`2c6bcd50e1904ab34196c07ad7d1ff41`) and warns on a mismatch (a different board revision may legitimately
differ; WiFi may then need other files). Pass the directory to `rootfs/build-rootfs.sh --firmware-dir`.

Image mode attaches the file with `losetup -r` (read-only loop device) and mounts with `-o ro,noload`.
The read-only device matters: an ext4 mount that is only `ro` still replays orphan-inode cleanup and
writes to the device unless the block device itself refuses writes.

## Not shipped on purpose: the AR100 firmware

`sun9i-a80-arisc.bin` (the firmware of the AR100 power-management coprocessor) is neither extracted nor
installed. Starting it hard-resets the board; see [docs/bring-up-notes.md](../docs/bring-up-notes.md).
