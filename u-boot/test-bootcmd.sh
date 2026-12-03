#!/usr/bin/env bash
# Run the Draco bootcmd/altbootcmd in a host-run (sandbox) U-Boot built from the same patched tree,
# to check the script logic: the env schema guard and the fallback chain.
#
#   u-boot/test-bootcmd.sh [--ref v2026.10]
#
# Needs a prior u-boot/build.sh (patched source in build/cache/u-boot, build/u-boot/default-env.txt).
# The sandbox has no MMC and cannot save its env, so the "saveenv failed" branch is what runs
# after an env reset; the success branch ("saveenv; reset") is the same code path minus the
# failure. No device is touched.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
REF=v2026.10
[ "${1:-}" != --ref ] || REF=${2:?}
SRC=$TOP/build/cache/u-boot/src-$REF
OBJ=$TOP/build/cache/u-boot/obj-sandbox-$REF
ENVTXT=$TOP/build/u-boot/default-env.txt
[ -d "$SRC" ] && [ -f "$ENVTXT" ] || { echo "run u-boot/build.sh first" >&2; exit 1; }

BOOTCMD=$(sed -n 's/^bootcmd=//p' "$ENVTXT")
ALTCMD=$(sed -n 's/^altbootcmd=//p' "$ENVTXT")
case $BOOTCMD$ALTCMD in *"'"*) echo "scripts contain a single quote; cannot inject" >&2; exit 1 ;; esac

if [ ! -x "$OBJ/u-boot" ] || [ "$(cat "$OBJ/.bootcmd" 2>/dev/null)" != "$BOOTCMD" ]; then
	rm -rf "$OBJ"; mkdir -p "$OBJ"
	make -C "$SRC" O="$OBJ" sandbox_defconfig >/dev/null
	# Same parser as the board; our bootcmd as the compiled default (so "env default -a" restores it);
	# capsule signing needs host tools we do not want.
	{
		echo '# CONFIG_HUSH_MODERN_PARSER is not set'
		echo '# CONFIG_EFI_CAPSULE_AUTHENTICATE is not set'
		grep '^CONFIG_BOOTCOMMAND=' "$HERE/configs/draco_aw80_defconfig"
	} >> "$OBJ/.config"
	make -C "$SRC" O="$OBJ" olddefconfig >/dev/null 2>&1
	make -C "$SRC" O="$OBJ" NO_SDL=1 -j"$(nproc)" > "$OBJ/build.log" 2>&1 ||
		{ echo "sandbox build failed: $OBJ/build.log" >&2; exit 1; }
	printf '%s' "$BOOTCMD" > "$OBJ/.bootcmd"
fi
grep -q '^CONFIG_HUSH_OLD_PARSER=y' "$OBJ/.config"

PASS=0; FAIL=0
run() { # run CMDS -> output of the sandbox
	# The sandbox's "reset" relaunches itself with the same -c, so stop reading at the first reset
	# (on the board the next boot loads the saved environment instead).
	{ timeout 60 "$OBJ/u-boot" -c "setenv altbootcmd '$ALTCMD'; $1" 2>&1 || true; } | sed '/^resetting \.\.\./q'
}
expect() { # expect NAME OUTPUT PATTERN... (each pattern must match, in order of appearance)
	local name=$1 out=$2 pos=0 p line; shift 2
	for p in "$@"; do
		line=$(printf '%s\n' "$out" | grep -n -E -- "$p" | awk -F: -v min="$pos" '$1 > min {print $1; exit}')
		if [ -z "$line" ]; then
			FAIL=$((FAIL + 1)); echo "FAIL [$name]: no '$p' after line $pos"; return
		fi
		pos=$line
	done
	PASS=$((PASS + 1)); echo "ok   [$name]"
}
reject() { # reject NAME OUTPUT PATTERN
	if printf '%s\n' "$2" | grep -q -E -- "$3"; then FAIL=$((FAIL + 1)); echo "FAIL [$1]: unexpected '$3'"
	else PASS=$((PASS + 1)); echo "ok   [$1]"; fi
}

# 1. FEL / unknown boot source: never touches the env.
out=$(run "setenv mmc_bootdev; setenv draco_env; run bootcmd")
reject "FEL boot: no env reset" "$out" 'environment schema|Saving Environment'
expect "FEL boot: extlinux tried on SD then eMMC" "$out" 'mmc 0:1' 'mmc 1:1' 'no bootable extlinux.conf'

# 2. Blank env (built-in defaults, no draco_env), booted from SD.
out=$(run "setenv mmc_bootdev 0; setenv draco_env; run bootcmd")
expect "blank env: reset, save, boot with defaults, then restart" "$out" \
	'environment schema \[\] is not 1' 'Saving Environment' 'saveenv failed, booting with the defaults' \
	'extlinux.conf' 'boot failed, restarting in 10 s' 'resetting'
n=$(printf '%s\n' "$out" | grep -c 'environment schema' || true)
[ "$n" -eq 1 ] && { PASS=$((PASS + 1)); echo "ok   [blank env: guard runs once per boot]"; } ||
	{ FAIL=$((FAIL + 1)); echo "FAIL [blank env: guard ran $n times]"; }

# 3. Env saved by an older schema.
out=$(run "setenv mmc_bootdev 0; setenv draco_env 0; run bootcmd")
expect "old schema: reset to defaults" "$out" 'environment schema \[0\] is not 1' 'Saving Environment' 'resetting'

# 4. Current schema: nothing written.
out=$(run "setenv mmc_bootdev 0; setenv draco_env 1; run bootcmd")
reject "current schema: no reset, no save" "$out" 'environment schema|Saving Environment'
expect "current schema: normal boot" "$out" 'extlinux.conf' 'no bootable extlinux.conf on SD or eMMC'

# 4b. Update path: the SAVED bootcmd is an older one (same guard, different boot part). Without
#     action it keeps running; with draco_env deleted (what draco-update-uboot does after writing)
#     its guard resets the env to the compiled defaults and the NEW bootcmd runs.
OLD="${BOOTCMD%%fi; fi;*}fi; fi; echo OLD-BOOTCMD-BOOT-PART"
out=$(run "setenv bootcmd '$OLD'; setenv mmc_bootdev 0; setenv draco_env 1; run bootcmd")
expect "old saved bootcmd, draco_env kept: old bootcmd stays" "$out" 'OLD-BOOTCMD-BOOT-PART'
reject "old saved bootcmd, draco_env kept: no reset" "$out" 'environment schema'
out=$(run "setenv bootcmd '$OLD'; setenv mmc_bootdev 0; setenv draco_env; run bootcmd")
expect "old saved bootcmd, draco_env deleted: reset to the new defaults" "$out" \
	'environment schema \[\] is not 1' 'Saving Environment' 'booting with the defaults' \
	'no bootable extlinux.conf on SD or eMMC' 'resetting'
reject "old saved bootcmd, draco_env deleted: old boot part not run" "$out" 'OLD-BOOTCMD-BOOT-PART'

# 5. altbootcmd: fallback menu on SD, eMMC, then the normal menu.
out=$(run "setenv mmc_bootdev 0; setenv draco_env 1; run altbootcmd")
expect "altbootcmd chain" "$out" 'boot limit exceeded' 'extlinux-fallback.conf' 'mmc 0:1' \
	'extlinux-fallback.conf' 'mmc 1:1' 'trying the normal menu' 'extlinux/extlinux.conf'
reject "altbootcmd: no env write" "$out" 'Saving Environment'

echo "sandbox bootcmd tests: passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
