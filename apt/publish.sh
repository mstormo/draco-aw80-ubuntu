#!/usr/bin/env bash
# Publish .deb packages to the project's flat APT repository.
#
#   apt/publish.sh [options] DEB_OR_DIR...
#   apt/publish.sh --local DIR [options] DEB_OR_DIR...
#
# The repository is the GitHub release with tag "apt" (docs/DESIGN.md, "APT repository"); every
# file of the repository is an asset of that release. Without --local the script talks to GitHub
# with `gh` (GH_TOKEN, --repo or $GITHUB_REPOSITORY) and creates the release if it is missing.
# With --local DIR, the directory DIR plays the part of the release (testing; no network).
#
# 1. Read the asset list and the published Packages (old .debs are never downloaded).
# 2. Copy the new .debs under normalised names, <pkg>_<version>_<arch>.deb with every character
#    outside [A-Za-z0-9._-] turned into "." (GitHub renames assets with other characters), so the
#    Filename in Packages ("./<asset>") is exactly the asset name.
# 3. Scan them, merge with the published index and prune (apt/repo-index.py): newest
#    --keep-kernels linux-image-<rel>-draco, newest linux-image-draco, draco-aw80-support and
#    u-boot-draco-aw80. linux-libc-dev and foreign packages are refused.
# 4. Write Packages, Packages.gz, Release (apt-ftparchive), InRelease and Release.gpg, signed with
#    APT_SIGNING_KEY in a temporary GNUPGHOME, and check the signatures with gpgv.
# 5. Upload the new .debs, check that every Filename in the index is now a complete asset, then
#    upload Packages.gz, Packages, Release, Release.gpg and InRelease together in one call, then
#    delete the .debs the index no longer references.
#
# Options:
#   --repo OWNER/NAME   GitHub repository (default: $GITHUB_REPOSITORY)
#   --tag TAG           release tag (default: apt)
#   --local DIR         publish into DIR instead of a GitHub release
#   --keep-kernels N    linux-image-<ver>-<abi>-draco<N> packages to keep (default: 3)
#   --replace           allow a new build of a Package/Version that is already published
#   --allow-missing-index  start a new index although the release has .debs but no Packages
#                       (those .debs are then deleted); without it, that is an error
#   --fingerprint FPR   the signing key must have this primary fingerprint
#                       (default: apt/FINGERPRINT for GitHub, none for --local)
#   --dry-run           build and sign the index, print the plan, change nothing
#   --work DIR          keep the work files (index, plan; never key material) in DIR, which must
#                       be new, empty, or a --work directory of an earlier run
#
# Environment: APT_SIGNING_KEY (ASCII-armored private key, required), APT_SIGNING_PASSPHRASE
# (optional), GH_TOKEN (GitHub mode). The key is imported into a private temporary GNUPGHOME that
# is deleted, with its gpg-agent stopped, as soon as the index is signed and on any exit.
set -euo pipefail
umask 022

APT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ORIGIN=draco-aw80-ubuntu
REPO=${GITHUB_REPOSITORY:-}
TAG=apt
LOCAL=""
KEEP_KERNELS=3
REPLACE=0
ALLOW_MISSING_INDEX=0
FPR=""
FPR_SET=0
DRY_RUN=0
WORK=""
INPUTS=()

die() { echo "publish.sh: error: $*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }
need_arg() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"; }
usage() { sed -n '2,41p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
	case "$1" in
	--repo) need_arg "$@"; REPO=$2; shift 2 ;;
	--tag) need_arg "$@"; TAG=$2; shift 2 ;;
	--local) need_arg "$@"; LOCAL=$2; shift 2 ;;
	--keep-kernels) need_arg "$@"; KEEP_KERNELS=$2; shift 2 ;;
	--replace) REPLACE=1; shift ;;
	--allow-missing-index) ALLOW_MISSING_INDEX=1; shift ;;
	--fingerprint) need_arg "$@"; FPR=$2; FPR_SET=1; shift 2 ;;
	--dry-run) DRY_RUN=1; shift ;;
	--work) need_arg "$@"; WORK=$2; shift 2 ;;
	-h|--help) usage; exit 0 ;;
	-*) usage >&2; die "unknown option: $1" ;;
	*) INPUTS+=("$1"); shift ;;
	esac
done

