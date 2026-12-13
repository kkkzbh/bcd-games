#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Hiro fork of BCD (kkkzbh/bcd-games, branch hiro). Modified from BCD's
# tools/update-altsource.py; BCD Material: additional terms under GPL-3.0
# section 7 apply, see LICENSE-BCD.md.
"""Write the AltStore/SideStore source for one Hiro fork build. Requires macOS.

The source is published as an asset of every fork release, so its stable URL is
https://github.com/<repo>/releases/latest/download/source.json and the IPA it
names is the BCD-Hiro.ipa of the same release.
"""

import argparse
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("bcd_altsource", HERE / "update-altsource.py")
bcd_altsource = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bcd_altsource)

IPA_NAME = "BCD-Hiro.ipa"
KEEP_VERSIONS = 5   # SideStore lists these under Version History, for going back after a bad build


def make_source(repo, tag, ipa, notes, previous=None):
    info, permissions = bcd_altsource.inspect_ipa(ipa)
    base = f"https://github.com/{repo}"
    icon = (f"https://raw.githubusercontent.com/{repo}/{tag}/"
            "app/Madeira/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png")
    version = {
        "version": info["CFBundleShortVersionString"],
        "buildVersion": info["CFBundleVersion"],
        "date": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "localizedDescription": notes,
        "downloadURL": f"{base}/releases/download/{tag}/{IPA_NAME}",
        "size": ipa.stat().st_size,
        "minOSVersion": info["MinimumOSVersion"],
    }
    return {
        "name": "BCD (Hiro fork)",
        "identifier": f"io.github.{repo.split('/')[0].lower()}.bcd-hiro",
        "sourceURL": f"{base}/releases/latest/download/source.json",
        "subtitle": "BCD with Hiro save sync",
        "description": ("Unofficial fork of BCD by thebcd69 (https://github.com/thebcd69/bcd-games) "
                        "with save sync to a self-hosted Hiro server. Not the official BCD."),
        "website": f"{base}/tree/hiro",
        "iconURL": icon,
        "apps": [{
            "name": "BCD Hiro",
            "bundleIdentifier": info["CFBundleIdentifier"],
            "developerName": "thebcd69 (BCD); Hiro fork",
            "subtitle": "Windows games on iPhone, saves synced with Hiro",
            "localizedDescription": ("Unofficial fork of BCD with Hiro save sync. BCD runs Windows games "
                                     "on iPhone and iPad; it needs iOS 18 or later and JIT."),
            "iconURL": icon,
            "category": "games",
            "versions": versions(version, previous, info["CFBundleIdentifier"]),
            "appPermissions": permissions,
        }],
        "news": [],
    }


def versions(new, previous, bundle_id):
    """The new version first, then the previous source's versions of the same app, newest first."""
    older = []
    if previous:
        for app in previous.get("apps", []):
            if app.get("bundleIdentifier") == bundle_id:
                older = [v for v in app.get("versions", []) if v.get("downloadURL") != new["downloadURL"]]
    return ([new] + older)[:KEEP_VERSIONS]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--ipa", type=Path, required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--tag", required=True)
    p.add_argument("--notes", default="")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--previous", type=Path, help="the last release's source.json, whose versions are kept")
    a = p.parse_args()
    previous = json.loads(a.previous.read_text()) if a.previous and a.previous.is_file() else None
    source = make_source(a.repo, a.tag, a.ipa, a.notes or a.tag, previous)
    a.out.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n")
    v = source["apps"][0]["versions"][0]
    print(f"source for {source['apps'][0]['bundleIdentifier']} {v['version']} ({v['buildVersion']})")


if __name__ == "__main__":
    main()
