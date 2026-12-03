#!/usr/bin/env bash
# Guarded writer: write a Draco AW80 SD image (.img or .img.zst) to an SD card and verify it.
#
# Usage: flash-sd.sh [--yes] [--allow-large] IMAGE DEVICE
#   DEVICE is a whole disk such as /dev/mmcblk0 or /dev/sdb (a card reader).
#
# Refuses: anything that is not /dev/mmcblkN or /dev/sdX, internal eMMC (mmc type is not SD),
# non-removable /dev/sdX disks, disks with mounted partitions, the disk holding the running
# root filesystem, cards smaller than the image, and (without --allow-large) disks above 256 GiB.
# Shows model and size, and writes only when --yes is given.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { echo "Usage: $0 [--yes] [--allow-large] IMAGE(.img|.img.zst) DEVICE"; }

YES=0 LARGE=0 ARGS=()
for a in "$@"; do
	case $a in
		--yes) YES=1;;
		--allow-large) LARGE=1;;
		-h|--help) usage; exit 0;;
		-*) usage >&2; die "unknown option $a";;
		*) ARGS+=("$a");;
	esac
done
((${#ARGS[@]} == 2)) || { usage >&2; exit 2; }
IMG=${ARGS[0]} DEV=${ARGS[1]}

SUDO=(sudo)
[[ $EUID -eq 0 ]] && SUDO=()

[[ -f $IMG ]] || die "no such image file: $IMG"
case $DEV in
	/dev/mmcblk[0-9]|/dev/mmcblk[0-9][0-9]|/dev/sd[a-z]|/dev/sd[a-z][a-z]) ;;
	*) die "refusing $DEV: expected a whole disk /dev/mmcblkN or /dev/sdX";;
esac
[[ -b $DEV ]] || die "$DEV is not a block device"
NAME=$(basename "$DEV")
SYS=/sys/block/$NAME
[[ -d $SYS ]] || die "$DEV is not a whole disk"

# ---- must be an SD card / removable disk
case $NAME in
	mmcblk*)
		[[ $(cat "$SYS/device/type" 2>/dev/null) == SD ]] \
			|| die "$DEV is not an SD card (internal eMMC and unknown types are refused)";;
	sd*)
		[[ $(cat "$SYS/removable" 2>/dev/null) == 1 ]] \
			|| die "$DEV is not a removable disk";;
esac

# ---- must not be in use
if [[ -n $(lsblk -nro MOUNTPOINTS "$DEV" | tr -d '[:space:]') ]]; then
	die "$DEV has mounted partitions; unmount them first"
fi
ROOTSRC=$(findmnt -no SOURCE / || true)
if [[ -n $ROOTSRC && $ROOTSRC == /dev/* ]]; then
	if lsblk -srno NAME "$ROOTSRC" 2>/dev/null | grep -qx "$NAME"; then
		die "$DEV holds the running root filesystem"
	fi
fi
if grep -q "^/dev/${NAME}" /proc/swaps 2>/dev/null; then die "$DEV is used as swap"; fi

# ---- sizes
DEV_BYTES=$(cat "$SYS/size"); DEV_BYTES=$((DEV_BYTES * 512))
((DEV_BYTES > 0)) || die "$DEV reports no medium"
if ((!LARGE && DEV_BYTES > 256 * 1024 * 1024 * 1024)); then
	die "$DEV is larger than 256 GiB; pass --allow-large if that is really the right disk"
fi
EXPECT_SHA=""
case $IMG in
	*.zst)
		command -v zstd >/dev/null || die "zstd is required for .zst images"
		IMG_BYTES=$(zstd -dc "$IMG" | wc -c)
		EXPECT_SHA=$(zstd -dc "$IMG" | sha256sum | cut -d' ' -f1);;
	*) IMG_BYTES=$(stat -c %s "$IMG");;
esac
((DEV_BYTES >= IMG_BYTES)) || die "$DEV ($DEV_BYTES bytes) is smaller than the image ($IMG_BYTES bytes)"

MODEL=$(tr -s ' ' <"$SYS/device/model" 2>/dev/null || true)
[[ -n $MODEL ]] || MODEL=$(cat "$SYS/device/name" 2>/dev/null || echo unknown)
VENDOR=$(tr -s ' ' <"$SYS/device/vendor" 2>/dev/null || true)
echo "Image : $IMG ($((IMG_BYTES / 1024 / 1024)) MiB)"
echo "Target: $DEV  ${VENDOR:+$VENDOR }$MODEL  $((DEV_BYTES / 1024 / 1024)) MiB"
lsblk -o NAME,SIZE,FSTYPE,LABEL "$DEV" || true
if ((!YES)); then
	echo "Everything on $DEV will be destroyed. Re-run with --yes to write." >&2
	exit 2
fi

# ---- write
echo "Writing ..."
# plain dd options only (the host's dd may be uutils: no iflag=direct)
case $IMG in
	*.zst) zstd -dc "$IMG" | "${SUDO[@]}" dd of="$DEV" bs=4M conv=fsync status=progress;;
	*) "${SUDO[@]}" dd if="$IMG" of="$DEV" bs=4M conv=fsync status=progress;;
esac
sync
"${SUDO[@]}" blockdev --flushbufs "$DEV"

# ---- verify: read the written range back from the device and compare checksums
echo "Verifying ..."
[[ -n $EXPECT_SHA ]] || EXPECT_SHA=$(sha256sum <"$IMG" | cut -d' ' -f1)
GOT_SHA=$("${SUDO[@]}" head -c "$IMG_BYTES" "$DEV" | sha256sum | cut -d' ' -f1)
if [[ $EXPECT_SHA == "$GOT_SHA" ]]; then
	echo "OK: $DEV matches the image (sha256 $EXPECT_SHA)"
else
	die "verification FAILED: $DEV does not match the image"
fi
"${SUDO[@]}" partprobe "$DEV" 2>/dev/null || true
echo "Done. Put the card into the Draco AW80; the root filesystem grows to the card on first boot."
