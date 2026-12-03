#!/usr/bin/env python3
"""Merge new package stanzas into the flat repository's Packages index and prune it.

Used by apt/publish.sh; not meant to be run by hand.

  repo-index.py --old OLD --new NEW --assets ASSETS --keep-kernels N [--replace]
                --out PACKAGES --plan PLAN

OLD     the Packages file currently published (may be empty)
NEW     `apt-ftparchive packages` output for the new .debs (already under their asset names)
ASSETS  one "<name>\\t<state>" line per asset of the release ("uploaded" = complete)
PACKAGES  the merged, pruned index to publish
PLAN    one "<action> <asset>" line per .deb: upload, unchanged, delete

Rules (docs/ci.md):
  - Only the project's own packages are accepted; linux-libc-dev never is.
  - linux-image-<ver>-<abi>-draco<N>: newest version of each name; of those, the N newest by
    package version (<ver>-<abi>.<upload>+draco<N>, i.e. by version, ABI, upload, N) are kept.
  - linux-image-draco, draco-aw80-support, u-boot-draco-aw80: only the newest version is kept.
  - The same Package/Version/Architecture (or the same file name) with different contents is an
    error unless --replace: clients that already have it would never see the new build.
  - Every linux-image-draco left in the index must have its exact linux-image-<rel> (= version).
Exit status 2 on any rule violation, with the reason on stderr.
"""
import argparse
import functools
import re
import subprocess
import sys

# linux-image-<makefile-version>-<abi>-draco<N> (KERNELRELEASE, kernel/build.sh). Every draco
# revision is its own package name, so its own release in the keep-newest count.
KERNEL_PAT = r"linux-image-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-draco[1-9][0-9]*"
KERNEL_RE = re.compile(r"^" + KERNEL_PAT + r"$")
SINGLE = ("linux-image-draco", "draco-aw80-support", "u-boot-draco-aw80")
ARCHES = ("armhf", "all")
ASSET_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def die(msg):
    print(f"repo-index: error: {msg}", file=sys.stderr)
    sys.exit(2)


def warn(msg):
    print(f"repo-index: warning: {msg}", file=sys.stderr)


def parse(path):
    """Return a list of stanzas: dict(fields) plus the raw text under the key None."""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except FileNotFoundError:
        return []
    out = []
    for block in re.split(r"\n\s*\n", text.strip("\n")):
        if not block.strip():
            continue
        fields, key = {}, None
        for line in block.split("\n"):
            if line[:1] in (" ", "\t"):
                if key is None:
                    die(f"{path}: continuation line without a field: {line!r}")
                fields[key] += "\n" + line
                continue
            m = re.match(r"^([A-Za-z0-9][A-Za-z0-9-]*):[ \t]*(.*)$", line)
            if not m:
                die(f"{path}: not a control field: {line!r}")
            key = m.group(1)
            fields[key] = m.group(2)
        for k in ("Package", "Version", "Architecture", "Filename", "SHA256"):
            if k not in fields:
                die(f"{path}: stanza without {k}: {block.splitlines()[0]!r}")
        fn = fields["Filename"]
        if not fn.startswith("./"):
            fn = "./" + fn.lstrip("/")
        fields["Filename"] = fn
        fields[None] = block
        out.append(fields)
    return out


def render(st):
    # Re-emit the stanza with the (possibly prefixed) Filename.
    lines = []
    for line in st[None].split("\n"):
        if line.startswith("Filename:"):
            line = "Filename: " + st["Filename"]
        lines.append(line)
    return "\n".join(lines) + "\n"


@functools.lru_cache(maxsize=None)
def vcmp(a, b):
    if a == b:
        return 0
    lt = subprocess.run(["dpkg", "--compare-versions", a, "lt", b], check=False).returncode == 0
    return -1 if lt else 1


def asset(st):
    return st["Filename"][2:]


def key(st):
    return (st["Package"], st["Version"], st["Architecture"])


