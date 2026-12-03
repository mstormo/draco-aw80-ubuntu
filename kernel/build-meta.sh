#!/usr/bin/env bash
# Build the linux-image-draco metapackage. It depends on exactly one linux-image-<KERNELRELEASE>.
#
#   kernel/build-meta.sh --deb linux-image-<KERNELRELEASE>_<pkgversion>_armhf.deb [--out DIR]
#   kernel/build-meta.sh --kernelrelease 7.0.14-44-draco1 --version 7.0.14-44.44+draco1 [--out DIR]
#
# Output: <out>/linux-image-draco_<pkgversion>_armhf.deb
#   Package: linux-image-draco, Version: <pkgversion>, Architecture: armhf,
#   Depends: linux-image-<KERNELRELEASE> (= <pkgversion>)
set -euo pipefail
umask 022   # package files must be 0644/0755 whatever the caller's umask is

KERNEL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OUT_DIR="$(dirname "$KERNEL_DIR")/build/kernel"
IMAGE_DEB=""
KERNELRELEASE=""
PKGVERSION=""

die() { echo "build-meta.sh: error: $*" >&2; exit 1; }
usage() { sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }

while [ $# -gt 0 ]; do
	case "$1" in
	--deb) need_arg "$@"; IMAGE_DEB=$2; shift 2 ;;
	--kernelrelease) need_arg "$@"; KERNELRELEASE=$2; shift 2 ;;
	--version) need_arg "$@"; PKGVERSION=$2; shift 2 ;;
	--out) need_arg "$@"; OUT_DIR=$2; shift 2 ;;
	-h|--help) usage; exit 0 ;;
	*) usage >&2; die "unknown argument: $1" ;;
	esac
done

if [ -n "$IMAGE_DEB" ]; then
	[ -f "$IMAGE_DEB" ] || die "$IMAGE_DEB not found"
	pkg=$(dpkg-deb -f "$IMAGE_DEB" Package)
	arch=$(dpkg-deb -f "$IMAGE_DEB" Architecture)
	PKGVERSION=$(dpkg-deb -f "$IMAGE_DEB" Version)
	[ "$arch" = armhf ] || die "$IMAGE_DEB is for '$arch', not armhf"
	KERNELRELEASE=${pkg#linux-image-}
	[ "$KERNELRELEASE" != "$pkg" ] || die "$IMAGE_DEB is '$pkg', not a linux-image-* package"
fi
[ -n "$KERNELRELEASE" ] && [ -n "$PKGVERSION" ] || { usage >&2; die "need --deb, or --kernelrelease and --version"; }
[[ $KERNELRELEASE =~ ^([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)-draco([1-9][0-9]*)$ ]] ||
	die "KERNELRELEASE '$KERNELRELEASE' is not <makefile-version>-<abi>-draco<N>"
krel_prefix="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}"
krel_rev=${BASH_REMATCH[3]}
[[ $PKGVERSION =~ ^([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)\.[0-9A-Za-z.~]+\+draco([1-9][0-9]*)$ ]] ||
	die "version '$PKGVERSION' is not <makefile-version>-<abi>.<upload>+draco<N>"
# The release and the version must name the same Makefile version, ABI and Draco revision.
[ "${BASH_REMATCH[1]}" = "$krel_prefix" ] && [ "${BASH_REMATCH[2]}" = "$krel_rev" ] ||
	die "KERNELRELEASE '$KERNELRELEASE' and version '$PKGVERSION' do not match"

mkdir -p "$OUT_DIR"
OUT_DIR=$(cd "$OUT_DIR" && pwd)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ROOT="$STAGE/linux-image-draco"
mkdir -p "$ROOT/DEBIAN" "$ROOT/usr/share/doc/linux-image-draco"

cat >"$ROOT/DEBIAN/control" <<EOF
Package: linux-image-draco
Version: $PKGVERSION
Architecture: armhf
Maintainer: ${DEBFULLNAME:-Marius Storm-Olsen} <${DEBEMAIL:-mstormo@gmail.com}>
Section: kernel
Priority: optional
Depends: linux-image-$KERNELRELEASE (= $PKGVERSION)
Description: Linux kernel for the Tronsmart Draco AW80 (metapackage)
 This package always depends on the newest Draco AW80 kernel image, so
 installing it keeps the board on the current kernel.
 .
 Current kernel: linux-image-$KERNELRELEASE ($PKGVERSION), an Ubuntu
 resolute kernel with the Allwinner A80 / Draco AW80 patch series.
EOF

cat >"$ROOT/usr/share/doc/linux-image-draco/copyright" <<'EOF'
This metapackage contains no software. The kernel it depends on is
licensed under the GNU General Public License, version 2 (see
/usr/share/common-licenses/GPL-2).
EOF

out="$OUT_DIR/linux-image-draco_${PKGVERSION}_armhf.deb"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$out" >/dev/null
echo "$out"
