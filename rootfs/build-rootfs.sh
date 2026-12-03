#!/usr/bin/env bash
# Build a lean Ubuntu 26.04 (resolute) armhf root filesystem tarball for the
# Tronsmart Draco AW80.
#
# Needs: sudo (or run as root), mmdebstrap, qemu-user with binfmt "qemu-arm" registered,
#        and (for --apt-repo) gpg.
# No secrets live in this repository: the SSH key, WiFi credentials, console password and
# the vendor WiFi firmware are all passed in at build time and end up only inside the tarball
# (wpa_supplicant config 0600, authorized_keys 0600). Their values are never printed.
#
# Example:
#   rootfs/build-rootfs.sh --hostname draco --ssh-key ~/.ssh/id_ed25519.pub \
#       --wifi-ssid MyNet --wifi-psk-file ./psk.txt \
#       --firmware-dir ./build/firmware --extra-debs ./build/debs --out build/rootfs.tar
set -euo pipefail

usage() {
	cat <<'EOF'
Usage: build-rootfs.sh [options] [STAGE...]

Required:
  --ssh-key FILE            public key(s) for authorized_keys (key-only ssh login)
  --firmware-dir DIR        directory produced by firmware/extract-vendor-firmware.sh

Optional:
  --hostname NAME           default: draco-aw80
  --user NAME               login user (uid 1000), default: ubuntu
  --wifi-ssid SSID          with --wifi-psk-file: generate the wpa_supplicant config
  --wifi-psk-file FILE      file holding the WPA2 passphrase (8..63 chars) or a 64-hex PSK
  --wpa-conf FILE           use this complete wpa_supplicant config instead
  --console-password-file F set a password for the user, usable on the console only
                            (ssh stays key-only); default: password locked
  --extra-debs DIR          install every *.deb in DIR (kernel, draco-aw80-support, ...);
                            dependencies are resolved from the Ubuntu archive
  --apt-repo                add the Draco apt repo and install linux-image-draco and
                            draco-aw80-support from it (needs the repo to be published)
  --apt-key FILE            repo signing key (default: <repo>/apt/draco-aw80.asc)
  --with-tools              also install alsa-utils v4l-utils libdrm-tests usbutils ethtool
  --workdir DIR             scratch directory (default: <repo>/build/rootfs)
  --out FILE.tar            output tarball (default: <workdir>/rootfs.tar)
  -h, --help

Stages (default: all): bootstrap configure verify pack
EOF
}

SELF=$(readlink -f "${BASH_SOURCE[0]}")
HERE=$(dirname "$SELF")
REPO=$(dirname "$HERE")
OVERLAY=$HERE/overlay

HOSTNAME_=draco-aw80
USER_=ubuntu
SSH_KEY="" FW_DIR="" WIFI_SSID="" WIFI_PSK_FILE="" WPA_CONF="" CONSOLE_PW_FILE=""
EXTRA_DEBS="" WIFI=0 APT_REPO=0 APT_KEY="" WITH_TOOLS=0 WORK="" OUT=""
STAGES=()

die() { echo "ERROR: $*" >&2; exit 1; }

while (($#)); do
	case $1 in
		--hostname) HOSTNAME_=${2:?}; shift 2;;
		--user) USER_=${2:?}; shift 2;;
		--ssh-key) SSH_KEY=${2:?}; shift 2;;
		--wifi-ssid) WIFI_SSID=${2:?}; shift 2;;
		--wifi-psk-file) WIFI_PSK_FILE=${2:?}; shift 2;;
		--wpa-conf) WPA_CONF=${2:?}; shift 2;;
		--console-password-file) CONSOLE_PW_FILE=${2:?}; shift 2;;
		--firmware-dir) FW_DIR=${2:?}; shift 2;;
		--extra-debs) EXTRA_DEBS=${2:?}; shift 2;;
		--apt-repo) APT_REPO=1; shift;;
		--apt-key) APT_KEY=${2:?}; shift 2;;
		--with-tools) WITH_TOOLS=1; shift;;
		--workdir) WORK=${2:?}; shift 2;;
		--out) OUT=${2:?}; shift 2;;
		-h|--help) usage; exit 0;;
		bootstrap|configure|verify|pack|all) STAGES+=("$1"); shift;;
		*) usage >&2; die "unknown argument: $1";;
	esac
