#!/bin/bash
# Tests for draco-update-boot, boot-confirm, fw-env-config/boot-device and draco-update-uboot --check.
# They run against a fake system tree (--root) with fw_printenv/fw_setenv stubbed through PATH;
# no board, no root, no block devices.
#
# Usage: tests/run-tests.sh [path/to/u-boot-sunxi-with-spl.bin]
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PKG=$(cd "$HERE/.." && pwd)
UPDATE_BOOT=$PKG/sbin/draco-update-boot
CONFIRM=$PKG/libexec/boot-confirm
UBOOT_BIN=${1:-$PKG/../../build/u-boot/u-boot-sunxi-with-spl.bin}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0
CUR=

ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL [$CUR]: $*"; }
check() { if eval "$1"; then ok; else bad "$2"; fi; }
section() { CUR=$1; echo "- $1"; }

# ---- stubs ----
mkdir -p "$T/bin"
cat > "$T/bin/fw_printenv" <<'EOF'
#!/bin/bash
# Stub: env in $FAKE_ENV (name=value lines); $FAKE_ENV_INVALID=1 mimics a bad CRC without defaults.
name=${0##*/}
args=()
while [ $# -gt 0 ]; do
	case $1 in -c|-f) shift 2 ;; -n) shift ;; *) args+=("$1"); shift ;; esac
done
echo "$name ${args[*]}" >> "$FAKE_LOG"
if [ "${FAKE_ENV_INVALID:-0}" = 1 ]; then
	echo "Cannot read environment, using default" >&2
	echo "Cannot read default environment from file" >&2
	exit 1
fi
touch "$FAKE_ENV"
if [ "$name" = fw_setenv ]; then
	[ "${FAKE_SETENV_FAIL:-0}" != 1 ] || exit 1
	set -- "${args[@]}"
	while [ $# -gt 0 ]; do
		grep -v "^$1=" "$FAKE_ENV" > "$FAKE_ENV.new" || true
		[ $# -lt 2 ] || echo "$1=$2" >> "$FAKE_ENV.new"
		mv "$FAKE_ENV.new" "$FAKE_ENV"
		shift 2 || shift
	done
	exit 0
fi
if [ ${#args[@]} -eq 0 ]; then cat "$FAKE_ENV"; exit 0; fi
for a in "${args[@]}"; do echo "$a=$(sed -n "s/^$a=//p" "$FAKE_ENV")"; done
EOF
chmod +x "$T/bin/fw_printenv"
ln -s fw_printenv "$T/bin/fw_setenv"
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/sh
# Stub: FAKE_SYSTEM_STATE (running), FAKE_MULTIUSER (1 = active), FAKE_FAILED (failed unit names);
# "reboot" is logged.
# FAKE_HOOK runs once, at the first health poll (simulates a kernel install during the window).
echo "systemctl $*" >> "$FAKE_SYSTEMCTL_LOG"
if [ -n "${FAKE_HOOK:-}" ] && [ ! -e "$FAKE_HOOK.done" ]; then touch "$FAKE_HOOK.done"; sh "$FAKE_HOOK"; fi
case "$1" in
--failed) for u in ${FAKE_FAILED:-}; do echo "$u loaded failed failed Some unit"; done ;;
is-system-running) echo "${FAKE_SYSTEM_STATE:-running}" ;;
is-active)
	for a; do
		case $a in
		multi-user.target) [ "${FAKE_MULTIUSER:-1}" = 1 ] || exit 3 ;;
		esac
	done ;;
esac
exit 0
EOF
chmod +x "$T/bin/systemctl"
cat > "$T/bin/ip" <<'EOF'
#!/bin/sh
# Stub: a default route exists when FAKE_ROUTE=1 (default).
[ "${FAKE_ROUTE:-1}" = 1 ] && [ "$1" = route ] && echo "default dev eth0 proto dhcp"
exit 0
EOF
chmod +x "$T/bin/ip"
export PATH="$T/bin:$PATH"
export FAKE_LOG=$T/fw.log FAKE_ENV=$T/env.txt FAKE_SYSTEMCTL_LOG=$T/systemctl.log
export DRACO_UPDATE_BOOT=$UPDATE_BOOT
echo "1000.00 2000.00" > "$T/uptime"
export DRACO_PROC_UPTIME=$T/uptime DRACO_PROC_CMDLINE=$T/cmdline
echo "console=ttyS0" > "$T/cmdline"

# Fake boot device: root on mmcblk0p1 of an SD card that carries U-Boot at 8 KiB.
S=$T/sys; D=$T/devroot
mkdir -p "$S/block/mmcblk0/mmcblk0p1" "$S/block/mmcblk0/device" "$D/dev"
echo 1 > "$S/block/mmcblk0/mmcblk0p1/partition"; echo SD > "$S/block/mmcblk0/device/type"
with_uboot() { { head -c 8192 /dev/zero; printf '\0\0\0\0eGON.BT0'; head -c 100 /dev/zero; } > "$D/dev/mmcblk0"; }
with_uboot
export DRACO_LIBEXEC=$PKG/libexec DRACO_SYSFS=$S DRACO_DEVROOT=$D DRACO_ROOT_SOURCE=/dev/mmcblk0p1

R=$T/root
DTB=sun9i-a80-tronsmart-draco.dtb
add_kernel() { # add_kernel REL [noinitrd]
	mkdir -p "$R/boot" "$R/usr/lib/linux-image-$1"
	echo "kernel $1" > "$R/boot/vmlinuz-$1"
	[ "${2:-}" = noinitrd ] || echo "initrd $1" > "$R/boot/initrd.img-$1"
	echo "dtb $1" > "$R/usr/lib/linux-image-$1/$DTB"
}
del_kernel() { rm -rf "$R/boot/vmlinuz-$1" "$R/boot/initrd.img-$1" "$R/usr/lib/linux-image-$1"; }
default_of() { # default kernel release of a menu file
	awk '/^default /{d=$2} /^label /{l=$2} /^\tlinux /{if (l==d) {sub("/boot/vmlinuz-","",$2); print $2; exit}}' "$1"
}
labels_of() { awk '/^label /{l=$2} /^\tlinux /{sub("/boot/vmlinuz-","",$2); printf "%s=%s ", l, $2}' "$1"; }
ub() { "$UPDATE_BOOT" --root "$R" "$@" 2> "$T/stderr"; }
fw_calls() { grep -c '^fw_setenv' "$FAKE_LOG" 2>/dev/null || true; }
EXT=$R/boot/extlinux/extlinux.conf
FB=$R/boot/extlinux/extlinux-fallback.conf
ST=$R/var/lib/draco-aw80

fwvar() { sed -n "s/^$1=//p" "$FAKE_ENV"; }
reset_env() { # reset_env: valid U-Boot env as saved by this U-Boot
	printf 'bootcmd=sysboot ...\nbootlimit=3\naltbootcmd=sysboot fallback\ndraco_env=1\n' > "$FAKE_ENV"
	: > "$FAKE_LOG"
}

