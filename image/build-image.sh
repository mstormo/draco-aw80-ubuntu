#!/usr/bin/env bash
# Build a raw SD card image for the Tronsmart Draco AW80 from a rootfs tarball
# (rootfs/build-rootfs.sh), a kernel package and U-Boot.
#
# Layout (MBR):
#   0        MBR
#   8 KiB    u-boot-sunxi-with-spl.bin (SPL + U-Boot, at most 760 KiB)
#   768 KiB  U-Boot environment (64 KiB, initialised by U-Boot itself on first boot)
#   16 MiB   p1: ext4, LABEL=draco-root, to the end of the image
#
# On first boot draco-growroot.service (shipped in the rootfs overlay) grows p1 and the
# filesystem to the size of the card. systemd-repart is not used because it only handles GPT
# partition tables; the SoC boot ROM and this layout use MBR.
#
# All privileged work happens on a loop device backed by the image FILE (losetup -P); no
# real block device is ever touched.
#
# Example:
#   image/build-image.sh --rootfs build/rootfs/rootfs.tar --uboot u-boot-sunxi-with-spl.bin \
#       --kernel-deb linux-image-7.0.14-44-draco_*.deb --out build/image/draco-aw80.img --zst
set -euo pipefail

usage() {
	cat <<'EOF'
Usage: build-image.sh --rootfs FILE.tar --uboot FILE [options]

  --rootfs FILE.tar     rootfs tarball from rootfs/build-rootfs.sh (required)
  --uboot FILE          u-boot-sunxi-with-spl.bin (required)
  --kernel-deb FILE     kernel package to install in a qemu-arm chroot (repeatable: give the
                        linux-image-<version>-draco deb, and optionally the linux-image-draco
                        metapackage; never linux-libc-dev);
                        not needed if the rootfs already contains a kernel (--extra-debs /
                        --apt-repo of build-rootfs.sh)
  --extra-debs DIR      also dpkg -i every *.deb in DIR after the kernel (e.g. draco-aw80-support)
  --size SIZE           image size, default 3G (K/M/G suffix); the root grows to the card on first boot
  --out FILE.img        output image (default: <repo>/build/image/draco-aw80.img)
  --zst                 also write FILE.img.zst
  -h, --help
EOF
}
die() { echo "ERROR: $*" >&2; exit 1; }

SELF=$(readlink -f "${BASH_SOURCE[0]}")
REPO=$(dirname "$(dirname "$SELF")")

ROOTFS="" UBOOT="" EXTRA_DEBS="" SIZE=3G OUT="" ZST=0
KDEBS=()
while (($#)); do
	case $1 in
		--rootfs) ROOTFS=${2:?}; shift 2;;
		--uboot) UBOOT=${2:?}; shift 2;;
		--kernel-deb) KDEBS+=("${2:?}"); shift 2;;
		--extra-debs) EXTRA_DEBS=${2:?}; shift 2;;
		--size) SIZE=${2:?}; shift 2;;
		--out) OUT=${2:?}; shift 2;;
		--zst) ZST=1; shift;;
		-h|--help) usage; exit 0;;
		*) usage >&2; die "unknown argument: $1";;
	esac
done

[[ -f $ROOTFS ]] || die "--rootfs FILE.tar is required"
[[ -f $UBOOT ]] || die "--uboot FILE is required"
[[ $SIZE =~ ^[0-9]+[KMGkmg]?$ ]] || die "invalid --size"
for d in "${KDEBS[@]}"; do [[ -f $d ]] || die "no such kernel deb: $d"; done
if [[ -n $EXTRA_DEBS ]]; then
	[[ -d $EXTRA_DEBS ]] || die "--extra-debs is not a directory"
	compgen -G "$EXTRA_DEBS/*.deb" >/dev/null || die "no .deb files in --extra-debs"
fi
[[ -e /proc/sys/fs/binfmt_misc/qemu-arm ]] || die "qemu-arm binfmt not registered (install qemu-user-binfmt)"
UB_SIZE=$(stat -c %s "$UBOOT")
((UB_SIZE > 0 && UB_SIZE <= 760 * 1024)) || die "U-Boot binary must be 1 byte..760 KiB (environment lives at 768 KiB)"

