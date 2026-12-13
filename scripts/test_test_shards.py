import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("test_shards", Path(__file__).with_name("test-shards.py"))
module = importlib.util.module_from_spec(spec)


def enumeration(*identifiers):
    tests = [{"identifier": identifier} for identifier in identifiers]
    return {"errors": [], "values": [{"disabledTests": [], "enabledTests": tests}]}


class TestShardsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        spec.loader.exec_module(module)

    def test_groups_tests_by_suite_and_keeps_nested_suites(self):
        suites = module.suites_from(enumeration(
            "ProwlTests/A/one()", "ProwlTests/A/two()", "ProwlTests/Root/Nested/three()", "ProwlTests/Root/Nested/four()",
        ))
        self.assertEqual(suites, {"A": 2, "Root/Nested": 2})

    def test_excludes_whole_suites_and_single_tests(self):
        suites = module.suites_from(
            enumeration("ProwlTests/A/one()", "ProwlTests/A/two()", "ProwlTests/B/one()"),
            excluded=["ProwlTests/A/two()", "ProwlTests/B"],
        )
        self.assertEqual(suites, {"A": 1})

    def test_excluding_a_parent_suite_excludes_its_nested_suites(self):
        suites = module.suites_from(
            enumeration("ProwlTests/Root/Nested/one()", "ProwlTests/Other/two()"),
            excluded=["ProwlTests/Root"],
        )
        self.assertEqual(suites, {"Other": 1})

    def test_prefix_of_a_suite_name_excludes_nothing(self):
        suites = module.suites_from(enumeration("ProwlTests/AB/one()"), excluded=["ProwlTests/A"])
        self.assertEqual(suites, {"AB": 1})

    def test_every_suite_lands_in_exactly_one_shard(self):
        suites = {f"S{index}": index + 1 for index in range(23)}
        shards = module.partition(suites, {}, 4)
        assigned = [suite for shard in shards for suite in shard]
        self.assertEqual(sorted(assigned), sorted(suites))

    def test_balances_by_cost_not_by_test_count(self):
        shards = module.partition({"Slow": 1, "A": 100, "B": 100}, {"Slow": 30.0}, 2)
        self.assertIn(["Slow"], shards)

    def test_an_unknown_suite_costs_by_its_test_count(self):
        shards = module.partition({"New": 1000, "A": 1, "B": 1}, {}, 2)
        self.assertIn(["New"], shards)

    def test_partition_does_not_depend_on_input_order(self):
        forward = {"A": 1, "B": 1, "C": 1, "D": 1}
        backward = dict(reversed(list(forward.items())))
        self.assertEqual(module.partition(forward, {}, 2), module.partition(backward, {}, 2))

    def test_more_shards_than_suites_leaves_no_empty_shard(self):
        self.assertEqual(module.partition({"A": 1}, {}, 4), [["A"]])

    def test_rejects_an_enumeration_with_errors(self):
        with self.assertRaises(ValueError):
            module.suites_from({"errors": ["boom"], "values": []})

    def test_rejects_an_empty_enumeration(self):
        with self.assertRaises(ValueError):
            module.suites_from(enumeration())

    def test_isolated_groups_and_shards_account_for_every_case(self):
        tests = enumeration("ProwlTests/A/one()", "ProwlTests/A/two()", "ProwlTests/B/one()",
                            "ProwlTests/C/one()", "ProwlTests/C/two()")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            module.write_plan(tests, {}, 2, root, {"special": ["A/two()", "C"]})
            self.assertEqual((root / "special.count").read_text().strip(), "3")
            self.assertEqual((root / "special.args").read_text().splitlines(),
                             ["-only-testing:ProwlTests/A/two()", "-only-testing:ProwlTests/C"])
            for i, suite in enumerate(["A", "B"]):
                self.assertEqual((root / f"tests-shard{i}.count").read_text().strip(), "1")
                lines = (root / f"tests-shard{i}.args").read_text().splitlines()
                self.assertEqual(lines, [f"-only-testing:ProwlTests/{suite}",
                                         "-skip-testing:ProwlTests/A/two()", "-skip-testing:ProwlTests/C"])

    def test_stale_or_overlapping_isolated_selections_fail(self):
        tests = enumeration("ProwlTests/A/one()", "ProwlTests/B/two()")
        with tempfile.TemporaryDirectory() as directory:
            for groups in [{"special": ["C"]}, {"first": ["A"], "second": ["A/one()"]}]:
                with self.subTest(groups=groups), self.assertRaises(ValueError):
                    module.write_plan(tests, {}, 2, Path(directory), groups)


if __name__ == "__main__":
    unittest.main()
