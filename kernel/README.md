# Draco AW80 kernel

One command builds the Draco AW80 kernel packages from any Ubuntu resolute kernel tag:

```sh
kernel/build.sh --tag Ubuntu-7.0.0-44.44 --draco-rev 1 --out build/kernel --jobs 32
```

The result in `--out`:

| file | what |
|---|---|
| `linux-image-<KERNELRELEASE>_<pkgversion>_armhf.deb` | kernel, modules and DTBs (from `make bindeb-pkg`) |
| `linux-image-draco_<pkgversion>_armhf.deb` | metapackage that depends on the image above (from `build-meta.sh`) |
| `sun9i-a80-tronsmart-draco.dtb` | the board's device tree, a copy of the one inside the image package |
| `config-<KERNELRELEASE>` | the final kernel `.config` |

## Files

| path | purpose |
|---|---|
| `build.sh` | the whole build: fetch, patch, configure, verify, compile, package |
| `build-meta.sh` | builds `linux-image-draco` from an image `.deb` (`--deb`), or from `--kernelrelease` + `--version` |
| `latest-tag.sh` | prints the newest resolute kernel tag (for CI to notice new Ubuntu kernels) |
| `patches/` | the 33-patch A80/Draco series (`git format-patch`), applied in `series` order. See `patches/README.md` |
| `config/draco.config` | Kconfig fragment applied on top of Ubuntu's armhf generic config, with a comment on every group |
| `deps.txt` | Ubuntu 26.04 packages the scripts need |

## Requirements

An amd64 Ubuntu 26.04 host, or an `ubuntu:26.04` container:

```sh
sudo apt-get install -y --no-install-recommends $(grep -v '^#' kernel/deps.txt)
```

`build.sh` first runs a preflight check of every tool, header and library it needs. It looks for
`gawk`, `bc`, `flex`, `bison`, `cpio`, `kmod`, `rsync`, `python3`, `zstd`, the armhf cross gcc
and binutils, `dpkg-dev` and `debhelper`, and for the `libelf`/`libdw`/`libssl` headers, the
armhf C library and `python3-lxml`. If anything is missing it stops within a second and names the
package, instead of failing an hour into the compile. `kernel/build.sh --check-deps` runs only this
check. `gawk` is required: the kernel calls it by name for `modules.builtin.ranges` at the end of
the vmlinux link, and Ubuntu's default `mawk` does not work there.

Inside a container, run the build as root. `build.sh` passes `safe.directory` for its own source
cache, so a cache owned by another uid still works. Network access is needed only for the first
fetch of a tag from `git.launchpad.net`, and for `latest-tag.sh`.

## How `build.sh` works

```
kernel/build.sh [--tag TAG] [--draco-rev N] [--out DIR] [--jobs N] [--src DIR]
                [--work DIR] [--base-config FILE] [--config-only] [--check-deps]
```

