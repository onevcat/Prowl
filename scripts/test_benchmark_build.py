import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class BenchmarkBuildTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name) / "benchmark runs"
        binary = Path(directory.name) / "bin"
        binary.mkdir()
        self.env = dict(os.environ, BUILD_BENCHMARK_ROOT=str(self.root), SPM_CACHE_DIR=directory.name,
                        PATH=f"{binary}:{os.environ['PATH']}")
        for name, command in {
            "xcodebuild": 'test "$1" = -version && echo Xcode',
            "sysctl": "echo 4",
            "mise": "cat",
        }.items():
            (binary / name).write_text(f"#!/bin/sh\n{command}\n")
        (binary / "make").write_text("""#!/usr/bin/env python3
import json, os, pathlib, sys
assert sys.argv[1] == 'test'
settings = dict(a.split('=', 1) for a in sys.argv[2:] if '=' in a)
assert settings['PROWL_CI_TEST_SLICE'] == ''
build = pathlib.Path(settings['PROWL_DERIVED_DATA_PATH']) / 'Build'
cache = pathlib.Path(settings['PROWL_TEST_CACHE_PATH'])
result = pathlib.Path(settings['PROWL_TEST_RESULTS_DIR']) / 'prowl-tests.xcresult'
with (pathlib.Path(os.environ['BUILD_BENCHMARK_ROOT']) / 'locations').open('a') as f:
    print(result, file=f)
with (pathlib.Path(os.environ['BUILD_BENCHMARK_ROOT']) / 'states').open('a') as f:
    print(json.dumps([build.exists(), cache.exists(), settings['PROWL_TEST_CACHE']]), file=f)
build.mkdir(exist_ok=True, parents=True)
if settings['PROWL_TEST_CACHE'] == 'YES':
    cache.mkdir(exist_ok=True, parents=True)
result.mkdir(exist_ok=True, parents=True)
pathlib.Path(str(result) + '.log').write_text('raw build log')
sys.exit(int(os.getenv('FAKE_STATUS', '0')))
""")
        for path in binary.iterdir():
            path.chmod(0o755)

    def benchmark(self, name, **env):
        script = Path(__file__).with_name("benchmark-build.sh")
        return subprocess.run(["bash", script, name], env={**self.env, **env}, capture_output=True, text=True)

    def test_incremental_needs_a_previous_build(self):
        result = self.benchmark("test-incremental")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("test DerivedData not found", result.stderr)

    def test_benchmark_uses_test_target_and_isolates_results(self):
        for scenario in ("ci", "test-incremental", "test-clean"):
            result = self.benchmark(scenario)
            self.assertEqual(result.returncode, 0, result.stderr)
        states = [json.loads(line) for line in (self.root / "states").read_text().splitlines()]
        self.assertEqual(states, [[False, False, "YES"], [False, True, "YES"],
                                  [True, True, "YES"], [False, True, "NO"]])
        records = [json.loads(line) for line in (self.root / "results.jsonl").read_text().splitlines()]
        self.assertEqual(len(records), 4)
        self.assertEqual(len(set((self.root / "locations").read_text().splitlines())), 1)
        self.assertEqual(len({record["raw_log"] for record in records}), 4)
        for record in records:
            self.assertTrue(Path(record["result_bundle"]).is_dir())
            self.assertEqual(Path(record["raw_log"]).read_text(), "raw build log")

    def test_failed_validation_is_a_failed_sample(self):
        result = self.benchmark("test-cas-cold", FAKE_STATUS="2")
        self.assertEqual(result.returncode, 2)
        record = json.loads((self.root / "results.jsonl").read_text())
        self.assertEqual(record["status"], 2)
