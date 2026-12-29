import importlib.util
import json
import re
from pathlib import Path
import tempfile
import unittest


spec = importlib.util.spec_from_file_location("ci_slices", Path(__file__).with_name("test-slices.py"))
module = importlib.util.module_from_spec(spec)


class TestSlices(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec.loader.exec_module(module)

    def test_full_source_partition_and_stable_additions(self):
        names = {f"Case{i}.swift" for i in range(100)} | {"TestWaiting.swift"}
        parts = module.partition(names)
        self.assertEqual(set.union(*parts), names)
        for name in names:
            self.assertEqual(sum(name in part for part in parts), len(parts) if name == "TestWaiting.swift" else 1)
        bigger = module.partition(names | {"BrandNew.swift"})
        self.assertEqual([part & names for part in bigger], parts)

    def test_unsafe_patterns_and_ambiguous_names_fail(self):
        for names in [["*.swift"], ["A.swift", "A.swift"], ["a b.swift"], ["$x.swift"]]:
            with self.subTest(names=names), self.assertRaises(ValueError):
                module.partition(names)

    def test_all_real_test_files_run_once(self):
        root = Path(__file__).resolve().parents[1] / "App/Tests"
        files = [p for p in root.rglob("*.swift") if root / "Fixtures" not in p.parents]
        parts = module.partition([p.name for p in files])
        for p in files:
            text = p.read_text()
            if "@Test" in text or "XCTestCase" in text:
                self.assertEqual(sum(p.name in part for part in parts), 1, p)
        self.assertTrue(all(part - module.SUPPORT for part in parts))

    def test_matrix_runs_every_slice_once(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/test.yml").read_text()
        slices, shards = (json.loads(re.search(rf"^ +{key}: (\[.*\])$", workflow, re.MULTILINE)[1])
                          for key in ("slice", "shard"))
        self.assertEqual(slices, list(range(len(module.CI_SLICES))))
        self.assertIn("PROWL_CI_TEST_SLICE: ${{ matrix.slice }}", workflow)
        self.assertEqual(shards, list(range(len(shards))))
        self.assertIn("SHARD: ${{ matrix.shard }}/${{ strategy.job-total }}", workflow)
        self.assertIn(f"shards.py build/acceptance-logs --expected-shards {len(shards)}", workflow)

    def test_ci_bundles_partition_the_local_build(self):
        names = [f"Test{i}.swift" for i in range(100)]
        jobs = [module.bundles(names, i) for i in range(len(module.CI_SLICES))]
        files = [name for job in jobs for part in job.values() for name in part]
        self.assertEqual(sorted(files), sorted(names))
        groups = [group for job in module.CI_SLICES for bundle in job for group in bundle]
        self.assertEqual(sorted(groups), list(range(len(module.GROUPS))))

    def test_every_ci_slice_fills_the_ci_scheme(self):
        project = (Path(__file__).resolve().parents[1] / "App/Project.swift").read_text()
        width = int(re.search(r'"ProwlCIChecks", targets: Array\(testTargets.prefix\((\d+)\)', project)[1])
        self.assertEqual([len(job) for job in module.CI_SLICES], [width] * len(module.CI_SLICES))

    def test_local_and_ci_reuse_scans_and_optimize_only_macro_tools(self):
        names = [f"Test{i}.swift" for i in range(100)]
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "settings.xcconfig"
            for index in [None, *range(len(module.CI_SLICES))]:
                module.write_config(config, names, module.bundles(names, index))
                text = config.read_text()
                self.assertIn("SWIFT_ENABLE_INCREMENTAL_SCAN = YES\n", text)
                self.assertIn("PROWL_OPT_swift_syntax = -O\n", text)
                self.assertIn("PROWL_OPT_ComposableArchitectureMacros = -O\n", text)
                self.assertNotIn("PROWL_OPT_Prowl", text)
                self.assertIn("SWIFT_OPTIMIZATION_LEVEL = $(PROWL_OPT_", text)
                self.assertIn(":default=$(inherited)", text)

    def test_duplicate_cases_in_two_bundles_fail(self):
        case = {"nodeType": "Test Case", "nodeIdentifier": "A/one()"}
        bundles = [
            {"name": key, "nodeType": "Unit test bundle", "result": "Passed", "children": [case]}
            for key in ("One", "Two")
        ]
        with self.assertRaisesRegex(ValueError, "Duplicate test identifiers"):
            module.verify_results({"testNodes": [{"nodeType": "Test Plan", "children": bundles}]}, ["One", "Two"])

    def test_result_without_tests_is_explained(self):
        plan = {"name": "ProwlChecks", "nodeType": "Test Plan", "result": "unknown"}
        empty = {"name": "One", "nodeType": "Unit test bundle", "result": "Passed"}
        for nodes in [[], [plan], [{**plan, "children": [empty]}]]:
            with self.subTest(nodes=nodes), self.assertRaisesRegex(SystemExit, "executed 0 tests"):
                module.verify_results({"testNodes": nodes}, ["One"])

    def test_explicit_groups_are_disjoint(self):
        self.assertEqual(len(set.union(*module.GROUPS)), sum(map(len, module.GROUPS)))

    def test_verification_rejects_missing_or_extra_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            inputs = root / "ProwlTests.SwiftFileList"
            inputs.write_text(f"{root}/A.swift\n{root}/Nested/B.swift\n")
            module.verify(root, inputs, {"A.swift", "B.swift"})
            for names in [{"A.swift"}, {"A.swift", "B.swift", "C.swift"}]:
                with self.assertRaises(ValueError):
                    module.verify(root, inputs, names)
