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
        matrix = re.search(r"^ +slice: .*needs.scope.outputs.acceptance == 'true' && '(\[.*?\])' \|\| '(\[.*?\])'",
                           workflow, re.MULTILINE)
        self.assertIsNotNone(matrix)
        with_acceptance, ordinary = map(json.loads, matrix.groups())
        self.assertEqual(ordinary, list(range(module.RUNNERS)))
        self.assertEqual(with_acceptance, [*ordinary, 3])
        self.assertIn("PROWL_CI_TEST_SLICE: ${{ matrix.slice }}", workflow)
        self.assertIn("Build app and run tests\n        if: matrix.slice != 3", workflow)
        self.assertIn("Build app for acceptance\n        if: matrix.slice == 3", workflow)
        self.assertIn("SHARD: ${{ matrix.slice }}/${{ strategy.job-total }}", workflow)
        self.assertIn("shards.py build/acceptance-logs --expected-shards 4", workflow)

    def test_ci_bundles_partition_the_local_build(self):
        names = [f"Test{i}.swift" for i in range(100)]
        local = list(module.bundles(names, None).values())
        jobs = [module.bundles(names, i) for i in range(module.RUNNERS)]
        self.assertEqual(local, [part for job in jobs for part in job.values()])

    def test_local_and_ci_reuse_scans_and_optimize_only_macro_tools(self):
        names = [f"Test{i}.swift" for i in range(100)]
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "settings.xcconfig"
            for index in [None, *range(module.RUNNERS)]:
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
            module.verify_results({"testNodes": [{"children": bundles}]}, ["One", "Two"])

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
