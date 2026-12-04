# Packaging

## draco-aw80-support

A native Debian package (`Architecture: all`) with the boot integration for the board. The
contracts are in [docs/DESIGN.md](../docs/DESIGN.md), and [u-boot/README.md](../u-boot/README.md)
describes the U-Boot side.

```sh
packaging/build.sh                         # tests + dpkg-buildpackage -b -us -uc -> build/packaging/
packaging/draco-aw80-support/tests/run-tests.sh   # tests only, no root and no board needed
```

| Installed path | What |
|---|---|
| `/usr/sbin/draco-update-boot` | Regenerates `/boot/extlinux/extlinux.conf` and `extlinux-fallback.conf`, copies device trees to `/boot/dtbs/<release>/`, and arms or disarms the U-Boot boot counter. Supports `--dry-run` and `--root DIR`. With no kernel installed (rootfs build) it is a quiet no-op. |
| `/etc/kernel/post{inst,rm}.d/zz-draco-aw80` | Run `draco-update-boot` after a kernel package is installed or removed. |
| `/etc/kernel/preinst.d/zz-draco-aw80` | Before a kernel package of an installed release is unpacked (reinstall or rebuild): `draco-update-boot --replacing <release>` moves the known-good role to another confirmed kernel while the old files are still there. |
| `draco-boot-snapshot.service` | Early at boot (before `sysinit.target`), records the running kernel, the menu default, their confirmation and the counter state in `/run/draco-aw80/boot-snapshot` for `draco-boot-confirm`. |
| `/etc/kernel/prerm.d/zz-draco-aw80` | Before a kernel package is removed: `draco-update-boot --removing <release>` moves the menus away from it while its files still exist. Refuses (aborts the removal) if no confirmed kernel would remain; `DRACO_ALLOW_REMOVE_LAST_GOOD=1` overrides. |
| `draco-boot-confirm.service` (`/usr/libexec/draco-aw80/boot-confirm`) | After a healthy boot, records the running kernel as known-good; `draco-update-boot` then points the menus at it and clears the counter, in that order. Reboots a trial kernel that does not become healthy in time (see below). |
| `draco-fw-env.service` (`/usr/libexec/draco-aw80/fw-env-config`) | Writes `/etc/fw_env.config` for the boot device, and refuses to guess when the device is unclear. |
| `/usr/sbin/draco-update-uboot` | Guarded writer for `u-boot-sunxi-with-spl.bin`. After a verified write it deletes `draco_env` from the saved U-Boot environment, so the next boot resets the environment to the new image's defaults (one extra restart, clears the boot counter). Refuses while a kernel trial is pending (unless `--force`). Before writing it records `/var/lib/draco-aw80/uboot-update-pending` (the image's sha256) and removes it once `draco_env` is deleted. A rerun with the same image finishes such an interrupted update, and only then; after a completed update a rerun is a no-op. `--reset-env --yes` zeroes the U-Boot environment area. That fixes an environment saved by a U-Boot whose `bootcmd` has no `draco_env` check. Without a `fw_env.config` for the boot device it refuses unless `--force`, because the environment cannot be checked, so a pending trial and the `draco_env` reset cannot be handled. |
| `/etc/default/draco-aw80` | Kernel command line, root override, menu timeout, health-check settings. |
| `/etc/systemd/system.conf.d/50-draco-watchdog.conf` | `RuntimeWatchdogSec=15s`, `RebootWatchdogSec=15s`. The sunxi watchdog cannot do more than 16 s; a larger value is rejected (EINVAL) and systemd would run without a hardware watchdog. |
| `70-draco-wifi-powersave.rules`, `draco-boot-once.service` | WiFi power save off. One-time test boots with `draco.once`. |
| `/etc/apt/sources.list.d/draco-aw80.sources`, `/usr/share/keyrings/draco-aw80.gpg` | The project's APT repository. |
| `/etc/apt/apt.conf.d/98draco-auto-upgrades`, `51draco-unattended-upgrades` | Nightly unattended upgrades with an automatic reboot at 04:00 when needed (see below). |
| `/etc/apt/apt.conf.d/02draco-keep-kernels` (generated) | `APT::NeverAutoRemove` for the known-good kernel, the previous known-good kernel, and the kernel on trial (if any). |
| `apt-daily.timer.d/50-draco.conf`, `apt-daily-upgrade.timer.d/50-draco.conf` (in `/usr/lib/systemd/system/`) | Package lists at 01:30, upgrade at 02:30 (each + up to 30 min), local time. |

