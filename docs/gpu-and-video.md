# Display, GPU and video decode

## What works today

1920x1080@60 over HDMI with the framebuffer console, HDMI audio and the CEC adapter, through the mainline
`sun4i-drm` stack plus `sun8i-dw-hdmi` with A80 support. Rendering is by the CPU (4x Cortex-A7).

## Who supports the A80

| Option | Kernel | HDMI | GPU (PowerVR G6230) | Notes |
|---|---|---|---|---|
| Vendor BSP images (Linaro 14.04, Android) | 3.4 (2015) | yes, up to 4K@30 | yes, closed GLES blobs | what the box ships with; dead end for 26.04 |
| Armbian, board Cubieboard4 | mainline + patches | yes (A80 dw-hdmi patch) | no | same SoC; patches reusable |
| github.com/tiagoagueda/a80 | mainline 7.x based | yes, 1080p60, audio and CEC | no | this exact board; WiFi, BT, Ethernet, USB3, DMA, crypto, IR, 4 GiB working |
| Ubuntu 26.04 armhf generic | 7.0 | n/a | n/a | `ARCH_SUNXI` off; cannot boot this box |

No distribution ships mainline A80 with 4K HDMI and GPU acceleration.

## 4K

- The A80 HDMI block is a Synopsys DesignWare HDMI TX (HDMI 1.4). HDMI 1.4 tops out at 297 MHz TMDS, so
  **3840x2160 at 30 Hz is the maximum**; 4K@60 is impossible on this SoC.
- Nobody has shown 4K on mainline yet. Needed: allow the 297 MHz mode in the A80 PHY/clock path (PLL for the
  TCON1/HDMI clock, a PHY configuration table entry) and validate against the EDID.
- A 4K scan-out buffer is 3840 x 2160 x 4 B = 33 MB; fine with this much RAM, but CPU-rendered.

## GPU

The G6230 is a PowerVR Rogue Series6 core, BVNC 1.75.2.30.

- Mesa's open `pvr` (Vulkan only) and the upstream `imagination` DRM driver target Series6XT and newer. The
  G6230 is not supported, and there is no firmware for this BVNC in linux-firmware.
- **Vendor DDK 1.4 user space versus public 1.3 kernel source.** The stock system's user space (GLES2, the USC
  shader compiler, the services bridge) is DDK **1.4** (build 3064661). The only public kernel-side source, the
  `rogue_km` module in the Allwinner 3.4 SDK drop, is DDK **1.3** (build 2966915). The kernel/user bridge is
  version-locked, so they do not pair. A DDK 1.4 `rogue_km` source drop has not been found. The stock kernel
  modules are binary-only and built for kernel 3.4.39.
- Even with matching sources the result would be GLES2/3 through closed 2015 libraries: no modern Mesa, no
  Vulkan, and Wayland only through whatever EGL/GBM shims exist.

Realistic options, all research-grade:

1. Port DDK 1.3 `rogue_km` to kernel 7.x and run the matching Android user space through libhybris.
2. Find a DDK 1.4 `rogue_km` source drop (other A80 vendors' 2015 SDKs) and pair it with the stock 1.4 user space.
3. Extend Mesa `pvr` and the `imagination` DRM driver to Series6; this needs firmware that Imagination never
   released for this core.

## Hardware video decode

The A80 video engine is the Cedar unit. The mainline `cedrus` driver (`sunxi-cedrus`) supports A10 through
H6-class engines but **not the A80**, and no one has ported it. There is no hardware decode; video is decoded
by the CPU.

## Other caveats

- The A15 cluster is off (see [bring-up-notes.md](bring-up-notes.md)); four Cortex-A7 cores are weak for a 4K desktop.
- cpufreq/DVFS is open: the AR100 firmware owns the A15 PLL.

## Sources

- https://github.com/tiagoagueda/a80 (README "State of the port" and notes)
- https://linux-sunxi.org/A80 , https://linux-sunxi.org/PowerVR
- https://docs.mesa3d.org/drivers/powervr.html
