#!/usr/bin/env python3
"""Verify same-app identity before an alpha artifact can be distributed."""
import argparse
import plistlib
from pathlib import Path
from validate_alpha_feed import alpha_version

FEED = "https://muesli-hq.github.io/muesli/appcast-alpha.xml"
EDKEY = "ok9CQBJ3f0MJ2GXuGBubc6VyeWyb5exmqP2b9DceqH4="


def verify(app: Path, version: str):
    alpha_version(version)
    if app.name != "Muesli.app":
        raise ValueError("Alpha must replace Muesli.app")
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    expected = {
        "CFBundleIdentifier": "com.muesli.app",
        "CFBundleExecutable": "Muesli",
        "CFBundleDisplayName": "muesli",
        "MuesliSupportDirectoryName": "Muesli",
        "CFBundleVersion": version.replace("-alpha.", "a"),
        "CFBundleShortVersionString": version,
        "MuesliReleaseChannel": "alpha",
        "MuesliBuildBadge": "ALPHA",
        "SUFeedURL": FEED,
        "SUPublicEDKey": EDKEY,
    }
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError(f"Alpha bundle mismatch: {key}")
    if not (app / "Contents/embedded.provisionprofile").is_file():
        raise ValueError("Alpha must retain the stable app's CloudKit provisioning")
    if not (app / "Contents/MacOS/Muesli").is_file():
        raise ValueError("Alpha executable missing")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("version")
    args = parser.parse_args()
    try:
        verify(args.app, args.version)
    except (ValueError, OSError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"{error}\n")
    print("Alpha app identity, local data path, and feed verified.")