# =========================================================================
section "fresh install, one (legacy) kernel"
mkdir -p "$R/etc/default" "$R/run"
KK=$R/etc/apt/apt.conf.d/02draco-keep-kernels
kept() { sed -n 's/^\t"^linux-image-\(.*\)\$";$/\1/p' "$KK" | sed 's/\\//g' | tr '\n' ' '; }
RB=$R/run/reboot-required
printf 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"\n' > "$R/etc/default/draco-aw80"
echo "/dev/mmcblk0 0xC0000 0x10000" > "$R/etc/fw_env.config"
reset_env
add_kernel 7.0.14-draco
export DRACO_RUNNING_KERNEL=7.0.14-draco
ub; rc=$?
check '[ $rc -eq 0 ]' "exit code $rc: $(cat "$T/stderr")"
check '[ -f "$R/boot/dtbs/7.0.14-draco/$DTB" ]' "dtb not copied"
check '[ "$(default_of "$EXT")" = 7.0.14-draco ]' "main default is $(default_of "$EXT")"
check '[ "$(default_of "$FB")" = 7.0.14-draco ]' "fallback default is $(default_of "$FB")"
check 'grep -q "append root=PARTUUID=0a1b2c3d-01 rootfstype=ext4 rootwait ro console=ttyS0,115200n8 console=tty1 maxcpus=4 a15=off panic=10$" "$EXT"' "append line wrong: $(grep append "$EXT")"
check 'grep -q "initrd /boot/initrd.img-7.0.14-draco" "$EXT"' "initrd line missing"
check 'grep -q "fdt /boot/dtbs/7.0.14-draco/$DTB" "$EXT"' "fdt line missing"
check '[ "$(grep -c ^label "$EXT")" -eq 1 ]' "expected one entry: $(labels_of "$EXT")"
check '[ "$(fw_calls)" -eq 0 ]' "fw_setenv called on a single-kernel system"
check '[ ! -e "$EXT.bak" ]' ".bak created for a new file"
ub; check '[ ! -e "$EXT.bak" ]' "rerun rewrote an unchanged file"
check '[ "$(kept)" = "7.0.14-draco " ] && grep -q "^APT::NeverAutoRemove {" "$KK" && grep -qF "\"^linux-image-7\\.0\\.14-draco\$\";" "$KK"' "keep-kernels after install: $(cat "$KK")"
check '[ ! -e "$RB" ]' "reboot-required without a trial"

section "cmdline from /etc/default, root from the existing menu"
printf 'DRACO_CMDLINE="quiet rw"\n' > "$R/etc/default/draco-aw80"
ub; rc=$?
check '[ $rc -eq 0 ]' "exit code $rc: $(cat "$T/stderr")"
check 'grep -q "append root=PARTUUID=0a1b2c3d-01 quiet rw$" "$EXT"' "custom cmdline/root not used: $(grep append "$EXT")"
check '[ -f "$EXT.bak" ] && grep -q "panic=10" "$EXT.bak"' ".bak does not hold the previous menu"
printf 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"\n' > "$R/etc/default/draco-aw80"
ub

section "new kernel added: trial default, fallback = known-good, counter armed"
echo 7.0.14-draco > "$ST/good-kernel"
add_kernel 7.0.14-44-draco
reset_env
ub --installed 7.0.14-44-draco; rc=$?
check '[ $rc -eq 0 ]' "exit code $rc: $(cat "$T/stderr")"
check '[ "$(default_of "$EXT")" = 7.0.14-44-draco ]' "main default is $(default_of "$EXT")"
check 'grep -q "kernel 7.0.14-44-draco (trial)" "$EXT"' "trial not labelled"
check '[ "$(default_of "$FB")" = 7.0.14-draco ]' "fallback default is $(default_of "$FB")"
check 'grep -q "^label known-good" "$EXT"' "no known-good entry in main menu: $(labels_of "$EXT")"
check 'grep -qx "fw_setenv upgrade_available 1 bootcount 0" "$FAKE_LOG"' "counter not armed: $(cat "$FAKE_LOG")"
check '[ "$(cat "$ST/trial-kernel")" = 7.0.14-44-draco ]' "trial-kernel state not written"
check '[ -f "$R/boot/dtbs/7.0.14-44-draco/$DTB" ]' "new dtb not copied"
check '[ "$(kept)" = "7.0.14-draco 7.0.14-44-draco " ]' "keep-kernels with a trial: $(kept)"
check 'grep -q "System restart required" "$RB" && [ "$(cat "$RB.pkgs")" = linux-image-7.0.14-44-draco ]' "reboot-required not created when arming: $(cat "$RB.pkgs" 2>/dev/null)"
: > "$FAKE_LOG"; cp "$EXT" "$T/ext.before"; rm -f "$RB" "$RB.pkgs"
ub
check '[ ! -e "$RB" ]' "reboot-required created again for an already armed trial"
check '[ "$(fw_calls)" -eq 0 ]' "rerun re-armed the counter (would reset bootcount)"
check 'cmp -s "$EXT" "$T/ext.before"' "rerun changed the menu"

section "dry run changes nothing"
add_kernel 7.0.15-50-draco
: > "$FAKE_LOG"
( cd "$R" && find . -type f -exec md5sum {} + | sort ) > "$T/sum.before"
"$UPDATE_BOOT" --root "$R" --dry-run > "$T/dry.out" 2> "$T/stderr"; rc=$?
( cd "$R" && find . -type f -exec md5sum {} + | sort ) > "$T/sum.after"
check '[ $rc -eq 0 ]' "dry-run exit code $rc: $(cat "$T/stderr")"
check 'cmp -s "$T/sum.before" "$T/sum.after"' "dry-run modified files: $(diff "$T/sum.before" "$T/sum.after")"
check '[ "$(fw_calls)" -eq 0 ]' "dry-run called fw_setenv"
check 'grep -q "would write /boot/extlinux/extlinux.conf" "$T/dry.out"' "dry-run did not print the menu"
check 'grep -q "would run: fw_setenv upgrade_available 1 bootcount 0" "$T/stderr"' "dry-run did not report arming"
del_kernel 7.0.15-50-draco

section "confirm promotes the trial kernel"
export DRACO_RUNNING_KERNEL=7.0.14-44-draco
echo "bootcount=1" >> "$FAKE_ENV"; echo "upgrade_available=1" >> "$FAKE_ENV"
: > "$FAKE_LOG"
"$CONFIRM" --root "$R" --no-wait 2> "$T/stderr"; rc=$?
check '[ $rc -eq 0 ]' "confirm exit code $rc: $(cat "$T/stderr")"
check '[ "$(cat "$ST/good-kernel")" = 7.0.14-44-draco ]' "good-kernel is $(cat "$ST/good-kernel")"
check 'grep -qx "fw_setenv upgrade_available 0 bootcount 0" "$FAKE_LOG"' "counter not cleared: $(cat "$FAKE_LOG")"
check '[ ! -e "$ST/trial-kernel" ]' "trial-kernel state left behind"
check '[ "$(default_of "$EXT")" = 7.0.14-44-draco ] && [ "$(default_of "$FB")" = 7.0.14-44-draco ]' "defaults after confirm: $(default_of "$EXT") / $(default_of "$FB")"
check 'grep -q "kernel 7.0.14-44-draco (known-good)" "$EXT"' "not labelled known-good"
check '[ "$(kept)" = "7.0.14-44-draco 7.0.14-draco " ] && [ "$(cat "$ST/previous-good-kernel")" = 7.0.14-draco ]' "keep-kernels after confirm (good + previous good): $(kept)"
check '[ ! -e "$RB" ]' "reboot-required after confirm"
check 'grep -q "^label previous" "$EXT" && grep -q "vmlinuz-7.0.14-draco" "$EXT"' "previous kernel not kept: $(labels_of "$EXT")"
: > "$FAKE_LOG"
"$CONFIRM" --root "$R" --no-wait 2> "$T/stderr"
check '[ "$(fw_calls)" -eq 0 ]' "confirm on a normal boot wrote the env again"

