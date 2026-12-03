# CI and the APT repository

GitHub Actions builds every package of this project and publishes it to a signed, flat APT
repository. The repository is the set of assets of the GitHub release with tag **`apt`**:

```
https://github.com/mstormo/draco-aw80-ubuntu/releases/download/apt/
    Packages  Packages.gz  Release  Release.gpg  InRelease  *.deb
```

## Workflows

| Workflow | Runs on | Does |
|---|---|---|
| `lint.yml` | every push and pull request | `bash -n` and `shellcheck --severity=warning` on every shell script (`*.sh`, `packaging/*/sbin/*`, `packaging/*/libexec/*`, and other files with a `sh`/`bash` shebang), then `packaging/draco-aw80-support/tests/run-tests.sh` |
| `kernel.yml` | daily at 04:17 UTC, and by hand | builds the newest Ubuntu resolute kernel tag that is not published yet, publishes `linux-image-<rel>` (`<rel>` = `<ver>-<abi>-draco<N>`) and `linux-image-draco`, and attaches them to a release `kernel-<rel>` |
| `support.yml` | push to `main` that changes `packaging/**` (or the public key), and by hand | `packaging/build.sh` (tests first), publishes `draco-aw80-support` |
| `u-boot.yml` | push to `main` that changes `u-boot/**`, and by hand | `u-boot/build.sh` and `u-boot/build-deb.sh`, publishes `u-boot-draco-aw80`, attaches the image to a release `u-boot-<version>` |

Every publishing job is in the concurrency group `apt-publish` (never cancelled), so only one job
changes the repository at a time. Only the publishing jobs have `contents: write`, and they run
only on `main`: a manual run on another branch builds and uploads artifacts, but publishes nothing.

### kernel.yml

1. **check** finds the tag with `kernel/latest-tag.sh --series 7.0.0`. Resolute's kernel stays on
   7.0, and tags of other series in the same git, such as `Ubuntu-7.3.0-*`, belong to the next
   Ubuntu release. It reads the tag's `Makefile` from git.launchpad.net to compute the
   KERNELRELEASE and package version (`.github/scripts/kernel-target.sh`, same rules as
   `kernel/build.sh`), downloads the published `Packages`, and stops if
   `linux-image-<rel> <version>` is already there.
2. **build** frees about 30 GB on the runner (dotnet, Android SDK, GHC, CodeQL, ...), then runs
   `kernel/build.sh` and therefore `build-meta.sh` in an `ubuntu:26.04` container. It uses an
   explicit `docker run` instead of `container:`, because a `container:` job pulls its image
   before any step can free disk. The kernel git database (`build/cache/kernel/linux-resolute/.git`)
   is cached with `actions/cache`, so only new tags are fetched. Artifacts: `kernel-debs`
   (the two `.deb`s) and `kernel-extras` (DTB, `.config`, `build.sh` log and the compressed
   `bindeb-pkg` log). `linux-libc-dev` stays in the work directory and is never uploaded:
   `publish.sh` and the workflow both refuse it.
3. **publish** runs `apt/publish.sh` and attaches the packages, the DTB, the config and
   `SHA256SUMS` to the release `kernel-<rel>`. The release notes give the Ubuntu tag and the
   number of patches in `kernel/patches/series`.

Time and space: the compile takes about 2.5 hours on a 4-core hosted runner (scaled from 20 min
on 32 cores; the job limit is 340 min). It needs about 10 GB of disk, and the cache holds about
2 GB plus some for each new tag.

### Trigger a kernel build by hand

Actions -> kernel -> Run workflow, or:

```sh
gh workflow run kernel.yml                                   # newest tag, if not yet published
gh workflow run kernel.yml -f tag=Ubuntu-7.0.0-46.46
gh workflow run kernel.yml -f tag=Ubuntu-7.0.0-46.46 -f draco_rev=2   # patches/config changed
gh workflow run kernel.yml -f tag=Ubuntu-7.0.0-46.46 -f force=true    # rebuild a published version
```

