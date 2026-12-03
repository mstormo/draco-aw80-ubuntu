#!/bin/bash
# Regression tests for the scenarios of the adversarial review (S1..S14) and for kernel release
# naming. Same fake system as crash-tests.sh (lib.sh); new-style release names, one legacy case.
#
# Usage: tests/adversarial-tests.sh
# shellcheck disable=SC2034  # variables are used by lib.sh and inside eval strings
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=$(cd "$HERE/.." && pwd)
PASS=0; FAIL=0; CUR=
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL [$CUR]: $*"; }
check() { if eval "$1"; then ok; else bad "$2"; fi; }
section() { CUR=$1; echo "- $1"; : > "$T/log"; : > "$T/systemctl.log"; }
# shellcheck source=lib.sh
. "$HERE/lib.sh"

desc() { echo "main=$(mdef "$EXT") fallback=$(mdef "$FB") ua=$(ev upgrade_available) bc=$(ev bootcount) good=$(st good-kernel) prev=$(st previous-good-kernel) trial=$(st trial-kernel) bad=$(cat "$ST/bad-kernels" 2>/dev/null | tr '\n' ' ')"; }
ubrc() { "$UPDATE_BOOT" --root "$R" "$@" >/dev/null 2>>"$T/log"; }   # with the tool's exit code
confirm_wait() { DRACO_RUNNING_KERNEL=$1 "$CONFIRM" --root "$R" >/dev/null 2>>"$T/log"; }   # with the health check
reboots() { grep -c 'systemctl reboot' "$T/systemctl.log" 2>/dev/null || true; }
snapshot() { DRACO_RUNNING_KERNEL=$1 "$CONFIRM" --root "$R" --snapshot 2>/dev/null; }
boot_now() { local k; k=$(boot); snapshot "$k"; echo "$k"; }   # U-Boot boots, the early unit records it
strict() { printf 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"\nDRACO_CONFIRM_TIMEOUT=0\nDRACO_CONFIRM_POLL=0\nDRACO_CONFIRM_MIN_UPTIME=0\n' > "$R/etc/default/draco-aw80"; }
uboot_reset() { printf 'bootcmd=if test "${draco_env}" != 1; then env default -a; fi\nbootlimit=3\naltbootcmd=y\ndraco_env=1\n' > "$FAKE_ENV"; }
RB=$R/run/reboot-required

section "S1: U-Boot update pending (draco_env deleted): a new kernel is not armed until U-Boot has reset its env"
setup_good; fw_setenv draco_env; add_k $N; postinst $N; rc=$?
check '[ $rc -eq 0 ] && [ "$(mdef "$EXT")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ -z "$(st trial-kernel)" ] && [ ! -e "$RB" ]' "armed during a pending U-Boot update: $(desc)"
check 'grep -q "U-Boot update is pending" "$T/log" && grep -q "^label newest" "$EXT"' "no explanation / not listed: $(tail -3 "$T/log")"
uboot_reset                     # first boot of the new U-Boot: env default -a, saveenv, reset
r=$(boot_now); confirm "$r" --no-wait
check '[ "$r" = $G ] && [ "$(mdef "$EXT")" = $N ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st trial-kernel)" = $N ] && [ -e "$RB" ]' "not armed after the U-Boot reset: booted $r; $(desc)"
section "S1b: the uboot-update-pending marker alone also blocks arming"
setup_good; mkdir -p "$ST"; echo abc > "$ST/uboot-update-pending"; add_k $N; postinst $N
check '[ "$(mdef "$EXT")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ ! -e "$RB" ]' "$(desc)"

section "S2: unhealthy trial while the U-Boot env is unreadable: menu fallback, then reboot"
setup_trial; strict; printf 'kernel %s\nroute yes\n' $G > "$ST/baseline"
r=$(boot); FAKE_ENV_INVALID=1 snapshot "$r"
FAKE_ENV_INVALID=1 FAKE_FAILED=brcmfmac-wifi.service confirm_wait "$r"; rc=$?
check '[ "$r" = $TK ] && [ $rc -ne 0 ] && [ "$(reboots)" -eq 1 ] && grep -q "menu fallback" "$T/log"' "no menu fallback: booted $r rc=$rc $(tail -3 "$T/log")"
check 'grep -qx $TK "$ST/bad-kernels" && [ "$(mdef "$EXT")" = $G ] && [ "$(st good-kernel)" = $G ]' "$(desc)"

section "S3: rebuilt known-good release (same release, new files, no preinst): untested again, on trial"
setup_good; add_k $G rebuilt; postinst $G
check '[ "$(st good-kernel)" = $P ] && [ "$(mdef "$FB")" = $P ] && [ "$(mdef "$EXT")" = $G ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st trial-kernel)" = $G ] && ! confirmed $G && [ -e "$RB" ]' "$(desc)"
check 'grep -q "files of $G changed" "$T/log"' "no warning"
section "S3c: rebuilt release and no other confirmed kernel: still armed, loud warning"
setup_good; del_k $P; rm -f "$ST/previous-good-kernel"; conf_write $G; ub; : > "$T/log"
add_k $G rebuilt; postinst $G
check '[ "$(ev upgrade_available)" = 1 ] && grep -q "NO CONFIRMED KERNEL IS INSTALLED" "$T/log" && ! confirmed $G' "$(desc): $(tail -3 "$T/log")"
section "S3b: a rebuilt release of a kernel that was confirmed and removed is untested"
setup_good; add_k $TK; conf_write $P $G $TK; del_k $TK; ub
check '! grep -q "^$TK " "$ST/confirmed-kernels"' "confirmation of a removed kernel kept"
add_k $TK rebuilt; postinst $TK; strict
r=$(boot_now); FAKE_FAILED=new.service confirm_wait "$r"
check '[ "$r" = $TK ] && grep -q "trial boot of $TK" "$T/log" && [ "$(reboots)" -eq 1 ]' "not judged as a trial: $(tail -3 "$T/log")"

section "S4: fresh install: the first run seeds the running kernel; a run during a trial keeps the fallback"
setup_good; rm -rf "$ST"; del_k $P; DRACO_RUNNING_KERNEL=$G ub
check '[ "$(st good-kernel)" = $G ] && confirmed $G' "not seeded: $(desc)"
add_k $N; DRACO_RUNNING_KERNEL=$G postinst $N
r=$(boot_now); DRACO_RUNNING_KERNEL=$r ub
check '[ "$r" = $N ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st good-kernel)" = $G ]' "trial kernel became known-good: $(desc)"
seq_=""; for i in 1 2 3 4; do seq_="$seq_ $(boot)"; done
check '[ "$seq_" = " $N $N $G $G" ]' "boot sequence:$seq_"
section "S4b: image build (running kernel not installed): the newest kernel is the seed"
setup_good; rm -rf "$ST"; DRACO_RUNNING_KERNEL=6.8.0-1-generic ub
check '[ "$(st good-kernel)" = $G ] && confirmed $G' "$(desc)"

section "migration: a confirmed-kernels file without hashes is re-seeded with the running kernel"
setup_good; printf '%s\n' $P $G > "$ST/confirmed-kernels"; DRACO_RUNNING_KERNEL=$G ub
check 'confirmed $G && [ "$(st good-kernel)" = $G ] && [ "$(mdef "$EXT")" = $G ] && [ "$(ev upgrade_available)" = 0 ]' "$(desc)"

section "S5: bad-kernels contains the known-good kernel: it stays the default"
setup_good; echo $G > "$ST/bad-kernels"; DRACO_RUNNING_KERNEL=$G ub
check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 0 ]' "$(desc)"