### Safe kernel updates

1. A new kernel package's postinst hook runs `draco-update-boot`, in this order:
   1. It writes `extlinux-fallback.conf`, whose default is the known-good kernel.
   2. It arms U-Boot's boot counter with `fw_setenv upgrade_available 1 bootcount 0`.
   3. Only then does it make the new kernel the `extlinux.conf` default ("trial"). If writing
      the menu fails, it disarms the counter again.

   A power cut between steps 2 and 3 leaves the known-good default with an armed counter.
   `draco-boot-confirm` recognises that, because the menu did not default to the trial. It does
   not record a failure, and re-arms properly.

   **If the counter cannot be armed**, the known-good kernel stays the default. Causes are an
   invalid or old U-Boot environment, a missing or mismatched `fw_env.config`, no U-Boot at
   8 KiB on the root disk, or `fw_setenv` failing. The new kernel is then only listed in the
   menu as `newest`, and no reboot is requested. `draco-update-boot` logs how to fix it (e.g.
   `sudo draco-update-uboot --reset-env --yes`, reboot, then `sudo draco-update-boot`).
2. U-Boot counts every boot while the counter is armed. After `bootlimit` (3) boots that were
   never confirmed, it boots `extlinux-fallback.conf`.
3. Failure modes, and what turns each into a counted, failed boot:
   - **Kernel panic** (also before userspace): `panic=10` in `DRACO_CMDLINE` reboots after 10 s.
   - **Hang in userspace:** systemd's hardware watchdog (`RuntimeWatchdogSec=15s` on `watchdog0`; the hardware maximum is 16 s)
     resets the board.
   - **Boots but is worse than the known-good kernel:** `draco-boot-confirm.service` (below)
     reboots it after `DRACO_CONFIRM_TIMEOUT`.
   - **Not covered: a silent hang before userspace** (no panic, before systemd opens the watchdog).
     Both SoC watchdogs are inactive when Linux starts, so the board stays hung until it is
     power-cycled. The next boot then counts towards `bootlimit` as usual.
4. Health check = "no regression against the known-good kernel". Whenever a kernel is confirmed,
   `/var/lib/draco-aw80/baseline` records its failed units (`systemctl --failed`) and whether it
   had a default route. The service polls every `DRACO_CONFIRM_POLL` s. A **trial** kernel is
   healthy when all of these hold:
   - uptime >= `DRACO_CONFIRM_MIN_UPTIME` (60 s)
   - `multi-user.target` is active and systemd is no longer starting
   - no unit has failed that is not in the baseline (`DRACO_CONFIRM_ALLOW_DEGRADED=yes` ignores
     failed units)
   - there is a default route, if the baseline had one. `DRACO_CONFIRM_REQUIRE_NETWORK=auto`
     (the default) follows the baseline; `yes` or `no` overrides it.

   A `network-online.target` that is never reached shows up as a failed wait-online unit, and is
   judged like any other unit. Without a baseline (first confirmation after install), the
   baseline is "no failed units, a default route". Timeouts use `/proc/uptime`, a monotonic
   clock, so time-sync steps do not affect them.
5. If a **trial** kernel is not healthy within `DRACO_CONFIRM_TIMEOUT` (300 s, about 5 minutes),
   the service logs at "crit" priority and runs `systemctl reboot`, so U-Boot counts the failure.
   Some boots are never rebooted, and the service only exits with an error:
   - a known-good or fallback kernel;
   - a boot with the counter not armed;
   - a `draco.once` test boot.
