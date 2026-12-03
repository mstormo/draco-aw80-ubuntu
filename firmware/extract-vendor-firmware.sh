#!/usr/bin/env bash
# Extract the three vendor WiFi/Bluetooth firmware files of the AP6335 module from a stock
# Tronsmart Draco AW80 system and store them under the names the mainline brcmfmac driver
# and build-rootfs.sh expect. The files are NOT redistributable and never live in this repo.
#
# Sources (pick one):
#   --ssh user@host   a running stock Linaro/Ubuntu system (files are read over ssh)
#   --root DIR        a mounted (or unpacked) stock root filesystem
#   --image FILE      a stock eMMC/SD image file (raw disk or a bare ext4 filesystem);
#                     attached with `losetup -r` and mounted `ro,noload` (needs sudo)
#
# Output (--out DIR, default ./vendor-firmware):
#   brcmfmac4339-sdio.bin                      <- fw_bcm4339a0_ag.bin
#   brcmfmac4339-sdio.txt                      <- nvram_ap6335.txt
#   brcmfmac4339-sdio.tronsmart,draco-aw80.txt <- nvram_ap6335.txt
#   BCM4335C0.hcd                              <- bcm4339a0.hcd
#   SHA256SUMS
set -euo pipefail

usage() {
	cat <<'EOF'
Usage: extract-vendor-firmware.sh (--ssh user@host | --root DIR | --image FILE) [--out DIR]
EOF
}
die() { echo "ERROR: $*" >&2; exit 1; }

MODE="" SRC="" OUT=./vendor-firmware
while (($#)); do
	case $1 in
		--ssh) MODE=ssh; SRC=${2:?}; shift 2;;
		--root) MODE=root; SRC=${2:?}; shift 2;;
		--image) MODE=image; SRC=${2:?}; shift 2;;
		--out) OUT=${2:?}; shift 2;;
		-h|--help) usage; exit 0;;
		*) usage >&2; die "unknown argument: $1";;
	esac
done
[[ -n $MODE ]] || { usage >&2; die "give one of --ssh, --root, --image"; }

FW_DIR_REL=lib/firmware/ap6335
# vendor name -> final names (space separated)
declare -A MAP=(
	[fw_bcm4339a0_ag.bin]="brcmfmac4339-sdio.bin"
	[nvram_ap6335.txt]="brcmfmac4339-sdio.txt brcmfmac4339-sdio.tronsmart,draco-aw80.txt"
	[bcm4339a0.hcd]="BCM4335C0.hcd"
)
KNOWN_MD5_FW=cc6d6a34941ae8b631956f863054832e
KNOWN_MD5_NVRAM=2c6bcd50e1904ab34196c07ad7d1ff41

SUDO=(sudo)
[[ $EUID -eq 0 ]] && SUDO=()

mkdir -p "$OUT"
STAGE=$(mktemp -d "$OUT/.extract.XXXXXX")
LOOP="" MNT=""
cleanup() {
	set +e
	[[ -n $MNT ]] && mountpoint -q "$MNT" && "${SUDO[@]}" umount "$MNT"
	[[ -n $MNT ]] && rmdir "$MNT" 2>/dev/null
	[[ -n $LOOP ]] && "${SUDO[@]}" losetup -d "$LOOP" 2>/dev/null
	rm -rf "$STAGE"
}
trap cleanup EXIT

fetch_from_root() {  # fetch_from_root ROOTDIR  (reads as root if needed)
	local root=$1 d f
	for d in "$root/$FW_DIR_REL" "$root/usr/$FW_DIR_REL"; do
		[[ -d $d ]] || continue
		for f in "${!MAP[@]}"; do
			[[ -r $d/$f ]] || "${SUDO[@]}" test -r "$d/$f" || return 1
			"${SUDO[@]}" cat "$d/$f" >"$STAGE/$f" || return 1
		done
		return 0
	done
	return 1
}

case $MODE in
	root)
		[[ -d $SRC ]] || die "$SRC is not a directory"
		fetch_from_root "$SRC" || die "no complete /$FW_DIR_REL in $SRC"
		;;
	ssh)
		for f in "${!MAP[@]}"; do
			# shellcheck disable=SC2029  # the remote command is meant to expand on the client side
			ssh "$SRC" "cat /$FW_DIR_REL/$f" >"$STAGE/$f" || die "could not read /$FW_DIR_REL/$f from $SRC"
		done
		;;
	image)
		[[ -f $SRC ]] || die "$SRC is not a file"
		# The loop device itself is read-only (losetup -r): ext4 orphan-inode cleanup writes to the
		# device even on a read-only mount unless the block device refuses writes, and "noload"
		# only skips the journal replay.
		LOOP=$("${SUDO[@]}" losetup -r -P --find --show "$SRC")
		"${SUDO[@]}" udevadm settle 2>/dev/null || true
		MNT=$(mktemp -d /tmp/draco-fw-mnt.XXXXXX)
		found=0
		candidates=("$LOOP"p*)
		[[ -b ${candidates[0]} ]] || candidates=("$LOOP")   # no partition table: bare filesystem
		for dev in "${candidates[@]}"; do
			if "${SUDO[@]}" mount -o ro,noload,nosuid,nodev,noexec "$dev" "$MNT" 2>/dev/null; then
				if fetch_from_root "$MNT"; then found=1; fi
				"${SUDO[@]}" umount "$MNT"
				((found)) && break
			fi
		done
		((found)) || die "no partition in $SRC contains a complete /$FW_DIR_REL"
		;;
esac

# ---- install under the final names
for f in "${!MAP[@]}"; do
	[[ -s $STAGE/$f ]] || die "$f is empty"
	for n in ${MAP[$f]}; do cp "$STAGE/$f" "$OUT/$n"; done
done
chmod 0644 "$OUT"/brcmfmac4339-sdio* "$OUT"/BCM4335C0.hcd

# ---- verify against the known-good vendor files (warn only: other board revisions exist)
md5() { md5sum <"$1" | cut -d' ' -f1; }
[[ $(md5 "$OUT/brcmfmac4339-sdio.bin") == "$KNOWN_MD5_FW" ]] \
	|| echo "WARNING: brcmfmac4339-sdio.bin md5 differs from the known-good file ($KNOWN_MD5_FW)" >&2
[[ $(md5 "$OUT/brcmfmac4339-sdio.txt") == "$KNOWN_MD5_NVRAM" ]] \
	|| echo "WARNING: brcmfmac4339-sdio.txt md5 differs from the known-good nvram ($KNOWN_MD5_NVRAM)" >&2

(cd "$OUT" && sha256sum brcmfmac4339-sdio.bin brcmfmac4339-sdio.txt \
	'brcmfmac4339-sdio.tronsmart,draco-aw80.txt' BCM4335C0.hcd >SHA256SUMS)
echo "firmware written to $OUT:"
(cd "$OUT" && ls -l brcmfmac4339-sdio.bin brcmfmac4339-sdio.txt 'brcmfmac4339-sdio.tronsmart,draco-aw80.txt' BCM4335C0.hcd SHA256SUMS)
