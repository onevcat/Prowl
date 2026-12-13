import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class CLITestTargets(unittest.TestCase):
    def test_package_tests_start_a_new_session_and_propagate_runner_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copyfile(Path(__file__).resolve().parents[1] / "Makefile", root / "Makefile")
            (root / "scripts").mkdir()
            (root / "scripts/test-progress.awk").write_text("{ next }\n")
            (root / "mise").write_text("#!/bin/sh\ncat\n")
            (root / "swift").write_text("""#!/bin/sh
if [ -n "$XCTestSessionIdentifier" ]; then
  echo "Inherited XCTest session" >&2
  exit 19
fi
case "$*" in
  *list) printf '%s\\n' UnitTests/testOne ProwlCLIIntegrationTests/testTwo ;;
  *) echo "Runner failed" >&2; exit 23 ;;
esac
""")
            for name in ["swift", "mise"]:
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", XCTestSessionIdentifier="parent")
            for target in ["test-cli-unit", "test-cli-integration"]:
                with self.subTest(target=target):
                    result = subprocess.run(
                        ["make", target, "SHELL=/bin/bash"], cwd=root, env=env, capture_output=True, text=True,
                    )
                    self.assertIn("Runner failed", result.stdout, result.stderr)
                    self.assertNotEqual(result.returncode, 0)
