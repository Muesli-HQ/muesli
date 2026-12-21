#!/usr/bin/env python3
"""Release-channel regression checks: no builds, credentials, or publication."""
import base64
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from validate_alpha_feed import validate, validate_transition
from merge_appcast_item import INSERTION_MARKER, merge_appcast_item
from xml.etree import ElementTree as ET
from verify_alpha_bundle import verify, FEED, EDKEY

ROOT = Path(__file__).resolve().parents[1]
SIGNATURE = base64.b64encode(bytes(64)).decode("ascii")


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
                    f'<enclosure length="12" sparkle:edSignature="{SIGNATURE}" url="https://example.test/unpublished.dmg"/>'
                    '</item></channel></rss>')
                validate(alpha, stable, version)
                merge_appcast_item(alpha, generated, version.replace("-alpha.", "a"), alpha)
            self.assertEqual(len(ET.parse(alpha).findall("channel/item")), 2)
            validate(alpha, stable, "0.8.7-alpha.11")
            for version in ["0.8.7-alpha.2", "0.8.7-alpha.10", "0.8.6-alpha.11", "0.8.7"]:
                with self.subTest(version=version), self.assertRaises(ValueError):
                    validate(alpha, stable, version)

    def test_initial_and_appended_items_require_fresh_signed_metadata(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            stable = root / "stable.xml"
            stable.write_text('<rss xmlns:s="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                              '<channel><item><s:version>0.8.8</s:version></item></channel></rss>')
            empty = root / "empty.xml"
            template = ('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                        f'<channel><link>{FEED}</link>{{}}</channel></rss>')
            empty.write_text(template.format(""))
            validate_transition(None, empty, stable)
            validate_transition(empty, empty, stable)
            candidate = root / "candidate.xml"
            item = ('<item><sparkle:version>0.8.9a1</sparkle:version>'
                    '<sparkle:shortVersionString>0.8.9-alpha.1</sparkle:shortVersionString>'
                    '<enclosure url="https://github.com/Muesli-HQ/muesli/releases/download/'
                    'v0.8.9-alpha.1/Muesli-0.8.9-alpha.1.dmg" '
                    f'length="12" sparkle:edSignature="{SIGNATURE}"/></item>')
            for previous in (None, empty):
                candidate.write_text(template.format(item))
                validate_transition(previous, candidate, stable, "v0.8.8")
                for tag in ("v0.8.9", "v0.9.0", ""):
                    with self.subTest(previous=previous, tag=tag), self.assertRaises(ValueError):
                        validate_transition(previous, candidate, stable, tag)
                for broken in (item.replace('length="12"', ''), item.replace('length="12"', 'length="0"'),
                               item.replace(f'sparkle:edSignature="{SIGNATURE}"', ''),
                               item.replace(SIGNATURE, "AAAA"), item.replace(SIGNATURE, "?"),
                               item.replace("0.8.9", "0.8.8")):
                    candidate.write_text(template.format(broken))
                    with self.subTest(previous=previous, broken=broken), self.assertRaises(ValueError):
                        validate_transition(previous, candidate, stable, "v0.8.7")

    def test_recover_feed_uses_verified_item_and_fresh_history(self):
        # Exercise the actual release script without macOS tooling, network or signing.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "scripts"
            scripts.mkdir()
            for name in ("release-alpha.sh", "muesli_alpha_channel.sh", "muesli_spm_cache.sh",
                         "merge_appcast_item.py", "validate_alpha_feed.py"):
                shutil.copy(ROOT / "scripts" / name, scripts)
            (root / "docs").mkdir()
            local = root / "docs/appcast-alpha.xml"
            remote = root / "remote.xml"
            stable = root / "stable.xml"
            empty = ('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                     f'<channel><link>{FEED}</link>\n{INSERTION_MARKER}</channel></rss>')
            local.write_text(empty)
            stable.write_text('<rss xmlns:s="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                              '<channel><item><s:version>0.8.8</s:version></item></channel></rss>')

            def feed(iteration):
                version = f"0.8.9-alpha.{iteration}"
                item = (f"<item><sparkle:version>0.8.9a{iteration}</sparkle:version>"
                        f"<sparkle:shortVersionString>{version}</sparkle:shortVersionString>"
                        f'<enclosure length="12" sparkle:edSignature="{SIGNATURE}" '
                        f'url="https://github.com/Muesli-HQ/muesli/releases/download/'
                        f'v{version}/Muesli-{version}.dmg"/></item>\n')
                return empty.replace(INSERTION_MARKER, INSERTION_MARKER + item)

            def stub(name, body):
                path = scripts / name
                path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
                path.chmod(0o755)

            stub("git", """
case "$1" in
  status|diff) ;;
  fetch) touch fetched ;;
  rev-parse) test -f fetched && echo snapshot ;;
  show) case "$2" in
    snapshot:docs/appcast-alpha.xml) cat remote.xml ;;
    snapshot:docs/appcast.xml) cat stable.xml ;;
    *) exit 1 ;;
  esac ;;
  *) exit 1 ;;
esac""")
            stub("gh", """
case "$1 $2" in
  "release view") if [[ "$*" == *isDraft* ]]; then echo true; else echo fixture; fi ;;
  "release download") cp Muesli-0.8.9-alpha.2.* "${!#}/" ;;
  "api repos/Muesli-HQ/muesli/releases/latest") echo v0.8.8 ;;
  *) exit 1 ;;
esac""")
            stub("hdiutil", r'if [[ "$1" == attach ]]; then printf "disk\t/Volumes/Test\n"; fi')
            stub("verify_update_flow.sh", """
test "$1" = --appcast && test -s "$2"
test "$9" = --dmg
test "$(cat "${10}")" = verified
""")
            stub("verify_signed_cloud_entitlements.sh", "exit 0")
            (scripts / "verify_alpha_bundle.py").write_text("pass\n")
            (root / "Muesli-0.8.9-alpha.2.xml").write_text(feed(2))
            dmg = root / "Muesli-0.8.9-alpha.2.dmg"

            def recover():
                return subprocess.run(
                    ["bash", str(scripts / "release-alpha.sh"), "0.8.9-alpha.2", "--recover-feed"],
                    env={**os.environ, "PATH": f"{scripts}:{os.environ['PATH']}"},
                    cwd=root, text=True, capture_output=True,
                )

            dmg.write_text("wrong")
            remote.write_text(feed(1))
            self.assertNotEqual(recover().returncode, 0)
            self.assertEqual(local.read_text(), empty)
            dmg.write_text("verified")
            remote.write_text(feed(3))
            stale = recover()
            self.assertNotEqual(stale.returncode, 0)
            self.assertIn("newer than the published alpha", stale.stderr)
            self.assertEqual(local.read_text(), empty)
            remote.write_text(feed(1))
            result = recover()
            self.assertEqual(result.returncode, 0, result.stderr)
            validate_transition(remote, local, stable)
            self.assertEqual(len(ET.parse(local).findall("channel/item")), 2)
            with self.assertRaises(ValueError):
                validate_transition(remote, root / "Muesli-0.8.9-alpha.2.xml", stable)
            remote.write_text(feed(1).replace("<item>", "<item><title>Changed</title>"))
            with self.assertRaises(ValueError):
                validate_transition(remote, local, stable)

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
