#!/bin/bash
# Crash-injection tests for the boot state machine (draco-update-boot, boot-confirm).
#
# For every transition, the number of state-changing writes (fw_setenv, menu writes, state-file
# writes) is counted first. Then, for N = 1..total, the transition is started on a fresh copy of its
# initial state and "loses power" right after the Nth write (DRACO_TEST_CRASH_AFTER: the tool
# SIGKILLs itself). After each crash:
#   INV-A  main menu default != known-good kernel  =>  upgrade_available=1
#   INV-B  fallback menu default is a confirmed kernel (and not a failed one)
# are asserted. Then the system "recovers" (hooks are rerun as dpkg would; a crash during
# boot-confirm means a reboot, simulated like U-Boot does it) and the final state is checked.
#
# Usage: tests/crash-tests.sh
# shellcheck disable=SC2034  # variables are used by lib.sh and inside eval strings
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PKG=$(cd "$HERE/.." && pwd)

# shellcheck source=lib.sh
. "$HERE/lib.sh"

# ---- transitions: name | setup | action | recovery | final-state check ----
t_install_new()        { postinst $N; }
t_install_with_trial() { postinst $N; }
t_install_two()        { postinst $M; }   # N and M installed before one run
t_confirm_trial()      { confirm $TK; }
t_fallback()           { confirm $G; }
t_remove_trial()       { remove_k $TK; }
t_remove_good()        { remove_k $G; }
t_remove_good_trial()  { remove_k $G; }
t_remove_prev()        { remove_k $P; }
t_all_but_one()        { remove_k $TK && remove_k $P; }
preinst() { DEB_MAINT_PARAMS="upgrade 1" ub --replacing "$1"; }
t_rebuilt_good()       { preinst $G || return 1; echo "k rebuilt" > "$R/boot/vmlinuz-$G"; postinst $G; }
t_identical_reinstall(){ preinst $G || return 1; postinst $G; }
t_install_uboot_pending() { postinst $N; }
# The running known-good release is rebuilt (full dpkg order) between its boot and boot-confirm.
t_confirm_swap() {
	preinst $G || return 1; echo "k SWAPPED" > "$R/boot/vmlinuz-$G"
	DEB_MAINT_PARAMS="upgrade 1" ub || return 1; postinst $G || return 1; confirm $G
}

s_install_new()        { setup_good; add_k $N; }
s_install_with_trial() { setup_trial; add_k $N; }
s_install_two()        { setup_good; add_k $N; add_k $M; }
s_confirm_trial()      { setup_trial; }
s_fallback()           { setup_fallen_back; }
s_remove_trial()       { setup_trial; }
s_remove_good()        { setup_good; }
s_remove_good_trial()  { setup_trial; }
s_remove_prev()        { setup_good; }
s_all_but_one()        { setup_trial; }
s_rebuilt_good()       { setup_good; }
s_identical_reinstall(){ setup_good; }
s_install_uboot_pending() { setup_good; fw_setenv draco_env; add_k $N; }
s_confirm_swap() { setup_good; DRACO_RUNNING_KERNEL=$G "$CONFIRM" --root "$R" --snapshot 2>/dev/null; }

# Recovery: hooks are idempotent and dpkg reruns them; a crash in boot-confirm is a reboot.
r_hooks() { "t_$1"; }
r_boot()  { local k; k=$(boot); DRACO_RUNNING_KERNEL=$k "$CONFIRM" --root "$R" --snapshot 2>/dev/null; confirm "$k"; }