Increase `draco_rev` when only `kernel/patches/` or `kernel/config/` changed for a tag that is
already published. The result is a new kernel release (`...-draco2`) that installs next to the
old one, and `linux-image-draco` moves to it. `force` rebuilds and replaces a version that is already published
(`publish.sh --replace`). Avoid it for anything a board may have installed: apt does not
reinstall a version it already has.

### support.yml and u-boot.yml

`draco-aw80-support` takes its version from `debian/changelog`. The build is reproducible, so a
push that does not change the package publishes nothing new. A push that changes the package
without a new changelog entry fails in `publish.sh` with "already published with different
contents". Add a changelog entry.

`u-boot-draco-aw80` is versioned `<uboot-version>+draco<N>`. By default, `N` is the number of
commits that changed `u-boot/`, and the build dates come from the last of them, so a re-run of
the same commit produces the same package. The package installs the image to
`/usr/lib/u-boot/draco-aw80/`. It never writes the boot device. Its postinst prints the
`draco-update-uboot` command that does.

## apt/publish.sh

```sh
APT_SIGNING_KEY="$(cat key.asc)" apt/publish.sh --repo mstormo/draco-aw80-ubuntu dist/
APT_SIGNING_KEY="$(cat key.asc)" apt/publish.sh --local /tmp/repo dist/      # no GitHub, for testing
```

1. It reads the release's asset list and the published `Packages`. Old `.deb`s are not
   downloaded.
2. It copies the new `.deb`s under normalised names, `<package>_<version>_<arch>.deb` with every
   character outside `[A-Za-z0-9._-]` replaced by `.`. For example,
   `linux-image-draco_7.0.14-44.44+draco1_armhf.deb` becomes
   `linux-image-draco_7.0.14-44.44.draco1_armhf.deb`. GitHub renames assets whose names contain
   other characters ("GitHub renames asset filenames that have special characters,
   non-alphanumeric characters, and leading or trailing periods", REST API docs, *Upload a release
   asset*). After normalisation GitHub has nothing to rename, so `Filename: ./<asset>` in
   `Packages` is always the real asset name. The package's own version is unchanged.
3. It merges the new packages with the published index (`apt/repo-index.py`) and prunes:
   - `linux-image-<ver>-<abi>-draco<N>`: the newest 3 kernel releases (`--keep-kernels`) are kept,
     ordered by package version (upstream version, ABI, upload, N). Each draco revision is a
     release of its own, because N is part of the package name.
   - `linux-image-draco`, `draco-aw80-support`, `u-boot-draco-aw80`: only the newest version is
     kept.
   - It refuses `linux-libc-dev`, any other package name, and a `linux-image-draco` whose exact
     kernel would not be in the index. It also refuses a different file for a
     package/version/architecture that is already published, unless `--replace` is given.
     Re-publishing an identical file does nothing.
4. It writes `Packages`, `Packages.gz` and `Release` (`apt-ftparchive`; Origin and Label
   `draco-aw80-ubuntu`, `Architectures: armhf all`). It then writes `InRelease` (clear-signed) and
   `Release.gpg` (detached), signed with `APT_SIGNING_KEY`, and checks both with `gpgv`. In GitHub
   mode the key must match `apt/FINGERPRINT`. The key is imported into a private temporary
   `GNUPGHOME`, outside `--work`. As soon as the index is signed, and on any exit (error, Ctrl-C,
   `--dry-run`), its gpg-agent is stopped and the directory is deleted. The passphrase goes to gpg
   through a pipe and is never written to disk. `--work` keeps only the index, the plan and the
   renamed `.deb`s.
