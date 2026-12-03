#!/usr/bin/env bash
# Build U-Boot for the Tronsmart Draco AW80 (Allwinner A80 / sun9i).
#
#   u-boot/build.sh [--ref v2026.10] [--out DIR] [--cache DIR] [--jobs N]
#
# Clones upstream U-Boot at --ref (cached), applies patches/series with git am,
# builds configs/draco_aw80_defconfig with arm-linux-gnueabihf-, and writes to --out:
#   u-boot-sunxi-with-spl.bin   the image for the 8 KiB offset of the boot device
#   default-env.txt             the built-in default environment (one var per line)
#   u-boot.cfg                  the full resolved configuration
#   SHA256SUMS
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
REF=v2026.10
OUT=$TOP/build/u-boot
CACHE=$TOP/build/cache/u-boot
JOBS=$(nproc)
URL=${UBOOT_GIT_URL:-https://github.com/u-boot/u-boot.git}
CROSS_COMPILE=${CROSS_COMPILE:-arm-linux-gnueabihf-}
MAX_SIZE=$((760 * 1024))   # 8 KiB offset + 760 KiB = 0xC0000, where the environment starts

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
	case $1 in
	--ref) REF=${2:?}; shift 2 ;;
	--out) OUT=${2:?}; shift 2 ;;
	--cache) CACHE=${2:?}; shift 2 ;;
	--jobs) JOBS=${2:?}; shift 2 ;;
	-h|--help) usage 0 ;;
	*) echo "unknown argument: $1" >&2; usage 1 >&2 ;;
	esac
done

command -v "${CROSS_COMPILE}gcc" >/dev/null || { echo "missing ${CROSS_COMPILE}gcc" >&2; exit 1; }
mkdir -p "$CACHE" "$OUT"
OUT=$(cd "$OUT" && pwd)

SRC=$CACHE/src-$REF
OBJ=$CACHE/obj-$REF
GIT="git -c user.name=draco-build -c user.email=draco-build@localhost -c advice.detachedHead=false"

if [ ! -d "$SRC/.git" ]; then
	rm -rf "$SRC"
	$GIT clone --depth 1 --branch "$REF" "$URL" "$SRC"
fi
# Always start from the pristine tag, then apply the series.
$GIT -C "$SRC" am --abort >/dev/null 2>&1 || true
$GIT -C "$SRC" checkout -q -f --detach "$REF"
$GIT -C "$SRC" clean -q -fdx
while read -r p; do
	case $p in ''|'#'*) continue ;; esac
	echo "applying $p"
	$GIT -C "$SRC" am -q --3way "$HERE/patches/$p"
done < "$HERE/patches/series"
cp "$HERE/configs/draco_aw80_defconfig" "$SRC/configs/draco_aw80_defconfig"

rm -rf "$OBJ"
mkdir -p "$OBJ"
make -C "$SRC" O="$OBJ" CROSS_COMPILE="$CROSS_COMPILE" draco_aw80_defconfig >/dev/null
make -C "$SRC" O="$OBJ" CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" 2>&1 | tee "$OBJ/build.log" | grep -E 'warning:|error:' || true
[ "${PIPESTATUS[0]}" -eq 0 ] || { echo "build failed, see $OBJ/build.log" >&2; exit 1; }

BIN=$OBJ/u-boot-sunxi-with-spl.bin
SIZE=$(stat -c %s "$BIN")
if [ "$SIZE" -ge "$MAX_SIZE" ]; then
	echo "u-boot-sunxi-with-spl.bin is $SIZE bytes, must be < $MAX_SIZE (it would overwrite the environment at 0xC0000)" >&2
	exit 1
fi

# Fragment symbols that must have survived Kconfig.
fail=0
for sym in CONFIG_DRAM_CLK=600 CONFIG_DRAM_ZQ=3881915 CONFIG_ENV_IS_IN_MMC=y CONFIG_ENV_OFFSET=0xC0000 \
	CONFIG_ENV_SIZE=0x10000 CONFIG_BOOTCOUNT_LIMIT=y CONFIG_BOOTCOUNT_ENV=y CONFIG_BOOTCOUNT_BOOTLIMIT=3 \
	CONFIG_WATCHDOG_AUTOSTART=y CONFIG_SPL_SUNXI_EARLY_WATCHDOG=y CONFIG_CMD_SYSBOOT=y CONFIG_MISC_INIT_R=y; do
	grep -qx "$sym" "$OBJ/.config" || { echo "config check failed: $sym" >&2; fail=1; }
done
grep -q '^# CONFIG_ENV_IS_NOWHERE is not set' "$OBJ/.config" || { echo "config check failed: ENV_IS_NOWHERE is set" >&2; fail=1; }
[ $fail -eq 0 ] || exit 1

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
(cd "$TMP" && CROSS_COMPILE="$CROSS_COMPILE" bash "$SRC/scripts/get_default_envs.sh" "$OBJ") > "$OUT/default-env.txt"
for v in 'bootlimit=3' 'altbootcmd=' 'bootcmd='; do
	grep -q "^$v" "$OUT/default-env.txt" || { echo "default env lacks $v" >&2; exit 1; }
done
if grep -q '^draco_env=' "$OUT/default-env.txt"; then
	echo "draco_env must not be in the default env (it marks a saved env)" >&2
	exit 1
fi
# Environment schema guard: bootcmd resets and saves the env when draco_env differs.
grep -q '^bootcmd=if test -n "${mmc_bootdev}"; then if test "${draco_env}" != "[0-9]*"; then .*env default -a; setenv draco_env [0-9]*; if saveenv; then .*reset; fi; .*run bootcmd; .*reset; fi; fi;' \
	"$OUT/default-env.txt" || { echo "bootcmd lacks the draco_env schema guard" >&2; exit 1; }

install -m 0644 "$BIN" "$OUT/u-boot-sunxi-with-spl.bin"
install -m 0644 "$OBJ/u-boot.cfg" "$OUT/u-boot.cfg"
(cd "$OUT" && sha256sum u-boot-sunxi-with-spl.bin default-env.txt u-boot.cfg > SHA256SUMS)

echo "U-Boot $REF ($($GIT -C "$SRC" describe --tags --always)) built:"
echo "  $OUT/u-boot-sunxi-with-spl.bin  $SIZE bytes (limit $MAX_SIZE)"
cat "$OUT/SHA256SUMS"
