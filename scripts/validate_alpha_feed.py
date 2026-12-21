#!/usr/bin/env python3
"""Check the alpha-only feed and reject obsolete or reused release versions."""
import argparse
import re
from pathlib import Path
from xml.etree import ElementTree as ET

NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def alpha_version(value):
    match = re.fullmatch(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)-alpha\.([1-9]\d*)", value)
    if not match:
        raise ValueError("Invalid alpha version")
    values = tuple(map(int, match.groups()))
    if values[3] > 255:
        raise ValueError("Apple prerelease build number exceeds 255")
    return values


def validate(alpha_path, stable_path, next_version=None, published_tag=None):
    root = ET.parse(alpha_path)
    if root.findtext("channel/link") != "https://muesli-hq.github.io/muesli/appcast-alpha.xml":
        raise ValueError("Incorrect alpha feed URL")
    versions = []
    for item in root.findall("channel/item"):
        value = item.findtext(NS + "shortVersionString", "")
        versions.append(alpha_version(value))
        enclosure = item.find("enclosure")
        if enclosure is None or enclosure.get("url") != (
            f"https://github.com/Muesli-HQ/muesli/releases/download/v{value}/Muesli-{value}.dmg"
        ):
            raise ValueError("Noncanonical alpha download URL")
        if item.findtext(NS + "version") != value.replace("-alpha.", "a"):
            raise ValueError("Incorrect alpha comparison version")
    if versions != sorted(set(versions), reverse=True):
        raise ValueError("Alpha releases must be unique and ordered newest first")
    if next_version:
        version = alpha_version(next_version)
        if versions and version <= versions[0]:
            raise ValueError("New alpha must be newer than the published alpha")
        stable = ET.parse(stable_path).findtext("channel/item/" + NS + "version", "")
        if not re.fullmatch(r"\d+\.\d+\.\d+", stable):
            raise ValueError("Stable build version scheme changed; review alpha ordering")
        stable_base = tuple(map(int, stable.split(".")))
        if published_tag is not None:
            if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", published_tag):
                raise ValueError("Expected the latest public stable tag in vX.Y.Z format")
            stable_base = max(stable_base, tuple(map(int, published_tag[1:].split("."))))
        if version[:3] <= stable_base:
            raise ValueError("Alpha base version must be newer than the current stable release")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--alpha", type=Path, required=True)
    parser.add_argument("--stable", type=Path, required=True)
    parser.add_argument("--next-version")
    parser.add_argument("--published-tag")
    args = parser.parse_args()
    try:
        validate(args.alpha, args.stable, args.next_version, args.published_tag)
    except (ValueError, OSError, ET.ParseError) as error:
        parser.exit(1, f"{error}\n")
    print("Alpha feed isolation and version order verified.")