6. On a healthy boot, the service records the running kernel as known-good (with a new baseline)
   and runs `draco-update-boot`, which points the menus at it and only then clears the counter.
   On a fallback boot, it records the trial kernel as failed
   (`bad-kernels`), but only if the menu really defaulted to it. The decision uses a snapshot
   taken when the service started, so a kernel installed while it waits is never marked failed.
   When a kernel is promoted, the one it replaces is recorded as `previous-good-kernel`.

Worst case for a kernel that boots but stays unhealthy: 3 × (boot + 300 s) before the known-good
kernel is back. Losing the default route during a trial (e.g. a router outage) also counts as a
failed trial. Reinstalling the kernel package gives it a new trial.

### Invariants and crash safety

Two invariants hold after every single write. A write is a `fw_setenv`, a menu file, or a
state file. So they hold at every possible power cut:

- **INV-A:** if `extlinux.conf` does not default to the known-good kernel, the boot counter is armed.
  Consequences: the counter is armed *before* the menu points at a trial kernel, and the menu
  points back at the known-good kernel *before* the counter is disarmed.
  `draco-boot-confirm` never touches the counter itself.
- **INV-B:** `extlinux-fallback.conf` always defaults to a confirmed kernel. On a fresh install with
  nothing confirmed yet, that is the running kernel, or the newest kernel in an image build.

The known-good kernel is `good-kernel` if installed, else `previous-good-kernel`, else the newest
installed kernel in `confirmed-kernels`; never an unconfirmed one. When it changes to another
confirmed kernel, the counter is armed for the switch. If no confirmed kernel is left after a
forced removal, the fallback menu is left alone and the counter stays armed, with a loud warning.

`draco-boot-confirm` identifies the boot from the state at boot time:

| Boot | Counter | Running kernel | Main menu default at boot |
|---|---|---|---|
| Trial | armed | the menu default | not confirmed |
| Fallback | armed | not the menu default | not confirmed (it is recorded as failed) |

All writers share one lock, `/var/lib/draco-aw80/.lock`: `draco-update-boot`, `draco-boot-confirm`
(across its whole write sequence) and `draco-update-uboot`.

`tests/crash-tests.sh` proves this. For ten transitions it cuts power after each write in turn, asserts
both invariants, then recovers and checks the final state. The transitions are: install a kernel,
install over a pending trial, install two kernels in one run, confirm a trial, fall back from a
failed trial, remove the trial kernel, remove the known-good kernel (with and without a trial),
remove the previous known-good kernel, and remove all but one kernel. Recovery means hooks rerun
as dpkg would, or a boot simulated the way U-Boot does it.

### Kernel identity, naming and edge cases

- **Identity = release + files.** `confirmed-kernels` holds
  `<release> <sha256 of vmlinuz> <sha256 of the device tree>`. A kernel is confirmed only while
  its files match that line, so a rebuilt package of the same release is untested again.
  - Normally the preinst hook has already moved the known-good role to the previous confirmed
    kernel. The rebuilt release then goes on trial, and postinst restores it if the files turn
    out identical.
  - If no other confirmed kernel exists, the rebuilt release still goes on trial with the counter
    armed. Its fallback menu then names the same release, so a broken rebuild is **not**
    recovered automatically (logged loudly).
  - Lines of removed kernels are dropped, so reinstalling a removed release starts untested.
- **First run:** the package's postinst records the running kernel as the confirmed known-good
  seed. In an image build, where the running kernel is not installed, it is the newest Draco kernel.
  A `confirmed-kernels` file that cannot be parsed is treated as missing (with a loud warning, kept
  as `confirmed-kernels.unparseable`), and the seed applies again.
- **What gets confirmed:** `draco-boot-snapshot.service` records the hashes of the running
  release's files early at boot. `draco-boot-confirm` confirms only those. If the release's files
  were replaced during the confirm window, nothing is confirmed, and the new files go through
  their own trial.
- **Release names:** `<version>-draco` (legacy), `<version>-<abi>-draco` and
  `<version>-<abi>-draco<N>`, ordered by version, ABI, then N. Nothing else is touched.
