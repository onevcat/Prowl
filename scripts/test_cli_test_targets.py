import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class CLITestTargets(unittest.TestCase):
    def test_batches_run_every_case_once_and_detect_a_false_success(self):
        script = Path(__file__).with_name("run-cli-tests.py")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".build/debug/ProwlCLITests.xctest").mkdir(parents=True)
            (root / "swift").write_text("""#!/bin/sh
case " $* " in
  *" list "*)
    echo ProwlCLITests.UnitTests/testA
    echo ProwlCLITests.UnitTests/testB
    echo ProwlCLITests.ProwlCLIIntegrationTests/testC
    echo 'ProwlCLITests.OtherTests/example()' ;;
  *" --disable-xctest "*) echo "✔ Test run with ${SWIFT_COUNT:-1} test in 1 suite passed after 0.001 seconds." ;;
  *) exit 11 ;;
esac
""")
            (root / "xcrun").write_text("""#!/bin/sh
test "$1" = xctest && test "$2" = -XCTest || exit 12
echo "$3" >> calls
IFS=,
for test in $3; do
  if [ -n "$DROP" ] && [ "${test#*/}" = testB ]; then continue; fi
  echo "Test Case '-[${test%/*} ${test#*/}]' passed (0.001 seconds)."
done
""")
            (root / "mise").write_text("#!/bin/sh\ncat\n")
            for name in ["swift", "xcrun", "mise"]:
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}")
            command = ["python3", str(script), "--package", str(root), "--scope", "all", "--workers", "2"]
            result = subprocess.run(command, cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = (root / "calls").read_text().splitlines()
            self.assertEqual(len(calls), 2)
            self.assertCountEqual([test.split("/")[1] for row in calls for test in row.split(",")],
                                  ["testA", "testB", "testC"])
            self.assertIn("1 test in 1 suite", result.stdout)
            failure = subprocess.run(command, cwd=root, env=dict(env, DROP="1"), capture_output=True, text=True)
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("testB", failure.stdout + failure.stderr)
            failure = subprocess.run(command, cwd=root, env=dict(env, SWIFT_COUNT="0"), capture_output=True, text=True)
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("Swift Testing", failure.stdout + failure.stderr)

    def test_package_tests_start_a_new_session_and_propagate_runner_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copyfile(Path(__file__).resolve().parents[1] / "Makefile", root / "Makefile")
            (root / "scripts").mkdir()
            shutil.copy(Path(__file__).with_name("run-cli-tests.py"), root / "scripts")
            (root / "scripts/test-progress.awk").write_text("{ next }\n")
            (root / "mise").write_text("#!/bin/sh\ncat\n")
            (root / "xcrun").write_text('#!/bin/sh\ntest "$*" = "--find git" && echo "/Xcode Tools/git"\n')
            (root / "swift").write_text("""#!/bin/sh
if [ -n "$XCTestSessionIdentifier" ]; then
  echo "Inherited XCTest session" >&2
  exit 19
fi
case "$*" in
  *Mirror/Relay*) echo relay >> packages; echo "Relay failed" >&2; exit 24 ;;
  *list)
    test "$PROWL_TEST_GIT" = "/Xcode Tools/git" || exit 20
    printf '%s\\n' UnitTests/testOne ProwlCLIIntegrationTests/testTwo ;;
  *) echo cli >> packages; echo "Runner failed" >&2; exit "${CLI_STATUS:-23}" ;;
esac
""")
            for name in ["swift", "xcrun", "mise"]:
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", XCTestSessionIdentifier="parent")
            for target in ["test-cli-unit", "test-cli-integration", "test-cli"]:
                with self.subTest(target=target):
                    (root / "packages").write_text("")
                    result = subprocess.run(
                        ["make", target, "SHELL=/bin/bash"], cwd=root, env=env, capture_output=True, text=True,
                    )
                    self.assertIn("Runner failed", result.stdout, result.stderr)
                    self.assertNotEqual(result.returncode, 0)
                    expected = ["cli"] if target == "test-cli-integration" else ["cli", "relay"]
                    self.assertCountEqual((root / "packages").read_text().splitlines(), expected)
            result = subprocess.run(
                ["make", "test-cli", "SHELL=/bin/bash"], cwd=root, env=dict(env, CLI_STATUS="0"),
                capture_output=True, text=True,
            )
            self.assertIn("Relay failed", result.stdout, result.stderr)
            self.assertNotEqual(result.returncode, 0)
