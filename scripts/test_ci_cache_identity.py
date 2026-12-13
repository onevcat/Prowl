import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class EmbeddedToolIdentityTests(unittest.TestCase):
    def test_binary_key_tracks_toolchain_names_contents_and_modes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script = Path(__file__).with_name("ci-cache-identity.sh").resolve()
            source = root / "Shared/Sources/Model.swift"
            source.parent.mkdir(parents=True)
            source.write_text("struct Model {}")
            fake = root / "xcodebuild"
            fake.write_text('#!/bin/sh\necho "Build version $BUILD_ID"\n')
            fake.chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RUNNER_OS="macOS",
                       RUNNER_ARCH="ARM64", GITHUB_ENV=str(root / "env"))

            def git(*args):
                subprocess.run(["git", *args], cwd=root, check=True, capture_output=True)

            def key(version="A"):
                git("add", "--", "Shared")
                git("-c", "user.name=Test", "-c", "user.email=test@example.com",
                    "commit", "--allow-empty", "-qm", "Set inputs")
                values = root / "env"
                values.write_text("")
                subprocess.run(["bash", script], cwd=root, env=dict(env, BUILD_ID=version),
                               capture_output=True, check=True)
                return dict(row.split("=", 1) for row in values.read_text().splitlines())["TOOLS_KEY"]

            git("init", "-q")
            original = key()
            self.assertEqual(key(), original)
            self.assertNotEqual(key("B"), original)
            source.write_text("struct Other {}")
            edited = key()
            self.assertNotEqual(edited, original)
            renamed = source.rename(source.with_name("Other.swift"))
            moved = key()
            self.assertNotEqual(moved, edited)
            git("update-index", "--chmod=+x", "--", str(renamed.relative_to(root)))
            renamed.chmod(0o755)
            self.assertNotEqual(key(), moved)
