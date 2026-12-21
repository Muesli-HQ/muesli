#!/usr/bin/env python3
"""Check the alpha-only feed and reject obsolete or reused release versions."""
import argparse
import base64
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
        if len(item.findall(".//enclosure")) != 1 or NS + "deltaFrom" in enclosure.attrib:
            raise ValueError("Expected one full alpha download")
        if not re.fullmatch(r"[1-9][0-9]*", enclosure.get("length", "")):
            raise ValueError("Alpha download length must be a positive integer")
        signature = enclosure.get(NS + "edSignature", "")
        if len(base64.b64decode(signature, validate=True)) != 64:
            raise ValueError("Invalid alpha download signature length")
        if item.findtext(NS + "version") != value.replace("-alpha.", "a"):
            raise ValueError("Incorrect alpha comparison version")
    if versions != sorted(set(versions), reverse=True):
        raise ValueError("Alpha releases must be unique and ordered newest first")
    if next_version:
        version = alpha_version(next_version)
        if versions and version <= versions[0]:
            raise ValueError("New alpha must be newer than the published alpha")
        check_stable_base(version, stable_path, published_tag)


def check_stable_base(version, stable_path, published_tag):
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


def validate_transition(previous, candidate, stable, published_tag=None):
    """A metadata PR may prepend one newer release and must retain every old item."""
    validate(candidate, stable)
    if previous is not None and previous.read_bytes() == candidate.read_bytes():
        return
    prior = ET.parse(previous).findall("channel/item") if previous is not None else []
    current = ET.parse(candidate).findall("channel/item")
    if previous is None and not current:
        return  # The infrastructure PR starts with an empty feed.
    if len(current) != len(prior) + 1 or any(
        ET.tostring(old) != ET.tostring(new) for old, new in zip(prior, current[1:])
    ):
        raise ValueError("Alpha metadata must prepend one item without changing history")
    # validate() already checked strict ordering across the whole candidate.
    newest = current[0].findtext(NS + "shortVersionString")
    check_stable_base(alpha_version(newest), stable, published_tag)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--alpha", type=Path, required=True)
    parser.add_argument("--stable", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--next-version")
    mode.add_argument("--initial", action="store_true")
    parser.add_argument("--published-tag")
    mode.add_argument("--previous", type=Path)
    args = parser.parse_args()
    try:
        if args.initial or args.previous:
            validate_transition(args.previous, args.alpha, args.stable, args.published_tag)
        else:
            validate(args.alpha, args.stable, args.next_version, args.published_tag)
    except (ValueError, OSError, ET.ParseError) as error:
        parser.exit(1, f"{error}\n")
    print("Alpha feed isolation and version order verified.")
