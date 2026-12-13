import importlib.util
import json
import re
from pathlib import Path
import tempfile
import unittest


spec = importlib.util.spec_from_file_location("ci_slices", Path(__file__).with_name("ci-test-slices.py"))
module = importlib.util.module_from_spec(spec)


class CITestSlices(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec.loader.exec_module(module)

    def test_full_source_partition_and_stable_additions(self):
        names = {f"Case{i}.swift" for i in range(100)} | {"TestWaiting.swift"}
        parts = module.partition(names)
        self.assertEqual(set.union(*parts), names)
        for name in names:
            self.assertEqual(sum(name in part for part in parts), 3 if name == "TestWaiting.swift" else 1)
        bigger = module.partition(names | {"BrandNew.swift"})
        self.assertEqual([part & names for part in bigger], parts)

    def test_unsafe_patterns_and_ambiguous_names_fail(self):
        for names in [["*.swift"], ["A.swift", "A.swift"], ["a b.swift"], ["$x.swift"]]:
            with self.subTest(names=names), self.assertRaises(ValueError):
                module.partition(names)

    def test_all_real_test_files_run_once(self):
        root = Path(__file__).resolve().parents[1] / "App/Tests"
        files = list(root.rglob("*.swift"))
        parts = module.partition([p.name for p in files])
        for p in files:
            text = p.read_text()
            if "@Test" in text or "XCTestCase" in text:
                self.assertEqual(sum(p.name in part for part in parts), 1, p)
        self.assertTrue(all(part - module.SUPPORT for part in parts))

    def test_matrix_runs_every_slice_once(self):
        workflow = (Path(__file__).resolve().parents[1] / ".github/workflows/test.yml").read_text()
        indices = json.loads(re.search(r"^ +slice: (\[.*\])$", workflow, re.MULTILINE).group(1))
        self.assertCountEqual(indices, range(len(module.GROUPS)))
        self.assertIn("PROWL_CI_TEST_SLICE: ${{ matrix.slice }}", workflow)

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
