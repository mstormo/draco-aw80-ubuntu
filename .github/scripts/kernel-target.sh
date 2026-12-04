#!/usr/bin/env bash
# CI: decide which Ubuntu kernel tag to build, and whether the APT repository already has it.
#
#   .github/scripts/kernel-target.sh [--tag TAG] [--draco-rev N] [--packages FILE] [--force]
#
# --tag       Ubuntu tag (default: the newest resolute 7.0.0 tag, kernel/latest-tag.sh --series 7.0.0;
#             tags of other series such as Ubuntu-7.3.0-* belong to the next Ubuntu release)
# --draco-rev N  the draco revision N: KERNELRELEASE <ver>-<abi>-draco<N>, version ...+draco<N> (default 1)
# --packages  the published Packages index (missing or empty: nothing is published yet)
# --force     report needed=true even if the package is already published
#
# Prints key=value lines for $GITHUB_OUTPUT:
#   tag, kernelrelease, version, package, patches, needed (true/false)
# The makefile version (e.g. 7.0.14) is read from the tag's Makefile on git.launchpad.net, so no
# clone is needed. The names follow docs/DESIGN.md ("Kernel") and kernel/build.sh.
set -euo pipefail

TOP=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GIT_URL=${DRACO_KERNEL_GIT_URL:-https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute}
TAG=""
DRACO_REV=1
PACKAGES=""
FORCE=0

die() { echo "kernel-target.sh: error: $*" >&2; exit 1; }
need_arg() { [ $# -ge 2 ] || die "$1 needs a value"; }
while [ $# -gt 0 ]; do
	case "$1" in
	--tag) need_arg "$@"; TAG=$2; shift 2 ;;
	--draco-rev) need_arg "$@"; DRACO_REV=$2; shift 2 ;;
	--packages) need_arg "$@"; PACKAGES=$2; shift 2 ;;
	--force) FORCE=1; shift ;;
	-h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) die "unknown argument: $1" ;;
	esac
done
[[ $DRACO_REV =~ ^[1-9][0-9]*$ ]] || die "--draco-rev must be a positive integer (got '$DRACO_REV')"

if [ -z "$TAG" ]; then
	TAG=$("$TOP/kernel/latest-tag.sh" --series 7.0.0)
	echo "newest resolute tag: $TAG" >&2
fi
# Same pattern as kernel/build.sh.
[[ $TAG =~ ^Ubuntu-([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)\.([0-9][0-9A-Za-z.~]*)$ ]] ||
	die "tag '$TAG' does not look like Ubuntu-<ver>-<abi>.<upload>"
ABI=${BASH_REMATCH[2]}
UPLOAD=${BASH_REMATCH[3]}

# The cgit web view is the quick path but returns HTTP 500 during Launchpad hiccups; the git
# protocol is a separate service, so fall back to a shallow fetch of just the tag.
makefile_via_git() {
	local d rc=0
	d=$(mktemp -d)
	git -C "$d" init -q &&
		timeout 300 git -C "$d" fetch -q --depth 1 "$GIT_URL" "refs/tags/$TAG" &&
		timeout 120 git -C "$d" show FETCH_HEAD:Makefile || rc=$?
	rm -rf "$d"
	return $rc
}
makefile=$(curl -fsSL --retry 5 --retry-delay 10 --max-time 60 "${GIT_URL%/}/plain/Makefile?h=$TAG") || {
	echo "kernel-target.sh: cgit failed, reading the Makefile over git instead" >&2
	makefile=$(makefile_via_git)
} || die "could not read the Makefile of $TAG from $GIT_URL (cgit and git both failed)"
field() { printf '%s\n' "$makefile" | sed -n "s/^$1 = *\\([0-9]*\\)\$/\\1/p" | head -n 1; }
MV="$(field VERSION).$(field PATCHLEVEL).$(field SUBLEVEL)"
[[ $MV =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not parse the Makefile version of $TAG (got '$MV')"

KERNELRELEASE="${MV}-${ABI}-draco${DRACO_REV}"   # = kernel/build.sh LOCALVERSION
VERSION="${MV}-${ABI}.${UPLOAD}+draco${DRACO_REV}"
PACKAGE="linux-image-${KERNELRELEASE}"
PATCHES=$(grep -cvE '^[[:space:]]*(#|$)' "$TOP/kernel/patches/series" || true)

published=0
if [ -n "$PACKAGES" ] && [ -s "$PACKAGES" ]; then
	if awk -v p="$PACKAGE" -v v="$VERSION" 'BEGIN { RS = ""; FS = "\n" }
		{
			pk = ""; ve = ""
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^Package: /) pk = substr($i, 10)
				else if ($i ~ /^Version: /) ve = substr($i, 10)
			}
			if (pk == p && ve == v) found = 1
		}
		END { exit !found }' "$PACKAGES"; then
		published=1
	fi
fi
needed=true
if [ "$published" -eq 1 ]; then
	if [ "$FORCE" -eq 1 ]; then
		echo "$PACKAGE $VERSION is already published; building anyway (force)" >&2
	else
		echo "$PACKAGE $VERSION is already published; nothing to do" >&2
		needed=false
	fi
fi

printf '%s\n' "tag=$TAG" "kernelrelease=$KERNELRELEASE" "version=$VERSION" "package=$PACKAGE" \
	"patches=$PATCHES" "needed=$needed"