section "trial fails, U-Boot fell back: confirm records the failure, no re-arm"
add_kernel 7.0.15-50-draco
reset_env
ub --installed 7.0.15-50-draco
check '[ "$(default_of "$EXT")" = 7.0.15-50-draco ]' "new kernel not default"
printf 'upgrade_available=1\nbootcount=4\n' >> "$FAKE_ENV"
: > "$FAKE_LOG"
"$CONFIRM" --root "$R" --no-wait 2> "$T/stderr"; rc=$?   # still running 7.0.14-44-draco
check '[ $rc -eq 0 ]' "confirm exit code $rc: $(cat "$T/stderr")"
check 'grep -qx 7.0.15-50-draco "$ST/bad-kernels"' "failed trial not recorded"
check '[ "$(default_of "$EXT")" = 7.0.14-44-draco ]' "failed kernel still default: $(default_of "$EXT")"
check '! grep -q "upgrade_available 1" "$FAKE_LOG"' "re-armed a failed kernel"
check 'grep -q "fw_setenv upgrade_available 0 bootcount 0" "$FAKE_LOG"' "counter not cleared after fallback"
check '[ "$(kept)" = "7.0.14-44-draco 7.0.14-draco " ]' "keep-kernels after fallback (good + previous good; failed trial not protected): $(kept)"
rm -f "$RB" "$RB.pkgs"
section "reinstalling the failed kernel gives it a new trial"
: > "$FAKE_LOG"
ub --installed 7.0.15-50-draco
check '[ ! -s "$ST/bad-kernels" ]' "bad mark not cleared"
check '[ "$(default_of "$EXT")" = 7.0.15-50-draco ]' "reinstalled kernel not default"
check 'grep -qx "fw_setenv upgrade_available 1 bootcount 0" "$FAKE_LOG"' "not re-armed"

section "kernel removed: menus, dtbs, trial and counter cleaned up"
del_kernel 7.0.15-50-draco
: > "$FAKE_LOG"
ub; rc=$?
check '[ $rc -eq 0 ]' "exit code $rc: $(cat "$T/stderr")"
check '! grep -q 7.0.15-50 "$EXT" "$FB"' "removed kernel still in menus"
check '[ ! -e "$R/boot/dtbs/7.0.15-50-draco" ]' "dtb dir of removed kernel left"
check '[ ! -e "$ST/trial-kernel" ]' "trial state of removed kernel left"
check 'grep -qx "fw_setenv upgrade_available 0 bootcount 0" "$FAKE_LOG"' "counter not disarmed: $(cat "$FAKE_LOG")"
check '[ "$(default_of "$EXT")" = 7.0.14-44-draco ]' "default after removal: $(default_of "$EXT")"

section "fresh install (no confirmed kernel recorded yet): fallback is the running kernel"
rm -f "$ST/good-kernel" "$ST/previous-good-kernel" "$ST/confirmed-kernels"
add_kernel 7.0.16-60-draco
reset_env
ub
check '[ "$(default_of "$EXT")" = 7.0.16-60-draco ] && [ "$(default_of "$FB")" = 7.0.14-44-draco ]' "defaults: $(default_of "$EXT") / $(default_of "$FB")"
check 'grep -qx "fw_setenv upgrade_available 1 bootcount 0" "$FAKE_LOG"' "not armed"

section "invalid U-Boot env: arming skipped with a warning"
rm -f "$ST/trial-kernel" "$RB" "$RB.pkgs"; : > "$FAKE_LOG"
FAKE_ENV_INVALID=1 ub; rc=$?
check '[ $rc -eq 0 ]' "exit code $rc"
check '[ "$(fw_calls)" -eq 0 ]' "fw_setenv called on an invalid env"
check 'grep -q "not valid yet" "$T/stderr"' "no warning: $(cat "$T/stderr")"
check '[ ! -e "$RB" ]' "reboot-required although the counter was not armed"
unarmed() { # unarmed NAME: the known-good kernel stays default, the new one is only listed
	check '[ "$(default_of "$EXT")" = 7.0.14-44-draco ] && grep -q "^label newest" "$EXT" && grep -q "kernel 7.0.16-60-draco (new, untested: boot counter not armed)" "$EXT"' "$1: default $(default_of "$EXT"): $(labels_of "$EXT")"
	check 'grep -q "NEW KERNEL 7.0.16-60-draco IS NOT THE BOOT DEFAULT" "$T/stderr" && grep -q "draco-update-uboot --reset-env --yes" "$T/stderr"' "$1: no loud warning: $(cat "$T/stderr")"
	check '[ ! -e "$RB" ] && [ ! -e "$ST/trial-kernel" ] && ! grep -q 7.0.16-60 "$KK"' "$1: reboot-required/trial state/protection for an unarmed kernel"
	check '[ "$(default_of "$FB")" = 7.0.14-44-draco ]' "$1: fallback default $(default_of "$FB")"
}
unarmed "invalid env"

section "env saved by an older U-Boot (no bootlimit): not armed"
printf 'bootcmd=old\n' > "$FAKE_ENV"; : > "$FAKE_LOG"
ub
check '[ "$(fw_calls)" -eq 0 ]' "armed without bootlimit"
check 'grep -q "no bootlimit" "$T/stderr"' "no warning: $(cat "$T/stderr")"
unarmed "legacy env"

section "fw_setenv fails: not armed, known-good stays default"
reset_env
FAKE_SETENV_FAIL=1 ub; rc=$?
check '[ $rc -eq 0 ] && grep -q "fw_setenv upgrade_available 1 bootcount 0 failed" "$T/stderr"' "rc=$rc $(cat "$T/stderr")"
unarmed "fw_setenv failure"

section "no U-Boot (eGON.BT0) on the root disk: not armed"
reset_env; head -c 9000 /dev/zero > "$D/dev/mmcblk0"
ub
unarmed "no eGON"
with_uboot

section "menu write fails after arming: counter disarmed again"
reset_env
DRACO_TEST_FAIL_WRITE="*/extlinux/extlinux.conf" ub; rc=$?
check '[ $rc -ne 0 ] && grep -q "boot counter disarmed again" "$T/stderr"' "rc=$rc $(cat "$T/stderr")"
check '[ "$(grep -c "^fw_setenv" "$FAKE_LOG")" -eq 2 ] && grep -q "^fw_setenv upgrade_available 1 bootcount 0" "$FAKE_LOG" && [ "$(fwvar upgrade_available)" = 0 ] && [ ! -e "$ST/trial-kernel" ] && [ ! -e "$RB" ]' "not disarmed: $(cat "$FAKE_LOG")"


section "interrupted update (armed, menu still on known-good): not a failed trial, re-armed"
reset_env; ub
check '[ "$(default_of "$EXT")" = 7.0.16-60-draco ]' "setup: trial not default"
# simulate the power cut: counter armed and trial-kernel written, but the old menu is still in place
sed -i 's/^default ubuntu/default known-good/' "$EXT"
rm -f "$RB" "$RB.pkgs"
DRACO_RUNNING_KERNEL=7.0.14-44-draco "$CONFIRM" --root "$R" --no-wait 2> "$T/stderr"; rc=$?
check '[ $rc -eq 0 ] && grep -q "interrupted update" "$T/stderr" && ! grep -qx 7.0.16-60-draco "$ST/bad-kernels" 2>/dev/null' "wrongly recorded as failed: $(cat "$T/stderr")"
check '[ "$(default_of "$EXT")" = 7.0.16-60-draco ] && [ "$(fwvar upgrade_available)" = 1 ] && [ "$(cat "$ST/trial-kernel")" = 7.0.16-60-draco ] && [ -e "$RB" ]' "not re-armed after the interrupted update: default=$(default_of "$EXT") ua=$(fwvar upgrade_available)"