f_install_new()        { check '[ "$(mdef "$EXT")" = $N ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(ev bootcount)" = 0 ] && [ "$(st trial-kernel)" = $N ]' "final: $(final_desc)"; }
f_install_with_trial() { f_install_new; }
f_install_two()        { check '[ "$(mdef "$EXT")" = $M ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st trial-kernel)" = $M ]' "final: $(final_desc)"; }
f_confirm_trial()      { check '[ "$(mdef "$EXT")" = $TK ] && [ "$(mdef "$FB")" = $TK ] && [ "$(ev upgrade_available)" = 0 ] && [ "$(st good-kernel)" = $TK ] && [ "$(st previous-good-kernel)" = $G ] && [ -z "$(st trial-kernel)" ]' "final: $(final_desc)"; }
f_fallback()           { check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && grep -qx $TK "$ST/bad-kernels" && [ "$(st good-kernel)" = $G ] && [ -z "$(st trial-kernel)" ]' "final: $(final_desc)"; }
f_remove_trial()       { check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ -z "$(st trial-kernel)" ] && ! grep -q $TK "$EXT" "$FB"' "final: $(final_desc)"; }
f_remove_good()        { check '[ "$(mdef "$EXT")" = $P ] && [ "$(mdef "$FB")" = $P ] && [ "$(ev upgrade_available)" = 0 ] && ! grep -q $G "$EXT" "$FB"' "final: $(final_desc)"; }
f_remove_good_trial()  { check '[ "$(mdef "$EXT")" = $TK ] && [ "$(mdef "$FB")" = $P ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st trial-kernel)" = $TK ] && ! grep -q $G "$EXT" "$FB"' "final: $(final_desc)"; }
f_remove_prev()        { check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && ! grep -q $P "$EXT" "$FB" "$R/etc/apt/apt.conf.d/02draco-keep-kernels"' "final: $(final_desc)"; }
f_all_but_one()        { check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ "$(grep -c "^label" "$EXT")" -eq 1 ]' "final: $(final_desc)"; }
f_rebuilt_good()       { check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $P ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(st good-kernel)" = $P ] && [ "$(st trial-kernel)" = $G ] && ! confirmed $G && [ -z "$(st replacing)" ] && [ -e "$R/run/reboot-required" ]' "final: $(final_desc)"; }
f_identical_reinstall(){ check '[ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ "$(st good-kernel)" = $G ] && confirmed $G && [ -z "$(st trial-kernel)" ] && [ -z "$(st replacing)" ]' "final: $(final_desc)"; }
f_install_uboot_pending() { check '[ "$(mdef "$EXT")" = $G ] && [ "$(ev upgrade_available)" = 0 ] && [ -z "$(st trial-kernel)" ] && grep -q "^label newest" "$EXT" && [ ! -e "$R/run/reboot-required" ]' "final: $(final_desc)"; }
f_confirm_swap() { check '! confirmed $G && [ "$(st good-kernel)" = $P ] && [ "$(st trial-kernel)" = $G ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(mdef "$EXT")" = $G ] && [ "$(mdef "$FB")" = $P ]' "final: $(final_desc)"; }
final_desc() { echo "main=$(mdef "$EXT") fallback=$(mdef "$FB") ua=$(ev upgrade_available) bc=$(ev bootcount) good=$(st good-kernel) prev=$(st previous-good-kernel) trial=$(st trial-kernel) bad=$(cat "$ST/bad-kernels" 2>/dev/null | tr '\n' ' ')"; }

run_transition() { # run_transition NAME RECOVERY
	local name=$1 recovery=$2 total n
	# 1. Without a crash: count the writes, check the invariants and the final state.
	CUR="$name: no crash"
	"s_$name"; invariants
	rm -f "$DRACO_TEST_CRASH_COUNTER" "$DRACO_TEST_CRASH_COUNTER.crashed"
	DRACO_TEST_CRASH_AFTER=1000000 "t_$name" || bad "transition failed: $(tail -3 "$T/log")"
	total=$(cat "$DRACO_TEST_CRASH_COUNTER" 2>/dev/null || echo 0)
	invariants; "f_$name"
	"t_$name" || bad "rerun failed"   # hooks are idempotent
	"f_$name"
	[ "$total" -gt 0 ] || bad "no writes counted"
	# 2. A power cut after every single write.
	for ((n = 1; n <= total; n++)); do
		CUR="$name: crash after write $n/$total"
		COMBOS=$((COMBOS + 1))
		"s_$name"
		rm -f "$DRACO_TEST_CRASH_COUNTER" "$DRACO_TEST_CRASH_COUNTER.crashed"
		if DRACO_TEST_CRASH_AFTER=$n "t_$name"; then
			bad "did not crash"
			continue
		fi
		check 'crashed' "crash flag missing"
		invariants
		rm -f "$DRACO_TEST_CRASH_COUNTER" "$DRACO_TEST_CRASH_COUNTER.crashed"
		"r_$recovery" "$name" || bad "recovery failed: $(tail -3 "$T/log")"
		invariants
		"f_$name"
	done
	echo "- $name: $total writes, $total crash points"
}

run_transition install_new hooks
run_transition install_with_trial hooks
run_transition install_two hooks
run_transition confirm_trial boot
run_transition fallback boot
run_transition remove_trial hooks
run_transition remove_good hooks
run_transition remove_good_trial hooks
run_transition remove_prev hooks
run_transition all_but_one hooks
run_transition rebuilt_good hooks
run_transition identical_reinstall hooks
run_transition install_uboot_pending hooks
run_transition confirm_swap hooks

CUR="refuse removing the last confirmed kernel"
setup_trial; rm -f "$ST/previous-good-kernel"; conf_write $G; del_k $P; ub
cp "$EXT" "$T/ext.before"; cp "$FAKE_ENV" "$T/env.before"
if DEB_MAINT_PARAMS=remove "$UPDATE_BOOT" --root "$R" --removing $G 2> "$T/stderr"; then bad "removal of the last confirmed kernel not refused"; else ok; fi
check 'grep -q "refusing to remove kernel $G: no confirmed kernel would remain" "$T/stderr" && cmp -s "$EXT" "$T/ext.before" && cmp -s "$FAKE_ENV" "$T/env.before"' "refusal changed state or wrong message: $(cat "$T/stderr")"
CUR="forced removal of the last confirmed kernel keeps the counter armed"
DRACO_ALLOW_REMOVE_LAST_GOOD=1 DEB_MAINT_PARAMS=remove "$UPDATE_BOOT" --root "$R" --removing $G 2>/dev/null
del_k $G; "$UPDATE_BOOT" --root "$R" 2> "$T/stderr"
check '[ "$(ev upgrade_available)" = 1 ] && [ "$(mdef "$EXT")" = $TK ] && grep -q "NO CONFIRMED KERNEL IS INSTALLED" "$T/stderr"' "$(final_desc): $(cat "$T/stderr")"

CUR="N2 staged (armed, trial-kernel=N2) but the menu still on trial N1: a boot of N1 is a trial of N1"
setup_trial; add_k $N
rm -f "$DRACO_TEST_CRASH_COUNTER" "$DRACO_TEST_CRASH_COUNTER.crashed"
DRACO_TEST_CRASH_AFTER=3 postinst $N   # fallback menu, arm, trial-kernel=N2; then the power cut
check 'crashed && [ "$(st trial-kernel)" = $N ] && [ "$(mdef "$EXT")" = $TK ] && [ "$(ev upgrade_available)" = 1 ]' "setup: $(final_desc)"
rm -f "$DRACO_TEST_CRASH_COUNTER.crashed"
running=$(boot)
check '[ "$running" = $TK ]' "U-Boot would boot $running"
: > "$T/systemctl.log"
printf 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"\nDRACO_CONFIRM_TIMEOUT=0\nDRACO_CONFIRM_POLL=0\n' > "$R/etc/default/draco-aw80"
FAKE_ROUTE=0 DRACO_RUNNING_KERNEL=$TK "$CONFIRM" --root "$R" 2> "$T/stderr"
check 'grep -q "trial boot of $TK" "$T/stderr" && grep -q "TRIAL KERNEL $TK NOT HEALTHY" "$T/stderr" && grep -q "systemctl reboot" "$T/systemctl.log"' "N1 not judged as a trial: $(cat "$T/stderr")"
echo 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"' > "$R/etc/default/draco-aw80"
DRACO_RUNNING_KERNEL=$TK "$CONFIRM" --root "$R" --no-wait 2> "$T/stderr"   # healthy this time
check '[ "$(st good-kernel)" = $TK ] && [ "$(mdef "$EXT")" = $N ] && [ "$(ev upgrade_available)" = 1 ] && [ "$(ev bootcount)" = 0 ] && [ "$(st trial-kernel)" = $N ]' "after confirming N1: $(final_desc)"

echo
echo "crash-injection: $COMBOS (transition, crash point) combinations"
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
