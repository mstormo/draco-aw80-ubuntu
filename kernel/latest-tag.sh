#!/usr/bin/env bash
# Print the newest Ubuntu resolute kernel tag, e.g. "Ubuntu-7.0.0-46.46".
#
#   kernel/latest-tag.sh [--series 7.0.0|any] [--verify]
#
# The tags come from `git ls-remote --tags` on Ubuntu's resolute kernel git, and are version-sorted.
# Only plain release tags (Ubuntu-<ver>-<abi>.<upload>, all numeric) count.
#
# --series  Upstream base to follow (default 7.0.0). Resolute's `linux` source package stays on 7.0
#           for the life of the release. The same git also carries tags of the next development
#           series (for example Ubuntu-7.3.0-*, which is "stonking"). Those are not resolute
#           kernels. With "any", every series counts: pass --verify too.
# --verify  Fetch the first line of debian.master/changelog for the candidates, newest first, and
#           print the first one whose distribution is "resolute".
#
# Exit status: 0 and the tag on stdout, non-zero if nothing matched or the remote failed.
set -euo pipefail

GIT_URL=${DRACO_KERNEL_GIT_URL:-https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute}
SERIES=7.0.0
VERIFY=0

die() { echo "latest-tag.sh: error: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
	case "$1" in
	--series) [ $# -ge 2 ] || die "--series needs a value"; SERIES=$2; shift 2 ;;
	--verify) VERIFY=1; shift ;;
	-h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) die "unknown argument: $1" ;;
	esac
done

if [ "$SERIES" = any ]; then
	pattern='^Ubuntu-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.[0-9]+$'
else
	[[ $SERIES =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--series must be like 7.0.0, or 'any'"
	pattern="^Ubuntu-${SERIES//./\\.}-[0-9]+\\.[0-9]+\$"
fi

refs=$(git ls-remote --tags --refs "$GIT_URL" 'Ubuntu-*') || die "git ls-remote $GIT_URL failed"
mapfile -t tags < <(printf '%s\n' "$refs" | sed -n 's#.*refs/tags/##p' | grep -E "$pattern" |
	sed 's/^Ubuntu-//' | sort -V -r | sed 's/^/Ubuntu-/')
[ ${#tags[@]} -gt 0 ] || die "no tag matches series '$SERIES'"

if [ "$VERIFY" -eq 0 ]; then
	echo "${tags[0]}"
	exit 0
fi

base="${GIT_URL%/}/plain/debian.master/changelog"
for t in "${tags[@]}"; do
	first=$(curl -fsSL --max-time 60 "$base?h=$t" 2>/dev/null | head -n 1 || true)
	[ -n "$first" ] || die "could not read debian.master/changelog of $t"
	# e.g. "linux (7.0.0-46.46) resolute; urgency=medium"
	if [[ $first =~ ^linux\ \([^\)]+\)\ resolute\; ]]; then
		echo "$t"
		exit 0
	fi
	echo "latest-tag.sh: skipping $t (${first})" >&2
done
die "no resolute tag found"