[[ -n $OUT ]] || OUT=$REPO/build/image/draco-aw80.img
mkdir -p "$(dirname "$OUT")"
OUT=$(readlink -f "$(dirname "$OUT")")/$(basename "$OUT")
ROOTFS=$(readlink -f "$ROOTFS")
UBOOT=$(readlink -f "$UBOOT")

SUDO=(sudo)
[[ $EUID -eq 0 ]] && SUDO=()

MNT="" LOOP=""
cleanup() {
	set +e
	cd /
	if [[ -n $MNT ]]; then
		local d
		for d in run dev/pts dev sys proc; do
			mountpoint -q "$MNT/$d" && { "${SUDO[@]}" umount "$MNT/$d" || "${SUDO[@]}" umount -l "$MNT/$d"; }
		done
		mountpoint -q "$MNT" && { "${SUDO[@]}" umount "$MNT" || "${SUDO[@]}" umount -l "$MNT"; }
		rmdir "$MNT" 2>/dev/null
	fi
	[[ -n $LOOP ]] && "${SUDO[@]}" losetup -d "$LOOP" 2>/dev/null
}
trap cleanup EXIT

chr() {  # run a command inside the mounted image (armhf via qemu binfmt)
	"${SUDO[@]}" chroot "$MNT" /usr/bin/env -i HOME=/root LANG=C.UTF-8 TERM=dumb \
		PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
		DEBIAN_FRONTEND=noninteractive "$@"
}

# ---- partition table + bootloader (plain file operations on the image)
echo "== creating $OUT ($SIZE)"
rm -f "$OUT"
truncate -s "$SIZE" "$OUT"
printf 'label: dos\nstart=16MiB, type=83, bootable\n' | sfdisk --quiet "$OUT"
dd if="$UBOOT" of="$OUT" bs=1024 seek=8 conv=notrunc,fsync status=none

# ---- filesystem on a loop device backed by the image file
LOOP=$("${SUDO[@]}" losetup -P --find --show "$OUT")
[[ $("${SUDO[@]}" losetup -nO BACK-FILE "$LOOP") == "$OUT" ]] || die "loop device $LOOP is not backed by the image"
"${SUDO[@]}" udevadm settle 2>/dev/null || true
for _ in 1 2 3 4 5; do [[ -b ${LOOP}p1 ]] && break; "${SUDO[@]}" partprobe "$LOOP" 2>/dev/null || true; sleep 1; done
[[ -b ${LOOP}p1 ]] || die "partition node ${LOOP}p1 did not appear"
PART=${LOOP}p1
"${SUDO[@]}" mkfs.ext4 -q -F -L draco-root -O ^metadata_csum_seed "$PART"
PARTUUID=$("${SUDO[@]}" blkid -s PARTUUID -o value "$PART")
[[ -n $PARTUUID ]] || die "no PARTUUID on $PART"

MNT=$(mktemp -d /tmp/draco-img.XXXXXX)
"${SUDO[@]}" mount "$PART" "$MNT"
echo "== extracting rootfs"
"${SUDO[@]}" tar --numeric-owner --xattrs --xattrs-include='*' --acls -xpf "$ROOTFS" -C "$MNT"
[[ -d $MNT/etc ]] || die "rootfs tarball did not unpack to a root filesystem"

for d in proc sys dev dev/pts run; do "${SUDO[@]}" mkdir -p "$MNT/$d"; done
"${SUDO[@]}" mount -t proc proc "$MNT/proc"
"${SUDO[@]}" mount -t sysfs sys "$MNT/sys"
"${SUDO[@]}" mount --bind /dev "$MNT/dev"
"${SUDO[@]}" mount --bind /dev/pts "$MNT/dev/pts"
"${SUDO[@]}" mount -t tmpfs tmpfs "$MNT/run"
printf '#!/bin/sh\nexit 101\n' | "${SUDO[@]}" install -D -m0755 /dev/stdin "$MNT/usr/sbin/policy-rc.d"

