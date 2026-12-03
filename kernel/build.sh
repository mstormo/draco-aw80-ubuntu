#!/usr/bin/env bash
# Build the Draco AW80 kernel packages from an Ubuntu resolute kernel tag.
#
#   kernel/build.sh [--tag Ubuntu-7.0.0-44.44] [--draco-rev N] [--out DIR] [--jobs N] [--src DIR]
#                   [--work DIR] [--base-config FILE] [--config-only]
#
# Steps: fetch the tag (shallow) -> git am patches/series -> export Ubuntu's armhf generic config
# from the tag's annotations -> merge config/draco.config -> olddefconfig -> check that every
# fragment symbol kept its value -> cross `make bindeb-pkg` -> copy the image .deb, DTB and config
# to --out -> build the linux-image-draco metapackage (build-meta.sh).
#
# Versioning (docs/DESIGN.md, "Kernel"):
#   KERNELRELEASE   = <makefile-version>-<abi>-draco<N>           e.g. 7.0.14-44-draco1
#   package version = <makefile-version>-<abi>.<upload>+draco<N>  e.g. 7.0.14-44.44+draco1
set -euo pipefail

KERNEL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(dirname "$KERNEL_DIR")
GIT_URL=${DRACO_KERNEL_GIT_URL:-https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute}
DTB_NAME=sun9i-a80-tronsmart-draco.dtb

TAG=""
DRACO_REV=1
OUT_DIR="$REPO_DIR/build/kernel"
JOBS=$(nproc)
SRC_DIR="$REPO_DIR/build/cache/kernel/linux-resolute"
WORK_DIR="$REPO_DIR/build/cache/kernel/work"
BASE_CONFIG=""
CONFIG_ONLY=0
CHECK_DEPS_ONLY=0

usage() {
	cat <<'EOF'
usage: kernel/build.sh [options]

  --tag TAG            Ubuntu kernel tag, e.g. Ubuntu-7.0.0-44.44 (default: newest, see latest-tag.sh)
  --draco-rev N        Draco revision N: KERNELRELEASE <ver>-<abi>-draco<N>, version <ver>-<abi>.<upload>+draco<N> (default 1)
  --out DIR            where the .debs, DTB and config go (default: build/kernel)
  --jobs N             parallel make jobs (default: nproc)
  --src DIR            kernel git checkout, reused across runs (default: build/cache/kernel/linux-resolute)
  --work DIR           object tree and intermediate files (default: build/cache/kernel/work)
  --base-config FILE   use FILE as the Ubuntu armhf generic config instead of exporting it
                       from the tag's debian.master/config/annotations
  --config-only        stop after the config has been generated and verified
  --check-deps         only check that every build dependency is installed (runs first anyway)
  -h, --help           this text

Environment: DEBFULLNAME / DEBEMAIL set the package Maintainer field.
EOF
}

die() { echo "build.sh: error: $*" >&2; exit 1; }
log() { printf '\n==> %s\n' "$*"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }

while [ $# -gt 0 ]; do
	case "$1" in
	--tag) need_arg "$@"; TAG=$2; shift 2 ;;
	--draco-rev) need_arg "$@"; DRACO_REV=$2; shift 2 ;;
	--out) need_arg "$@"; OUT_DIR=$2; shift 2 ;;
	--jobs) need_arg "$@"; JOBS=$2; shift 2 ;;
	--src) need_arg "$@"; SRC_DIR=$2; shift 2 ;;
	--work) need_arg "$@"; WORK_DIR=$2; shift 2 ;;
	--base-config) need_arg "$@"; BASE_CONFIG=$2; shift 2 ;;
	--config-only) CONFIG_ONLY=1; shift ;;
	--check-deps) CHECK_DEPS_ONLY=1; shift ;;
	-h|--help) usage; exit 0 ;;
	*) usage >&2; die "unknown argument: $1" ;;
	esac
done