- **U-Boot update pending:** while `uboot-update-pending` exists, or the saved env has no
  `draco_env`, the next U-Boot boot resets its env and would drop `upgrade_available`. So no new
  trial is started: the known-good kernel stays the default and the new kernel is listed without
  a reboot request. `draco-boot-confirm` runs `draco-update-boot` after the next healthy boot,
  which arms it. The next nightly unattended-upgrades run then reboots into it, because it acts
  on `/run/reboot-required` at the end of every run.
- **Trial detection** uses the boot snapshot: running kernel == menu default, and not confirmed.
  It does not need the U-Boot env. If such a trial stays unhealthy and the counter cannot count
  the failure (env unreadable, or not armed), the service does a **menu fallback**: it records
  the trial as failed, points the main menu at the known-good kernel, and reboots.
- **Removing kernels:** the prerm hook refuses to remove the running kernel
  (`DRACO_ALLOW_REMOVE_RUNNING=1` overrides) or the last confirmed kernel.
- **Device trees:** if a kernel's device tree cannot be installed, the hook fails loudly and that
  kernel is not offered. If the known-good kernel's device tree is missing, it is not offered
  either, and the known-good role moves to the previous confirmed kernel.
- **`draco.once` test boots** are never recorded and never rebooted, but each one still uses up
  one count of a pending trial. Do not use them while a trial is armed.

### Known limitations

These are accepted and documented, not fixed:

- **Stale `replacing` record.** A reinstall can be aborted after its preinst step, e.g. by a
  failed unpack followed by `abort-upgrade`. That can leave
  `/var/lib/draco-aw80/replacing` behind. If a later reinstall of the same release then has files
  identical to the recorded ones, the "was known-good" mark in that old record can make the
  release known-good again, rolling the known-good kernel back. Delete the file after an aborted
  reinstall.
- **No boot snapshot.** If `draco-boot-snapshot.service` failed, `draco-boot-confirm` takes the
  snapshot itself. A kernel installed between boot and that moment can then be judged against the
  new menu: it may be mis-marked as a failed trial, until it is reinstalled. Its file hashes are
  also taken at that later point.
- **Hash window before `sysinit.target`.** The snapshot hashes the files early at boot, not what
  U-Boot actually loaded. A replacement between U-Boot and the snapshot service would go
  unnoticed.
- **Equal-key release names.** `7.0.14-draco` and `7.0.14-0-draco` (or `-draco0`) sort as equal.
  Do not mix them.
- **`draco.once` during a trial.** Each test boot uses up one count of the pending trial.
- **Missing device tree.** A kernel without a device tree is not offered. If that is the
  known-good kernel, the known-good role moves to the previous confirmed kernel.
- **Same-release rebuild without another confirmed kernel.** The rebuilt release is put on trial
  with the counter armed, but the fallback menu names the same release, so a broken rebuild is
  not recovered automatically.
- **Same-release rebuild without the preinst hook.** For example a package that does not run
  `/etc/kernel/preinst.d`. Here dpkg replaces the known-good files before any hook runs. Until the
  postinst hook has rewritten the menus, they point at untested files. While a U-Boot update is
  pending, the counter is not armed either, because the next U-Boot boot would reset it anyway.
- **Menu fallback that cannot rewrite the menu.** If `draco-update-boot` fails during a menu
  fallback, the system stays up without rebooting, to avoid a loop, and logs the failure at
  "crit" priority. The menu has to be fixed by hand.

### Automatic updates

The box updates itself unattended (`unattended-upgrades`, a dependency):

- **What:** Ubuntu security updates (`origin=Ubuntu,archive=<codename>-security`) plus Ubuntu's own
  default origins from `50unattended-upgrades`, and everything from the Draco repository
  (`origin=draco-aw80-ubuntu,label=draco-aw80-ubuntu`). That covers new kernels via
  `linux-image-draco`, this package, and the U-Boot package. The Draco flat repository's `Release`
  has `Origin`/`Label` but no `Suite`, so the pattern matches only on those two fields. This was
  checked with unattended-upgrades' own matcher.
