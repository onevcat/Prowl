import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).parent


class ReleaseChangesTests(unittest.TestCase):
    """`release-changes.sh` counts each platform's commits since that platform's own tag."""

    def setUp(self):
        self.repo = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.repo)
        (self.repo / "scripts").mkdir()
        for name in ("release-changes.sh", "release-platforms.sh"):
            shutil.copy(SCRIPTS / name, self.repo / "scripts" / name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        self.git("config", "tag.gpgSign", "false")
        self.git("config", "commit.gpgSign", "false")
        self.commit("README.md", "Add the scripts")

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.repo, check=True, capture_output=True, text=True
        ).stdout

    def commit(self, path, message):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        with file.open("a") as handle:
            handle.write(message + "\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def changes(self, *platforms):
        output = subprocess.run(
            ["bash", "scripts/release-changes.sh", "--json", *platforms],
            cwd=self.repo,
            check=True,
            capture_output=True,
            text=True,
        ).stdout
        return {row["platform"]: row for row in json.loads(output)}

    def test_each_platform_counts_from_its_own_tag(self):
        self.commit("App/Sources/A.swift", "Mac change before the release")
        self.git("tag", "v2026.1.1")
        self.commit("Mirror/iOS/App/B.swift", "iOS change after the Mac release")
        self.git("tag", "-a", "mirror-ios/v2026.1.2", "-m", "iOS")
        self.commit("App/Sources/A.swift", "Mac change after both releases")

        rows = self.changes()

        self.assertEqual(rows["macos"]["previous_tag"], "v2026.1.1")
        self.assertEqual(rows["macos"]["commits"], 1)
        self.assertEqual(rows["ios"]["previous_tag"], "mirror-ios/v2026.1.2")
        self.assertEqual(rows["ios"]["commits"], 0)
        self.assertEqual(set(rows), {"macos", "ios"})

    def test_shared_mirror_sources_count_for_mac_and_ios(self):
        self.git("tag", "v2026.1.1")
        self.git("tag", "-a", "mirror-ios/v2026.1.1", "-m", "iOS")
        self.commit("Mirror/Shared/Wire.swift", "Change the wire format")

        rows = self.changes("macos", "ios")

        self.assertEqual(rows["macos"]["commits"], 1)
        self.assertEqual(rows["ios"]["commits"], 1)

    def test_app_store_listing_is_not_an_ios_change(self):
        self.git("tag", "-a", "mirror-ios/v2026.1.1", "-m", "iOS")
        self.commit("Mirror/iOS/AppStore/metadata/version/2026.1.2/en-US.json", "Add the listing")

        self.assertEqual(self.changes("ios")["ios"]["commits"], 0)

    def test_android_is_not_released(self):
        self.git("tag", "v2026.1.1")
        self.git("tag", "-a", "mirror-ios/v2026.1.1", "-m", "iOS")
        self.commit("Mirror/Android/app/Main.kt", "Change the Android app")

        rows = self.changes()

        self.assertEqual(rows["macos"]["commits"], 0)
        self.assertEqual(rows["ios"]["commits"], 0)

    def test_unknown_platform_is_refused(self):
        for platform in ("windows", "android"):
            with self.subTest(platform=platform):
                result = subprocess.run(
                    ["bash", "scripts/release-changes.sh", platform],
                    cwd=self.repo,
                    capture_output=True,
                    text=True,
                )

                self.assertEqual(result.returncode, 2)
                self.assertIn("unknown platform", result.stderr)


if __name__ == "__main__":
    unittest.main()