5. Upload order:
   1. the new `.deb`s
   2. a check that every `Filename` in the new index is a complete asset
   3. `Packages.gz`, `Packages`, `Release`, `Release.gpg` and `InRelease`, all in one
      `gh release upload --clobber` call
   4. deletion of the `.deb`s that the index no longer lists

   A new index never references a file that is not there yet, and a client that read the old
   index a moment earlier can still download the files it lists.

   **Residual window.** GitHub cannot replace several assets atomically. `--clobber` deletes each
   old asset and then uploads the new one. For the second or two that step 3 takes, a client
   running `apt update` can get a new `Packages.gz` with an old `InRelease`, or the reverse, or a
   missing `InRelease`. apt then reports `Hash Sum mismatch`, `File has unexpected size` or a
   missing Release file. It keeps its previous package lists and installs nothing from the
   mismatched index. Running `apt update` again fixes it. With `--local` the five files are
   renamed into place one after another, which leaves the same, much shorter, window.

If the release has `.deb`s but no `Packages` (somebody deleted it), `publish.sh` stops rather than
start an index that would delete them. Use `--allow-missing-index` to start over. `--dry-run`
builds and signs everything and prints the plan without changing anything.

## Before the first run

1. Settings -> Secrets and variables -> Actions: add **`APT_SIGNING_KEY`**, the ASCII-armored
   private key whose fingerprint is in `apt/FINGERPRINT`
   (`gpg --armor --export-secret-keys <fingerprint>`). If the key has a passphrase, add it as
   `APT_SIGNING_PASSPHRASE`.
2. Settings -> Actions -> General -> Workflow permissions: either setting works, because the
   publishing jobs ask for `contents: write` themselves. If the organisation forces read-only
   tokens, publishing fails.
3. Workflows run from the default branch (`main`): the schedule, and pushes to `main` for
   support and u-boot. Push this repository to `main` first.
4. The first publish creates the `apt` release. It is not marked "latest", so the newest kernel or
   U-Boot release stays at the top of the page.

## Add the repository on a board

`draco-aw80-support` installs both of these files. On a system without it:

```sh
sudo curl -fsSLo /usr/share/keyrings/draco-aw80.gpg \
    https://raw.githubusercontent.com/mstormo/draco-aw80-ubuntu/main/apt/draco-aw80.gpg
gpg --show-keys --with-fingerprint /usr/share/keyrings/draco-aw80.gpg   # compare with apt/FINGERPRINT
sudo tee /etc/apt/sources.list.d/draco-aw80.sources >/dev/null <<'EOF'
Types: deb
URIs: https://github.com/mstormo/draco-aw80-ubuntu/releases/download/apt
Suites: ./
Signed-By: /usr/share/keyrings/draco-aw80.gpg
EOF
sudo apt update
sudo apt install linux-image-draco draco-aw80-support
```

Fingerprint (`apt/FINGERPRINT`): `50B9 B1C3 C226 32B2 D795  6CB6 02C8 93F0 7A8F E37F`.

## Rotate the signing key

Boards trust only the keys in `/usr/share/keyrings/draco-aw80.gpg`, and that file comes from
`draco-aw80-support`. Ship the new key before you sign with it:

1. Make the new key offline and keep its private part out of this repository.
2. Put **both** public keys into `apt/draco-aw80.asc` and `apt/draco-aw80.gpg` (a keyring may
   hold several keys). Bump `packaging/draco-aw80-support/debian/changelog` and push.
   `support.yml` publishes the package, still signed with the old key.
3. Wait until the boards have upgraded `draco-aw80-support`.
4. Replace the `APT_SIGNING_KEY` secret (and `APT_SIGNING_PASSPHRASE`) with the new key. In the
   same push, put the new fingerprint into `apt/FINGERPRINT`; `publish.sh` refuses a key that
   does not match it. Run `support.yml` by hand. It re-publishes the same package, so nothing
   changes except the signatures, which now use the new key.
5. Later, remove the old public key from `apt/draco-aw80.*` and publish `draco-aw80-support`
   again.

If the old key is compromised, do steps 2 and 4 at once and tell users to install the new keyring
by hand (see above). Boards that do not have the new key reject the repository until they get it.
