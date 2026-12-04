#!/usr/bin/env bash
# Build the draco-aw80-support .deb.
#
#   packaging/build.sh [--out DIR] [--no-test]
#
# Runs the package tests, copies the source to a scratch directory (dpkg-buildpackage writes its
# results next to the source tree), builds with dpkg-buildpackage -b -us -uc, and moves the .deb,
# .buildinfo and .changes to --out (default build/packaging/). Runs lintian when it is installed.
# The APT keyring is taken from apt/draco-aw80.gpg or apt/draco-aw80.asc if present
# (or $DRACO_APT_KEYRING); otherwise the APT source is shipped disabled.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
OUT=$TOP/build/packaging
TEST=1
while [ $# -gt 0 ]; do
	case $1 in
	--out) OUT=${2:?}; shift 2 ;;
	--no-test) TEST=0; shift ;;
	-h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "unknown argument: $1" >&2; exit 1 ;;
	esac
done
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

# Packaging identity for anything that writes changelog entries (dch) or signatures; never the
# global git identity.
export DEBFULLNAME="Marius Storm-Olsen" DEBEMAIL="mstormo@gmail.com"

PKG=draco-aw80-support
SRC=$HERE/$PKG
if [ "$TEST" -eq 1 ]; then
	"$SRC/tests/run-tests.sh"
	"$SRC/tests/crash-tests.sh"
	"$SRC/tests/adversarial-tests.sh"
fi
# tests/maintscript-tests.sh needs root and installs the package: run it in a container on the
# built .deb (see the script's header).

if [ -z "${DRACO_APT_KEYRING:-}" ]; then
	for k in "$TOP/apt/draco-aw80.gpg" "$TOP/apt/draco-aw80.asc"; do
		[ -f "$k" ] && { export DRACO_APT_KEYRING=$k; break; }
	done
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cp -a "$SRC" "$WORK/$PKG"
(cd "$WORK/$PKG" && dpkg-buildpackage -b -us -uc)

for f in "$WORK"/*.deb "$WORK"/*.buildinfo "$WORK"/*.changes; do
	[ -e "$f" ] && mv -f "$f" "$OUT/"
done
DEB=$(ls -t "$OUT"/${PKG}_*_all.deb | head -n 1)
echo "built: $DEB ($(stat -c %s "$DEB") bytes)"
if command -v lintian >/dev/null; then
	lintian --info "$DEB" || true
else
	echo "lintian not installed; skipped"
fi