def check_allowed(st, where):
    pkg, arch = st["Package"], st["Architecture"]
    if pkg == "linux-libc-dev":
        die(f"{where}: linux-libc-dev must never be published (it would replace Ubuntu's)")
    if not (KERNEL_RE.match(pkg) or pkg in SINGLE):
        die(f"{where}: package {pkg!r} is not one of this repository's packages "
            f"(linux-image-<ver>-<abi>-draco<N>, {', '.join(SINGLE)})")
    if arch not in ARCHES:
        die(f"{where}: {pkg} has Architecture {arch!r}, expected one of {ARCHES}")
    if not ASSET_RE.match(asset(st)):
        die(f"{where}: Filename {st['Filename']!r} is not a normalised asset name")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--old", required=True)
    ap.add_argument("--new", required=True)
    ap.add_argument("--assets", required=True)
    ap.add_argument("--keep-kernels", type=int, default=3)
    ap.add_argument("--replace", action="store_true")
    ap.add_argument("--out", required=True)
    ap.add_argument("--plan", required=True)
    a = ap.parse_args()
    if a.keep_kernels < 1:
        die("--keep-kernels must be at least 1")

    assets = {}
    with open(a.assets, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line:
                name, _, state = line.partition("\t")
                assets[name] = state or "uploaded"

    old = []
    for st in parse(a.old):
        if assets.get(asset(st)) != "uploaded":
            warn(f"existing index lists {asset(st)}, which is not a complete asset; dropping it")
            continue
        check_allowed(st, "existing index")
        old.append(st)
    new = parse(a.new)
    for st in new:
        check_allowed(st, "new package")

    by_file = {asset(st): st for st in old}
    by_key = {key(st): st for st in old}
    plan = {}
    merged = list(old)
    for st in new:
        name = asset(st)
        prev = by_file.get(name) or by_key.get(key(st))
        if prev is not None and prev["SHA256"] == st["SHA256"] and asset(prev) == name:
            plan[name] = "unchanged"
            continue
        if prev is not None and not a.replace:
            die(f"{st['Package']} {st['Version']} ({st['Architecture']}) is already published as "
                f"{asset(prev)} with different contents. Bump the version (draco revision, "
                f"debian/changelog) or pass --replace.")
        if prev is not None:
            warn(f"replacing {asset(prev)} with a different build of the same version")
            merged.remove(prev)
        merged.append(st)
        plan[name] = "upload"

    # --- prune ---------------------------------------------------------------------------------
    def newest_first(sts):
        return sorted(sts, key=functools.cmp_to_key(lambda x, y: vcmp(y["Version"], x["Version"])))

    groups = {}
    for st in merged:
        groups.setdefault((st["Package"], st["Architecture"]), []).append(st)
    keep = []
    kernels = []
    for (pkg, _arch), sts in groups.items():
        best = newest_first(sts)[0]
        if KERNEL_RE.match(pkg):
            kernels.append(best)
        else:
            keep.append(best)
    keep += newest_first(kernels)[: a.keep_kernels]
    final = sorted(keep, key=functools.cmp_to_key(
        lambda x, y: (x["Package"] > y["Package"]) - (x["Package"] < y["Package"])
        or vcmp(y["Version"], x["Version"])))

    # --- consistency ---------------------------------------------------------------------------
    have = {(st["Package"], st["Version"]) for st in final}
    for st in final:
        if st["Package"] != "linux-image-draco":
            continue
        for dep in re.split(r"\s*,\s*", st.get("Depends", "")):
            m = re.match(r"^(" + KERNEL_PAT + r")\s*\(\s*=\s*([^)\s]+)\s*\)$", dep.strip())
            if m and (m.group(1), m.group(2)) not in have:
                die(f"linux-image-draco {st['Version']} depends on {m.group(1)} (= {m.group(2)}), "
                    f"which would not be in the index")
    names = [asset(st) for st in final]
    if len(set(names)) != len(names):
        die("two index entries share one file name")

    final_names = set(names)
    for name in list(plan):
        if name not in final_names:
            plan[name] = "skip-pruned"   # new, but older than what is kept: never uploaded
    for name, state in sorted(assets.items()):
        if name.endswith(".deb") and name not in final_names and name not in plan:
            plan[name] = "delete"

    with open(a.out, "w", encoding="utf-8") as f:
        f.write("\n".join(render(st) for st in final))
    with open(a.plan, "w", encoding="utf-8") as f:
        for name in sorted(plan):
            f.write(f"{plan[name]} {name}\n")
        for name in sorted(final_names - set(plan)):
            f.write(f"keep {name}\n")


if __name__ == "__main__":
    main()