section "N1 on trial, N2 installed, menu write fails: N1 stays armed and the default"
N1=7.0.16-60-draco; N2=7.0.17-65-draco
sed -i 's/^bootcount=.*/bootcount=2/' "$FAKE_ENV"; grep -q '^bootcount=' "$FAKE_ENV" || echo bootcount=2 >> "$FAKE_ENV"
add_kernel $N2; rm -f "$RB" "$RB.pkgs"
: > "$FAKE_LOG"
DRACO_TEST_FAIL_WRITE="*/extlinux/extlinux.conf" ub --installed $N2; rc=$?   # the main menu write fails
check '[ $rc -ne 0 ] && grep -q "previous menu and boot counter state are unchanged" "$T/stderr"' "rc=$rc $(cat "$T/stderr")"
check '[ "$(cat "$ST/trial-kernel")" = $N1 ] && [ "$(fwvar upgrade_available)" = 1 ] && [ "$(fwvar bootcount)" = 2 ] && [ "$(default_of "$EXT")" = $N1 ]' "N1 not restored: trial=$(cat "$ST/trial-kernel" 2>/dev/null) ua=$(fwvar upgrade_available) bc=$(fwvar bootcount) default=$(default_of "$EXT")"
check '[ ! -e "$RB" ] && grep -q "restored the boot counter for the previous trial $N1" "$T/stderr"' "reboot requested or restore not logged"
ub --installed $N2
check '[ "$(default_of "$EXT")" = $N2 ] && [ "$(cat "$ST/trial-kernel")" = $N2 ] && [ "$(fwvar upgrade_available)" = 1 ] && [ "$(fwvar bootcount)" = 0 ]' "N2 not armed after the retry"

section "trial kernels removed: menu first, then disarm; a menu write failure changes nothing"
del_kernel $N1; del_kernel $N2
: > "$FAKE_LOG"
DRACO_TEST_FAIL_WRITE="*/extlinux/extlinux.conf" ub; rc=$?
check '[ $rc -ne 0 ] && [ "$(fwvar upgrade_available)" = 1 ] && [ "$(cat "$ST/trial-kernel")" = $N2 ] && [ "$(fw_calls)" -eq 0 ]' "counter/trial changed although the menu was not written: ua=$(fwvar upgrade_available) calls=$(fw_calls)"
ub; rc=$?
check '[ $rc -eq 0 ] && [ "$(default_of "$EXT")" = 7.0.14-44-draco ] && [ "$(fwvar upgrade_available)" = 0 ] && [ ! -e "$ST/trial-kernel" ]' "removal not completed: default=$(default_of "$EXT") ua=$(fwvar upgrade_available)"
check '[ "$(grep -n "wrote /boot/extlinux/extlinux.conf" "$T/stderr" | cut -d: -f1)" -lt "$(grep -n "U-Boot env: upgrade_available 0" "$T/stderr" | cut -d: -f1)" ]' "disarmed before the menu was written: $(cat "$T/stderr")"

section "no fw_env.config: not armed, menus still written"
mv "$R/etc/fw_env.config" "$T/fwcfg"; : > "$FAKE_LOG"
ub; rc=$?
check '[ $rc -eq 0 ] && [ "$(fw_calls)" -eq 0 ]' "rc=$rc calls=$(fw_calls)"
mv "$T/fwcfg" "$R/etc/fw_env.config"
del_kernel 7.0.16-60-draco; reset_env; ub

section "kernel without a device tree is not offered"
mkdir -p "$R/boot"; echo k > "$R/boot/vmlinuz-7.0.17-70-draco"
ub
check '! grep -q 7.0.17-70 "$EXT"' "kernel without dtb offered"
check 'grep -q "has no $DTB" "$T/stderr"' "no warning"
rm -f "$R/boot/vmlinuz-7.0.17-70-draco"

section "version order: legacy < ABI 44 < ABI 100 < next upstream"
for k in 7.0.14-100-draco 7.0.15-1-draco; do add_kernel $k; done
reset_env
ub
check '[ "$(default_of "$EXT")" = 7.0.15-1-draco ]' "newest is $(default_of "$EXT")"
check 'grep -q "^label previous" "$EXT" && [ "$(labels_of "$EXT" | grep -o "previous=[^ ]*")" = previous=7.0.14-100-draco ]' "previous: $(labels_of "$EXT")"
for k in 7.0.14-100-draco 7.0.15-1-draco; do del_kernel $k; done; ub

section "no root device: error, menus untouched"
printf '' > "$R/etc/default/draco-aw80"
cp "$EXT" "$T/ext.keep"
sed -i 's/ root=[^ ]*//' "$EXT"
"$UPDATE_BOOT" --root "$R" 2> "$T/stderr"; rc=$?
check '[ $rc -ne 0 ] && grep -q "cannot determine the root device" "$T/stderr"' "rc=$rc $(cat "$T/stderr")"
cp "$T/ext.keep" "$EXT"

section "no kernel installed (rootfs build): quiet no-op"
E=$T/empty; mkdir -p "$E"
"$UPDATE_BOOT" --root "$E" 2> "$T/stderr"; rc=$?
check '[ $rc -eq 0 ] && [ "$(wc -l < "$T/stderr")" -eq 1 ] && grep -q "no kernel installed yet" "$T/stderr"' "rc=$rc: $(cat "$T/stderr")"
check '[ ! -e "$E/boot/extlinux/extlinux.conf" ]' "menu written without kernels"

