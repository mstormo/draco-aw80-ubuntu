# Tronsmart Draco AW80 (Telos): hardware

Facts gathered from a stock Linaro 14.04 system (BSP kernel 3.4.39+), the vendor board description
(`sys_config.fex`), and the mainline Linux and U-Boot trees.

## Blocks

| Block | What it is | Mainline status |
|---|---|---|
| SoC | Allwinner A80 (sun9i): 4x Cortex-A15 + 4x Cortex-A7, ARMv7 + NEON + LPAE | `sun9i-a80.dtsi`; SMP via `mach-sunxi/mc_smp.c` (MCPM) |
| DRAM | 4 GB DDR3 at 672 MHz, dual channel | U-Boot SPL `dram_sun9i.c` |
| PMICs | AXP809 and AXP806 on the RSB bus | `axp20x-rsb`, `axp20x-regulator` |
| eMMC | 29 GB on mmc2, 8-bit | `sun9i-a80-mmc` (aging flash: 1-16 MB/s by region, see [bring-up-notes.md](bring-up-notes.md)) |
| microSD | mmc0, card-detect PH18 | same driver |
| WiFi | AP6335 module; the die reports BCM4339 rev 1 (SDIO id 02d0:4335) on mmc1 | `brcmfmac` with the vendor firmware |
| WiFi power | WL_REG_ON on PL2, host-wake PL3; supplies AXP809 DLDO1, AXP806 CLDO3, AXP809 LDO_IO0 | `mmc-pwrseq-simple` on PL2 |
| Bluetooth | AP6335 BT on UART2, BT_REG_ON PL5 | `hci_bcm` (not enabled yet) |
| Ethernet | GMAC, RGMII; Realtek RTL8211E PHY at MDIO address 0 | `dwmac-sunxi` |
| RTC / 32 kHz | AC100 codec + RTC; its 32 kHz output is the WiFi low-power clock | `ac100` MFD and RTC clocks |
| HDMI | Synopsys DesignWare HDMI TX (HDMI 1.4) | `sun4i-drm` + `sun8i-dw-hdmi` (A80 support patched in) |
| GPU | PowerVR G6230 (Rogue), BVNC 1.75.2.30 | no open driver |
| VPU | Cedar video engine | no mainline A80 support |
| IR | `s_cir0` | `sunxi-cir` (not enabled yet) |
| LEDs | red PH6, green PH17 | `gpio-leds` |
| AR100 | power-management coprocessor (`arisc`) | firmware deliberately not used |

## Stock boot chain (eMMC)

```
BROM -> boot0 (eGON.BT0 at 8 KiB, DRAM init)
     -> Allwinner U-Boot 2011 (reads its environment from an eMMC partition)
     -> legacy uImage "Linux-3.4.39+", no device tree (board data from script.bin)
```

Stock eMMC partitions: a large FAT data partition, a small bootlogo partition, the environment, the boot
(uImage) partition and a 5 GB ext4 root.

**The boot ROM tries the microSD card before the eMMC.** That is what makes the SD-first approach safe: the
eMMC is never modified, and removing the card restores the stock system.

## Ubuntu 26.04 (resolute) armhf facts

- armhf is still an official 26.04 architecture on `ports.ubuntu.com`.
- Ubuntu's armhf `generic` kernel has `CONFIG_ARM_LPAE=y` (all 4 GB addressable) but
  `# CONFIG_ARCH_SUNXI is not set` and ships no sun9i device trees, so it cannot boot this box as it is.
  "Ubuntu kernel" here means Ubuntu's kernel source and config rebuilt with `ARCH_SUNXI`, `MACH_SUN9I`, the
  sun9i clock/reset controller, RSB/AXP, sunxi MMC, dwmac-sunxi and a Draco device tree, plus the Draco patches.

## Gotchas

- The board has a UART (ttyS0, 115200) on internal pads; the documentation here does not assume one is connected,
  so the image has to bring up the network and sshd unattended.
- Reading `/sys/class/script/dump` on the stock BSP kernel hangs the box; do not touch that node.
- If the SD card seems to be ignored after a crash, the board is falling back to the eMMC: see
  [bring-up-notes.md](bring-up-notes.md).
