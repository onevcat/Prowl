import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class DebugToolStagingTests(unittest.TestCase):
    def test_reuse_requires_the_same_inputs_and_executable(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repository = Path(__file__).resolve().parents[1]
            shutil.copyfile(repository / "Makefile", root / "Makefile")
            (root / "scripts").mkdir()
            script = repository / "scripts/stage-debug-tool.py"
            if script.exists():
                shutil.copy(script, root / "scripts")
            for package in ["CLI", "Shared", "Mirror/Relay"]:
                (root / package / "Sources").mkdir(parents=True)
                (root / package / "Package.swift").touch()
            (root / "Shared/Sources/ProwlCLIShared").mkdir()
            (root / "App/Config").mkdir(parents=True)
            (root / "App/Config/Version.xcconfig").write_text("MARKETING_VERSION = 1.2.3\n")
            (root / "swift").write_text("""#!/bin/bash
set -eu
bin="$3/.build/debug"
if [[ "$4" == --show-bin-path ]]; then echo "$bin"; exit; fi
echo "$5" >> builds
mkdir -p "$bin"
echo debug > "$bin/$5"
chmod +x "$bin/$5"
""")
            (root / "swift").chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}")

            def stage(*expected):
                builds = root / "builds"
                builds.write_text("")
                subprocess.run(["make", "embed-cli-debug"], cwd=root, env=env, capture_output=True, check=True)
                self.assertCountEqual(builds.read_text().splitlines(), expected)

            stage("prowl", "prowl-mirror-relay")
            stage()
            source = root / "Shared/Sources/New.swift"
            source.write_text("one")
            stage("prowl")
            source.write_text("two")
            os.utime(source, (1, 1))
            stage("prowl")
            source.unlink()
            stage("prowl")
            relay = root / "App/Resources/prowl-mirror-relay/prowl-mirror-relay"
            relay.write_text("release")
            stage("prowl-mirror-relay")
            self.assertEqual(relay.read_text(), "debug\n")
            relay.chmod(0o644)
            stage("prowl-mirror-relay")
            self.assertTrue(os.access(relay, os.X_OK))
