#!/usr/bin/env bash
# CI: build the kernel packages inside an ubuntu:26.04 container (.github/workflows/kernel.yml).
#
#   docker run --rm -v "$GITHUB_WORKSPACE:/w" -w /w -e HOST_UID -e HOST_GID ubuntu:26.04 \
#       bash .github/scripts/kernel-build-container.sh TAG DRACO_REV
#
# Installs kernel/deps.txt, runs kernel/build.sh (which also runs build-meta.sh) into build/kernel,
# and copies the logs to build/kernel-logs. On exit, success or not, the files under build/ are
# handed back to HOST_UID:HOST_GID so the runner can cache and upload them.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 TAG DRACO_REV" >&2; exit 2; }
TAG=$1
DRACO_REV=$2
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
OUT=build/kernel
LOGS=build/kernel-logs
WORK=build/cache/kernel/work
mkdir -p "$OUT" "$LOGS"

finish() {
	local rc=$?
	[ ! -f "$WORK/build.log" ] || xz -T0 -c "$WORK/build.log" >"$LOGS/bindeb-pkg.log.xz" || true
	if [ -n "${HOST_UID:-}" ]; then
		chown -R "$HOST_UID:${HOST_GID:-$HOST_UID}" build || true
	fi
	exit "$rc"
}
trap finish EXIT

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
# shellcheck disable=SC2046 # one package per word
apt-get install -y -q --no-install-recommends $(grep -v '^#' kernel/deps.txt)
gcc --version | head -n 1
arm-linux-gnueabihf-gcc --version | head -n 1
echo "CPUs: $(nproc)"
df -h /w 2>/dev/null || df -h .

kernel/build.sh --tag "$TAG" --draco-rev "$DRACO_REV" --out "$OUT" --jobs "$(nproc)" \
	2>&1 | tee "$LOGS/build.sh.log"