[[ $DRACO_REV =~ ^[1-9][0-9]*$ ]] || die "--draco-rev must be a positive integer (got '$DRACO_REV')"
[[ $JOBS =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer (got '$JOBS')"

# --- 0. preflight: every host tool, header and library the build needs ------------------------
# A missing tool must fail here, in seconds, not an hour into the compile (gawk, for example, is
# first needed by `GEN modules.builtin.ranges` at the very end of vmlinux; mawk does not work there).
preflight() {
	local -a missing=()
	local tool pkg hdr
	# tool:package (package = what to install on Ubuntu 26.04; all are in kernel/deps.txt)
	local -a tools=(
		git:git make:make gcc:gcc perl:perl python3:python3 sha256sum:coreutils
		arm-linux-gnueabihf-gcc:gcc-arm-linux-gnueabihf arm-linux-gnueabihf-ld:binutils-arm-linux-gnueabihf
		bc:bc bison:bison flex:flex gawk:gawk openssl:openssl rsync:rsync depmod:kmod cpio:cpio
		tar:tar gzip:gzip xz:xz-utils zstd:zstd
		dpkg-deb:dpkg dpkg-buildpackage:dpkg-dev dpkg-architecture:dpkg-dev dpkg-source:dpkg-dev
		dh:debhelper fakeroot:fakeroot pahole:dwarves
	)
	for tool in "${tools[@]}"; do
		pkg=${tool#*:}
		tool=${tool%%:*}
		command -v "$tool" >/dev/null 2>&1 || missing+=("$tool (package $pkg)")
	done
	# Host headers for the kernel's own build tools (objtool, sign-file, extract-cert, ...).
	for hdr in gelf.h:libelf-dev elfutils/libdw.h:libdw-dev openssl/opensslv.h:libssl-dev; do
		pkg=${hdr#*:}
		hdr=${hdr%%:*}
		if command -v gcc >/dev/null 2>&1 &&
			! printf '#include <%s>\n' "$hdr" | gcc -E -x c - >/dev/null 2>&1; then
			missing+=("<$hdr> (package $pkg)")
		fi
	done
	# The armhf C library: without it Kconfig sees CC_CAN_LINK=n and the config differs from the
	# verified one.
	if command -v arm-linux-gnueabihf-gcc >/dev/null 2>&1 &&
		[[ $(arm-linux-gnueabihf-gcc -print-file-name=crt1.o) != /* ]]; then
		missing+=("armhf crt1.o (package libc6-dev-armhf-cross)")
	fi
	# Kconfig probes for lxml (DRM_MSM_VALIDATE_XML); keep the config the same on every host.
	if command -v python3 >/dev/null 2>&1 && ! python3 -c 'import lxml' >/dev/null 2>&1; then
		missing+=("python3 lxml (package python3-lxml)")
	fi
	if [ ${#missing[@]} -gt 0 ]; then
		printf 'build.sh: missing build dependencies:\n' >&2
		printf '  - %s\n' "${missing[@]}" >&2
		die "install them with: apt-get install --no-install-recommends \$(grep -v '^#' kernel/deps.txt)"
	fi
	echo "Preflight: all build dependencies present."
}
preflight
[ "$CHECK_DEPS_ONLY" -eq 0 ] || exit 0

if [ -z "$TAG" ]; then
	TAG=$("$KERNEL_DIR/latest-tag.sh")
	echo "No --tag given; newest Ubuntu tag is $TAG"
fi
# Ubuntu-<ver>-<abi>.<upload>, e.g. Ubuntu-7.0.0-44.44
[[ $TAG =~ ^Ubuntu-([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)\.([0-9][0-9A-Za-z.~]*)$ ]] ||
	die "tag '$TAG' does not look like Ubuntu-<ver>-<abi>.<upload>"
UBUNTU_VER=${BASH_REMATCH[1]}
ABI=${BASH_REMATCH[2]}
UPLOAD=${BASH_REMATCH[3]}

mkdir -p "$OUT_DIR" "$WORK_DIR" "$(dirname "$SRC_DIR")"
OUT_DIR=$(cd "$OUT_DIR" && pwd)
WORK_DIR=$(cd "$WORK_DIR" && pwd)
SRC_DIR=$(cd "$(dirname "$SRC_DIR")" && pwd)/$(basename "$SRC_DIR")
OBJ_DIR="$WORK_DIR/obj"   # bindeb-pkg writes its .debs to the parent of the object tree ($WORK_DIR)
mkdir -p "$OBJ_DIR"

# Fixed identities: nothing from the build host ends up in the packages or in `uname -v`.
# (git am keeps each patch's own author; only the committer comes from here.)
export GIT_COMMITTER_NAME="Marius Storm-Olsen" GIT_COMMITTER_EMAIL="mstormo@gmail.com"
export DEBFULLNAME="${DEBFULLNAME:-Marius Storm-Olsen}"
export DEBEMAIL="${DEBEMAIL:-mstormo@gmail.com}"
export KBUILD_BUILD_USER=draco KBUILD_BUILD_HOST=draco-aw80-ubuntu
export KBUILD_BUILD_VERSION="${UPLOAD}+draco${DRACO_REV}"

# --- 1. source --------------------------------------------------------------------------------
log "Source: $TAG -> $SRC_DIR"
# safe.directory: the cache may belong to another uid (CI containers run as root).
sgit() { git -c safe.directory="$SRC_DIR" -C "$SRC_DIR" "$@"; }
if [ ! -d "$SRC_DIR/.git" ]; then
	git init -q "$SRC_DIR"
	sgit remote add origin "$GIT_URL"
else
	sgit remote set-url origin "$GIT_URL" 2>/dev/null ||
		sgit remote add origin "$GIT_URL"
fi
if ! sgit rev-parse -q --verify "refs/tags/$TAG^{commit}" >/dev/null; then
	sgit fetch --depth 1 --no-tags origin "+refs/tags/$TAG:refs/tags/$TAG"
fi
TAG_COMMIT=$(sgit rev-parse "refs/tags/$TAG^{commit}")
SOURCE_DATE_EPOCH=$(sgit log -1 --format=%ct "$TAG_COMMIT")
export SOURCE_DATE_EPOCH
KBUILD_BUILD_TIMESTAMP=$(date -u -d "@$SOURCE_DATE_EPOCH" '+%a %b %e %H:%M:%S UTC %Y')
export KBUILD_BUILD_TIMESTAMP
export GIT_COMMITTER_DATE="@$SOURCE_DATE_EPOCH +0000"

# --- 2. patches -------------------------------------------------------------------------------
PATCH_DIR="$KERNEL_DIR/patches"
mapfile -t PATCHES < <(grep -vE '^[[:space:]]*(#|$)' "$PATCH_DIR/series")
[ ${#PATCHES[@]} -gt 0 ] || die "patches/series is empty"
PATCH_FILES=()
for p in "${PATCHES[@]}"; do
	[ -f "$PATCH_DIR/$p" ] || die "patches/series lists '$p', which does not exist"
	PATCH_FILES+=("$PATCH_DIR/$p")
done
SERIES_HASH=$( (cd "$PATCH_DIR" && cat series "${PATCHES[@]}") | sha256sum | cut -d' ' -f1)
STAMP="$SRC_DIR/.git/draco-series.stamp"
WANT_STAMP="$TAG $TAG_COMMIT $SERIES_HASH"

if [ -f "$STAMP" ] && [ "$(sed -n 1p "$STAMP")" = "$WANT_STAMP" ] &&
	[ "$(sgit rev-parse HEAD 2>/dev/null)" = "$(sed -n 2p "$STAMP")" ] &&
	[ -z "$(sgit status --porcelain --untracked-files=normal)" ]; then
	log "Patches: ${#PATCHES[@]} already applied on $TAG (tree unchanged), skipping git am"
else
	log "Patches: applying ${#PATCHES[@]} patches from patches/series"
	rm -f "$STAMP"
	if [ -d "$SRC_DIR/.git/rebase-apply" ]; then
		sgit am --abort || true
	fi
	sgit checkout -q -f -B draco "$TAG_COMMIT"
	sgit clean -q -fdx
	if ! sgit am -q --whitespace=nowarn "${PATCH_FILES[@]}"; then
		failed=$(sgit am --show-current-patch=raw 2>/dev/null | sed -n 's/^Subject: //p' | head -1 || true)
		sgit am --abort || true
		die "the patch series does not apply to $TAG (stopped at: ${failed:-unknown}).
See 'Rebasing the patches' in kernel/README.md."
	fi
	printf '%s\n%s\n' "$WANT_STAMP" "$(sgit rev-parse HEAD)" >"$STAMP"
fi

KMAKE=(make -C "$SRC_DIR" O="$OBJ_DIR" ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-)
MAKEFILE_VERSION=$(make -s --no-print-directory -C "$SRC_DIR" kernelversion)
[[ $MAKEFILE_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected Makefile version '$MAKEFILE_VERSION'"
# N is part of the release, so every rebuild is a new kernel that installs next to the old one
# (the on-box trial/fallback logic is keyed by KERNELRELEASE).
LOCALVERSION="-${ABI}-draco${DRACO_REV}"
KERNELRELEASE="${MAKEFILE_VERSION}${LOCALVERSION}"
PKGVERSION="${MAKEFILE_VERSION}-${ABI}.${UPLOAD}+draco${DRACO_REV}"
echo "Makefile version $MAKEFILE_VERSION, Ubuntu $UBUNTU_VER-$ABI.$UPLOAD"
echo "KERNELRELEASE    $KERNELRELEASE"
echo "package version  $PKGVERSION"

# --- 3. config --------------------------------------------------------------------------------
UBUNTU_CONFIG="$WORK_DIR/ubuntu-armhf-generic.config"
if [ -n "$BASE_CONFIG" ]; then
	log "Config: Ubuntu armhf generic base from $BASE_CONFIG"
	cp "$BASE_CONFIG" "$UBUNTU_CONFIG"
else
	log "Config: exporting Ubuntu's armhf generic config from $TAG's annotations"
	(cd "$SRC_DIR" && PYTHONDONTWRITEBYTECODE=1 python3 debian/scripts/misc/annotations \
		--file debian.master/config/annotations --arch armhf --flavour generic --export) \
		>"$UBUNTU_CONFIG"
fi
grep -qx 'CONFIG_ARM=y' "$UBUNTU_CONFIG" && grep -qx 'CONFIG_ARCH_MULTI_V7=y' "$UBUNTU_CONFIG" &&
	[ "$(grep -cE '^(CONFIG_|# CONFIG_)' "$UBUNTU_CONFIG")" -gt 5000 ] ||
	die "$UBUNTU_CONFIG does not look like a full armhf config"

FRAGMENT="$KERNEL_DIR/config/draco.config"
(cd "$SRC_DIR" && ARCH=arm scripts/kconfig/merge_config.sh -m -O "$OBJ_DIR" "$UBUNTU_CONFIG" "$FRAGMENT")
# Ubuntu's debian/rules sets this string; ours names the Draco package version instead.
"$SRC_DIR/scripts/config" --file "$OBJ_DIR/.config" \
	--set-str VERSION_SIGNATURE "Ubuntu ${UBUNTU_VER}-${ABI}.${UPLOAD}+draco${DRACO_REV}-draco ${MAKEFILE_VERSION}"
"${KMAKE[@]}" -s olddefconfig

# Every symbol in the fragment must have kept its value. "is not set" may also mean "absent"
# (dependencies off), but only for a symbol that still exists in Kconfig.
log "Config: verifying $(grep -cE '^(CONFIG_|# CONFIG_)' "$FRAGMENT") fragment entries"
verify_out=$(awk '
	function parse(line, arr,   s, f) {
		if (match(line, /^CONFIG_[A-Za-z0-9_]+=/)) {
			s = substr(line, 1, RLENGTH - 1); arr[s] = substr(line, RLENGTH + 1); return s
		}
		if (line ~ /^# CONFIG_[A-Za-z0-9_]+ is not set$/) {
			split(line, f, " "); arr[f[2]] = "n"; return f[2]
		}
		return ""
	}
	FNR == NR { s = parse($0, want); if (s != "" && !(s in seen)) { seen[s] = 1; order[++n] = s }; next }
	{ parse($0, got) }
	END {
		for (i = 1; i <= n; i++) {
			s = order[i]
			if (s in got) { if (got[s] != want[s]) printf "MISMATCH %s want=%s got=%s\n", s, want[s], got[s] }
			else if (want[s] == "n") printf "ABSENT %s\n", s
			else printf "MISMATCH %s want=%s got=(absent)\n", s, want[s]
		}
	}' "$FRAGMENT" "$OBJ_DIR/.config")
bad=0
while IFS= read -r line; do
	[ -n "$line" ] || continue
	case "$line" in
	ABSENT\ *)
		sym=${line#ABSENT CONFIG_}
		if ! grep -rqE "^[[:space:]]*(menu)?config[[:space:]]+${sym}[[:space:]]*$" \
			--include='Kconfig*' "$SRC_DIR"; then
			echo "UNKNOWN CONFIG_$sym (not defined in any Kconfig; renamed or removed?)" >&2
			bad=$((bad + 1))
		fi
		;;
	*) echo "$line" >&2; bad=$((bad + 1)) ;;
	esac
done <<<"$verify_out"
[ "$bad" -eq 0 ] || die "$bad config fragment entries did not stick after olddefconfig (see above)"
echo "All fragment entries verified."
cp "$OBJ_DIR/.config" "$WORK_DIR/config-$KERNELRELEASE"

if [ "$CONFIG_ONLY" -eq 1 ]; then
	cp "$OBJ_DIR/.config" "$OUT_DIR/config-$KERNELRELEASE"
	log "Done (--config-only): $OUT_DIR/config-$KERNELRELEASE"
	exit 0
fi

# --- 4. build ---------------------------------------------------------------------------------
log "Build: make bindeb-pkg -j$JOBS (log: $WORK_DIR/build.log)"
rm -f "$WORK_DIR"/*.deb "$WORK_DIR"/*.buildinfo "$WORK_DIR"/*.changes
export DEB_BUILD_PROFILES=pkg.linux-upstream.nokernelheaders
export KDEB_CHANGELOG_DIST=resolute
start=$(date +%s)
"${KMAKE[@]}" -j"$JOBS" LOCALVERSION="$LOCALVERSION" KDEB_PKGVERSION="$PKGVERSION" \
	DEB_BUILD_PROFILES="$DEB_BUILD_PROFILES" bindeb-pkg 2>&1 | tee "$WORK_DIR/build.log"
echo "Build took $(( ($(date +%s) - start) / 60 )) min."

got_release=$(cat "$OBJ_DIR/include/config/kernel.release")
[ "$got_release" = "$KERNELRELEASE" ] || die "kernel.release is '$got_release', expected '$KERNELRELEASE'"

# --- 5. collect -------------------------------------------------------------------------------
IMAGE_DEB="$WORK_DIR/linux-image-${KERNELRELEASE}_${PKGVERSION}_armhf.deb"
[ -f "$IMAGE_DEB" ] || die "bindeb-pkg did not produce $(basename "$IMAGE_DEB")"
# (no grep -q here: it stops reading early, and pipefail would then report dpkg-deb's SIGPIPE)
dpkg-deb -c "$IMAGE_DEB" | grep "/usr/lib/linux-image-${KERNELRELEASE}/${DTB_NAME}\$" >/dev/null ||
	die "$DTB_NAME is missing from $(basename "$IMAGE_DEB")"
DTB_PATH=$(find "$OBJ_DIR/arch/arm/boot/dts" -name "$DTB_NAME" -print -quit)
[ -n "$DTB_PATH" ] || die "$DTB_NAME was not built"

log "Collect: $OUT_DIR"
cp "$IMAGE_DEB" "$OUT_DIR/"
cp "$DTB_PATH" "$OUT_DIR/$DTB_NAME"
cp "$OBJ_DIR/.config" "$OUT_DIR/config-$KERNELRELEASE"
# bindeb-pkg also makes linux-libc-dev. It is left in $WORK_DIR on purpose: its version sorts above
# Ubuntu's own linux-libc-dev, so publishing it would replace the distribution's package.
"$KERNEL_DIR/build-meta.sh" --deb "$IMAGE_DEB" --out "$OUT_DIR"

log "Done"
(cd "$OUT_DIR" && ls -l "linux-image-${KERNELRELEASE}_${PKGVERSION}_armhf.deb" \
	"linux-image-draco_${PKGVERSION}_armhf.deb" "$DTB_NAME" "config-$KERNELRELEASE")
