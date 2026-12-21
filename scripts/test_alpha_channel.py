#!/usr/bin/env python3
"""Release-channel regression checks: no builds, credentials, or publication."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from validate_alpha_feed import validate
from merge_appcast_item import INSERTION_MARKER, merge_appcast_item
from xml.etree import ElementTree as ET
from verify_alpha_bundle import verify, FEED, EDKEY

ROOT = Path(__file__).resolve().parents[1]


class AlphaChannelTests(unittest.TestCase):
    def plan(self, version="0.8.7-alpha.1", **env):
        return subprocess.run(
            ["bash", str(ROOT / "scripts/release-alpha.sh"), version, "--plan"],
            env={**os.environ, **env}, text=True, capture_output=True,
        )

    def test_plan_preserves_identity_and_ignores_inherited_app_settings(self):
        result = self.plan(MUESLI_APP_NAME="MuesliDevC", MUESLI_SUPPORT_DIR_NAME="Wrong",
                           MUESLI_INSTALL_DIR="/Applications",
                           MUESLI_SPARKLE_FEED_URL="https://example.test/wrong")
        self.assertEqual(result.returncode, 0, result.stderr)
        config = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
        expected = {
            "MUESLI_APP_NAME": "Muesli", "MUESLI_APP_BUNDLE_NAME": "Muesli.app",
            "MUESLI_BUNDLE_ID": "com.muesli.app", "MUESLI_SUPPORT_DIR_NAME": "Muesli",
            "MUESLI_EXECUTABLE_NAME": "Muesli", "MUESLI_RELEASE_CHANNEL": "alpha",
            "MUESLI_SPARKLE_FEED_URL": FEED, "MUESLI_SPARKLE_EDKEY": EDKEY,
            "MUESLI_BUNDLE_VERSION": "0.8.7a1",
            "MUESLI_SHORT_VERSION": "0.8.7-alpha.1", "MUESLI_SKIP_SIGN": "0",
        }
        for key, value in expected.items():
            self.assertEqual(config[key], value)
        self.assertTrue(config["MUESLI_INSTALL_DIR"].startswith(str(ROOT / "dist-release/alpha/")))
        self.assertEqual(config["MUESLI_ICLOUD_CONTAINER_ENVIRONMENT"], "Production")

    def test_rejects_stable_tags_traversal_and_invalid_versions(self):
        for version in ["", "0.8.7", "v0.8.7-alpha.1", "0.8.7-beta.1",
                        "../0.8.7-alpha.1", "0.8.7-alpha.0", "0.8.7-alpha.01", "0.8.7-alpha.256"]:
            with self.subTest(version=version):
                self.assertNotEqual(self.plan(version).returncode, 0)

    def test_feed_isolation(self):
        validate(ROOT / "docs/appcast-alpha.xml", ROOT / "docs/appcast.xml")
        alpha = ET.parse(ROOT / "docs/appcast-alpha.xml").getroot()
        self.assertEqual(alpha.findtext("channel/link"), FEED)
        # An empty feed is valid before first publication; entries are alpha-only later.
        ns = {"s": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
        for item in alpha.findall("channel/item"):
            self.assertIn("-alpha.", item.findtext("s:shortVersionString", namespaces=ns))
        for item in ET.parse(ROOT / "docs/appcast.xml").findall("channel/item"):
            self.assertNotIn("-alpha.", item.findtext("s:shortVersionString", "", ns))
            self.assertNotRegex(item.findtext("s:version", "", ns), r"a[0-9]+$")

    def test_alpha_feed_history_and_version_guards(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            alpha = temp / "alpha.xml"
            stable = temp / "stable.xml"
            generated = temp / "generated.xml"
            # Keep this history independent of any real releases in the feed.
            alpha.write_text(
                '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                f'<channel><link>{FEED}</link>\n{INSERTION_MARKER}</channel></rss>'
            )
            stable.write_text('<rss xmlns:s="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><s:version>0.8.6</s:version></item></channel></rss>')
            validate(alpha, stable, "0.8.7-alpha.1")
            # The latest published DMG can lead the stable feed, or lag it.
            validate(alpha, stable, "0.8.8-alpha.1", "v0.8.7")
            for tag in ["v0.8.7", "v0.8.8", "v0.8.7-alpha.2", ""]:
                with self.subTest(tag=tag), self.assertRaises(ValueError):
                    validate(alpha, stable, "0.8.7-alpha.1", tag)
            with self.assertRaises(ValueError):
                validate(alpha, stable, "0.8.6-alpha.1", "v0.8.5")
            with self.assertRaises(ValueError):
                validate(alpha, stable, "0.8.6-alpha.1")
            for version in ["0.8.7-alpha.1", "0.8.7-alpha.10"]:
                generated.write_text(
                    '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>'
                    f'<sparkle:version>{version.replace("-alpha.", "a")}</sparkle:version>'
                    f'<sparkle:shortVersionString>{version}</sparkle:shortVersionString>'
                    '<enclosure url="https://example.test/unpublished.dmg"/>'
                    '</item></channel></rss>')
                validate(alpha, stable, version)
                merge_appcast_item(alpha, generated, version.replace("-alpha.", "a"), alpha)
            self.assertEqual(len(ET.parse(alpha).findall("channel/item")), 2)
            validate(alpha, stable, "0.8.7-alpha.11")
            for version in ["0.8.7-alpha.2", "0.8.7-alpha.10", "0.8.6-alpha.11", "0.8.7"]:
                with self.subTest(version=version), self.assertRaises(ValueError):
                    validate(alpha, stable, version)

    def test_plan_does_not_modify_any_feed(self):
        feeds = list((ROOT / "docs").glob("appcast*.xml"))
        before = {p: p.read_bytes() for p in feeds}
        self.assertEqual(self.plan().returncode, 0)
        self.assertEqual(before, {p: p.read_bytes() for p in feeds})

    def test_artifact_validation_rejects_data_path_and_feed_drift(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "Muesli.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/MacOS/Muesli").touch()
            (app / "Contents/embedded.provisionprofile").touch()
            plist = app / "Contents/Info.plist"
            info = {
                "CFBundleIdentifier": "com.muesli.app", "CFBundleExecutable": "Muesli",
                "CFBundleDisplayName": "muesli", "MuesliSupportDirectoryName": "Muesli",
                "CFBundleVersion": "0.8.7a1", "CFBundleShortVersionString": "0.8.7-alpha.1",
                "MuesliReleaseChannel": "alpha", "MuesliBuildBadge": "ALPHA",
                "SUFeedURL": FEED, "SUPublicEDKey": EDKEY,
            }
            plist.write_bytes(plistlib.dumps(info))
            verify(app, "0.8.7-alpha.1")
            invalid = {**info, "CFBundleVersion": "0.8.7a256", "CFBundleShortVersionString": "0.8.7-alpha.256"}
            plist.write_bytes(plistlib.dumps(invalid))
            with self.assertRaises(ValueError):
                verify(app, "0.8.7-alpha.256")
            for key in info:
                plist.write_bytes(plistlib.dumps({**info, key: "wrong"}))
                with self.subTest(key=key), self.assertRaises(ValueError):
                    verify(app, "0.8.7-alpha.1")


if __name__ == "__main__":
    unittest.main()
