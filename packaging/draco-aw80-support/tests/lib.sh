# Shared fake system for crash-tests.sh and adversarial-tests.sh (sourced): stubbed U-Boot env tools,
# systemctl and ip, a fake SD card with U-Boot, a fake root R, kernels P/G/TK/N/M, the hook and boot
# steps, the initial states and the invariant checker.
# shellcheck shell=bash disable=SC2034
HERE=${HERE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
PKG=${PKG:-$(cd "$HERE/.." && pwd)}
UPDATE_BOOT=$PKG/sbin/draco-update-boot
CONFIRM=$PKG/libexec/boot-confirm
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export TMPDIR=$T/tmp; mkdir -p "$TMPDIR"   # killed runs cannot clean up their temp dirs
PASS=0; FAIL=0; COMBOS=0
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL [$CUR]: $*"; }
check() { if eval "$1"; then ok; else bad "$2"; fi; }

# ---- stubs: U-Boot env tools, systemctl/ip for a healthy system ----
mkdir -p "$T/bin"
cat > "$T/bin/fw_printenv" <<'EOF'
#!/bin/bash
name=${0##*/}; args=()
while [ $# -gt 0 ]; do case $1 in -c|-f) shift 2 ;; *) args+=("$1"); shift ;; esac; done
if [ "${FAKE_ENV_INVALID:-0}" = 1 ]; then echo "Cannot read environment, using default" >&2; exit 1; fi
touch "$FAKE_ENV"
if [ "$name" = fw_setenv ]; then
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
chmod +x "$T/bin/fw_printenv"; ln -s fw_printenv "$T/bin/fw_setenv"
cat > "$T/bin/systemctl" <<EOF
#!/bin/sh
echo "systemctl \$*" >> "$T/systemctl.log"
case "\$1" in
--failed) for u in \${FAKE_FAILED:-}; do echo "\$u loaded failed failed X"; done ;;
is-system-running) echo "\${FAKE_SYSTEM_STATE:-running}" ;;
esac
exit 0
EOF
printf '#!/bin/sh\n[ "${FAKE_ROUTE:-1}" = 1 ] && [ "$1" = route ] && echo "default dev eth0"\nexit 0\n' > "$T/bin/ip"
chmod +x "$T/bin/systemctl" "$T/bin/ip"
export PATH="$T/bin:$PATH"

# Fake boot device: root on mmcblk0p1 of an SD card with U-Boot at 8 KiB.
S=$T/sys; D=$T/devroot
mkdir -p "$S/block/mmcblk0/mmcblk0p1" "$S/block/mmcblk0/device" "$D/dev"
echo 1 > "$S/block/mmcblk0/mmcblk0p1/partition"; echo SD > "$S/block/mmcblk0/device/type"
{ head -c 8192 /dev/zero; printf '\0\0\0\0eGON.BT0'; head -c 100 /dev/zero; } > "$D/dev/mmcblk0"
export DRACO_LIBEXEC=$PKG/libexec DRACO_SYSFS=$S DRACO_DEVROOT=$D DRACO_ROOT_SOURCE=/dev/mmcblk0p1
export DRACO_UPDATE_BOOT=$UPDATE_BOOT DRACO_PROC_CMDLINE=$T/cmdline DRACO_PROC_UPTIME=$T/uptime
echo console=ttyS0 > "$T/cmdline"; echo "1000.0 0" > "$T/uptime"
export DRACO_TEST_CRASH_COUNTER=$T/crash-counter

R=$T/root
export FAKE_ENV=$R/uboot-env   # inside R, so a snapshot of R includes the U-Boot environment
DTB=sun9i-a80-tronsmart-draco.dtb
# New-style releases (<version>-<abi>-draco<N>); the legacy form is covered by run-tests.sh.
P=7.0.14-44-draco1; G=7.0.14-46-draco1; TK=7.0.14-46-draco2; N=7.0.15-47-draco1; M=7.0.15-47-draco2

conf_write() { local k; { echo "# confirmed kernels"; for k; do echo "$k $("$UPDATE_BOOT" --root "$R" --print-hash "$k")"; done; } > "$ST/confirmed-kernels"; }
add_k() { mkdir -p "$R/boot" "$R/usr/lib/linux-image-$1"; echo "k ${2:-}" > "$R/boot/vmlinuz-$1"; echo i > "$R/boot/initrd.img-$1"; echo d > "$R/usr/lib/linux-image-$1/$DTB"; }
del_k() { rm -rf "$R/boot/vmlinuz-$1" "$R/boot/initrd.img-$1" "$R/usr/lib/linux-image-$1"; }
mdef() { awk '/^default /{d=$2} /^label /{l=$2} /^[[:space:]]+linux /{if (l==d) {sub(".*/vmlinuz-","",$2); print $2; exit}}' "$1" 2>/dev/null; }
ev() { sed -n "s/^$1=//p" "$FAKE_ENV" 2>/dev/null; }
st() { sed -n 1p "$R/var/lib/draco-aw80/$1" 2>/dev/null; }
EXT=$R/boot/extlinux/extlinux.conf; FB=$R/boot/extlinux/extlinux-fallback.conf; ST=$R/var/lib/draco-aw80

# ---- steps; each returns 1 if the (simulated) power cut happened ----
crashed() { [ -e "$DRACO_TEST_CRASH_COUNTER.crashed" ]; }
ub() { { "$UPDATE_BOOT" --root "$R" "$@" >/dev/null 2>>"$T/log"; } 2>/dev/null; ! crashed; }
postinst() { ub --installed "$1"; }
prerm() { DEB_MAINT_PARAMS=remove ub --removing "$1"; }
postrm() { ub; }
confirm() { { DRACO_RUNNING_KERNEL=$1 "$CONFIRM" --root "$R" --no-wait >/dev/null 2>>"$T/log"; } 2>/dev/null; ! crashed; }
remove_k() { prerm "$1" || return 1; del_k "$1"; postrm; }

# What U-Boot boots after a power cut: armed => bootcount+1, fallback menu once it exceeds 3.
boot() {
	local ua bc
	ua=$(ev upgrade_available); bc=$(ev bootcount)
	if [ "$ua" = 1 ]; then
		bc=$(( ${bc:-0} + 1 ))
		fw_setenv bootcount "$bc"
		if [ "$bc" -gt 3 ]; then mdef "$FB"; return; fi
	fi
	mdef "$EXT"
}

# ---- initial states ----
setup_good() {   # P (previous known-good) and G (known-good) installed, nothing armed
	rm -rf "$R"; mkdir -p "$R/etc/default" "$R/run" "$ST"
	echo 'DRACO_ROOT="PARTUUID=0a1b2c3d-01"' > "$R/etc/default/draco-aw80"
	echo "/dev/mmcblk0 0xC0000 0x10000" > "$R/etc/fw_env.config"
	printf 'bootcmd=if test "${draco_env}" != 1; then env default -a; fi\nbootlimit=3\naltbootcmd=y\ndraco_env=1\nupgrade_available=0\nbootcount=0\n' > "$FAKE_ENV"
	add_k $P; add_k $G
	echo $G > "$ST/good-kernel"; echo $P > "$ST/previous-good-kernel"; conf_write $P $G
	DRACO_RUNNING_KERNEL=$G ub || exit 2
}
setup_trial() { setup_good; add_k $TK; postinst $TK || exit 2; }   # TK on trial, armed
setup_fallen_back() { setup_trial; fw_setenv bootcount 4; }        # TK failed 3 times; U-Boot boots G

# ---- invariants ----
confirmed() { [ -n "$1" ] && "$UPDATE_BOOT" --root "$R" --query-confirmed "$1" 2>/dev/null; }
installed() { [ -e "$R/boot/vmlinuz-$1" ]; }
known_good() {   # what the tools consider known-good: good, else previous-good, else newest confirmed
	local k
	for k in "$(st good-kernel)" "$(st previous-good-kernel)"; do
		confirmed "$k" && { echo "$k"; return; }
	done
	for k in $(grep -v '^#' "$ST/confirmed-kernels" 2>/dev/null | awk '{print $1}' | sort -rV); do confirmed "$k" && { echo "$k"; return; }; done
}
invariants() {
	local md fd kg
	md=$(mdef "$EXT"); fd=$(mdef "$FB"); kg=$(known_good)
	check '[ "$md" = "$kg" ] || [ "$(ev upgrade_available)" = 1 ]' "INV-A: main default '$md' is not known-good '$kg' and the counter is not armed (ua=$(ev upgrade_available))"
	check 'confirmed "$fd" && ! grep -qx -- "$fd" "$ST/bad-kernels" 2>/dev/null' "INV-B: fallback default '$fd' is not a confirmed kernel"
}

