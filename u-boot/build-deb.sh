#!/usr/bin/env bash
# Package a built U-Boot as u-boot-draco-aw80_<uboot-version>+draco<N>_all.deb.
#
#   u-boot/build-deb.sh [--in DIR] [--out DIR] [--version 2026.10] [--draco-rev N]
#
# --in        output of u-boot/build.sh (default build/u-boot): u-boot-sunxi-with-spl.bin,
#             default-env.txt, u-boot.cfg and SHA256SUMS, which must all verify
# --out       where the .deb goes (default build/u-boot-deb)
# --version   U-Boot version (default: read from the "U-Boot SPL <version>" string in the
#             image; "-rcN" becomes "~rcN")
# --draco-rev N  the +draco<N> suffix (default 1); bump it for every new build of one version
#
# The files are installed to /usr/lib/u-boot/draco-aw80/. Installing the package never writes the
# boot device: the postinst only says how to apply the image with draco-update-uboot.
# SOURCE_DATE_EPOCH (default: the image's mtime) fixes the timestamps inside the package.
set -euo pipefail
umask 022

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
IN=$TOP/build/u-boot
OUT=$TOP/build/u-boot-deb
VERSION=""
DRACO_REV=1
PKG=u-boot-draco-aw80
DEST=usr/lib/u-boot/draco-aw80
BIN=u-boot-sunxi-with-spl.bin
MAX_SIZE=$((760 * 1024))   # 8 KiB offset + 760 KiB = 0xC0000, where the environment starts

die() { echo "build-deb.sh: error: $*" >&2; exit 1; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }
while [ $# -gt 0 ]; do
	case "$1" in
	--in) need_arg "$@"; IN=$2; shift 2 ;;
	--out) need_arg "$@"; OUT=$2; shift 2 ;;
	--version) need_arg "$@"; VERSION=$2; shift 2 ;;
	--draco-rev) need_arg "$@"; DRACO_REV=$2; shift 2 ;;
	-h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) die "unknown argument: $1" ;;
	esac
done
[[ $DRACO_REV =~ ^[1-9][0-9]*$ ]] || die "--draco-rev must be a positive integer (got '$DRACO_REV')"
[ -d "$IN" ] || die "$IN does not exist (run u-boot/build.sh first)"
IN=$(cd "$IN" && pwd)

FILES=("$BIN" default-env.txt u-boot.cfg)
for f in "${FILES[@]}" SHA256SUMS; do
	[ -f "$IN/$f" ] || die "$IN/$f is missing"
done
for f in "${FILES[@]}"; do
	grep -qE "^[0-9a-f]{64}  $f\$" "$IN/SHA256SUMS" || die "SHA256SUMS does not list $f"
done
(cd "$IN" && sha256sum --quiet --strict -c SHA256SUMS) || die "SHA256SUMS does not match the files in $IN"
SIZE=$(stat -c %s "$IN/$BIN")
[ "$SIZE" -lt "$MAX_SIZE" ] || die "$BIN is $SIZE bytes; it must be smaller than $MAX_SIZE"

if [ -z "$VERSION" ]; then
	spl=$(LC_ALL=C grep -aoE 'U-Boot SPL 20[0-9]{2}\.[0-9]{2}(-rc[0-9]+)?' "$IN/$BIN" | head -n 1 || true)
	[ -n "$spl" ] || die "no 'U-Boot SPL <version>' string in $BIN; pass --version"
	VERSION=${spl#U-Boot SPL }
	VERSION=${VERSION/-rc/\~rc}
fi
[[ $VERSION =~ ^[0-9]{4}\.[0-9]{2}(~rc[0-9]+)?$ ]] || die "version '$VERSION' is not like 2026.10 or 2026.10~rc1"
PKGVERSION="${VERSION}+draco${DRACO_REV}"
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(stat -c %Y "$IN/$BIN")}

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ROOT=$STAGE/$PKG
mkdir -p "$ROOT/DEBIAN" "$ROOT/$DEST" "$ROOT/usr/share/doc/$PKG"
for f in "${FILES[@]}" SHA256SUMS; do
	install -m 0644 "$IN/$f" "$ROOT/$DEST/$f"
done

cat >"$ROOT/usr/share/doc/$PKG/copyright" <<'EOF'
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: U-Boot
Source: https://github.com/mstormo/draco-aw80-ubuntu (u-boot/), https://source.denx.de/u-boot/u-boot

Files: *
Copyright: The U-Boot authors
License: GPL-2.0+
 On Debian systems, the complete text of the GNU General Public License
 version 2 can be found in /usr/share/common-licenses/GPL-2.
EOF

cat >"$ROOT/DEBIAN/control" <<EOF
Package: $PKG
Version: $PKGVERSION
Architecture: all
Maintainer: Marius Storm-Olsen <mstormo@gmail.com>
Installed-Size: $(du -k -s "$ROOT" | cut -f1)
Section: admin
Priority: optional
Recommends: draco-aw80-support
Description: U-Boot image for the Tronsmart Draco AW80 (Allwinner A80)
 U-Boot $VERSION with the Draco AW80 patch series, built for booting from
 the SD card or eMMC (u-boot-sunxi-with-spl.bin), with its default
 environment and configuration, in /usr/lib/u-boot/draco-aw80/.
 .
 Installing this package does not change the boot device. Write the image
 with draco-update-uboot from the draco-aw80-support package.
EOF

cat >"$ROOT/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
if [ "\$1" = configure ]; then
	cat <<'MSG'
u-boot-draco-aw80: U-Boot $VERSION is in /$DEST/.
It has NOT been written to the boot device. To apply it, check it, then write it:
  sudo draco-update-uboot /$DEST/$BIN          (checks only, writes nothing)
  sudo draco-update-uboot --yes /$DEST/$BIN    (writes it to the boot device)
MSG
fi
exit 0
EOF
chmod 0755 "$ROOT/DEBIAN/postinst"

(cd "$ROOT" && find usr -type f -print0 | sort -z | xargs -0 md5sum) >"$ROOT/DEBIAN/md5sums"
find "$ROOT" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

deb="$OUT/${PKG}_${PKGVERSION}_all.deb"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$deb" >/dev/null
echo "$deb"