section "S6/m7: removing the running kernel is refused"
setup_good; cp "$EXT" "$T/ext.before"
DRACO_RUNNING_KERNEL=$G DEB_MAINT_PARAMS=remove "$UPDATE_BOOT" --root "$R" --removing $G 2>"$T/stderr"; rc=$?
check '[ $rc -ne 0 ] && grep -q "it is the running kernel" "$T/stderr" && cmp -s "$EXT" "$T/ext.before"' "rc=$rc $(cat "$T/stderr")"
DRACO_ALLOW_REMOVE_RUNNING=1 DRACO_RUNNING_KERNEL=$G "$UPDATE_BOOT" --root "$R" --removing $G 2>/dev/null; rc=$?
check '[ $rc -eq 0 ] && [ "$(mdef "$FB")" = $P ]' "override: rc=$rc $(desc)"

section "S9/m8: the known-good kernel's device tree is missing: known-good moves to the previous one"
setup_good; rm -f "$R/usr/lib/linux-image-$G/$DTB" "$R/boot/dtbs/$G/$DTB"; DRACO_RUNNING_KERNEL=$G ub
check '[ "$(mdef "$FB")" = $P ] && [ "$(mdef "$EXT")" = $P ] && ! grep -q "vmlinuz-$G" "$EXT"' "$(desc)"
section "m9: a device tree that cannot be installed fails the hook and the kernel is not offered"
setup_good; add_k $N; mkdir -p "$R/boot/dtbs/$N"; chmod 555 "$R/boot/dtbs/$N"
ubrc --installed $N; rc=$?
chmod 755 "$R/boot/dtbs/$N"
check '[ $rc -ne 0 ] && grep -q "could not install the device tree of $N" "$T/log" && ! grep -q "$N" "$EXT" && [ "$(ev upgrade_available)" = 0 ]' "rc=$rc $(desc)"

