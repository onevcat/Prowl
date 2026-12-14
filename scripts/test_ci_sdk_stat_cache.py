import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class SDKStatCacheTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.destination = self.root / "Derived Data/SDKStatCaches.noindex"
        self.destination.mkdir(parents=True)
        self.cached = self.destination / "macosx27.0-26A425-hash.sdkstatcache"
        self.cached.write_text("old")
        (self.root / "xcrun").write_text("""#!/bin/sh
case "$3" in
  --show-sdk-path) echo "/Xcode Tools/MacOSX27.0.sdk" ;;
  --show-sdk-version) echo 27.0 ;;
  --show-sdk-build-version) echo 26A425 ;;
  clang-stat-cache)
    test "$4" = "/Xcode Tools/MacOSX27.0.sdk" && test "$5" = -o || exit 10
    printf new > "$6"
    exit "${TOOL_STATUS:-0}" ;;
  *) exit 11 ;;
esac
""")
        (self.root / "xcrun").chmod(0o755)

    def invoke(self, action, **settings):
        script = Path(__file__).with_name("ci-sdk-stat-cache.sh")
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                   PROWL_DERIVED_DATA_PATH=str(self.destination.parent))
        env.update(settings)
        return subprocess.run(["bash", script, action, self.root], env=env, capture_output=True, text=True)

    def test_only_replace_the_matching_archive_entry_after_restore(self):
        other = self.destination / "macosx27.0-other-hash.sdkstatcache"
        other.write_text("untouched")
        self.assertEqual(self.invoke("prepare").returncode, 0)
        self.assertEqual(self.cached.read_text(), "old")
        self.assertEqual(self.invoke("install").returncode, 0)
        self.assertEqual(self.cached.read_text(), "new")
        self.assertEqual(other.read_text(), "untouched")

    def test_one_scan_can_seed_two_independent_swiftpm_builds(self):
        other = self.root / "Relay/.build/out/SDKStatCaches.noindex"
        other.mkdir(parents=True)
        second = other / self.cached.name
        second.write_text("other")
        self.assertEqual(self.invoke("prepare").returncode, 0)
        self.assertEqual(self.invoke("install").returncode, 0)
        self.assertEqual(self.invoke("install", PROWL_DERIVED_DATA_PATH=str(other.parent)).returncode, 0)
        self.assertEqual([self.cached.read_text(), second.read_text()], ["new", "new"])
        self.cached.write_text("updated")
        self.assertEqual(second.read_text(), "new")

    def test_ambiguous_or_missing_paths_are_left_to_xcode(self):
        second = self.destination / "macosx27.0-26A425-other.sdkstatcache"
        second.write_text("other")
        self.assertEqual(self.invoke("prepare").returncode, 0)
        self.assertEqual(self.invoke("install").returncode, 0)
        self.assertEqual([self.cached.read_text(), second.read_text()], ["old", "other"])
        second.unlink()
        self.cached.unlink()
        self.assertEqual(self.invoke("install").returncode, 0)
        self.assertEqual(list(self.destination.iterdir()), [])

    def test_a_failed_scan_cannot_publish_partial_output(self):
        self.assertNotEqual(self.invoke("prepare", TOOL_STATUS="4").returncode, 0)
        self.assertEqual(self.invoke("install").returncode, 0)
        self.assertEqual(self.cached.read_text(), "old")
