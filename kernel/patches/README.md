# Draco AW80 kernel patch series

These 34 patches add Allwinner A80 (sun9i) and Tronsmart Draco AW80 (Telos) support on top of
Ubuntu's resolute kernel. `kernel/build.sh` applies them with `git am` in the order of `series`.

## Origin and credit

The patches were written by Tiago Águeda and come from
[github.com/tiagoagueda/a80](https://github.com/tiagoagueda/a80), where they target a newer
mainline kernel (about 7.2). They are GPL-2.0 Linux kernel patches. Each file keeps its original
`From:` (author), `Date:`, `Subject:` and any `Signed-off-by:` lines.

`0034` is this project's own: it switches the DRC to pass-through mode (see the table).

The order was rebuilt from that project's per-topic exports. The series was then rebased onto
`Ubuntu-7.0.0-44.44` (Linux 7.0.14), which is the base recorded in `0001` (`base-commit:`).
Four patches needed small context changes for 7.0. Each of them says so in a
`[Backport to Ubuntu-7.0.0-44.44: ...]` line in its commit message:

- `0003`: include context only. `<linux/of.h>` is re-added.
- `0011`: the `lli_last` compare comes after 7.0's `DMA_CHAN_LLI_ADDR` re-read loop.
- `0023`: adds an explicit `#include <linux/of.h>`, which 7.0 needs.
- `0033`: drops one whitespace-only hunk.

## Series

| # | Subject |
|---|---|
| 0001 | clk: sunxi-ng: sun9i-a80: add USB OTG PHY gate and CPU PLL notifier |
| 0002 | thermal: sun8i: add sun9i-a80 support |
| 0003 | phy: allwinner: phy-sun50i-usb3: add sun9i-a80 variant |
| 0004 | net: stmmac: wait for the PHY to answer MDIO before registering the bus |
| 0005 | soc: sunxi: add a driver for the A80 AR100 coprocessor |
| 0006 | ARM: sunxi: mc_smp: power on the A15 cluster, and do not miscount failures |
| 0007 | cpufreq: dt-platdev: add allwinner,sun9i-a80 |
| 0008 | ARM: dts: sun9i: add the Tronsmart Draco AW80 Telos |
| 0009 | dmaengine: sun6i: fix interrupt attribution above channel 7 |
| 0010 | dmaengine: sun6i: read the last interrupt status register |
| 0011 | dmaengine: sun6i: add sun9i-a80 support |
| 0012 | pinctrl: sunxi: sun9i-a80: add the S/PDIF function on PH18 |
| 0013 | ASoC: sun4i-spdif: add sun9i-a80 variant |
| 0014 | ARM: dts: sun9i: add the DMA controller and the S/PDIF transmitter |
| 0015 | ARM: dts: sun9i: draco: fix the SD card detect pin, and enable S/PDIF |
| 0016 | ARM: dts: sun9i: add the HDMI controller and its PHY |
| 0017 | ARM: dts: sun9i: draco: enable the display engine and HDMI |
| 0018 | ARM: dts: sun9i: ask for the IR clock to run off the 24 MHz oscillator |
| 0019 | ARM: dts: sun9i: draco: use the real card-detect line instead of polling |
| 0020 | ARM: sunxi: mc_smp: the A15 clamp is only inverted on A80 rev A |
| 0021 | ARM: sunxi: mc_smp: read the A15 rail back before powering the cluster |
| 0022 | soc: sunxi: arisc: do not start the coprocessor as early as possible |
| 0023 | drm/sun4i: sun6i_drc: actually program the DRC on the A80 |
| 0024 | drm/sun4i: backend: fix the A80 layer address and layer alpha |
| 0025 | drm/sun4i: tcon: select the right display engine on the A80 |
| 0026 | ASoC: sun4i-i2s: add sun9i-a80 variant |
| 0027 | ARM: dts: sun9i: add HDMI audio and CEC to the A80 and the Draco |
| 0028 | clk: sunxi-ng: sun9i: fix the pll-audio M divider offset |
| 0029 | ARM: dts: sun9i: pin the Draco HDMI audio slot width to 32 bits |
| 0030 | clk: sunxi-ng: sun9i: use sigma-delta modulation for pll-audio |
| 0031 | ARM: sunxi: cap the A80's A15 cluster at 1608 MHz |
| 0032 | soc: sunxi: arisc: detect a dead voltage service and restart the firmware |
| 0033 | ASoC: sun4i-spdif: make FCTL.TXIM follow the sample width |
| 0034 | drm/sun4i: sun6i_drc: run the A80 DRC in pass-through mode (GNECTL mode 2 washed out every non-black colour; tested live on the board) |

## Notes

- `0005`, `0022` and `0032` add the AR100 (`arisc`) coprocessor driver. Because of `0006`, the
  built-in `mc_smp` code calls into it, so `CONFIG_SUNXI_ARISC` must be `=y` (see
  `../config/draco.config`). The firmware itself is not shipped. Without it the driver gives up
  after about 60 s, and that does no harm.
- The A15 patches (`0006`, `0020`, `0021`, `0031`) are present, but the shipped boot policy
  (`maxcpus=4 a15=off`) never brings the A15 cluster up.
- To refresh the series after a rebase, see "Rebasing the patches" in `../README.md`.