0. **Preflight.** All build dependencies are checked; see [Requirements](#requirements).
1. **Source.** `--src` (default `build/cache/kernel/linux-resolute`) is a git checkout that is
   reused across runs. The tag is fetched with `git fetch --depth 1` from
   `https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/resolute`, only if it is
   not there yet (about 2 GB on disk, about 2 minutes). Without `--tag`, `latest-tag.sh` picks the
   newest tag.
2. **Patches.** A branch `draco` is reset to the tag and `git am` applies `patches/series`. A stamp
   file records the tag, the hash of the series and the resulting HEAD. If they all match and the
   tree is clean, the step is skipped, so a re-run does not touch source mtimes. If a patch does
   not apply, `git am` is aborted and the build stops with the patch's subject (see
   [Rebasing the patches](#rebasing-the-patches)).
3. **Ubuntu config.** Ubuntu's armhf `generic` config for *this* tag is exported from the tag's
   own `debian.master/config/annotations` with the tree's own tool:
   `debian/scripts/misc/annotations --arch armhf --flavour generic --export`.
   `--base-config FILE` replaces this step (see below).
4. **Draco config.** `scripts/kconfig/merge_config.sh -m` merges `config/draco.config` on top.
   `CONFIG_VERSION_SIGNATURE` is set to `Ubuntu <ver>-<abi>.<upload>+draco<N>-draco <makefile-version>`
   (this is what `/proc/version_signature` shows). Then `make olddefconfig` runs.
5. **Verify.** Every entry of `draco.config` must have its value in the final `.config`. A
   `# ... is not set` entry may also be absent, but only if the symbol still exists in some
   `Kconfig*` file. Otherwise the build fails and lists every `MISMATCH`/`UNKNOWN` symbol.
   `--config-only` stops here.
6. **Build.** `make ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf- O=<work>/obj LOCALVERSION=-<abi>-draco<N>
   KDEB_PKGVERSION=<pkgversion> DEB_BUILD_PROFILES=pkg.linux-upstream.nokernelheaders bindeb-pkg`.
   There is no debug info (`DEBUG_INFO_NONE`), so there is no `-dbg` package, and no headers package.
   The build user, host, timestamp (the tag's commit date) and `uname -v` (`#<upload>+draco<N>`)
   are fixed, so nothing from the build machine leaks into the packages. The log goes to
   `<work>/build.log`.
7. **Collect.** The script checks that `kernel.release` is the expected KERNELRELEASE and that the
   DTB is inside the image package under `/usr/lib/linux-image-<KERNELRELEASE>/`. It then copies
   the image `.deb`, the DTB and the config to `--out` and runs `build-meta.sh`.
   `bindeb-pkg` also produces `linux-libc-dev_<pkgversion>_armhf.deb`. That file stays in `<work>`
   and must **not** be published: its version sorts above Ubuntu's `linux-libc-dev`, so it would
   replace the distribution's package.

Running the script again is safe. The fetch and the patch steps are skipped when they are already
done, the object tree in `<work>/obj` is rebuilt incrementally, and the outputs are overwritten.

### Why the Ubuntu config comes from the annotations

The tag's `debian.master/config/annotations` is the source Ubuntu generates its configs from, so
exporting it gives the config for exactly the tag being built, with no extra download. For
`Ubuntu-7.0.0-44.44` the export is identical to `/boot/config-7.0.0-44-generic` from the published
armhf `linux-modules-7.0.0-44-generic` package, except for `CONFIG_VERSION_SIGNATURE`, which Ubuntu's
`debian/rules` fills in at build time. The export also works as soon as a tag is pushed, before the
packages reach `ports.ubuntu.com`, and it does not depend on which pocket (`resolute`, `-updates` or
`-security`) a version is in. (Ubuntu's own `fakeroot debian/rules genconfigs` was not used: it
runs `olddefconfig` for every architecture and needs every cross compiler.)

Fallback, if an annotations format change ever breaks the export: take the config from the
published package and pass it with `--base-config`:

```sh
v=7.0.0-44; d=$(mktemp -d)
# find the file under pool/main/l/linux/ on ports.ubuntu.com (resolute, -updates or -security)
curl -fLo "$d/m.deb" "http://ports.ubuntu.com/ubuntu-ports/pool/main/l/linux/linux-modules-${v}-generic_<version>_armhf.deb"
dpkg-deb --fsys-tarfile "$d/m.deb" | tar -xO "./boot/config-${v}-generic" > "$d/config"
kernel/build.sh --tag Ubuntu-7.0.0-44.44 --base-config "$d/config"
```

## Versioning

These rules come from `docs/DESIGN.md` ("Kernel"), with the Draco revision `N` also in the KERNELRELEASE:

| | rule | example (`Ubuntu-7.0.0-44.44`, `--draco-rev 1`) |
|---|---|---|
| KERNELRELEASE | `<makefile-version>-<abi>-draco<N>` (`LOCALVERSION=-<abi>-draco<N>`) | `7.0.14-44-draco1` |
| package version | `<makefile-version>-<abi>.<upload>+draco<N>` (`KDEB_PKGVERSION`) | `7.0.14-44.44+draco1` |
| image package | `linux-image-<KERNELRELEASE>` | `linux-image-7.0.14-44-draco1` |
| metapackage | `linux-image-draco`, same version, `Depends: linux-image-<KERNELRELEASE> (= <pkgversion>)` | `Depends: linux-image-7.0.14-44-draco1 (= 7.0.14-44.44+draco1)` |

`<makefile-version>` is `make kernelversion` of the tag (the upstream stable version, for example
7.0.14), not Ubuntu's `7.0.0`. Use `--draco-rev 1` for a new Ubuntu tag. Increase `N` when only
`patches/` or `config/` changed for the same tag.

Every build is a distinct KERNELRELEASE: a new Ubuntu ABI changes `<abi>`, and a Draco-only rebuild
changes `draco<N>`. A new kernel is therefore always a new `linux-image-*` package that installs
next to the old one. It never upgrades a kernel in place. The on-box trial/fallback logic
(`draco-update-boot`, keyed by KERNELRELEASE) always sees a new kernel to try, and the previous one
stays bootable as the fallback. `build-meta.sh` refuses a KERNELRELEASE and a version whose
`<makefile-version>-<abi>` or `N` differ.

## CI notes

- New Ubuntu kernels: `kernel/latest-tag.sh` prints the newest plain `Ubuntu-7.0.0-<abi>.<upload>`
  tag. Compare it with the last tag that was built. Tags of other series in the same git (for
  example `Ubuntu-7.3.0-*`, which belongs to the next Ubuntu release) are ignored. With
  `--series any --verify` it reads each candidate's `debian.master/changelog` and keeps only
  `resolute`.
- Disk: 2.0 GB for the source checkout, 5.0 GB for the object tree and work files, and 0.1 GB of
  packages. Plan for 10 GB free, plus 2 GB for every additional cached tag.
- Time: about 2 minutes to fetch, and 20 minutes to compile and package on 32 cores (see
  Verification). Scaled linearly, a 4-core hosted runner needs about 2.5 hours, which is within
  GitHub's 6-hour job limit. Cache `build/cache/kernel` or use a larger runner. A re-run with the
  object tree already built takes about 1 minute.
- To check only that a new tag still takes the patches and the config, run
  `build.sh --tag <new> --config-only`. It takes about 3 minutes and does not compile.

## Rebasing the patches

When `build.sh` stops with "the patch series does not apply to <tag>", rebase the series from the
last tag that worked (OLD) onto the new one (NEW). Both tags are depth-1 commits. `git rebase` can
still do three-way merges, because it has both full trees:

```sh
OLD=Ubuntu-7.0.0-44.44 NEW=Ubuntu-7.0.0-46.46
kernel/build.sh --tag "$OLD" --config-only      # puts branch "draco" = OLD + series in the cache
kernel/build.sh --tag "$NEW" --config-only || true   # fetches NEW (and fails at git am)
cd build/cache/kernel/linux-resolute
git checkout -B rebase "refs/tags/$OLD^{commit}"
git am -q $(sed 's#^#../../../../kernel/patches/#' ../../../../kernel/patches/series)
git rebase --onto "refs/tags/$NEW^{commit}" "refs/tags/$OLD^{commit}" rebase
# on a conflict: fix the files, `git add` them, then `git rebase --continue`; in the commit
# message editor it opens, add a line  [Backport to <NEW>: what changed and why]
cd ../../../../kernel/patches
rm -f 0*.patch
git -C ../../build/cache/kernel/linux-resolute format-patch -o "$PWD" \
    --base="refs/tags/$NEW^{commit}" "refs/tags/$NEW^{commit}..rebase"
ls 0*.patch > series
```

Next, update the base tag that `patches/README.md` names, and run `kernel/build.sh --tag $NEW
--config-only`. If the verify step reports a `MISMATCH` or `UNKNOWN` symbol, upstream or Ubuntu has
renamed a symbol or changed its dependencies. Fix `config/draco.config` and give the reason in its
comment. Finish with a full build and a boot test on the board before you publish.

## Verification

Done on the build host (32 cores, Ubuntu 26.04, `arm-linux-gnueabihf-gcc` 15.2.0) for
`Ubuntu-7.0.0-44.44`, `--draco-rev 1`. The full build ran before the KERNELRELEASE gained the
`draco<N>` suffix, so its file names say `7.0.14-44-draco`. The current script produces
`7.0.14-44-draco1` from the same sources and config. Only `LOCALVERSION` differs, and that is passed
on the make command line, not stored in `.config`:

| check | result |
|---|---|
| full build `kernel/build.sh --tag Ubuntu-7.0.0-44.44 --draco-rev 1 --out build/kernel --jobs 32` (cold object tree, source already fetched) | exit 0. The compile and packaging took 20 min, and the run took 1235 s in total |
| patched tree vs the tree of the kernel that was verified on the board | same git tree hash (`cd61617054e5`) |
| exported Ubuntu config vs `/boot/config-7.0.0-44-generic` from the published armhf package | only `VERSION_SIGNATURE` differs |
| `scripts/diffconfig` of the board-verified kernel's `.config` vs `build/kernel/config-7.0.14-44-draco` | one line: `VERSION_SIGNATURE "Ubuntu 7.0.0-44.44-generic 7.0.14" -> "Ubuntu 7.0.0-44.44+draco1-draco 7.0.14"`. `# CONFIG_RESET_GPIO is not set` is present |
| fragment verify | all 87 entries verified. A test with an unknown symbol and an unknown `is not set` symbol fails with `MISMATCH` and `UNKNOWN` |
| `linux-image-7.0.14-44-draco_7.0.14-44.44+draco1_armhf.deb` | 100,244,100 B. Package `linux-image-7.0.14-44-draco`, Version `7.0.14-44.44+draco1`, armhf. Contains `/boot/vmlinuz-7.0.14-44-draco` (14,803,456 B), `/boot/config-7.0.14-44-draco`, 7,744 `.ko` files with vermagic `7.0.14-44-draco SMP mod_unload modversions ARMv7 p2v8`, and `/usr/lib/linux-image-7.0.14-44-draco/sun9i-a80-tronsmart-draco.dtb` |
| `sun9i-a80-tronsmart-draco.dtb` | 28,469 B. Byte-identical to the copy in the deb and to the DTB of the board-verified kernel |
| `linux-image-draco_7.0.14-44.44+draco1_armhf.deb` | Architecture armhf, `Depends: linux-image-7.0.14-44-draco (= 7.0.14-44.44+draco1)` |
| re-run of the same command | patches skipped (stamp), exit 0 in 67 s |
| `ubuntu:26.04` container, `apt-get install $(grep -v '^#' deps.txt)`, `--config-only` as root on a cache owned by uid 1000 | exit 0. Its config differs from the host's only in `RUSTC_*` probe symbols (no rustc in the container; Rust stays off on both) |
| newest tag `Ubuntu-7.0.0-46.46` with `--config-only` (current naming) | the 33 patches apply and all fragment entries verify. KERNELRELEASE `7.0.14-46-draco1`, version `7.0.14-46.46+draco1`. Not compiled |
| `build-meta.sh --kernelrelease 7.0.14-46-draco1 --version 7.0.14-46.46+draco1` | `linux-image-draco_7.0.14-46.46+draco1_armhf.deb`, `Depends: linux-image-7.0.14-46-draco1 (= 7.0.14-46.46+draco1)`. A mismatched pair (`-draco2` with `+draco1`) and the old `-draco` form are refused |
| `bash -n` and `shellcheck` 0.11.0 on `build.sh`, `build-meta.sh`, `latest-tag.sh` | clean |

| full build in a clean `ubuntu:26.04` container (on the 32-core host) with exactly `deps.txt` installed: `build.sh --check-deps`, then `build.sh --tag Ubuntu-7.0.0-44.44 --draco-rev 1 --jobs 32` | exit 0 in 1040 s, and the compile took 17 min. It passes `GEN modules.builtin.ranges` (that file is in the package). It produced `linux-image-7.0.14-44-draco1_7.0.14-44.44+draco1_armhf.deb` (100,218,818 B, DTB under `/usr/lib/linux-image-7.0.14-44-draco1/`) and `linux-image-draco` with `Depends: linux-image-7.0.14-44-draco1 (= 7.0.14-44.44+draco1)`. Its `.config` differs from the host build's only in `RUSTC_*` probe symbols |
| preflight in a bare `ubuntu:26.04` container | fails in 0.02 s and lists the 22 missing tools with their packages |
| preflight with `deps.txt` minus `gawk` (only `mawk` present, as in the failed CI run) | fails at once: `gawk (package gawk)` |