section "S10: fallback boot of G, N installed before boot-confirm: TK is recorded as failed, not N"
setup_trial; fw_setenv bootcount 3; r=$(boot_now)
add_k $N; postinst $N; confirm "$r" --no-wait
check '[ "$r" = $G ] && grep -qx $TK "$ST/bad-kernels" && ! grep -qx $N "$ST/bad-kernels" && [ "$(mdef "$EXT")" = $N ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st trial-kernel)" = $N ]' "booted $r; $(desc)"

section "S11: installing an older kernel does not put it on trial"
setup_good; O=7.0.13-40-draco1; add_k $O; postinst $O
check '[ "$(mdef "$EXT")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ -z "$(st trial-kernel)" ]' "$(desc)"

section "S12: removing the last confirmed kernel is refused"
setup_trial; del_k $P; rm -f "$ST/previous-good-kernel"; conf_write $G; echo $TK > "$ST/bad-kernels"; ub
DRACO_RUNNING_KERNEL=$TK DEB_MAINT_PARAMS=remove "$UPDATE_BOOT" --root "$R" --removing $G 2>"$T/stderr"; rc=$?
check '[ $rc -ne 0 ] && grep -q "no confirmed kernel would remain" "$T/stderr" && [ "$(mdef "$FB")" = $G ]' "rc=$rc $(cat "$T/stderr")"

section "S13: concurrent hook, manual run and boot-confirm keep INV-A (15 rounds)"
broken=0
for i in $(seq 15); do
	setup_good; add_k $N
	postinst $N & ub & confirm $G --no-wait & wait
	md=$(mdef "$EXT"); [ "$md" = "$(st good-kernel)" ] || [ "$(ev upgrade_available)" = 1 ] || broken=$((broken + 1))
done
check '[ $broken -eq 0 ]' "INV-A broken in $broken rounds"

section "S14/m6: draco.once boots are never recorded (documented: do not use them during a trial)"
setup_trial; echo "console=ttyS0 draco.once" > "$T/cmdline"; confirm $G --no-wait
check '[ "$(st good-kernel)" = $G ] && [ "$(st trial-kernel)" = $TK ] && [ "$(ev upgrade_available)" = 1 ]' "$(desc)"
echo console=ttyS0 > "$T/cmdline"

section "naming: legacy, old-style and draco<N> releases sort by version, ABI, N; others are ignored"
setup_good
for k in 7.0.14-draco 7.0.14-44-draco 7.0.14-46-draco10 7.0.14-46-dracofoo 7.0.14-46-draco1x; do add_k $k; done
ub
order=$(sed -n 's/.*kernels: \([^;]*\);.*/\1/p' "$T/log" | tail -n 1)
check '[ "$order" = "7.0.14-draco 7.0.14-44-draco $P $G 7.0.14-46-draco10" ]' "order: $order"
check '! grep -q "dracofoo\|draco1x" "$EXT" "$FB"' "invalid release offered"
check '[ "$(mdef "$EXT")" = 7.0.14-46-draco10 ] && [ "$(st trial-kernel)" = 7.0.14-46-draco10 ]' "newest draco<N> not on trial: $(desc)"

