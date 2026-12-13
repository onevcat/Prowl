import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class EmbeddedToolIdentityTests(unittest.TestCase):
    def test_swift_environment_keeps_build_inputs_and_drops_run_specific_values(self):
        script = Path(__file__).with_name("ci-swift-env.sh")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            select = root / "xcode-select"
            select.write_text("#!/bin/sh\necho '/Applications/Selected Xcode/Contents/Developer'\n")
            select.chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RUNNER_TEMP="/tmp/ci",
                       MISE_DISABLE_TOOLS="node,zig", GITHUB_RUN_ID="1234", MISE_GITHUB_TOKEN="private",
                       PROWL_CI_TEST_SLICE="0", PROWL_CI_BUILD_SETTINGS="FLAGS=two words", PROWL_CLI_TEST_WORKERS="4")
            output = subprocess.check_output(["/bin/bash", script, "/usr/bin/env"], text=True, env=env)
            values = dict(line.split("=", 1) for line in output.splitlines())
            for name in ["PATH", "HOME", "MISE_DISABLE_TOOLS", "PROWL_CI_TEST_SLICE", "PROWL_CI_BUILD_SETTINGS",
                         "PROWL_CLI_TEST_WORKERS"]:
                self.assertEqual(values[name], env[name])
            self.assertEqual(values["DEVELOPER_DIR"], "/Applications/Selected Xcode/Contents/Developer")
            self.assertEqual(values["TMPDIR"], "/tmp/ci/")
            self.assertNotIn("GITHUB_RUN_ID", values)
            self.assertNotIn("MISE_GITHUB_TOKEN", values)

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