setcfg() { printf 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"\n' > "$R/etc/default/draco-aw80"; printf '%s\n' "$@" >> "$R/etc/default/draco-aw80"; }
reboots() { grep -c 'systemctl reboot' "$FAKE_SYSTEMCTL_LOG" 2>/dev/null || true; }
confirm() { : > "$FAKE_SYSTEMCTL_LOG"; "$CONFIRM" --root "$R" 2> "$T/stderr"; }
GOOD0=7.0.14-44-draco
conf_write() { # conf_write REL...: confirmed-kernels with exactly these kernels (current files)
	local k; { echo "# confirmed kernels"; for k; do echo "$k $("$UPDATE_BOOT" --root "$R" --print-hash "$k")"; done; } > "$ST/confirmed-kernels"
}
setgood() { echo "$GOOD0" > "$ST/good-kernel"; conf_write "$GOOD0"; rm -f "$ST/previous-good-kernel"; }
setgood
TK=7.0.18-80-draco

section "boot counter is not armed when the root disk has no U-Boot (unsupported boot setup)"
add_kernel $TK; reset_env; rm -f "$ST/trial-kernel"
head -c 9000 /dev/zero > "$D/dev/mmcblk0"
ub --installed $TK
check '[ "$(fw_calls)" -eq 0 ] && grep -q "boot device check failed" "$T/stderr"' "armed without U-Boot on the root disk: $(cat "$T/stderr")"
check '! grep -q "armed the boot counter" "$T/stderr"' "claims armed"
with_uboot
echo "/dev/mmcblk1 0xC0000 0x10000" > "$R/etc/fw_env.config"; : > "$FAKE_LOG"
ub
check '[ "$(fw_calls)" -eq 0 ] && grep -q "points at ./dev/mmcblk1." "$T/stderr"' "armed with fw_env.config on another device: $(cat "$T/stderr")"
echo "/dev/mmcblk0 0xC0000 0x10000" > "$R/etc/fw_env.config"; : > "$FAKE_LOG"
ub
check 'grep -qx "fw_setenv upgrade_available 1 bootcount 0" "$FAKE_LOG" && [ "$(cat "$ST/trial-kernel")" = $TK ]' "trial of $TK not armed"
export DRACO_RUNNING_KERNEL=$TK

base() { # base ROUTE [FAILED-UNIT...]: health baseline of the known-good kernel
	{ echo "kernel $GOOD0"; echo "route $1"; shift; for u; do echo "failed $u"; done; } > "$ST/baseline"
}
rearm() { setgood; reset_env; ub --installed $TK; }
unhealthy_trial() { # unhealthy_trial NAME REASON: expect a reboot and unchanged state
	check '[ $rc -ne 0 ] && [ "$(reboots)" -eq 1 ] && grep -q "TRIAL KERNEL $TK NOT HEALTHY" "$T/stderr" && grep -qF "$2" "$T/stderr"' "$1: rc=$rc reboots=$(reboots): $(cat "$T/stderr")"
	check '[ "$(cat "$ST/good-kernel")" = "$GOOD0" ] && [ "$(cat "$ST/trial-kernel")" = $TK ] && [ "$(fwvar upgrade_available)" = 1 ]' "$1: state changed on an unhealthy trial"
}
healthy_trial() { # healthy_trial NAME: expect confirmation without reboot
	check '[ $rc -eq 0 ] && [ "$(reboots)" -eq 0 ] && [ "$(cat "$ST/good-kernel")" = $TK ] && [ "$(fwvar upgrade_available)" = 0 ]' "$1: rc=$rc reboots=$(reboots): $(cat "$T/stderr")"
}

section "unhealthy trial kernel is rebooted after the timeout"
setcfg DRACO_CONFIRM_TIMEOUT=0 DRACO_CONFIRM_POLL=0
base yes
FAKE_ROUTE=0 confirm; rc=$?;                       unhealthy_trial "route lost" "no default route"
FAKE_FAILED=foo.service confirm; rc=$?;            unhealthy_trial "new failed unit" "failed units not failed on the known-good kernel: foo.service"
FAKE_MULTIUSER=0 confirm; rc=$?;                   unhealthy_trial "multi-user" "multi-user.target not active"
FAKE_SYSTEM_STATE=maintenance confirm; rc=$?;      unhealthy_trial "maintenance" "system is 'maintenance'"
FAKE_SYSTEM_STATE=starting confirm; rc=$?;         unhealthy_trial "still starting" "system is 'starting'"
echo "12.5 20.0" > "$T/uptime"
confirm; rc=$?;                                    unhealthy_trial "minimum uptime" "uptime 12s < 60s"
echo "1000.00 2000.00" > "$T/uptime"

section "trial health is judged against the known-good baseline"
base yes old.service
FAKE_FAILED="old.service new.service" confirm; rc=$?
unhealthy_trial "unit failed on known-good too, plus a new one" "known-good kernel: new.service"
check '! grep -q "known-good kernel: .*old.service" "$T/stderr"' "baseline unit reported as new"
base no old.service
FAKE_FAILED=old.service FAKE_ROUTE=0 confirm; rc=$?
healthy_trial "same failed unit and no route, as on known-good"
check 'grep -qx "kernel $TK" "$ST/baseline" && grep -qx "route no" "$ST/baseline" && grep -qx "failed old.service" "$ST/baseline"' "baseline not recorded on confirm: $(cat "$ST/baseline")"
rearm
base no
setcfg DRACO_CONFIRM_TIMEOUT=0 DRACO_CONFIRM_POLL=0 DRACO_CONFIRM_REQUIRE_NETWORK=yes
FAKE_ROUTE=0 confirm; rc=$?;                       unhealthy_trial "REQUIRE_NETWORK=yes overrides baseline" "no default route"
base yes
setcfg DRACO_CONFIRM_TIMEOUT=0 DRACO_CONFIRM_POLL=0 DRACO_CONFIRM_REQUIRE_NETWORK=no
FAKE_ROUTE=0 confirm; rc=$?;                       healthy_trial "REQUIRE_NETWORK=no"
check 'grep -qx "route no" "$ST/baseline" && ! grep -q "^failed" "$ST/baseline"' "baseline: $(cat "$ST/baseline")"
rearm
setcfg DRACO_CONFIRM_TIMEOUT=0 DRACO_CONFIRM_POLL=0
rm -f "$ST/baseline"
FAKE_FAILED=foo.service confirm; rc=$?;            unhealthy_trial "no baseline: any failed unit" "foo.service"
FAKE_ROUTE=0 confirm; rc=$?;                       unhealthy_trial "no baseline: route required" "no default route"
check 'grep -q "no baseline yet" "$T/stderr"' "no-baseline mode not reported"

section "the timeout runs on the monotonic clock (/proc/uptime), not wall time"
base yes
setcfg DRACO_CONFIRM_TIMEOUT=100 DRACO_CONFIRM_POLL=7
mkdir -p "$T/sleepbin"
cat > "$T/sleepbin/sleep" <<SLEEP
#!/bin/sh
# each poll advances the fake uptime by 50 s
read -r u rest < "$T/uptime"; echo "\$((\${u%%.*} + 50)).00 0" > "$T/uptime"
SLEEP
chmod +x "$T/sleepbin/sleep"
: > "$FAKE_SYSTEMCTL_LOG"
FAKE_ROUTE=0 PATH="$T/sleepbin:$PATH" timeout 20 "$CONFIRM" --root "$R" 2> "$T/stderr"; rc=$?
unhealthy_trial "uptime-driven timeout" "NOT HEALTHY after 100s"
echo "1000.00 2000.00" > "$T/uptime"

section "never rebooted: draco.once test boot, known-good or fallback kernel; an unarmed trial gets the menu fallback"
setcfg DRACO_CONFIRM_TIMEOUT=0 DRACO_CONFIRM_POLL=0
base yes
echo "console=ttyS0 draco.once" > "$T/cmdline"
FAKE_ROUTE=0 confirm; rc=$?
check '[ $rc -eq 0 ] && [ "$(reboots)" -eq 0 ] && [ "$(cat "$ST/good-kernel")" = "$GOOD0" ]' "draco.once: rc=$rc reboots=$(reboots)"
echo "console=ttyS0" > "$T/cmdline"
DRACO_RUNNING_KERNEL=$GOOD0 FAKE_ROUTE=0 confirm; rc=$?   # U-Boot fell back; route lost
check '[ $rc -ne 0 ] && [ "$(reboots)" -eq 0 ] && grep -q "not a trial boot, so no reboot" "$T/stderr"' "fallback kernel rebooted: rc=$rc $(cat "$T/stderr")"
check '! grep -qx $TK "$ST/bad-kernels" 2>/dev/null' "unconfirmed fallback boot recorded the trial as failed"
rm -f "$ST/baseline"
DRACO_RUNNING_KERNEL=$GOOD0 FAKE_FAILED=x.service FAKE_ROUTE=0 confirm; rc=$?   # no baseline, known-good
check '[ $rc -ne 0 ] && [ "$(reboots)" -eq 0 ]' "known-good kernel without baseline rebooted: rc=$rc"
base yes
sed -i 's/^upgrade_available=.*/upgrade_available=0/' "$FAKE_ENV"
FAKE_FAILED=x.service FAKE_ROUTE=0 confirm; rc=$?   # trial kernel, but the counter is not armed
check '[ $rc -ne 0 ] && [ "$(reboots)" -eq 1 ] && grep -q "menu fallback" "$T/stderr" && grep -qx $TK "$ST/bad-kernels" && [ "$(default_of "$EXT")" = "$GOOD0" ]' "unarmed unhealthy trial: no menu fallback: rc=$rc $(cat "$T/stderr")"

section "healthy trial is confirmed by polling, without reboot"
rearm
setcfg DRACO_CONFIRM_TIMEOUT=300 DRACO_CONFIRM_POLL=0 DRACO_CONFIRM_ALLOW_DEGRADED=yes
FAKE_FAILED=new.service FAKE_SYSTEM_STATE=degraded confirm; rc=$?
healthy_trial "new failed unit with ALLOW_DEGRADED=yes"
setcfg DRACO_CONFIRM_TIMEOUT=0 DRACO_CONFIRM_POLL=0
FAKE_FAILED=other.service FAKE_SYSTEM_STATE=degraded confirm; rc=$?
check '[ $rc -eq 0 ] && [ "$(reboots)" -eq 0 ]' "known-good kernel with a failed unit not confirmed: rc=$rc $(cat "$T/stderr")"
base yes

section "race: a kernel installed during the confirm window is not marked failed"
setcfg DRACO_CONFIRM_TIMEOUT=300 DRACO_CONFIRM_POLL=0
mkhook() { # mkhook REL: install REL and run the kernel postinst hook
	cat > "$T/hook" <<HOOK
mkdir -p "$R/usr/lib/linux-image-$1"
echo k > "$R/boot/vmlinuz-$1"; echo i > "$R/boot/initrd.img-$1"; echo d > "$R/usr/lib/linux-image-$1/$DTB"
"$UPDATE_BOOT" --root "$R" --installed $1 2>/dev/null
HOOK
	rm -f "$T/hook.done"
}
reset_env; mkhook 7.0.19-90-draco
FAKE_HOOK=$T/hook confirm; rc=$?   # running known-good $TK, nothing armed at start
check '[ $rc -eq 0 ] && [ -e "$T/hook.done" ]' "hook did not run: rc=$rc $(cat "$T/stderr")"
check '! grep -qx 7.0.19-90-draco "$ST/bad-kernels" 2>/dev/null' "never-booted new kernel marked failed"
check '[ "$(cat "$ST/trial-kernel")" = 7.0.19-90-draco ] && [ "$(fwvar upgrade_available)" = 1 ] && [ "$(default_of "$EXT")" = 7.0.19-90-draco ]' "new kernel's trial lost: trial=$(cat "$ST/trial-kernel" 2>/dev/null) ua=$(fwvar upgrade_available) default=$(default_of "$EXT")"
check '[ "$(cat "$ST/good-kernel")" = $TK ]' "good kernel changed"
# Fallback boot from 7.0.19 (armed at start), and 7.0.20 installed during the window.
mkhook 7.0.20-95-draco
FAKE_HOOK=$T/hook confirm; rc=$?
check '[ $rc -eq 0 ] && [ "$(cat "$ST/bad-kernels")" = 7.0.19-90-draco ]' "bad-kernels: $(cat "$ST/bad-kernels" 2>/dev/null | tr '\n' ' ') rc=$rc"
check '[ "$(cat "$ST/trial-kernel")" = 7.0.20-95-draco ] && [ "$(fwvar upgrade_available)" = 1 ] && [ "$(default_of "$EXT")" = 7.0.20-95-draco ]' "7.0.20 trial lost: trial=$(cat "$ST/trial-kernel" 2>/dev/null) ua=$(fwvar upgrade_available) default=$(default_of "$EXT")"
for k in $TK 7.0.19-90-draco 7.0.20-95-draco; do del_kernel $k; done
export DRACO_RUNNING_KERNEL=7.0.14-44-draco
setgood; setcfg; reset_env; ub

# =========================================================================
section "boot-device / fw-env-config"
rm -f "$R/etc/fw_env.config"   # the hand-written one used above
DRACO_ROOT_SOURCE=/dev/mmcblk0p1 "$PKG/libexec/fw-env-config" --root "$R" 2> "$T/stderr"
check 'grep -qx "/dev/mmcblk0 0xC0000 0x10000" "$R/etc/fw_env.config" && grep -q "boot device: SD" "$R/etc/fw_env.config"' "SD config wrong: $(cat "$R/etc/fw_env.config"; cat "$T/stderr")"
echo MMC > "$S/block/mmcblk0/device/type"
DRACO_ROOT_SOURCE=/dev/mmcblk0p1 "$PKG/libexec/fw-env-config" --root "$R" 2> "$T/stderr"
check 'grep -q "boot device: MMC" "$R/etc/fw_env.config" && grep -qx "/dev/mmcblk0 0xC0000 0x10000" "$R/etc/fw_env.config"' "eMMC config wrong"
DRACO_ROOT_SOURCE=/dev/sda1 "$PKG/libexec/fw-env-config" --root "$R" 2> "$T/stderr"; rc=$?
check '[ $rc -eq 0 ] && [ ! -e "$R/etc/fw_env.config" ] && grep -q "refusing to guess" "$T/stderr"' "non-MMC root not refused (rc=$rc): $(cat "$T/stderr")"
echo "/dev/foo 0 0" > "$R/etc/fw_env.config"
DRACO_ROOT_SOURCE=/dev/mmcblk0p1 "$PKG/libexec/fw-env-config" --root "$R" 2> "$T/stderr"
check 'grep -qx "/dev/foo 0 0" "$R/etc/fw_env.config"' "hand-written fw_env.config overwritten"
rm -f "$R/etc/fw_env.config"
head -c 9000 /dev/zero > "$D/dev/mmcblk0"
out=$(DRACO_ROOT_SOURCE=/dev/mmcblk0p1 "$PKG/libexec/boot-device" 2>&1); rc=$?
check '[ $rc -ne 0 ] && echo "$out" | grep -q "no sunxi boot image"' "disk without U-Boot accepted: $out"
echo XYZ > "$S/block/mmcblk0/device/type"
out=$(DRACO_ROOT_SOURCE=/dev/mmcblk0p1 "$PKG/libexec/boot-device" 2>&1); rc=$?
check '[ $rc -ne 0 ] && echo "$out" | grep -q "unknown MMC type"' "unknown type accepted: $out"
unset DRACO_LIBEXEC DRACO_SYSFS DRACO_DEVROOT

# =========================================================================
section "draco-update-uboot --check"
if [ -f "$UBOOT_BIN" ]; then
	"$PKG/sbin/draco-update-uboot" --check "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "checksum ok" "$T/stderr" && grep -q "env schema 1" "$T/stderr"' "good image rejected: $(cat "$T/stderr")"
	cp "$UBOOT_BIN" "$T/corrupt.bin"; printf 'X' | dd of="$T/corrupt.bin" bs=1 seek=1000 conv=notrunc 2>/dev/null
	"$PKG/sbin/draco-update-uboot" --check "$T/corrupt.bin" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "checksum mismatch" "$T/stderr"' "corrupted SPL accepted"
	{ cat "$UBOOT_BIN"; head -c 400000 /dev/zero; } > "$T/big.bin"
	"$PKG/sbin/draco-update-uboot" --check "$T/big.bin" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "must be <" "$T/stderr"' "oversize image accepted"
	head -c 40000 /dev/urandom > "$T/random.bin"
	"$PKG/sbin/draco-update-uboot" --check "$T/random.bin" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "eGON.BT0" "$T/stderr"' "random file accepted"

	section "draco-update-uboot: write path on a fake disk (no block device)"
	export DRACO_LIBEXEC=$PKG/libexec DRACO_SYSFS=$S DRACO_DEVROOT=$D DRACO_FW_ENV_CONFIG=$T/fw_env.uboot DRACO_STATE_DIR=$T/uustate
	PENDING=$T/uustate/uboot-update-pending
	echo SD > "$S/block/mmcblk0/device/type"
	with_uboot; truncate -s 2M "$D/dev/mmcblk0"
	echo 2048 > "$S/block/mmcblk0/mmcblk0p1/start"
	echo "/dev/mmcblk0 0xC0000 0x10000" > "$T/fw_env.uboot"
	UU=$PKG/sbin/draco-update-uboot
	on_disk() { cmp -s -n "$(stat -c %s "$UBOOT_BIN")" <(tail -c +8193 "$D/dev/mmcblk0") "$UBOOT_BIN"; }
	guard_env() { printf 'bootcmd=if test "${draco_env}" != "1"; then env default -a; fi\nbootlimit=3\naltbootcmd=x\ndraco_env=1\n' > "$FAKE_ENV"; : > "$FAKE_LOG"; }
	guard_env; echo "upgrade_available=1" >> "$FAKE_ENV"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "kernel trial is pending" "$T/stderr" && ! on_disk' "wrote during a pending trial: rc=$rc $(cat "$T/stderr")"
	guard_env
	"$UU" "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "would write" "$T/stderr" && ! on_disk && [ "$(fw_calls)" -eq 0 ]' "without --yes: rc=$rc $(cat "$T/stderr")"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && on_disk && grep -q "verified" "$T/stderr"' "write failed: rc=$rc $(cat "$T/stderr")"
	check 'grep -qx "fw_setenv draco_env" "$FAKE_LOG" && ! grep -q "^draco_env=" "$FAKE_ENV" && grep -q "deleted draco_env" "$T/stderr"' "draco_env not deleted: $(cat "$FAKE_LOG")"
	check '[ ! -e "$PENDING" ]' "pending-update marker left after a completed update"
	check '[ "$(head -c 8192 "$D/dev/mmcblk0" | tr -d "\0" | wc -c)" -eq 0 ] && [ "$(stat -c %s "$D/dev/mmcblk0")" -eq 2097152 ]' "bytes outside the image area changed"
	sed -i '/^draco_env=/d' "$FAKE_ENV"; : > "$FAKE_LOG"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "already has exactly this U-Boot" "$T/stderr" && grep -q "nothing to do" "$T/stderr" && [ "$(fw_calls)" -eq 0 ]' "rerun not a no-op: $(cat "$T/stderr")"
	section "draco-update-uboot: a rerun after a completed update does not reset the env again"
	guard_env   # U-Boot has saved draco_env=1 again after the completed update; no marker
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "nothing to do" "$T/stderr" && [ "$(fw_calls)" -eq 0 ] && grep -q "^draco_env=1" "$FAKE_ENV"' "completed update reset again: rc=$rc $(cat "$T/stderr")"

	section "draco-update-uboot: an interrupted update (marker present) is finished"
	with_uboot; truncate -s 2M "$D/dev/mmcblk0"; guard_env
	FAKE_SETENV_FAIL=1 "$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?   # image written, env change fails
	check '[ $rc -ne 0 ] && on_disk && grep -q "^draco_env=1" "$FAKE_ENV" && [ "$(cat "$PENDING")" = "$(sha256sum "$UBOOT_BIN" | cut -d" " -f1)" ]' "interruption not recorded: rc=$rc marker=$(cat "$PENDING" 2>/dev/null)"
	"$UU" "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "would delete draco_env" "$T/stderr" && [ -e "$PENDING" ] && grep -q "^draco_env=1" "$FAKE_ENV"' "without --yes: $(cat "$T/stderr")"
	echo "upgrade_available=1" >> "$FAKE_ENV"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "kernel trial is pending" "$T/stderr" && grep -q "^draco_env=1" "$FAKE_ENV" && [ -e "$PENDING" ]' "interrupted update during a trial: rc=$rc $(cat "$T/stderr")"
	guard_env
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "finishing an interrupted update" "$T/stderr" && ! grep -q "^draco_env=" "$FAKE_ENV" && [ ! -e "$PENDING" ]' "interrupted update not finished: rc=$rc $(cat "$T/stderr")"
	check 'on_disk' "image changed"
	guard_env; echo 0000 > "$PENDING"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "marker for another image" "$T/stderr" && grep -q "nothing to do" "$T/stderr" && grep -q "^draco_env=1" "$FAKE_ENV" && [ ! -e "$PENDING" ]' "stale marker acted on: $(cat "$T/stderr")"
	with_uboot; truncate -s 2M "$D/dev/mmcblk0"
	printf 'bootcmd=sysboot old\ndraco_env=1\n' > "$FAKE_ENV"; : > "$FAKE_LOG"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && on_disk && grep -q "without the draco_env check" "$T/stderr" && [ "$(fw_calls)" -eq 0 ]' "legacy env: rc=$rc $(cat "$T/stderr")"
	with_uboot; truncate -s 2M "$D/dev/mmcblk0"; echo 100 > "$S/block/mmcblk0/mmcblk0p1/start"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "overlaps the image area" "$T/stderr" && ! on_disk' "partition overlap accepted"
	section "draco-update-uboot: refuses without a fw_env.config for the boot device (unless --force)"
	with_uboot; truncate -s 2M "$D/dev/mmcblk0"; echo 2048 > "$S/block/mmcblk0/mmcblk0p1/start"
	guard_env; mv "$T/fw_env.uboot" "$T/fw_env.saved"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "is missing: the U-Boot environment cannot be checked" "$T/stderr" && ! on_disk' "missing fw_env.config accepted: rc=$rc $(cat "$T/stderr")"
	echo "/dev/mmcblk1 0xC0000 0x10000" > "$T/fw_env.uboot"
	"$UU" --yes "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "points at ./dev/mmcblk1., not the boot device" "$T/stderr" && ! on_disk' "mismatched fw_env.config accepted: rc=$rc $(cat "$T/stderr")"
	"$UU" --reset-env --yes 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "cannot be checked" "$T/stderr"' "--reset-env with mismatched fw_env.config accepted"
	"$UU" --yes --force "$UBOOT_BIN" 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && on_disk && grep -q "WARNING: --force" "$T/stderr" && [ "$(fw_calls)" -eq 0 ]' "--force did not write (or touched the env): rc=$rc $(cat "$T/stderr")"
	mv "$T/fw_env.saved" "$T/fw_env.uboot"

	section "draco-update-uboot --reset-env"
	echo 2048 > "$S/block/mmcblk0/mmcblk0p1/start"
	envfill() { printf 'X%.0s' $(seq 65536) | dd of="$D/dev/mmcblk0" bs=512 seek=1536 conv=notrunc status=none; }
	envzero() { [ "$(tail -c +786433 "$D/dev/mmcblk0" | head -c 65536 | tr -d "\0" | wc -c)" -eq 0 ]; }
	with_uboot; truncate -s 2M "$D/dev/mmcblk0"; envfill
	cp "$D/dev/mmcblk0" "$T/disk.before"
	printf 'bootcmd=sysboot old\nupgrade_available=1\n' > "$FAKE_ENV"
	"$UU" --reset-env --yes 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "kernel trial is pending" "$T/stderr" && cmp -s "$D/dev/mmcblk0" "$T/disk.before"' "reset during a trial: rc=$rc $(cat "$T/stderr")"
	printf 'bootcmd=sysboot old\n' > "$FAKE_ENV"
	"$UU" --reset-env 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && grep -q "would zero" "$T/stderr" && cmp -s "$D/dev/mmcblk0" "$T/disk.before"' "reset without --yes: rc=$rc $(cat "$T/stderr")"
	"$UU" --reset-env --yes 2> "$T/stderr"; rc=$?
	check '[ $rc -eq 0 ] && envzero && grep -q "verified: the environment area is zero" "$T/stderr"' "env area not zeroed: rc=$rc $(cat "$T/stderr")"
	check 'cmp -s -n 786432 "$D/dev/mmcblk0" "$T/disk.before" && cmp -s -i 851968 "$D/dev/mmcblk0" "$T/disk.before"' "bytes outside the env area changed"
	envfill; echo 1600 > "$S/block/mmcblk0/mmcblk0p1/start"; cp "$D/dev/mmcblk0" "$T/disk.before"
	"$UU" --reset-env --yes 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "overlaps the environment area" "$T/stderr" && cmp -s "$D/dev/mmcblk0" "$T/disk.before"' "env/partition overlap accepted: $(cat "$T/stderr")"
	echo 2048 > "$S/block/mmcblk0/mmcblk0p1/start"
	head -c 2097152 /dev/zero > "$D/dev/mmcblk0"   # no U-Boot on the root disk
	"$UU" --reset-env --yes 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ] && grep -q "cannot determine the boot device" "$T/stderr"' "reset on a disk without U-Boot: $(cat "$T/stderr")"
	"$UU" --reset-env --check 2> "$T/stderr"; rc=$?
	check '[ $rc -ne 0 ]' "--reset-env --check accepted"
	unset DRACO_LIBEXEC DRACO_SYSFS DRACO_DEVROOT DRACO_FW_ENV_CONFIG DRACO_STATE_DIR
