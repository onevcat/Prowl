import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class AppBuildPathTests(unittest.TestCase):
    def run_build(self, *settings, fail=False, missing=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            repo = Path(__file__).resolve().parents[1]
            shutil.copyfile(repo / "Makefile", root / "Makefile")
            (root / "overrides.mk").write_text("ensure-ghostty ensure-project:\n\t@true\n")
            scripts = root / "scripts"
            scripts.mkdir()
            shutil.copy(repo / "scripts/test-slices.py", scripts)
            (scripts / "test-progress.awk").write_text("{ next }\n")
            (scripts / "print-xcresult-failures.sh").write_text("exit 0\n")
            (scripts / "assert-xcresult-tests.sh").write_text('echo "$2" > count\n')
            tests = root / "App/Tests"
            tests.mkdir(parents=True)
            for i in range(100):
                (tests / f"File{i}.swift").touch()
            (root / "xcodebuild").write_text("""#!/usr/bin/env python3
import json, pathlib, platform, sys
args = sys.argv[1:]
with open('calls.jsonl', 'a') as out:
    out.write(json.dumps(args) + '\\n')
def arg(name):
    return pathlib.Path(args[args.index(name) + 1])
arg('-resultBundlePath').mkdir()
""" + ("sys.exit(23)\n" if fail else "") + """
targets = []
for line in arg('-xcconfig').read_text().splitlines():
    if not line.startswith('PROWL_SKIP_'):
        continue
    target, excluded = line.removeprefix('PROWL_SKIP_').split(' = ')
    folder = arg('-derivedDataPath') / 'Build/Intermediates.noindex/Prowl.build/Debug'
    folder = folder / (target + '.build') / 'Objects-normal' / platform.machine()
    folder.mkdir(parents=True)
    files = [str(p.resolve()) for p in pathlib.Path('App/Tests').glob('*.swift') if p.name not in excluded.split()]
    (folder / (target + '.SwiftFileList')).write_text('\\n'.join(files))
    targets.append({'name':target, 'nodeType':'Unit test bundle', 'result':'Passed',
                    'children':[{'nodeType':'Test Case', 'nodeIdentifier':target+'/case()'}]})
""" + ("targets.pop()\n" if missing else "") + """
pathlib.Path('report').write_text(json.dumps({'testNodes':[{'children':targets}]}))
""")
            (root / "xcrun").write_text("#!/bin/sh\ncat report\n")
            (root / "mise").write_text("#!/bin/sh\ncat\n")
            for name in ["xcodebuild", "mise", "xcrun"]:
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", HOME=str(root))
            for name in ["PROWL_DERIVED_DATA_PATH", "PROWL_CI_TEST_SLICE", "PROWL_TEST_SHARDS"]:
                env.pop(name, None)
            result = subprocess.run(
                ["make", "-f", "Makefile", "-f", "overrides.mk", "test-app", "SHELL=/bin/bash", *settings],
                cwd=root, env=env, capture_output=True, text=True,
            )
            calls = (root / "calls.jsonl").read_text().splitlines()
            self.assertEqual(len(calls), 1)
            count = (root / "count").read_text().strip() if (root / "count").exists() else None
            return result, json.loads(calls[0]), count

    def test_one_test_action_runs_all_local_bundles(self):
        result, args, count = self.run_build("PROWL_TEST_SHARDS=5")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(args[0], "test")
        self.assertEqual(args[args.index("-scheme") + 1], "ProwlChecks")
        self.assertEqual(args[args.index("-parallel-testing-worker-count") + 1], "5")
        self.assertEqual(count, "9")

    def test_ci_uses_three_bundles_including_for_slice_zero(self):
        for index in range(3):
            result, args, count = self.run_build(f"PROWL_CI_TEST_SLICE={index}")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(args[args.index("-scheme") + 1], "ProwlCIChecks")
            self.assertEqual(args[args.index("-parallel-testing-worker-count") + 1], "3")
            self.assertEqual(count, "3")

    def test_missing_bundle_fails_a_successful_build(self):
        result, _, count = self.run_build(missing=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unexpected test bundles", result.stderr)
        self.assertIsNone(count)

    def test_explicit_build_path_preserves_spaces_and_failure(self):
        result, args, _ = self.run_build("PROWL_DERIVED_DATA_PATH=/tmp/build path", fail=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(args[args.index("-derivedDataPath") + 1], "/tmp/build path")