[ ${#INPUTS[@]} -gt 0 ] || { usage >&2; die "no .deb files or directories given"; }
[[ $KEEP_KERNELS =~ ^[1-9][0-9]*$ ]] || die "--keep-kernels must be a positive integer"
[ -n "${APT_SIGNING_KEY:-}" ] || die "APT_SIGNING_KEY is not set (ASCII-armored private key)"
for tool in apt-ftparchive dpkg-deb dpkg gpg gpgv gzip python3 sha256sum; do
	command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool (apt-utils, dpkg, gnupg, gpgv, python3)"
done
if [ -n "$LOCAL" ]; then
	mkdir -p "$LOCAL"
	LOCAL=$(cd "$LOCAL" && pwd)
else
	command -v gh >/dev/null 2>&1 || die "missing tool: gh"
	[ -n "$REPO" ] || die "no repository: pass --repo OWNER/NAME or set GITHUB_REPOSITORY"
	if [ "$FPR_SET" -eq 0 ] && [ -f "$APT_DIR/FINGERPRINT" ]; then
		FPR=$(tr -d ' \n' <"$APT_DIR/FINGERPRINT")
	fi
fi

# The secret key lives only in GNUPG_DIR, a private temporary directory that is never under
# --work; it is removed (after stopping its gpg-agent) on every exit, including errors and signals.
# The passphrase is handed to gpg through a pipe, never written to a file.
GNUPG_DIR=""
KEEP_WORK=0
OWNED_WORK=""   # only a directory this script made with mktemp is ever deleted
cleanup() {
	if [ -n "$GNUPG_DIR" ] && [ -d "$GNUPG_DIR" ]; then
		gpgconf --homedir "$GNUPG_DIR" --kill all >/dev/null 2>&1 || true
		rm -rf "$GNUPG_DIR"
	fi
	if [ -n "$OWNED_WORK" ]; then
		rm -rf "$OWNED_WORK"
	fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# --work DIR: a new or empty directory is marked with WORK_MARKER. A non-empty directory is reused
# only if it carries the marker, and then only the script's own entries in it are replaced. The
# directory itself is never deleted.
WORK_MARKER=.draco-apt-publish-work
WORK_ENTRIES=(new index assets assets.after Packages.old Packages.new plan pubring.gpg Release)
if [ -n "$WORK" ]; then
	if [ -e "$WORK" ] && [ ! -d "$WORK" ]; then
		die "--work $WORK exists and is not a directory"
	fi
	mkdir -p "$WORK"
	WORK=$(cd "$WORK" && pwd)
	if [ -n "$(ls -A "$WORK")" ] && [ ! -f "$WORK/$WORK_MARKER" ]; then
		die "--work $WORK is not empty and was not created by publish.sh (no $WORK_MARKER); use a new directory"
	fi
	for e in "${WORK_ENTRIES[@]}"; do rm -rf "${WORK:?}/$e"; done
	echo "work directory of apt/publish.sh; its contents are replaced on every run" >"$WORK/$WORK_MARKER"
	KEEP_WORK=1
else
	WORK=$(mktemp -d)
	OWNED_WORK=$WORK
fi
mkdir -p "$WORK/new" "$WORK/index"

# --- backend: a GitHub release, or a local directory --------------------------------------------
ghr() { gh release "$@" --repo "$REPO"; }
release_body() {
	cat <<EOF
Flat APT repository for Ubuntu 26.04 (resolute) on the Tronsmart Draco AW80 (armhf).
The assets of this release are the repository. CI updates them; do not edit them by hand.

\`/etc/apt/sources.list.d/draco-aw80.sources\`:

\`\`\`
Types: deb
URIs: https://github.com/${REPO}/releases/download/${TAG}
Suites: ./
Signed-By: /usr/share/keyrings/draco-aw80.gpg
\`\`\`

The keyring is \`apt/draco-aw80.gpg\` from this repository (fingerprint in \`apt/FINGERPRINT\`).
The \`draco-aw80-support\` package installs both. See \`docs/ci.md\`.
EOF
}

# Writes "<name>\t<state>" lines for every asset.
be_assets() {
	if [ -n "$LOCAL" ]; then
		find "$LOCAL" -maxdepth 1 -type f -printf '%f\tuploaded\n' | sort
		return
	fi
	local err
	err=$(mktemp)
	if ! ghr view "$TAG" --json assets \
		--jq '.assets[] | [.name, .state] | @tsv' 2>"$err"; then
		if grep -qi 'release not found' "$err"; then
			rm -f "$err"
			return 3
		fi
		cat "$err" >&2
		rm -f "$err"
		die "could not read release '$TAG' of $REPO"
	fi
	rm -f "$err"
}

be_fetch() { # name dest
	if [ -n "$LOCAL" ]; then
		cp "$LOCAL/$1" "$2"
	else
		local d
		d=$(mktemp -d)
		ghr download "$TAG" --pattern "$1" --dir "$d"
		mv "$d/$1" "$2"
		rmdir "$d"
	fi
}

be_upload() { # file... (replaces assets of the same name)
	if [ -n "$LOCAL" ]; then
		local f
		# copy everything first, then rename into place in argument order (each rename is atomic)
		for f in "$@"; do cp "$f" "$LOCAL/.$(basename "$f").tmp"; done
		for f in "$@"; do mv -f "$LOCAL/.$(basename "$f").tmp" "$LOCAL/$(basename "$f")"; done
	else
		ghr upload "$TAG" --clobber "$@"
	fi
}

be_delete() { # name
	if [ -n "$LOCAL" ]; then
		rm -f "$LOCAL/$1"
	else
		ghr delete-asset "$TAG" "$1" --yes
	fi
}

# --- 1. current state ---------------------------------------------------------------------------
log "Repository: ${LOCAL:-github.com/$REPO, release $TAG}"
rc=0
RELEASE_MISSING=0
be_assets >"$WORK/assets" || rc=$?
if [ "$rc" -eq 3 ]; then
	echo "Release $TAG does not exist yet; it is created right before the upload."
	RELEASE_MISSING=1
	: >"$WORK/assets"
elif [ "$rc" -ne 0 ]; then
	die "could not list the assets"
fi
if grep -q $'^Packages\tuploaded$' "$WORK/assets"; then
	be_fetch Packages "$WORK/Packages.old"
	echo "Published index: $(grep -c '^Package:' "$WORK/Packages.old" || true) packages"
else
	: >"$WORK/Packages.old"
	echo "Published index: none"
	ndebs=$(grep -c $'\\.deb\t' "$WORK/assets" || true)
	if [ "$ndebs" -gt 0 ] && [ "$ALLOW_MISSING_INDEX" -eq 0 ]; then
		die "the release has $ndebs .deb assets but no complete Packages; a new index would delete them.
Check the release by hand, or pass --allow-missing-index to start over."
	fi
fi

# --- 2. new packages under normalised names -------------------------------------------------------
DEBS=()
for in in "${INPUTS[@]}"; do
	if [ -d "$in" ]; then
		while IFS= read -r -d '' f; do DEBS+=("$f"); done \
			< <(find "$in" -maxdepth 1 -type f -name '*.deb' -print0 | sort -z)
	elif [ -f "$in" ]; then
		DEBS+=("$in")
	else
		die "$in: no such file or directory"
	fi
done
[ ${#DEBS[@]} -gt 0 ] || die "no .deb files in: ${INPUTS[*]}"

for deb in "${DEBS[@]}"; do
	pkg=$(dpkg-deb -f "$deb" Package) || die "$deb is not a .deb"
	ver=$(dpkg-deb -f "$deb" Version)
	arch=$(dpkg-deb -f "$deb" Architecture)
	[ "$pkg" != linux-libc-dev ] || die "$deb: linux-libc-dev must never be published"
	name="${pkg}_${ver#*:}_${arch}.deb"
	name=$(printf '%s' "$name" | LC_ALL=C tr -c 'A-Za-z0-9._-' '.')
	if [ -e "$WORK/new/$name" ]; then
		cmp -s "$deb" "$WORK/new/$name" || die "two different inputs map to $name"
		continue
	fi
	cp "$deb" "$WORK/new/$name"
	echo "  $(basename "$deb") -> $name"
done

(cd "$WORK/new" && apt-ftparchive packages .) >"$WORK/Packages.new"

# --- 3. merge and prune -----------------------------------------------------------------------------
replace=()
[ "$REPLACE" -eq 0 ] || replace=(--replace)
python3 "$APT_DIR/repo-index.py" --old "$WORK/Packages.old" --new "$WORK/Packages.new" \
	--assets "$WORK/assets" --keep-kernels "$KEEP_KERNELS" "${replace[@]}" \
	--out "$WORK/index/Packages" --plan "$WORK/plan"
log "Plan"
sed 's/^/  /' "$WORK/plan"

# --- 4. index and signatures --------------------------------------------------------------------------
gzip -9n -c "$WORK/index/Packages" >"$WORK/index/Packages.gz"
(cd "$WORK/index" && apt-ftparchive \
	-o APT::FTPArchive::Release::Origin="$ORIGIN" \
	-o APT::FTPArchive::Release::Label="$ORIGIN" \
	-o APT::FTPArchive::Release::Architectures="armhf all" \
	-o APT::FTPArchive::Release::Description="Tronsmart Draco AW80 packages for Ubuntu 26.04 (resolute)" \
	release .) >"$WORK/Release"
mv "$WORK/Release" "$WORK/index/Release"

GNUPG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/publish-gnupg.XXXXXX")
chmod 700 "$GNUPG_DIR"
export GNUPGHOME="$GNUPG_DIR"
printf '%s\n' "$APT_SIGNING_KEY" | gpg --batch --quiet --import 2>/dev/null ||
	die "APT_SIGNING_KEY could not be imported"
mapfile -t secret_fprs < <(gpg --batch --with-colons --list-secret-keys |
	awk -F: '$1 == "sec" { want = 1; next } want && $1 == "fpr" { print $10; want = 0 }')
[ ${#secret_fprs[@]} -eq 1 ] || die "APT_SIGNING_KEY must hold exactly one secret key (found ${#secret_fprs[@]})"
KEY=${secret_fprs[0]}
if [ -n "$FPR" ] && [ "${FPR^^}" != "$KEY" ]; then
	die "APT_SIGNING_KEY is $KEY, but the repository's key is $FPR (apt/FINGERPRINT)"
fi
echo "Signing key: $KEY"
sign() {
	local cmd=(gpg --batch --yes --quiet --local-user "$KEY" --digest-algo SHA512)
	if [ -n "${APT_SIGNING_PASSPHRASE:-}" ]; then
		"${cmd[@]}" --pinentry-mode loopback --passphrase-fd 3 "$@" 3< <(printf '%s' "$APT_SIGNING_PASSPHRASE")
	else
		"${cmd[@]}" "$@"
	fi
}
sign --clearsign --output "$WORK/index/InRelease" "$WORK/index/Release"
sign --armor --detach-sign --output "$WORK/index/Release.gpg" "$WORK/index/Release"
gpg --batch --quiet --export "$KEY" >"$WORK/pubring.gpg"
gpgv --quiet --keyring "$WORK/pubring.gpg" "$WORK/index/InRelease" 2>/dev/null ||
	die "InRelease does not verify"
gpgv --quiet --keyring "$WORK/pubring.gpg" "$WORK/index/Release.gpg" "$WORK/index/Release" 2>/dev/null ||
	die "Release.gpg does not verify"
echo "Index: $(grep -c '^Package:' "$WORK/index/Packages") packages, signed and verified"
# Signing is done: drop the secret key now rather than at exit.
gpgconf --homedir "$GNUPG_DIR" --kill all >/dev/null 2>&1 || true
rm -rf "$GNUPG_DIR"
GNUPG_DIR=""
unset GNUPGHOME

if [ "$DRY_RUN" -eq 1 ]; then
	if [ "$KEEP_WORK" -eq 1 ]; then
		log "Dry run: nothing uploaded (index and plan in $WORK)"
	else
		log "Dry run: nothing uploaded (pass --work DIR to keep the index and plan)"
	fi
	exit 0
fi

# --- 5. upload: debs, then the index (InRelease last), then deletions ---------------------------------
if [ "$RELEASE_MISSING" -eq 1 ]; then
	log "Creating release $TAG"
	target=()
	[ -z "${GITHUB_SHA:-}" ] || target=(--target "$GITHUB_SHA")
	ghr create "$TAG" "${target[@]}" --title "APT repository" --notes "$(release_body)" --latest=false
fi
mapfile -t uploads < <(awk '$1 == "upload" { print $2 }' "$WORK/plan")
if [ ${#uploads[@]} -gt 0 ]; then
	log "Uploading ${#uploads[@]} package(s)"
	files=()
	for n in "${uploads[@]}"; do files+=("$WORK/new/$n"); done
	be_upload "${files[@]}"
fi

# Every Filename in the new index must now be a complete asset with exactly that name.
be_assets >"$WORK/assets.after" || die "could not list the assets after the upload"
missing=0
while IFS= read -r fn; do
	n=${fn#./}
	if ! grep -qxF "$n"$'\tuploaded' "$WORK/assets.after"; then
		echo "publish.sh: missing asset after upload: $n" >&2
		missing=1
	fi
done < <(sed -n 's/^Filename: //p' "$WORK/index/Packages")
[ "$missing" -eq 0 ] || die "the index would reference missing assets; the published index was not changed"

# All five index files in one call, so the window in which a client can see a new Packages with
# an old InRelease (or the reverse) is as short as possible. In local mode they are renamed into
# place in this order; `gh release upload` sends them concurrently (each --clobber replaces the old
# asset by deleting it first). A client that runs `apt update` inside that window of a second or
# two gets a hash/size mismatch or a missing InRelease, keeps its old lists, and succeeds on retry.
log "Uploading the index"
be_upload "$WORK/index/Packages.gz" "$WORK/index/Packages" "$WORK/index/Release" \
	"$WORK/index/Release.gpg" "$WORK/index/InRelease"

mapfile -t deletes < <(awk '$1 == "delete" { print $2 }' "$WORK/plan")
for n in "${deletes[@]}"; do
	log "Deleting $n"
	be_delete "$n"
done
log "Done: $(grep -c '^Package:' "$WORK/index/Packages") packages in ${LOCAL:-release $TAG}"