else
	echo "  (skipped: no $UBOOT_BIN; run u-boot/build.sh first)"
fi

# =========================================================================
section "effective APT config: a 9x leftover cannot switch off the nightly updates; warning otherwise"
AC=$T/aptconf; mkdir -p "$AC/parts"; : > "$AC/apt.conf"
printf 'Dir::Etc::Parts "%s/parts";\nDir::Etc::Main "%s/apt.conf";\n' "$AC" "$AC" > "$AC/main"
CHK=$PKG/libexec/check-apt-periodic
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > "$AC/parts/20auto-upgrades"
printf 'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";\n' > "$AC/parts/90-draco"   # the field leftover
cp "$PKG/etc/apt/apt.conf.d/98draco-auto-upgrades" "$AC/parts/"
APT_CONFIG=$AC/main "$CHK" 2> "$T/stderr"; rc=$?
check '[ $rc -eq 0 ] && [ ! -s "$T/stderr" ]' "98draco-auto-upgrades does not win over 90-draco: rc=$rc $(cat "$T/stderr")"
check '[ "$(APT_CONFIG=$AC/main apt-config shell U APT::Periodic::Unattended-Upgrade | sed "s/.*=//; s/[^0-9]//g")" = 1 ]' "effective Unattended-Upgrade is not 1"
mv "$AC/parts/98draco-auto-upgrades" "$AC/parts/20draco-auto-upgrades"   # the pre-0.2.7 name loses
APT_CONFIG=$AC/main "$CHK" 2> "$T/stderr"; rc=$?
check '[ $rc -eq 1 ] && grep -q "automatic updates are OFF" "$T/stderr" && grep -q "set in $AC/parts/90-draco" "$T/stderr" && grep -q "99draco-local" "$T/stderr"' "no warning naming 90-draco: rc=$rc $(cat "$T/stderr")"
printf 'APT::Periodic::Unattended-Upgrade "0";\n' > "$AC/parts/99draco-local"   # deliberate opt-out
APT_CONFIG=$AC/main "$CHK" 2> "$T/stderr"; rc=$?
check '[ $rc -eq 0 ] && [ ! -s "$T/stderr" ]' "opt-out still warned: rc=$rc $(cat "$T/stderr")"
rm -f "$AC/parts/"*; printf 'APT::Periodic::Update-Package-Lists "1";\n' > "$AC/parts/20auto-upgrades"   # Unattended-Upgrade unset = off
APT_CONFIG=$AC/main "$CHK" 2> "$T/stderr"; rc=$?
check '[ $rc -eq 1 ] && grep -q "Unattended-Upgrade=\"0\"" "$T/stderr"' "unset value not reported: $(cat "$T/stderr")"
check 'grep -qx "mv_conffile /etc/apt/apt.conf.d/20draco-auto-upgrades /etc/apt/apt.conf.d/98draco-auto-upgrades 0.2.7~" "$PKG/debian/draco-aw80-support.maintscript"' "maintscript entry missing"

