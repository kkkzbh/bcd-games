#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Hiro fork of BCD (kkkzbh/bcd-games, branch hiro).
# BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
"""Checks that the Hiro fork's hooks in BCD's own files still sit where they work.

The fork adds a few one-line calls into BCD's files (docs/hiro/README.md). A merge of
upstream can compile and still break them: a hook that stays in a function BCD no longer
calls, or that moved away from the BCD code it must run beside. Each hook here names its
function and an anchor, a line of BCD's own that must be in the same function (and, where
order matters, before or after the hook). Any miss fails, so the fork publishes no build
whose save sync silently stopped. It cannot see a change of meaning inside BCD's code.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "app" / "Madeira"

# (file, hook, enclosing function declaration, anchor, where the anchor must be)
HOOKS = [
    ("Library.swift", "HiroSync.appStarted()", r"init\(", "BCDSessionRecorder.appStarted()", "before"),
    ("Library.swift", "HiroSync.sessionBegan(entry, started: launchStarted)", r"func begin\(_ entry: LibraryEntry",
     "launchStarted = Date()", "before"),
    ("Library.swift", "HiroSync.sessionEnded(activeEntry, started: launchStarted)", r"func finish\(\)",
     "GameSaveAuto.sessionEnded(activeEntry, started: launchStarted)", "before"),
    ("SavesAndShortcuts.swift", "if HiroSync.handle(url) { return }", r"func handle\(_ url: URL\)",
     'url.host?.lowercased() == "play"', "after"),
    ("ContentView.swift", "if HiroSync.holdPlayForSaves(entry, spinner: spinner, then: { launchLibraryEntry(entry) }) { return }",
     r"func launchLibraryEntry\(_ entry: LibraryEntry\)", "AutoTune.holdPlayForVerdict(", "before"),
    ("BCDAddGame.swift", "HiroAddGameRow()", r"var listing: some View", "run: addEveryGame)", "before"),
]

DECL = re.compile(r"^(\s*)(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|internal|public|static|final|override|mutating|nonisolated|convenience|required|@MainActor)\s+)*(?:func\s+\w+\s*[(<]|init\s*[(<]|var\s+\w+\s*:[^=]*\{\s*$)")


def enclosing(lines, index):
    """The declaration line index and the body's last line index of the function (or computed property) around lines[index]."""
    indent = len(lines[index]) - len(lines[index].lstrip())
    for i in range(index - 1, -1, -1):
        m = DECL.match(lines[i])
        if m and len(m.group(1)) < indent:
            close = m.group(1) + "}"
            for j in range(i + 1, len(lines)):
                if lines[j].rstrip() == close:
                    return i, j
            return i, len(lines) - 1
    return None


def check():
    errors = []
    for name, hook, decl, anchor, where in HOOKS:
        lines = (APP / name).read_text().splitlines()
        found = [i for i, l in enumerate(lines) if l.strip().startswith(hook)]
        if len(found) != 1:
            errors.append(f"{name}: expected the hook once, found it {len(found)} times: {hook}")
            continue
        h = found[0]
        span = enclosing(lines, h)
        if not span:
            errors.append(f"{name}:{h + 1}: no enclosing function for {hook}")
            continue
        start, end = span
        if not re.search(decl, lines[start]):
            errors.append(f"{name}:{h + 1}: {hook} is in `{lines[start].strip()}`, expected /{decl}/")
            continue
        body = range(start + 1, end)
        anchors = [i for i in body if anchor in lines[i]]
        if not anchors:
            errors.append(f"{name}:{h + 1}: BCD's `{anchor}` is no longer in the same function as {hook}")
        elif where == "before" and not any(i < h for i in anchors):
            errors.append(f"{name}:{h + 1}: BCD's `{anchor}` must come before {hook}")
        elif where == "after" and not any(i > h for i in anchors):
            errors.append(f"{name}:{h + 1}: BCD's `{anchor}` must come after {hook}")
    plist = (APP / "Info.plist").read_text()
    if not re.search(r"<key>NSAllowsLocalNetworking</key>\s*<true/>", plist):
        errors.append("Info.plist: NSAllowsLocalNetworking is no longer true (plain HTTP to the Hiro server)")
    project = (ROOT / "app" / "Madeira.xcodeproj" / "project.pbxproj").read_text()
    for source in ("HiroSyncCore.swift", "HiroSyncLive.swift", "HiroLibrary.swift"):
        if not re.search(rf"/\* (?:Hiro/)?{re.escape(source)} in Sources \*/,", project):
            errors.append(f"project.pbxproj: {source} is not compiled into the app")
    return errors


def main():
    errors = check()
    for e in errors:
        print(f"::error::Hiro hook: {e}")
    if errors:
        sys.exit(1)
    print(f"Hiro hooks: {len(HOOKS)} hooks in place, Info.plist and project.pbxproj as expected")


if __name__ == "__main__":
    main()
