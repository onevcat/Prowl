import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class AppBuildPathTests(unittest.TestCase):
    def test_stable_host_environment_never_reuses_an_existing_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ["DARWIN_USER_TEMP_DIR", "DARWIN_USER_CACHE_DIR", "DARWIN_USER_DIR"]:
                (root / name).mkdir()
            (root / "getconf").write_text('#!/bin/sh\necho "$PWD/$1/"\n')
            (root / "getconf").chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", GITHUB_ACTIONS="false")
            wrapper = Path(__file__).with_name("with-test-temp.sh").resolve()

            def run():
                return Path(subprocess.check_output(
                    ["/bin/bash", wrapper, "/bin/bash", "-c", 'echo "$TEST_RUNNER_TMPDIR"'],
                    cwd=root, env=env, text=True,
                ).strip())

            first = run()
            self.assertEqual(run(), first)
            self.assertFalse(first.exists())
            first.mkdir()
            (first / "other-run").touch()
            self.assertNotEqual(run(), first)
            self.assertTrue((first / "other-run").exists())

    def run_build(self, *settings, fail=False, missing=False, bad_count=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            repo = Path(__file__).resolve().parents[1]
            shutil.copyfile(repo / "Makefile", root / "Makefile")
            (root / "overrides.mk").write_text("ensure-ghostty ensure-project:\n\t@true\n")
            scripts = root / "scripts"
            scripts.mkdir()
            shutil.copy(repo / "scripts/test-slices.py", scripts)
            shutil.copy(repo / "scripts/with-test-temp.sh", scripts)
            (scripts / "test-progress.awk").write_text("{ next }\n")
            (scripts / "print-xcresult-failures.sh").write_text("exit 0\n")
            (scripts / "assert-xcresult-tests.sh").write_text(
                'echo "$2" > count\n' + ("exit 9\n" if bad_count else "")
            )
            tests = root / "App/Tests"
            tests.mkdir(parents=True)
            for i in range(100):
                (tests / f"File{i}.swift").touch()
            for folder in ["DARWIN_USER_TEMP_DIR", "DARWIN_USER_CACHE_DIR", "DARWIN_USER_DIR"]:
                (root / folder).mkdir()
                (root / folder / "existing").touch()
            (root / "getconf").write_text('#!/bin/sh\necho "$PWD/$1/"\n')
            (root / "xcodebuild").write_text("""#!/usr/bin/env python3
import json, os, pathlib, platform, sys
args = sys.argv[1:]
with open('calls.jsonl', 'a') as out:
    out.write(json.dumps(args) + '\\n')
assert "CODEX_TOOL_CALL_ID" not in os.environ, "The tool call ID invalidates the build plan"
assert os.environ["CODEX_THREAD_ID"] == "test-session"
assert os.environ["TEST_RUNNER_PROWL_TEST_GIT"] == "/Xcode Tools/git"
suffix = os.environ['TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX']
assert 0 < len(suffix) <= 7
for folder in ['DARWIN_USER_TEMP_DIR', 'DARWIN_USER_CACHE_DIR', 'DARWIN_USER_DIR']:
    path = pathlib.Path(folder) / suffix
    (path / 'fixture').touch()
assert pathlib.Path(os.environ['TEST_RUNNER_TMPDIR']) == pathlib.Path.cwd() / 'DARWIN_USER_TEMP_DIR' / suffix
pathlib.Path('isolated').touch()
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
            (root / "xcrun").write_text(
                '#!/bin/sh\nif [ "$*" = "--find git" ]; then echo "/Xcode Tools/git"; else cat report; fi\n'
            )
            (root / "mise").write_text("#!/bin/sh\ncat\n")
            (root / "test formatter").write_text("#!/bin/sh\necho 'Used cached formatter'\ncat\n")
            for name in ["xcodebuild", "mise", "test formatter", "xcrun", "getconf"]:
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", HOME=str(root))
            env.update(CODEX_TOOL_CALL_ID="one-call", CODEX_THREAD_ID="test-session")
            for name in ["PROWL_DERIVED_DATA_PATH", "PROWL_CI_TEST_SLICE", "PROWL_TEST_SHARDS", "GITHUB_ACTIONS"]:
                env.pop(name, None)
            result = subprocess.run(
                ["make", "-f", "Makefile", "-f", "overrides.mk", "test-app", "SHELL=/bin/bash", *settings],
                cwd=root, env=env, capture_output=True, text=True,
            )
            calls = (root / "calls.jsonl").read_text().splitlines()
            self.assertEqual(len(calls), 1)
            args = json.loads(calls[0])
            config = root / args[args.index("-xcconfig") + 1]
            self.assertIn("PROWL_TEST_CONFIG_SHA=" + hashlib.sha256(config.read_bytes()).hexdigest(), args)
            self.assertTrue((root / "isolated").exists(), result.stdout + result.stderr)
            for folder in root.glob("DARWIN_USER*"):
                self.assertEqual(list(folder.iterdir()), [folder / "existing"])
            count = (root / "count").read_text().strip() if (root / "count").exists() else None
            return result, args, count

    def test_one_test_action_runs_all_local_bundles(self):
        result, args, count = self.run_build("PROWL_TEST_SHARDS=5")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(args[0], "test")
        self.assertEqual(args[args.index("-scheme") + 1], "ProwlChecks")
        self.assertEqual(args[args.index("-parallel-testing-worker-count") + 1], "5")
        self.assertEqual(args[args.index("-collect-test-diagnostics") + 1], "never")
        self.assertEqual(count, "9")

    def test_ci_uses_three_bundles_including_for_slice_zero(self):
        for index in range(3):
            result, args, count = self.run_build(f"PROWL_CI_TEST_SLICE={index}")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(args[args.index("-scheme") + 1], "ProwlCIChecks")
            self.assertEqual(args[args.index("-parallel-testing-worker-count") + 1], "3")
            self.assertEqual(args[args.index("-collect-test-diagnostics") + 1], "on-failure")
            self.assertEqual(count, "3")

    def test_missing_bundle_fails_a_successful_build(self):
        result, _, count = self.run_build(missing=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unexpected test bundles", result.stderr)
        self.assertIsNone(count)

    def test_app_job_can_use_the_standalone_formatter(self):
        result, _, count = self.run_build("PROWL_CI_TEST_SLICE=0", "PROWL_TEST_XCSIFT=./test formatter")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Used cached formatter", result.stdout)
        self.assertEqual(count, "3")

    def test_exported_metrics_do_not_hide_a_failed_count_check(self):
        result, _, count = self.run_build(bad_count=True)
        self.assertEqual(count, "9")
        self.assertNotEqual(result.returncode, 0)

    def test_explicit_build_path_preserves_spaces_and_failure(self):
        result, args, _ = self.run_build("PROWL_DERIVED_DATA_PATH=build path", fail=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(args[args.index("-derivedDataPath") + 1], "build path")

    def test_benchmark_uses_its_own_results_and_compiler_cache(self):
        result, args, count = self.run_build(
            "PROWL_TEST_RESULTS_DIR=benchmark logs", "PROWL_TEST_CACHE_PATH=benchmark cache", "PROWL_TEST_CACHE=NO"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(count, "9")
        self.assertEqual(args[args.index("-resultBundlePath") + 1], "benchmark logs/prowl-tests.xcresult")
        derived = Path(args[args.index("-derivedDataPath") + 1])
        self.assertEqual(Path(args[args.index("-xcconfig") + 1]).parent, derived)
        self.assertIn("COMPILATION_CACHE_CAS_PATH=benchmark cache", args)
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=NO", args)