# ---- final adversarial pass ----
rebuild() { # rebuild REL: full dpkg order of a same-release reinstall with new files
	DEB_MAINT_PARAMS="upgrade 1" ub --replacing "$1"; echo "k REBUILT $1" > "$R/boot/vmlinuz-$1"
	DEB_MAINT_PARAMS="upgrade 1" ub; postinst "$1"
}
section "A1: the running known-good release is rebuilt during the confirm window: the new files are not confirmed"
setup_good; snapshot $G; rebuild $G
confirm $G --no-wait
check 'grep -q "files of $G changed since boot" "$T/log" && ! confirmed $G && [ "$(st good-kernel)" = $P ] && [ "$(st trial-kernel)" = $G ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(mdef "$FB")" = $P ]' "$(desc)"
section "A1b: the trial kernel is rebuilt during its own confirm window: not confirmed, still on trial"
setup_trial; r=$(boot_now); rebuild $TK
confirm "$r" --no-wait
check '[ "$r" = $TK ] && ! confirmed $TK && [ "$(st good-kernel)" = $G ] && [ "$(st trial-kernel)" = $TK ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(mdef "$EXT")" = $TK ]' "$(desc)"

section "A2: an unparseable confirmed-kernels is missing state: loud warning, then the first-run seed"
setup_trial; printf '%s\n' $P $G > "$ST/confirmed-kernels"; DRACO_RUNNING_KERNEL=$G ub
check 'grep -q "WARNING: .*confirmed-kernels is unparseable" "$T/log" && [ -e "$ST/confirmed-kernels.unparseable" ] && confirmed $G && [ "$(st good-kernel)" = $G ]' "$(desc)"

section "A3: an identical reinstall (preinst armed, postinst restored) takes back its reboot request"
setup_good; rm -f "$RB" "$RB.pkgs"; rebuild_same() { DEB_MAINT_PARAMS="upgrade 1" ub --replacing $G; DEB_MAINT_PARAMS="upgrade 1" ub; postinst $G; }
rebuild_same
check '[ ! -e "$RB" ] && [ ! -e "$RB.pkgs" ] && confirmed $G && [ "$(st good-kernel)" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ -z "$(st trial-kernel)" ]' "$(desc) rb=$(cat "$RB.pkgs" 2>/dev/null)"
setup_good; echo "*** System restart required ***" > "$RB"; echo libc6 > "$RB.pkgs"
rebuild_same
check '[ -e "$RB" ] && [ "$(cat "$RB.pkgs")" = libc6 ]' "another package's reboot request touched: $(cat "$RB.pkgs" 2>/dev/null)"

section "A5: menu fallback where draco-update-boot fails: no reboot (no loop under a double fault)"
setup_trial; strict; printf 'kernel %s\nroute yes\n' $G > "$ST/baseline"
r=$(boot); FAKE_ENV_INVALID=1 snapshot "$r"; chmod 555 "$R/boot/extlinux"
FAKE_ENV_INVALID=1 FAKE_FAILED=bad.service confirm_wait "$r"; rc=$?
chmod 755 "$R/boot/extlinux"
check '[ $rc -ne 0 ] && [ "$(reboots)" -eq 0 ] && grep -q "NOT rebooting" "$T/log"' "rc=$rc reboots=$(reboots) $(tail -2 "$T/log")"

section "C1: U-Boot update pending + rebuilt known-good release: nothing is armed, at any crash point"
c1_total=0
for n in $(seq 1 12); do
	setup_good; fw_setenv draco_env; echo "k REBUILT" > "$R/boot/vmlinuz-$G"
	rm -f "$DRACO_TEST_CRASH_COUNTER" "$DRACO_TEST_CRASH_COUNTER.crashed"
	DRACO_TEST_CRASH_AFTER=$n postinst $G; c=$?
	rm -f "$DRACO_TEST_CRASH_COUNTER" "$DRACO_TEST_CRASH_COUNTER.crashed"
	check '[ "$(ev upgrade_available)" = 0 ]' "n=$n: armed while U-Boot is pending: $(desc)"
	# No invariant check here: without the preinst hook dpkg replaced the known-good files before
	# any of this ran, and arming is not possible while U-Boot is pending (README, known limitations).
	[ $c -ne 0 ] || break
	c1_total=$n
done
check '[ "$(mdef "$EXT")" = $P ] && [ "$(mdef "$FB")" = $P ] && ! confirmed $G && [ ! -e "$RB" ]' "final: $(desc)"
echo "  C1: $c1_total crash points"

echo
echo "adversarial regression tests: passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
