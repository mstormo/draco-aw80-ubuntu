#!/bin/bash
# dpkg-level test of the conffile rename 20draco-auto-upgrades -> 98draco-auto-upgrades
# (debian/draco-aw80-support.maintscript, mv_conffile). Needs root and dpkg; run it in a throwaway
# container (it installs the package), e.g.:
#   docker run --rm -v "$PWD":/repo:ro ubuntu:26.04 /repo/packaging/draco-aw80-support/tests/maintscript-tests.sh \
#       /repo/build/packaging/draco-aw80-support_0.2.7_all.deb
# Cases: fresh install; upgrade from a 0.2.6 that owns the old file; same with the old file
# modified locally (the modification must survive under the new name).
set -uo pipefail
DEB=${1:?usage: $0 draco-aw80-support_<version>_all.deb}
[ "$(id -u)" -eq 0 ] || { echo "maintscript-tests: needs root (run it in a container); skipped"; exit 0; }
command -v dpkg-deb >/dev/null || { echo "maintscript-tests: no dpkg-deb; skipped"; exit 0; }
PASS=0; FAIL=0; CUR=
check() { if eval "$1"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "  FAIL [$CUR]: $2"; fi; }
OLD=/etc/apt/apt.conf.d/20draco-auto-upgrades
NEW=/etc/apt/apt.conf.d/98draco-auto-upgrades
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# A minimal stand-in for 0.2.6: same package name, owns the old conffile.
mkdir -p "$T/old/DEBIAN" "$T/old/etc/apt/apt.conf.d"
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > "$T/old$OLD"
printf 'Package: draco-aw80-support\nVersion: 0.2.6\nArchitecture: all\nMaintainer: test <test@example.invalid>\nDescription: stand-in for 0.2.6\n' > "$T/old/DEBIAN/control"
echo "$OLD" > "$T/old/DEBIAN/conffiles"
dpkg-deb --root-owner-group -b "$T/old" "$T/old.deb" >/dev/null

DPKG=(dpkg --force-depends --force-confdef --force-confold)
purge() { dpkg --purge --force-depends draco-aw80-support >/dev/null 2>&1; rm -f "$OLD" "$NEW" "$NEW.dpkg-"*; }
install_new() { "${DPKG[@]}" -i "$DEB" > "$T/dpkg.log" 2>&1; }
status() { dpkg-query -W -f='${Status} ${Version}' draco-aw80-support 2>/dev/null; }

CUR="fresh install"; echo "- $CUR"
purge; install_new; rc=$?
check '[ $rc -eq 0 ] && [ -f "$NEW" ] && [ ! -e "$OLD" ] && grep -q "Unattended-Upgrade \"1\"" "$NEW"' "rc=$rc $(tail -5 "$T/dpkg.log")"
check 'status | grep -q "install ok installed"' "status: $(status)"

CUR="upgrade from 0.2.6, old conffile unmodified"; echo "- $CUR"
purge; "${DPKG[@]}" -i "$T/old.deb" >/dev/null 2>&1; check '[ -f "$OLD" ]' "stand-in not installed"
install_new; rc=$?
check '[ $rc -eq 0 ] && [ ! -e "$OLD" ] && [ -f "$NEW" ] && cmp -s "$NEW" <(dpkg-deb --fsys-tarfile "$DEB" | tar -xO ".$NEW")' "rc=$rc old=$([ -e "$OLD" ] && echo present) new=$(cat "$NEW" 2>/dev/null)"
check 'dpkg-query -L draco-aw80-support | grep -qx "$NEW" && ! dpkg-query -L draco-aw80-support | grep -qx "$OLD"' "file ownership"

CUR="upgrade from 0.2.6, old conffile modified locally"; echo "- $CUR"
purge; "${DPKG[@]}" -i "$T/old.deb" >/dev/null 2>&1
echo '// local change' >> "$OLD"
install_new; rc=$?
check '[ $rc -eq 0 ] && [ ! -e "$OLD" ] && grep -q "local change" "$NEW"' "rc=$rc local change lost: $(cat "$NEW" 2>/dev/null)"
purge

echo
echo "maintscript tests: passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