done
((${#STAGES[@]})) || STAGES=(all)

SUITE=resolute
MIRROR=http://ports.ubuntu.com/ubuntu-ports
KEYRING=/usr/share/keyrings/ubuntu-archive-keyring.gpg
APT_REPO_LINE='deb [signed-by=/usr/share/keyrings/draco-aw80.gpg] https://github.com/mstormo/draco-aw80-ubuntu/releases/download/apt ./'

[[ -n $WORK ]] || WORK=$REPO/build/rootfs
mkdir -p "$WORK"
WORK=$(readlink -f "$WORK")
TREE=$WORK/tree
LOGS=$WORK/logs
[[ -n $OUT ]] || OUT=$WORK/rootfs.tar
mkdir -p "$LOGS" "$(dirname "$OUT")"
OUT=$(readlink -f "$(dirname "$OUT")")/$(basename "$OUT")

SUDO=(sudo)
[[ $EUID -eq 0 ]] && SUDO=()

PACKAGES=(
	systemd systemd-sysv udev systemd-resolved systemd-timesyncd dbus libpam-systemd
	iproute2 iw wpasupplicant wireless-regdb openssh-server sudo ca-certificates
	kmod initramfs-tools zstd nano less netbase iputils-ping procps e2fsprogs fdisk
	u-boot-tools util-linux apt ubuntu-keyring locales tzdata systemd-zram-generator
)
TOOLS_PACKAGES=(alsa-utils v4l-utils libdrm-tests usbutils ethtool)
((WITH_TOOLS)) && PACKAGES+=("${TOOLS_PACKAGES[@]}")

# Known-good vendor firmware checksums (md5) for the AP6335 / BCM4339 module.
FW_MD5_BIN=cc6d6a34941ae8b631956f863054832e
FW_MD5_NVRAM=2c6bcd50e1904ab34196c07ad7d1ff41
FW_FILES=(brcmfmac4339-sdio.bin brcmfmac4339-sdio.txt 'brcmfmac4339-sdio.tronsmart,draco-aw80.txt' BCM4335C0.hcd)

# ---------------------------------------------------------------- helpers
chr() {  # run a command inside the target tree (armhf via qemu binfmt)
	"${SUDO[@]}" chroot "$TREE" /usr/bin/env -i HOME=/root LANG=C.UTF-8 TERM=dumb \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		DEBIAN_FRONTEND=noninteractive "$@"
}
put() {  # put MODE PATH  (content on stdin) -> $TREE/PATH, root:root
	"${SUDO[@]}" install -D -o root -g root -m "$1" /dev/stdin "$TREE$2"
}
mounts_up() {  # pseudo filesystems inside the tree; always removed again by mounts_down
	local d
	for d in proc sys dev dev/pts run; do "${SUDO[@]}" mkdir -p "$TREE/$d"; done
	mountpoint -q "$TREE/proc" || "${SUDO[@]}" mount -t proc proc "$TREE/proc"
	mountpoint -q "$TREE/sys" || "${SUDO[@]}" mount -t sysfs sys "$TREE/sys"
	mountpoint -q "$TREE/dev" || "${SUDO[@]}" mount --bind /dev "$TREE/dev"
	mountpoint -q "$TREE/dev/pts" || "${SUDO[@]}" mount --bind /dev/pts "$TREE/dev/pts"
	mountpoint -q "$TREE/run" || "${SUDO[@]}" mount -t tmpfs tmpfs "$TREE/run"
	trap mounts_down EXIT
}
mounts_down() {
	local d
	for d in run dev/pts dev sys proc; do
		if mountpoint -q "$TREE/$d" 2>/dev/null; then
			"${SUDO[@]}" umount "$TREE/$d" 2>/dev/null || "${SUDO[@]}" umount -l "$TREE/$d" 2>/dev/null || true
		fi
	done
}
install_overlay() {  # files only, root-owned; never touches the owner/mode of existing directories
	local src=$1 f mode
	[[ -d $src ]] || die "missing overlay directory $src"
	while IFS= read -r -d '' f; do
		f=${f#./}
		if [[ -x $src/$f ]]; then mode=0755; else mode=0644; fi
		"${SUDO[@]}" install -D -o root -g root -m "$mode" "$src/$f" "$TREE/$f"
	done < <(cd "$src" && find . -type f -print0)
}

validate_args() {
	[[ $HOSTNAME_ =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die "invalid --hostname"
	[[ $USER_ =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || die "invalid --user"
	[[ $USER_ != root ]] || die "--user must not be root"
	[[ -n $SSH_KEY ]] || die "--ssh-key FILE is required"
	[[ -r $SSH_KEY ]] || die "cannot read --ssh-key file"
	grep -q 'PRIVATE KEY' "$SSH_KEY" && die "--ssh-key must be a PUBLIC key file"
	ssh-keygen -l -f "$SSH_KEY" >/dev/null 2>&1 || die "--ssh-key is not a valid public key file"
	[[ -n $FW_DIR ]] || die "--firmware-dir DIR is required (see firmware/extract-vendor-firmware.sh)"
	local f
	for f in "${FW_FILES[@]}"; do
		[[ -r $FW_DIR/$f ]] || die "firmware file missing in --firmware-dir: $f"
	done
	if [[ -n $WIFI_SSID || -n $WIFI_PSK_FILE ]]; then
		[[ -n $WIFI_SSID && -n $WIFI_PSK_FILE ]] || die "--wifi-ssid and --wifi-psk-file go together"
		[[ -r $WIFI_PSK_FILE ]] || die "cannot read --wifi-psk-file"
		[[ -z $WPA_CONF ]] || die "use either --wifi-ssid/--wifi-psk-file or --wpa-conf"
	fi
	[[ -z $WPA_CONF || -r $WPA_CONF ]] || die "cannot read --wpa-conf"
	if [[ -n $WPA_CONF || -n $WIFI_SSID ]]; then WIFI=1; else WIFI=0; fi
	[[ -z $CONSOLE_PW_FILE || -r $CONSOLE_PW_FILE ]] || die "cannot read --console-password-file"
	if [[ -n $EXTRA_DEBS ]]; then
		[[ -d $EXTRA_DEBS ]] || die "--extra-debs is not a directory"
		compgen -G "$EXTRA_DEBS/*.deb" >/dev/null || die "no .deb files in --extra-debs"
	fi
	# The support package ships the boot integration (draco-update-boot, boot confirmation, WiFi power-save
	# rule, one-time test boots); an image without it cannot update its kernel safely.
	local have_support=0 d
	((APT_REPO)) && have_support=1
	if [[ -n $EXTRA_DEBS ]]; then
		for d in "$EXTRA_DEBS"/*.deb; do
			[[ $(dpkg-deb -f "$d" Package 2>/dev/null) == draco-aw80-support ]] && have_support=1
		done
	fi
	((have_support)) || die "draco-aw80-support is required: put its .deb (packaging/build.sh) in the --extra-debs directory, or use --apt-repo"
	if ((APT_REPO)); then
		[[ -n $APT_KEY ]] || APT_KEY=$REPO/apt/draco-aw80.asc
		[[ -r $APT_KEY ]] || die "--apt-repo needs the repo signing key: $APT_KEY not found (pass --apt-key FILE)"
		command -v gpg >/dev/null || die "--apt-repo needs gpg on the build host"
	fi
}

check_firmware() {  # md5 sanity check, warn only (other board revisions exist)
	local m
	m=$(md5sum <"$FW_DIR/brcmfmac4339-sdio.bin" | cut -d' ' -f1)
	[[ $m == "$FW_MD5_BIN" ]] || echo "WARNING: brcmfmac4339-sdio.bin md5 differs from the known-good vendor file" >&2
	m=$(md5sum <"$FW_DIR/brcmfmac4339-sdio.txt" | cut -d' ' -f1)
	[[ $m == "$FW_MD5_NVRAM" ]] || echo "WARNING: brcmfmac4339-sdio.txt md5 differs from the known-good vendor nvram" >&2
	return 0
}

# ---------------------------------------------------------------- bootstrap
stage_bootstrap() {
	command -v mmdebstrap >/dev/null || die "mmdebstrap not installed"
	[[ -e /proc/sys/fs/binfmt_misc/qemu-arm ]] || die "qemu-arm binfmt not registered (install qemu-user-binfmt)"
	[[ -r $KEYRING ]] || die "missing $KEYRING (install ubuntu-keyring)"
	case $TREE in "$WORK"/tree) ;; *) die "refusing to rm unexpected path $TREE";; esac
	mounts_down
	"${SUDO[@]}" rm -rf --one-file-system "$TREE"

	local pkgs; pkgs=$(IFS=,; echo "${PACKAGES[*]}")
	# Lean policy: no man pages / docs (copyright files kept) / translations.
	"${SUDO[@]}" mmdebstrap --mode=root --variant=minbase --architectures=armhf \
		--components="main restricted universe" \
		--keyring="$KEYRING" \
		--include="$pkgs" \
		--aptopt='APT::Install-Recommends "false"' \
		--aptopt='APT::Install-Suggests "false"' \
		--dpkgopt='path-exclude=/usr/share/man/*' \
		--dpkgopt='path-exclude=/usr/share/groff/*' \
		--dpkgopt='path-exclude=/usr/share/info/*' \
		--dpkgopt='path-exclude=/usr/share/lintian/*' \
		--dpkgopt='path-exclude=/usr/share/doc/*' \
		--dpkgopt='path-include=/usr/share/doc/*/copyright' \
		--dpkgopt='path-exclude=/usr/share/locale/*' \
		--dpkgopt='path-include=/usr/share/locale/locale.alias' \
		"$SUITE" "$TREE" \
		"deb [arch=armhf] $MIRROR $SUITE main restricted universe" \
		"deb [arch=armhf] $MIRROR $SUITE-updates main restricted universe" \
		"deb [arch=armhf] $MIRROR $SUITE-security main restricted universe" \
		2>&1 | tee "$LOGS/mmdebstrap.log"
}

# ---------------------------------------------------------------- secrets -> files
gen_wpa_conf() {  # prints wpa_supplicant.conf on stdout; never echoes values to the log
	local psk
	IFS= read -r psk <"$WIFI_PSK_FILE" || true
	psk=${psk%$'\r'}
	[[ -n $psk ]] || die "the WiFi PSK file is empty"
	local psk_out
	if [[ $psk =~ ^[0-9a-fA-F]{64}$ ]]; then
		psk_out=$psk                                 # raw 256-bit PSK: unquoted
	else
		((${#psk} >= 8 && ${#psk} <= 63)) || die "WiFi passphrase length must be 8..63 characters"
		psk_out="\"$psk\""                           # passphrase: quoted
	fi
	local ssid_hex
	ssid_hex=$(printf '%s' "$WIFI_SSID" | od -An -v -tx1 | tr -d ' \n')
	((${#ssid_hex} >= 2 && ${#ssid_hex} <= 64)) || die "SSID must be 1..32 bytes"
	printf '# Generated by build-rootfs.sh - do not edit by hand.\n'
	printf 'ctrl_interface=/run/wpa_supplicant\n'
	printf 'update_config=0\n'
	printf '# country= intentionally unset (kernel uses the wireless-regdb world domain)\n'
	printf 'network={\n'
	printf '\tssid=%s\n' "$ssid_hex"
	printf '\tkey_mgmt=WPA-PSK\n'
	printf '\tpsk=%s\n' "$psk_out"
	printf '}\n'
}

# ---------------------------------------------------------------- configure
install_extra_packages() {  # --extra-debs and --apt-repo; needs network inside the chroot
	((${#EXTRA_DEBS} || APT_REPO)) || return 0
	# the host's resolver for the duration of the apt run (replaced by the systemd-resolved symlink later)
	"${SUDO[@]}" rm -f "$TREE/etc/resolv.conf"
	"${SUDO[@]}" install -m0644 -o root -g root /dev/stdin "$TREE/etc/resolv.conf" </etc/resolv.conf
	# no services may start inside the chroot
	printf '#!/bin/sh\nexit 101\n' | put 0755 /usr/sbin/policy-rc.d

	if ((APT_REPO)); then
		gpg --dearmor <"$APT_KEY" | put 0644 /usr/share/keyrings/draco-aw80.gpg
		echo "$APT_REPO_LINE" | put 0644 /etc/apt/sources.list.d/draco-aw80.list
	fi
	local aptopts=(-y -o Dpkg::Options::=--force-confnew)
	chr apt-get update 2>&1 | tee -a "$LOGS/apt-extra.log" | tail -n 3
	if [[ -n $EXTRA_DEBS ]]; then
		"${SUDO[@]}" rm -rf "$TREE/tmp/extra-debs"
		"${SUDO[@]}" install -d -m0755 -o root -g root "$TREE/tmp/extra-debs"
		"${SUDO[@]}" install -m0644 -o root -g root "$EXTRA_DEBS"/*.deb "$TREE/tmp/extra-debs/"
		(cd "$TREE/tmp/extra-debs" && ls -1 ./*.deb) | sed 's#^\./##' | sed 's/^/extra deb: /'
		chr sh -c 'cd /tmp/extra-debs && apt-get install "$@" ./*.deb' sh "${aptopts[@]}" 2>&1 | tee -a "$LOGS/apt-extra.log" | tail -n 15
		"${SUDO[@]}" rm -rf "$TREE/tmp/extra-debs"
	fi
	if ((APT_REPO)); then
		chr apt-get install "${aptopts[@]}" linux-image-draco draco-aw80-support 2>&1 | tee -a "$LOGS/apt-extra.log" | tail -n 15
		# if the support package ships its own sources entry, drop ours (avoid a duplicate target)
		local own
		own=$(chr dpkg -L draco-aw80-support 2>/dev/null | grep '^/etc/apt/sources.list.d/' || true)
		if [[ -n $own && $own != "/etc/apt/sources.list.d/draco-aw80.list" ]]; then
			"${SUDO[@]}" rm -f "$TREE/etc/apt/sources.list.d/draco-aw80.list"
		fi
	fi
	"${SUDO[@]}" rm -f "$TREE/usr/sbin/policy-rc.d"
}

stage_configure() {
	[[ -d $TREE/etc ]] || die "no tree; run bootstrap first"
	check_firmware
	mounts_up

	# --- identity / locale / time
	echo "$HOSTNAME_" | put 0644 /etc/hostname
	put 0644 /etc/hosts <<EOF
127.0.0.1 localhost
127.0.1.1 $HOSTNAME_
::1       localhost ip6-localhost ip6-loopback
ff02::1   ip6-allnodes
ff02::2   ip6-allrouters
EOF
	chr ln -sf /usr/share/zoneinfo/Etc/UTC /etc/localtime
	echo Etc/UTC | put 0644 /etc/timezone

	# --- static configuration (fstab, apt, dpkg, locale, networkd, zram, journald, sshd, presets,
	#     WiFi power-save udev rule, boot-once and grow-root services)
	"${SUDO[@]}" rm -f "$TREE/etc/apt/sources.list" "$TREE/etc/apt/sources.list.d/"*.sources
	install_overlay "$OVERLAY"
	chr locale-gen >/dev/null
	"${SUDO[@]}" install -d -m2755 -o root -g root "$TREE/var/log/journal"
	"${SUDO[@]}" ln -sf /run/systemd/resolve/stub-resolv.conf "$TREE/etc/resolv.conf"

	# --- WiFi vendor firmware (no linux-firmware package; AR100 firmware is deliberately absent)
	local f
	for f in "${FW_FILES[@]}"; do
		"${SUDO[@]}" install -D -m0644 -o root -g root "$FW_DIR/$f" "$TREE/usr/lib/firmware/brcm/$f"
	done

	# --- WiFi credentials
	if [[ -n $WPA_CONF ]]; then
		put 0600 /etc/wpa_supplicant/wpa_supplicant-wlan0.conf <"$WPA_CONF"
	elif [[ -n $WIFI_SSID ]]; then
		gen_wpa_conf | put 0600 /etc/wpa_supplicant/wpa_supplicant-wlan0.conf
	else
		echo "note: no WiFi credentials given; Ethernet only, wpa_supplicant@wlan0 stays disabled"
	fi
	# What network-online.target waits for (systemd-networkd-wait-online needs at least one required link):
	#  - WiFi configured: wlan0 is the primary link and stays required; eth0 is optional, so a missing cable
	#    does not stall boot.
	#  - no WiFi: eth0 is the only link and required; wlan0 will never come up, so it is optional.
	if ((WIFI)); then
		put 0644 /etc/systemd/network/20-eth0.network.d/10-online.conf <<'EOF2'
[Link]
# WiFi is the primary link: do not wait for (or stall boot on) a cable
RequiredForOnline=no
EOF2
	else
		put 0644 /etc/systemd/network/20-eth0.network.d/10-online.conf <<'EOF2'
[Link]
# Ethernet-only image: eth0 is the only link, so network-online.target waits for it
RequiredForOnline=yes
EOF2
		put 0644 /etc/systemd/network/20-wlan0.network.d/10-online.conf <<'EOF2'
[Link]
# no WiFi configured: wlan0 never comes up and must not hold up network-online.target
RequiredForOnline=no
EOF2
	fi

	# --- users
	chr id "$USER_" >/dev/null 2>&1 && die "user $USER_ already exists in base tree"
	local g groups=""
	for g in sudo adm dialout video render netdev audio; do
		chr getent group "$g" >/dev/null && groups+="${groups:+,}$g"
	done
	chr useradd -m -u 1000 -U -s /bin/bash -G "$groups" "$USER_"
	chr passwd -l "$USER_" >/dev/null
	chr passwd -l root >/dev/null
	if [[ -n $CONSOLE_PW_FILE ]]; then
		local pw
		IFS= read -r pw <"$CONSOLE_PW_FILE" || true
		[[ -n $pw ]] || die "the console password file is empty"
		printf '%s:%s\n' "$USER_" "$pw" | chr chpasswd
		unset pw
		echo "console password set for $USER_ (ssh stays key-only)"
	fi
	echo "$USER_ ALL=(ALL) NOPASSWD:ALL" | put 0440 "/etc/sudoers.d/90-$USER_"
	chr visudo -c -q
	"${SUDO[@]}" install -d -m0700 -o 1000 -g 1000 "$TREE/home/$USER_/.ssh"
	"${SUDO[@]}" install -m0600 -o 1000 -g 1000 "$SSH_KEY" "$TREE/home/$USER_/.ssh/authorized_keys"

	# --- sshd: host keys are generated on first boot (see ssh.service.d drop-in)
	"${SUDO[@]}" rm -f "$TREE"/etc/ssh/ssh_host_*

	# --- local kernel / support packages and/or the Draco apt repo
	install_extra_packages

	# --- services
	chr systemctl disable wpa_supplicant.service
	chr systemctl enable systemd-networkd.service systemd-resolved.service \
		systemd-timesyncd.service ssh.service \
		serial-getty@ttyS0.service getty@tty1.service \
		draco-growroot.service
	if ((WIFI)); then
		put 0644 /etc/systemd/system-preset/10-draco-wifi.preset <<<"enable wpa_supplicant@wlan0.service"
		chr systemctl enable wpa_supplicant@wlan0.service
	else
		put 0644 /etc/systemd/system-preset/10-draco-wifi.preset <<<"disable wpa_supplicant@wlan0.service"
		chr systemctl disable wpa_supplicant@wlan0.service
	fi
	# apt-daily*.timer stay as the packages ship them: unattended updates come from draco-aw80-support
	chr systemctl mask man-db.timer motd-news.timer motd-news.service

	# --- marker, first-boot identity, cleanup
	local gd; gd=$(git -C "$REPO" describe --always --dirty --tags 2>/dev/null || echo unknown)
	put 0644 /etc/draco-build <<EOF
build_date=$(date -u +%Y-%m-%dT%H:%M:%SZ)
git_describe=$gd
suite=$SUITE
arch=armhf
EOF
	: | put 0444 /etc/machine-id
	"${SUDO[@]}" rm -f "$TREE/var/lib/dbus/machine-id"
	chr apt-get clean
	"${SUDO[@]}" find "$TREE/var/lib/apt/lists" -type f -delete 2>/dev/null || true
	"${SUDO[@]}" rm -rf "$TREE/var/cache/ldconfig/"* "$TREE/tmp/"* "$TREE/root/.bash_history"
	"${SUDO[@]}" ln -sf /run/systemd/resolve/stub-resolv.conf "$TREE/etc/resolv.conf"
	mounts_down
	echo "configure: done"
}

# ---------------------------------------------------------------- verify
# shellcheck disable=SC2016  # ${...} below are dpkg-query format fields, not shell expansions
stage_verify() {
	local v=$LOGS/verify.txt wpa=$TREE/etc/wpa_supplicant/wpa_supplicant-wlan0.conf
	mounts_up
	{
		echo "### installed packages"; chr dpkg-query -W -f='${binary:Package}\n' | wc -l
		echo "### service enablement (systemctl --root)"
		local u st want rc=0
		for u in systemd-networkd systemd-resolved systemd-timesyncd ssh serial-getty@ttyS0 getty@tty1 \
			draco-growroot draco-boot-confirm draco-boot-once draco-fw-env; do
			st=$(systemctl --root="$TREE" is-enabled "$u" 2>&1 || true)
			echo "$u: $st"
			[[ $st == enabled || $st == static ]] || { echo "FAIL: $u should be enabled"; rc=1; }
		done
		if ((WIFI)); then want=enabled; else want=disabled; fi
		st=$(systemctl --root="$TREE" is-enabled wpa_supplicant@wlan0 2>&1 || true)
		echo "wpa_supplicant@wlan0: $st (WiFi configured: $WIFI)"
		[[ $st == "$want" ]] || { echo "FAIL: wpa_supplicant@wlan0 should be $want"; rc=1; }
		local nd=$TREE/etc/systemd/network
		if ((WIFI)); then
			[[ -e $wpa ]] || { echo "FAIL: wpa_supplicant-wlan0.conf missing"; rc=1; }
			[[ ! -e $nd/20-wlan0.network.d ]] || { echo "FAIL: wlan0 has an online override although WiFi is configured"; rc=1; }
			grep -qx 'RequiredForOnline=no' "$nd/20-eth0.network.d/10-online.conf" || { echo "FAIL: eth0 should be optional with WiFi"; rc=1; }
		else
			[[ ! -e $wpa ]] || { echo "FAIL: wpa_supplicant-wlan0.conf present without WiFi settings"; rc=1; }
			grep -qx 'RequiredForOnline=no' "$nd/20-wlan0.network.d/10-online.conf" || { echo "FAIL: wlan0 should be optional without WiFi"; rc=1; }
			grep -qx 'RequiredForOnline=yes' "$nd/20-eth0.network.d/10-online.conf" || { echo "FAIL: eth0 should be required without WiFi"; rc=1; }
		fi
		grep -rn 'RequiredForOnline' "$nd" | sed "s#$TREE##"
		echo "enablement check rc=$rc"
		echo "### unattended updates (apt timers, unattended-upgrades, Draco apt source)"
		for u in apt-daily.timer apt-daily-upgrade.timer; do
			st=$(systemctl --root="$TREE" is-enabled "$u" 2>&1 || true)
			echo "$u: $st"
			[[ $st == enabled ]] || echo "FAIL: $u should be enabled"
		done
		chr dpkg-query -W -f='unattended-upgrades ${Version}\n' unattended-upgrades 2>/dev/null \
			|| echo "FAIL: unattended-upgrades is not installed (draco-aw80-support must depend on it)"
		for u in etc/apt/sources.list.d/draco-aw80.sources etc/apt/sources.list.d/draco-aw80.list usr/share/keyrings/draco-aw80.gpg; do
			[[ -e $TREE/$u ]] && echo "present: /$u"
		done
		[[ -e $TREE/etc/apt/sources.list.d/draco-aw80.sources || -e $TREE/etc/apt/sources.list.d/draco-aw80.list ]] \
			|| echo "FAIL: no Draco apt source in the image"
		[[ -e $TREE/usr/share/keyrings/draco-aw80.gpg ]] || echo "FAIL: Draco apt keyring missing"
		echo "### support package files"
		for u in usr/lib/udev/rules.d/70-draco-wifi-powersave.rules usr/lib/systemd/system/draco-boot-once.service usr/sbin/draco-update-boot; do
			[[ -e $TREE/$u ]] && echo "present: /$u" || echo "FAIL: missing /$u"
		done
		[[ ! -e $TREE/etc/udev/rules.d/70-draco-wifi-powersave.rules && ! -e $TREE/etc/systemd/system/draco-boot-once.service ]] \
			&& echo "no /etc shadow copies of the packaged unit/rule" || echo "FAIL: /etc shadow copies exist"
		echo "### id $USER_"; chr id "$USER_"
		echo "### root/$USER_ password state (L = locked, P = set)"
		for u in root "$USER_"; do chr passwd -S "$u" | awk '{print $1, $2}'; done
		echo "### effective sshd auth settings (temporary host keys)"
		"${SUDO[@]}" mkdir -p "$TREE/run/sshd"
		chr ssh-keygen -A >/dev/null
		chr /usr/sbin/sshd -t && echo "sshd -t: OK"
		chr /usr/sbin/sshd -T | grep -E '^(passwordauthentication|permitrootlogin|pubkeyauthentication|kbdinteractiveauthentication) '
		"${SUDO[@]}" rm -f "$TREE"/etc/ssh/ssh_host_*
		"${SUDO[@]}" rmdir "$TREE/run/sshd" 2>/dev/null || true
		echo "host keys left in tree: $(find "$TREE/etc/ssh" -name 'ssh_host_*' 2>/dev/null | wc -l)"
		echo "### firmware (size md5)"
		local f s1 s2 m1 m2 r
		for f in "${FW_FILES[@]}"; do
			s1=$(stat -c %s "$FW_DIR/$f"); s2=$("${SUDO[@]}" stat -c %s "$TREE/usr/lib/firmware/brcm/$f")
			m1=$(md5sum <"$FW_DIR/$f" | cut -d' ' -f1); m2=$("${SUDO[@]}" md5sum <"$TREE/usr/lib/firmware/brcm/$f" | cut -d' ' -f1)
			[[ $s1 == "$s2" && $m1 == "$m2" ]] && r=MATCH || r=MISMATCH
			echo "$f size=$s2 md5=$m2 -> $r"
		done
		echo "### AR100 firmware must be absent"
		if "${SUDO[@]}" find "$TREE/usr/lib/firmware" -name 'sun9i-a80-arisc*' | grep -q .; then echo "FAIL: sun9i-a80-arisc present"; else echo "OK: absent"; fi
		echo "### banned packages"
		chr dpkg-query -W -f='${Package}\n' | grep -E '^(linux-firmware|snapd|cloud-init|netplan\.io|network-manager|ubuntu-standard|ubuntu-server|ubuntu-desktop)' || echo "none installed"
		echo "### kernel packages"
		chr dpkg-query -W -f='${Package} ${Version}\n' 'linux-image-*' 'draco-aw80-support' 2>/dev/null || echo "none (the image builder installs the kernel)"
		echo "### permissions (mode uid:gid)"
		"${SUDO[@]}" stat -c '%a %u:%g %n' "$TREE/etc/sudoers.d/90-$USER_" "$TREE/home/$USER_/.ssh" \
			"$TREE/home/$USER_/.ssh/authorized_keys" "$TREE/etc/machine-id" "$TREE" "$TREE/etc" | sed "s#$TREE##"
		[[ -e $wpa ]] && "${SUDO[@]}" stat -c '%a %u:%g %n' "$wpa" | sed "s#$TREE##"
		echo "### resolv.conf"; "${SUDO[@]}" readlink "$TREE/etc/resolv.conf"
		echo "### /etc/draco-build"; "${SUDO[@]}" cat "$TREE/etc/draco-build"
		if [[ -e $wpa ]]; then
			echo "### wpa conf structure (values redacted)"
			"${SUDO[@]}" sed -E 's/^(\s*(ssid|psk|key_mgmt|proto|identity|password)=).*/\1<redacted>/' "$wpa"
			# Parser check without leaking values: output is only classified, never shown.
			local wout
			wout=$("${SUDO[@]}" chroot "$TREE" /usr/bin/timeout 4 /usr/sbin/wpa_supplicant -Dnone -iwlan0 \
				-c /etc/wpa_supplicant/wpa_supplicant-wlan0.conf 2>&1 || true)
			if grep -q 'Successfully initialized wpa_supplicant' <<<"$wout" && ! grep -qiE 'failed to read|parse|^Line [0-9]+' <<<"$wout"
			then echo "wpa_supplicant config parse test: ACCEPTED"
			else echo "wpa_supplicant config parse test: REJECTED"; fi
			"${SUDO[@]}" rm -rf "$TREE/run/wpa_supplicant"
		fi
		echo "### du -sh tree"; "${SUDO[@]}" du -sh --one-file-system "$TREE"
	} 2>&1 | tee "$v"
	mounts_down
	if grep -q '^FAIL' "$v"; then die "verification failed, see $v"; fi
}

# ---------------------------------------------------------------- pack
stage_pack() {
	mounts_down
	"${SUDO[@]}" rm -f "$OUT"
	"${SUDO[@]}" tar --numeric-owner --xattrs --xattrs-include='*' --acls --one-file-system \
		-cpf "$OUT" -C "$TREE" .
	"${SUDO[@]}" chmod 0644 "$OUT"
	"${SUDO[@]}" chown "$(id -u):$(id -g)" "$OUT"
	ls -l "$OUT"
	echo "tar entries owned by non-root uid/gid (expect only the login user, 1000):"
	tar --numeric-owner -tvf "$OUT" | awk '{split($2,o,"/"); if (o[1]!="0"||o[2]!="0") print o[1]"/"o[2]}' | sort | uniq -c
}

# check every argument before the (long) bootstrap starts
validate_args
for st in "${STAGES[@]}"; do
	case $st in
		bootstrap) stage_bootstrap;;
		configure) stage_configure;;
		verify)    stage_verify;;
		pack)      stage_pack;;
		all)       stage_bootstrap; stage_configure; stage_verify; stage_pack;;
	esac
done