- **When:** the package's timer drop-ins replace Ubuntu's schedule. `apt-daily.timer`
  refreshes the package lists at 01:30 and `apt-daily-upgrade.timer` installs at 02:30, each with
  up to 30 minutes of random delay and `Persistent=true`. So updates are in before the 04:00
  reboot of the same night.
  - Both timers are enabled by the package on first install. A timer the admin has masked stays
    masked, with a note.
  - **Times are local time, and the images are set to UTC.** Change it with
    `sudo timedatectl set-timezone Europe/Oslo` (any `Area/City`).
  - To change the schedule, override the drop-in with your own in
    `/etc/systemd/system/apt-daily-upgrade.timer.d/`.
  - Unused kernels and dependencies are removed. Never removed: the known-good kernel, the
    previous known-good kernel (once a second kernel has been confirmed), and the kernel on trial
    (`02draco-keep-kernels`, regenerated by `draco-update-boot` on every run).
- **Reboot:** only when needed, at 04:00 (`Unattended-Upgrade::Automatic-Reboot-Time`). A
  package that needs a reboot creates `/run/reboot-required`. Kernel packages built with
  `bindeb-pkg` do not, so `draco-update-boot` creates it whenever it arms a kernel trial, and
  only then. The
  reboot then boots the new kernel on trial, and the safe-kernel-update logic above takes over.
- **How the files interact:** apt reads `/etc/apt/apt.conf.d/` in name order, and the last value
  wins. `98draco-auto-upgrades` switches on the list refresh and the unattended upgrade
  (`APT::Periodic::Update-Package-Lists "1"`, `APT::Periodic::Unattended-Upgrade "1"`).
  - It was named `20draco-auto-upgrades` up to 0.2.6. Upgrades rename it with `mv_conffile`, and
    keep local changes.
  - Being 98, it is read after Ubuntu's `20auto-upgrades` and after any `90-*` leftover. On the
    first board, a stray `90-draco` from an older image had set both values to `"0"`.
  - Only `99*` files come later, and `99draco-local` is the opt-out.
- **Check:** `/usr/libexec/draco-aw80/check-apt-periodic` evaluates the effective values with
  `apt-config shell`. It runs in the package's postinst and after every healthy boot (from
  `draco-boot-confirm`). If either value is off and `99draco-local` does not exist, it warns
  loudly, naming every file that sets them. It never edits a file.
- **Turning it off** (do not edit the shipped files; add `/etc/apt/apt.conf.d/99draco-local`):
  - `APT::Periodic::Unattended-Upgrade "0";` stops automatic installs. Package lists are still
    refreshed.
  - `Unattended-Upgrade::Automatic-Reboot "false";` installs automatically but never reboots.
    A new kernel then waits for a manual reboot.
  - `sudo systemctl mask apt-daily.timer apt-daily-upgrade.timer` stops everything.

### Limitation: boot device

`/usr/libexec/draco-aw80/boot-device` takes the boot device to be the disk holding the root
filesystem, and requires U-Boot's `eGON.BT0` header at 8 KiB on that disk. U-Boot loaded from the
SD card with the root filesystem on the eMMC (or the reverse) is not supported. Then
`/etc/fw_env.config` is not written and `draco-update-boot` refuses to arm the counter, with a
warning.

State lives in `/var/lib/draco-aw80/`: `good-kernel`, `previous-good-kernel`, `confirmed-kernels`,
`baseline`, `uboot-update-pending`, `trial-kernel` (armed trial) and
`bad-kernels` (trials that U-Boot had to fall back from). Reinstalling a kernel clears its
failed mark.

### APT signing key

The keyring is not part of the package source. The build takes it from `apt/draco-aw80.gpg`
(binary) or `apt/draco-aw80.asc` (armored) at the top of the repository, or from
`$DRACO_APT_KEYRING`. CI provides that public key. If no keyring is found, the APT source is
shipped with `Enabled: no`, so `apt update` does not fail on a source it cannot verify.
