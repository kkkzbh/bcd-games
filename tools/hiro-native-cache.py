#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Hiro fork of BCD (kkkzbh/bcd-games, branch hiro).
"""The IPA build's native phase as one cache entry.

Everything the build makes before "Stage licence copies" (Wine and its DLL farms, DXMT, FEX, the
static libraries, the fetched runtimes) depends only on files the build reads from the checkout, the
submodules' commits and the runner image. The app's Swift sources are compiled by xcodebuild alone,
later. So a commit that changes only Swift sources or docs restores the native phase's outputs and
goes straight to the archive; any other change runs the whole native phase, as before.

  key                 print key=<cache key> for $GITHUB_OUTPUT
  pack <tar>          write the native phase's outputs to <tar> and ok=true|false for $GITHUB_OUTPUT
  unpack <tar>        put them back into the checkout

The key covers every tracked file but those the native phase cannot read (KEY_IGNORES), the submodule
commits (gitlinks), this workflow and the image (ImageOS, ImageVersion, the selected Xcode). A file
that matters and is left out of the key would give a stale build, so the ignores name only Swift
sources, which no native step reads (tools/hiro-build-workflow.py checks the steps for ".swift"),
docs, and the fork's own tools that make nothing the app contains.

What is packed: the files the native phase added or changed in the checkout, all of app/ among them,
the build logs (the availability check reads them), FEX's changed sources and FEX/build-ios's headers
and archives (Xcode's header and library search paths); not the build trees and toolchains the native
phase keeps for itself, which are big and which nothing after it reads.
"""

import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = "v1"   # bump when what is packed changes: this file is not in the key, so editing it keeps the cache
MANIFEST = ".hiro-native.json"
LIMIT = 6 << 30   # GitHub keeps 10 GB of caches per repository; the component caches use under 2

KEY_IGNORES_PREFIX = ("docs/",)
KEY_IGNORES = {
    ".github/workflows/hiro-swift-check.yml",
    ".github/workflows/hiro-sync-upstream.yml",
    "tools/check-hiro-hooks.py",
    "tools/hiro-altsource.py",
    "tools/hiro-native-cache.py",   # packs and unpacks; makes nothing (VERSION covers a change in what it packs)
}

# Outside app/: build trees and toolchains only the native phase reads.
SKIP_TOP = {"wine-fresh", "toolchains", "build-out", "research"}
SKIP_PART = {"obj", "target", "CMakeFiles", "DerivedData", "xcode-derived", "__pycache__"}
FEX_KEEP = (".a", ".h", ".hpp", ".inc", ".def")


def git(*args, cwd=ROOT):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True).stdout


def key_ignored(path):
    if path in KEY_IGNORES or path.startswith(KEY_IGNORES_PREFIX):
        return True
    return path.startswith("app/") and path.endswith(".swift")


def key():
    h = hashlib.sha256()
    for entry in git("ls-files", "-s", "-z").split(b"\0"):
        if not entry:
            continue
        meta, path = entry.split(b"\t", 1)
        if not key_ignored(path.decode("utf-8", "surrogateescape")):
            h.update(entry + b"\n")
    try:
        xcode = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True).stdout
    except FileNotFoundError:
        xcode = ""
    for part in (os.environ.get("ImageOS", ""), os.environ.get("ImageVersion", ""), xcode, os.uname().machine):
        h.update(b"\0" + part.encode())
    print(f"key=hiro-native-{VERSION}-{h.hexdigest()[:40]}")


def keep(path):
    if path.endswith((".log", ".err")):
        return True
    parts = path.split("/")
    if parts[0] == "app":
        return parts[1] not in ("build", "DerivedData")
    if parts[0] in SKIP_TOP or path.endswith(".o"):
        return False
    return not any(p in SKIP_PART for p in parts[:-1])


def lines(raw):
    return [p.decode("utf-8", "surrogateescape") for p in raw.split(b"\0") if p]


def outputs():
    """(files to pack, tracked files the native phase deleted)."""
    files = set()
    # Untracked and ignored files; a nested repository shows as "dir/" and is not ours to pack.
    for p in lines(git("ls-files", "-z", "--others")):
        if not p.endswith("/") and keep(p):
            files.add(p)
    deleted = set(lines(git("ls-files", "-z", "--deleted")))
    submodules = {line.split()[1] for line in git("submodule", "status").decode().splitlines() if line.strip()}
    for p in lines(git("ls-files", "-z", "--modified")):
        if p not in deleted and p not in submodules:
            files.add(p)
    fex = ROOT / "FEX"
    if fex.is_dir():
        for p in lines(git("ls-files", "-z", "--modified", cwd=fex)):
            if (fex / p).is_file():
                files.add(f"FEX/{p}")
        for d, _, names in os.walk(fex / "build-ios"):
            for n in names:
                if n.endswith(FEX_KEEP):
                    files.add(str(Path(d, n).relative_to(ROOT)))
    return sorted(f for f in files if (ROOT / f).is_file() or (ROOT / f).is_symlink()), sorted(deleted)


def report(files):
    sizes = {}
    total = 0
    for f in files:
        p = ROOT / f
        n = 0 if p.is_symlink() else p.stat().st_size
        total += n
        group = "/".join(f.split("/")[:2])
        sizes[group] = sizes.get(group, 0) + n
    for group, n in sorted(sizes.items(), key=lambda kv: -kv[1])[:30]:
        print(f"  {n / 1048576:9.1f} MB  {group}")
    print(f"{len(files)} files, {total / 1048576:.1f} MB")
    return total


def pack(tar):
    files, deleted = outputs()
    total = report(files)
    ok = total <= LIMIT
    if ok:
        with tarfile.open(tar, "w") as t:
            for f in files:
                t.add(ROOT / f, arcname=f, recursive=False)
            data = json.dumps({"deleted": deleted}).encode()
            info = tarfile.TarInfo(MANIFEST)
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
    else:
        print(f"::warning::native outputs are {total >> 20} MB, over {LIMIT >> 20} MB: not cached")
    with open(os.environ.get("GITHUB_OUTPUT", os.devnull), "a") as out:
        out.write(f"ok={'true' if ok else 'false'}\n")


def unpack(tar):
    with tarfile.open(tar) as t:
        members = t.getmembers()
        for m in members:
            target = (ROOT / m.name).resolve()
            if m.name.startswith("/") or ".." in Path(m.name).parts or not target.is_relative_to(ROOT):
                raise SystemExit(f"hiro-native-cache: refusing {m.name}")
        # "tar", not the default "data": the native phase leaves absolute symlinks into the checkout
        # (build/dxmt-d3d11/patchroot/dxmt), which "data" refuses. The names were checked above.
        t.extractall(ROOT, members=members, filter="tar")
    manifest = ROOT / MANIFEST
    for f in json.loads(manifest.read_text())["deleted"]:
        (ROOT / f).unlink(missing_ok=True)
    manifest.unlink()
    print(f"restored {len(members) - 1} files")


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "key":
        key()
    elif len(sys.argv) == 3 and sys.argv[1] == "pack":
        pack(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "unpack":
        unpack(sys.argv[2])
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