# =========================================================================
section "nightly schedule: lists, then upgrade, both finished before the automatic reboot"
mins() { local t; t=$(sed -n "s/^OnCalendar=\*-\*-\* \([0-9:]*\)$/\1/p" "$1"); echo $(( 10#${t%%:*} * 60 + 10#${t##*:} )); }
delay() { sed -n 's/^RandomizedDelaySec=\([0-9]*\)m$/\1/p' "$1"; }
LISTS=$PKG/systemd/apt-daily.timer.d/50-draco.conf
UPG=$PKG/systemd/apt-daily-upgrade.timer.d/50-draco.conf
UUCONF=$PKG/etc/apt/apt.conf.d/51draco-unattended-upgrades
rb=$(sed -n 's/^Unattended-Upgrade::Automatic-Reboot-Time "\([0-9]*\):\([0-9]*\)";/\1 \2/p' "$UUCONF")
rbm=$(( 10#${rb% *} * 60 + 10#${rb#* } ))
for f in "$LISTS" "$UPG"; do
	check '[ "$(grep -c "^OnCalendar=$" "$f")" -eq 1 ] && grep -q "^Persistent=true$" "$f"' "$f: upstream OnCalendar not reset or Persistent missing"
done
check '[ $(( $(mins "$LISTS") + $(delay "$LISTS") )) -le "$(mins "$UPG")" ]' "list refresh can run after the upgrade"
check '[ $(( $(mins "$UPG") + $(delay "$UPG") )) -lt "$rbm" ]' "upgrade window ends after the reboot time ($rbm min)"
check 'grep -q "^Unattended-Upgrade::Automatic-Reboot \"true\";" "$UUCONF"' "automatic reboot not enabled"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
