import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class CheckTargets(unittest.TestCase):
    def test_script_suites_both_finish_and_either_can_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            shutil.copy(Path(__file__).resolve().parents[1] / "Makefile", root)
            (root / "scripts").mkdir()
            (root / "python3").write_text('#!/bin/bash\necho unit >> finished\ntest "$FAIL" != unit\n')
            (root / "python3").chmod(0o755)
            (root / "scripts/test-performance-measurement-scripts.sh").write_text(
                'echo measurement >> finished\ntest "$FAIL" != measurement\n'
            )
            for failed in ["unit", "measurement", "neither"]:
                with self.subTest(failed=failed):
                    done = root / "finished"
                    done.write_text("")
                    env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", FAIL=failed)
                    result = subprocess.run(["make", "test-scripts"], cwd=root, env=env, capture_output=True)
                    self.assertEqual(result.returncode == 0, failed == "neither", result.stderr)
                    self.assertCountEqual(done.read_text().splitlines(), ["unit", "measurement"])
