#!/usr/bin/env python3
"""Add/replace one version of MathsMaster in the SideStore/AltStore source (sidestore/apps.json).

usage: update-sidestore-feed.py FEED.json VERSION SIZE_BYTES NOTES [TAG]

Newest version first; older versions are preserved. Re-running for the same version replaces its entry.
"""
import json, os, sys
from datetime import datetime, timezone

REPO = "DarkInTheNight/MathsMaster"
BUNDLE_ID = "com.darkinthenight.mathsmaster"
RAW = f"https://raw.githubusercontent.com/{REPO}/main/sidestore"
MIC = "Record voice notes and questions to transcribe into MathsMaster."


def vkey(v):
    return tuple(int(p) if p.isdigit() else 0 for p in v.split("."))


def main():
    feed_path, version, size, notes = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    tag = sys.argv[5] if len(sys.argv) > 5 else f"ios-v{version}"
    date = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    url = f"https://github.com/{REPO}/releases/download/{tag}/MathsMaster-v{version}.ipa"

    feed = json.load(open(feed_path)) if os.path.exists(feed_path) else {}
    old = (feed.get("apps") or [{}])[0] if feed.get("apps") else {}
    versions = [v for v in old.get("versions", []) if v.get("version") != version]
    versions.append({"version": version, "date": date, "localizedDescription": notes,
                     "downloadURL": url, "size": size, "minOSVersion": "26.0"})
    versions.sort(key=lambda v: vkey(v["version"]), reverse=True)
    latest = versions[0]

    app = {
        "name": "MathsMaster",
        "bundleIdentifier": BUNDLE_ID,
        "developerName": "DarkInTheNight",
        "subtitle": "Cambridge Part IB maths hub",
        "localizedDescription": "The hub for the whole maths degree: courses, lecture-note PDFs with Apple Pencil "
                                "annotation, example sheets, handwritten notes and spaced-repetition flashcards.",
        "tintColor": "#0D9488",
        "iconURL": f"{RAW}/icon.png",
        "category": "productivity",
        "screenshotURLs": [],
        "versions": versions,
        # Legacy (pre-v2) fields, kept so older SideStore/AltStore builds also see the latest version.
        "version": latest["version"], "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"], "size": latest["size"], "minOSVersion": "26.0",
        "appPermissions": {"entitlements": [], "privacy": {"NSMicrophoneUsageDescription": MIC}},
    }
    src = {
        "name": "MathsMaster",
        "subtitle": "Builds of MathsMaster for SideStore",
        "description": "Unsigned MathsMaster builds. SideStore re-signs them on your iPad with your Apple ID.",
        "identifier": "com.darkinthenight.mathsmaster.source",
        "sourceURL": f"{RAW}/apps.json",
        "iconURL": f"{RAW}/icon.png",
        "tintColor": "#0D9488",
        "apps": [app],
        "news": [],
    }
    os.makedirs(os.path.dirname(os.path.abspath(feed_path)), exist_ok=True)
    with open(feed_path, "w") as f:
        json.dump(src, f, indent=2, ensure_ascii=False)
        f.write("\n")


main()
