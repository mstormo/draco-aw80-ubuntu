# Updating

## Apt repository

The support package `draco-aw80-support` installs the signing key and the sources entry. On a system without it,
add the repository by hand:

```
deb [signed-by=/usr/share/keyrings/draco-aw80.gpg] https://github.com/mstormo/draco-aw80-ubuntu/releases/download/apt ./
```

(`draco-aw80.gpg` is the dearmored form of `apt/draco-aw80.asc` from this repository.)

```
sudo apt update
sudo apt install linux-image-draco draco-aw80-support
sudo apt full-upgrade
```

`linux-image-draco` is a metapackage that always pulls the newest `linux-image-<version>-draco`. Old and new
kernels coexist (the version contains the Ubuntu ABI), and at least two are kept.

## Unattended updates

Images update themselves. The `draco-aw80-support` package depends on `unattended-upgrades`, ships its policy and
enables the apt timers (`apt-daily.timer`, `apt-daily-upgrade.timer`):

- Nightly, Ubuntu security updates (plus Ubuntu's default origins) and everything from the Draco apt repository
  (kernels, `draco-aw80-support`, the U-Boot package) are downloaded and installed.
- If an installed update needs a reboot (a new kernel, or a library such as libc that running services use), the
  box reboots automatically at 04:00. Without such an update it is not rebooted.
- After a kernel update the reboot lands in the trial boot described below.

Check what happened with `journalctl -u apt-daily-upgrade` and `/var/log/unattended-upgrades/`.

To turn it off, do not edit the shipped files; add `/etc/apt/apt.conf.d/99draco-local` with
`APT::Periodic::Unattended-Upgrade "0";` (no automatic installs, package lists are still refreshed) or
`Unattended-Upgrade::Automatic-Reboot "false";` (install but never reboot; a new kernel waits for a manual reboot),
or `sudo systemctl mask apt-daily.timer apt-daily-upgrade.timer` to stop everything. The details are in
[packaging/README.md](../packaging/README.md#automatic-updates). Updating by hand (`apt full-upgrade`) keeps working.

## Safe kernel fallback

A new kernel is first booted as a trial. U-Boot counts boots until the system has confirmed itself:

1. Installing a kernel runs `draco-update-boot`, which writes `extlinux.conf` (newest kernel, marked as a trial)
   and `extlinux-fallback.conf` (last known-good kernel) and arms the U-Boot boot counter.
2. Every boot of the trial kernel increments the counter. After 3 boots that were not confirmed, U-Boot boots the
   known-good kernel from `extlinux-fallback.conf` instead.
3. `draco-boot-confirm.service` runs after boot and compares the system with the known-good kernel's baseline:
   the trial kernel is healthy if it shows no regressions (failed units, missing default route). A healthy trial
   kernel is recorded as known-good and the counter is cleared. A trial kernel that is not healthy within about
   5 minutes makes the system reboot, which counts as a failed boot.

What is and is not recovered automatically:

- A kernel panic before userspace resets the board through `panic=10` and counts as a failed boot, so the boot
  counter falls back to the known-good kernel after 3 tries.
- A **silent hang before userspace** (no panic, no reset) is not recovered automatically; power-cycle the board
  and, if it keeps hanging, edit `extlinux.conf` on the card from another machine.
- A hang in userspace is handled by systemd's watchdog (`RuntimeWatchdogSec=15s`; the sunxi hardware maximum is 16 s), which resets the board.
- The check is a basic one, not a test of every driver. A kernel with a defect it does not notice is confirmed like
  any other.
- A trial that fails the check for an outside reason, for example a network outage during the first boot, is
  marked failed and is not tried again by itself. To give it another trial, reinstall the kernel package:
  `sudo apt install --reinstall linux-image-<release>-draco` (for example `linux-image-7.0.14-44-draco`).
- The U-Boot environment must be valid for the counter to arm. U-Boot creates it on its first boot from the card;
  if the counter cannot be armed, the new kernel is **not** made the default: the known-good kernel keeps booting,
  the new one is listed as a non-default "new, untested" entry, no reboot is requested, and
  `draco-update-boot` logs how to fix the environment (`sudo draco-update-uboot --reset-env --yes`).

The details (files, U-Boot variables, services) are in [DESIGN.md](DESIGN.md#boot-flow-and-safe-kernel-updates).

## One-time test boot

Adding `draco.once` to a boot entry's kernel command line makes `draco-boot-once.service` put the default
boot entry back as soon as the system is up, so a later reset returns to the known-good kernel.