# ---- kernel (+ extra packages) via dpkg in the qemu-arm chroot; postinst builds the initramfs
if ((${#KDEBS[@]})) || [[ -n $EXTRA_DEBS ]]; then
	echo "== installing packages"
	"${SUDO[@]}" install -d -m0755 -o root -g root "$MNT/tmp/image-debs"
	n=0
	for d in "${KDEBS[@]}"; do
		n=$((n + 1)); "${SUDO[@]}" install -m0644 "$d" "$MNT/tmp/image-debs/$(printf '%02d' "$n")-kernel.deb"
	done
	if [[ -n $EXTRA_DEBS ]]; then
		for d in "$EXTRA_DEBS"/*.deb; do
			n=$((n + 1)); "${SUDO[@]}" install -m0644 "$d" "$MNT/tmp/image-debs/$(printf '%02d' "$n")-extra.deb"
		done
	fi
	chr sh -c 'dpkg --force-confnew -i /tmp/image-debs/*.deb' 2>&1 | tail -n 25
	"${SUDO[@]}" rm -rf "$MNT/tmp/image-debs"
fi

# ---- which kernel did we end up with?
KVER=""
if ((${#KDEBS[@]})); then
	# the metapackage linux-image-draco may be among the --kernel-deb files; it carries no kernel
	for d in "${KDEBS[@]}"; do
		pkg=$(dpkg-deb -f "$d" Package)
		[[ $pkg == linux-image-draco ]] && continue
		KVER=${pkg#linux-image-}
	done
else
	KVER=$("${SUDO[@]}" find "$MNT/boot" -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' | sed 's/^vmlinuz-//' | sort -V | tail -n1)
fi
[[ -n $KVER ]] || die "no kernel found: pass --kernel-deb, or build the rootfs with --extra-debs/--apt-repo"
[[ -e $MNT/boot/vmlinuz-$KVER ]] || die "/boot/vmlinuz-$KVER missing after installation"
if [[ ! -e $MNT/boot/initrd.img-$KVER ]]; then
	echo "== generating initramfs"
	chr update-initramfs -c -k "$KVER"
fi
[[ -e $MNT/boot/initrd.img-$KVER ]] || die "initramfs was not generated"
DTB=sun9i-a80-tronsmart-draco.dtb
[[ -e $MNT/usr/lib/linux-image-$KVER/$DTB ]] || die "$DTB missing in /usr/lib/linux-image-$KVER"

# ---- boot menu
# A15 cluster hard-resets the board under load: run the A7 cluster only (maxcpus=4 a15=off).
CMDLINE="root=PARTUUID=$PARTUUID rootfstype=ext4 rootwait ro console=ttyS0,115200n8 console=tty1 maxcpus=4 a15=off panic=10"
write_extlinux() {
	"${SUDO[@]}" install -D -m0644 "$MNT/usr/lib/linux-image-$KVER/$DTB" "$MNT/boot/dtbs/$KVER/$DTB"
	"${SUDO[@]}" install -d -m0755 "$MNT/boot/extlinux"
	local conf
	conf=$(cat <<EOF
# Tronsmart Draco AW80 - Ubuntu 26.04 (generated by build-image.sh)
menu title Draco AW80
timeout 30
default ubuntu

label ubuntu
	menu label Ubuntu 26.04, kernel $KVER (A7 cluster)
	linux /boot/vmlinuz-$KVER
	initrd /boot/initrd.img-$KVER
	fdt /boot/dtbs/$KVER/$DTB
	append $CMDLINE

label noinitrd
	menu label Ubuntu 26.04, kernel $KVER, no initramfs
	linux /boot/vmlinuz-$KVER
	fdt /boot/dtbs/$KVER/$DTB
	append ${CMDLINE/ ro / rw }
EOF
)
	printf '%s\n' "$conf" | "${SUDO[@]}" install -m0644 /dev/stdin "$MNT/boot/extlinux/extlinux.conf"
	printf '%s\n' "$conf" | "${SUDO[@]}" install -m0644 /dev/stdin "$MNT/boot/extlinux/extlinux-fallback.conf"
}

BOOT_MODE=builtin
if [[ -x $MNT/usr/sbin/draco-update-boot ]]; then
	echo "== draco-update-boot (from draco-aw80-support)"
	# /etc/default/draco-aw80 (DRACO_CMDLINE, DRACO_ROOT) is left exactly as the package ships it:
	# draco-update-boot adds root= itself, taking the PARTUUID of the root filesystem it runs on.
	if chr /usr/sbin/draco-update-boot && [[ -s $MNT/boot/extlinux/extlinux.conf ]]; then
		BOOT_MODE=draco-update-boot
		# It must have found this image's partition (not, say, the build host's disk). The menu
		# files are generated output, so correcting root= there does not touch any conffile.
		for f in extlinux.conf extlinux-fallback.conf; do
			[[ -e $MNT/boot/extlinux/$f ]] || continue
			if "${SUDO[@]}" grep -E '^[[:space:]]*append ' "$MNT/boot/extlinux/$f" | grep -vqE "root=PARTUUID=$PARTUUID( |\$)"; then
				echo "WARNING: $f has an unexpected root=; setting root=PARTUUID=$PARTUUID" >&2
				"${SUDO[@]}" sed -i -E "s#root=[^[:space:]]+#root=PARTUUID=$PARTUUID#" "$MNT/boot/extlinux/$f"
			fi
		done
	else
		echo "WARNING: draco-update-boot failed in the chroot; writing the built-in layout instead" >&2
	fi
fi
if [[ $BOOT_MODE == builtin ]]; then
	write_extlinux
fi
"${SUDO[@]}" grep -q "PARTUUID=$PARTUUID" "$MNT/boot/extlinux/extlinux.conf" \
	|| echo "WARNING: extlinux.conf does not reference PARTUUID=$PARTUUID" >&2
[[ -e $MNT/boot/dtbs/$KVER/$DTB ]] || die "$DTB was not installed under /boot/dtbs/$KVER"

# ---- cleanup inside the image
"${SUDO[@]}" rm -f "$MNT/usr/sbin/policy-rc.d"
chr apt-get clean 2>/dev/null || true
"${SUDO[@]}" find "$MNT/var/lib/apt/lists" -type f -delete 2>/dev/null || true
"${SUDO[@]}" rm -rf "$MNT/tmp/"* "$MNT/root/.bash_history"
"${SUDO[@]}" ln -sf /run/systemd/resolve/stub-resolv.conf "$MNT/etc/resolv.conf"

# ---- sanity: nothing outside /home/<user> may belong to uid/gid 1000
BAD=$("${SUDO[@]}" find "$MNT" -xdev \( -uid 1000 -o -gid 1000 \) -not -path "$MNT/home/*" | head -n 5)
[[ -z $BAD ]] || { echo "ownership problem:"; echo "$BAD"; die "files outside /home are owned by uid/gid 1000"; }
"${SUDO[@]}" test "$(stat -c '%u:%g' "$MNT")" = "0:0" || die "image root directory is not root-owned"

echo "== kernel $KVER, boot config via $BOOT_MODE, PARTUUID=$PARTUUID"
"${SUDO[@]}" ls -l "$MNT/boot" | grep -E 'vmlinuz|initrd' || true
sync
cleanup
trap - EXIT
MNT="" LOOP=""

# ---- filesystem check on the finished image, then optional compression
LOOP=$("${SUDO[@]}" losetup -r -P --find --show "$OUT")
"${SUDO[@]}" udevadm settle 2>/dev/null || true
if "${SUDO[@]}" e2fsck -fn "${LOOP}p1" >/dev/null 2>&1; then
	echo "e2fsck: clean"
else
	echo "WARNING: e2fsck reported problems on the finished image" >&2
fi
"${SUDO[@]}" losetup -d "$LOOP"; LOOP=""
if ((ZST)); then
	echo "== compressing"
	zstd -q -T0 -9 -f -k "$OUT" -o "$OUT.zst"
	ls -l "$OUT.zst"
fi
ls -ls "$OUT"
echo "image: $OUT"
