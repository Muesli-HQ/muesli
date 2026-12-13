"""Exercise the real build entry points without touching installed dev apps."""
import fcntl
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import unittest


class LaneCacheTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.cache = self.home / "Library/Caches/muesli-spm"
        self.trees = [self.home / name for name in ("first checkout", "other")]
        for tree in self.trees:
            (tree / "native/MuesliXcode").mkdir(parents=True)
            (tree / "scripts").mkdir()
            for script in ("dev-test", "canary-test", "local-test", "build_native_app", "muesli_spm_cache",
                           "muesli_telemetry_channels", "localvqe_runtime", "muesli_build_badge"):
                shutil.copy(Path(__file__).with_name(script + ".sh"), tree / "scripts")
        tools = self.home / "bin"
        tools.mkdir()
        self.env = dict(HOME=str(self.home), PATH=str(tools) + ":" + os.environ["PATH"])
        for name, body in {
            "pkill": 'touch "$HOME/stop-attempt"',
            "launchctl": ":", "open": "exit 99", "sleep": ":", "xcodegen": ":",
            "xcodebuild": 'echo "$@"; exit 42',
            "swift": 'echo "$@"; exit 42',
        }.items():
            path = tools / name
            path.write_text("#!/bin/bash\n" + body + "\n")
            path.chmod(0o755)

    def invoke(self, *cmd, tree=0, status=42, **env):
        result = subprocess.run(["./scripts/" + cmd[0], *cmd[1:]], cwd=self.trees[tree],
                                env={**self.env, **env}, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_canary_claims_default_before_stopping_app(self):
        locks = self.cache / ".lane-locks"
        locks.mkdir(parents=True)
        with (locks / "default.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertIn("busy", self.invoke("canary-test.sh", "--no-seed", status=1))
            self.assertFalse((self.home / "stop-attempt").exists())
        out = self.invoke("canary-test.sh", "--no-seed")
        self.assertIn(f"--scratch-path {self.cache}/lanes/default", out)

    def test_cli_follows_installed_lane_even_with_cached_binaries(self):
        tree = self.trees[0]
        relative = Path("skills/muesli-agent/scripts/resolve_muesli_cli.sh")
        runner = tree / relative
        runner.parent.mkdir(parents=True)
        source = (Path(__file__).resolve().parents[1] / relative).read_text()
        self.assertIn("/Applications/MuesliDev", source)
        runner.write_text(source.replace("/Applications/", "$HOME/Applications/"))
        runner.chmod(0o755)
        for config in ("debug", "release"):
            cached = self.cache / "lanes/default" / config / "muesli-cli"
            cached.parent.mkdir(parents=True)
            cached.write_text("#!/bin/bash\nexit 99\n")
            cached.chmod(0o755)
        missing = self.invoke("../" + str(relative), "--", "info", status=1)
        self.assertIn("Missing development CLI", missing)
        for lane in ("", "A", "B", "C"):
            app = "MuesliDev" + lane
            installed = self.home / "Applications" / (app + ".app/Contents/MacOS/muesli-cli")
            installed.parent.mkdir(parents=True)
            installed.write_text('#!/bin/bash\necho "$0|$MUESLI_SUPPORT_DIR|$MUESLI_DB_PATH|$*"\n')
            installed.chmod(0o755)
            args = ["--lane", lane] if lane else []
            out = self.invoke("../" + str(relative), *args, "--", "info", status=0)
            support = self.home / "Library/Application Support" / app
            self.assertEqual(out.strip(), f"{installed}|{support}|{support}/muesli.db|info")
        self.invoke("../" + str(relative), "--", "info", "--db-path=other", status=2)

    def test_catalog_signers_find_lane_tool(self):
        root = Path(__file__).resolve().parents[1]
        tree = self.trees[0]
        (tree / "docs/models").mkdir(parents=True)
        shutil.copy(root / "scripts/cleanup_model_catalog.py", tree / "scripts")
        signer = self.cache / "lanes/A/artifacts/sparkle/Sparkle/bin/sign_update"
        signer.parent.mkdir(parents=True)
        signer.write_text('#!/bin/bash\necho "$3" >&2\nexit 42\n')
        signer.chmod(0o755)
        for kind in ("cleanup", "dictation"):
            name = f"sign_{kind}_model_catalog.sh"
            shutil.copy(root / "scripts" / name, tree / "scripts")
            catalog = f"docs/models/{kind}-models.json"
            shutil.copy(root / catalog, tree / catalog)
            self.assertIn(str(tree / catalog), self.invoke(name))

    def test_lanes_across_checkouts(self):
        for slot in ("default", "A", "B", "C"):
            args = [] if slot == "default" else ["--lane", slot]
            name = "MuesliDev" + ("" if not args else slot)
            for tree in (0, 1):
                out = self.invoke("dev-test.sh", *args, tree=tree)
                path = self.cache / "lanes" / slot
                self.assertIn(f"scratch path: {path}\n", out)
                self.assertIn(f"-derivedDataPath {path}/xcodebuild/{name}-debug", out)
        self.assertFalse((self.cache / "worktrees").exists())

    def test_warm_alias_and_overrides(self):
        old = self.cache / "worktrees/old/dev"
        old.mkdir(parents=True)
        (self.cache / "lanes").mkdir()
        (self.cache / "lanes/B").symlink_to(old)
        out = self.invoke("dev-test.sh", "--lane=b", "--release")
        self.assertIn(f"-derivedDataPath {old}/xcodebuild/MuesliDevB-release", out)
        out = self.invoke("dev-test.sh", MUESLI_SWIFTPM_SCRATCH_PATH=str(self.home / "custom"),
                          MUESLI_XCODEBUILD_DERIVED_DATA=str(self.home / "derived"))
        self.assertIn(f"scratch path: {self.home}/custom", out)
        self.assertIn(f"-derivedDataPath {self.home}/derived", out)
        out = self.invoke("build_native_app.sh", "release", MUESLI_USE_XCODE_BUILD="1")
        self.assertIn(f"-derivedDataPath {self.cache}/release/xcodebuild/Muesli-release", out)
        out = self.invoke("build_native_app.sh", "debug", MUESLI_APP_NAME="MuesliDevC")
        self.assertIn(f"--scratch-path {self.cache}/lanes/C", out)

    def test_test_slots(self):
        for slot, args in (("test", []), ("test2", ["--second"])):
            out = self.invoke("local-test.sh", *args, "--filter", "Foo")
            self.assertIn(f"--scratch-path {self.cache}/lanes/{slot} --filter Foo", out)
        out = self.invoke("local-test.sh", MUESLI_DISABLE_SWIFTPM_SCRATCH_PATH="1")
        self.assertNotIn("--scratch-path", out)
        out = self.invoke("local-test.sh", MUESLI_EXTERNAL_SPM_CACHE_ROOT=str(self.home),
                          MUESLI_SWIFTPM_SCRATCH_CHANNEL="custom")
        self.assertIn(f"--scratch-path {self.home}/custom", out)
        self.invoke("local-test.sh", "--skip-build", status=2)

    def test_busy_slot_fails_before_stopping_app(self):
        locks = self.cache / ".lane-locks"
        locks.mkdir(parents=True)
        with (locks / "A.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertIn("busy", self.invoke("dev-test.sh", "--lane", "A", status=1))
            self.assertFalse((self.home / "stop-attempt").exists())
            self.invoke("dev-test.sh", "--lane", "B")

    def test_automatic_fallback_and_retry(self):
        locks = self.cache / ".lane-locks"
        locks.mkdir(parents=True)
        with (locks / "test.lock").open("a") as first, (locks / "test2.lock").open("a") as second:
            fcntl.flock(first, fcntl.LOCK_EX)
            out = self.invoke("local-test.sh", "--filter", "Foo", tree=1)
            self.assertIn(f"--scratch-path {self.cache}/lanes/test2 --filter Foo", out)
            fcntl.flock(second, fcntl.LOCK_EX)
            with subprocess.Popen(["./scripts/local-test.sh"], cwd=self.trees[0], env=self.env,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                try:
                    self.assertTrue(select.select([proc.stderr], [], [], 10)[0])
                    self.assertIn("Waiting", proc.stderr.readline())
                    self.assertIsNone(proc.poll())
                    fcntl.flock(first, fcntl.LOCK_UN)
                    out, err = proc.communicate(timeout=10)
                    self.assertEqual(proc.returncode, 42, err)
                    self.assertIn(f"--scratch-path {self.cache}/lanes/test\n", out)
                finally:
                    if proc.poll() is None:
                        proc.kill()
        self.assertEqual({p.name for p in locks.iterdir()}, {"test.lock", "test2.lock"})


if __name__ == "__main__":
    unittest.main()
