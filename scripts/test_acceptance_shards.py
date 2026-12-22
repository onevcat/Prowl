from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

from acceptance import run, shards


def manifest(shard, passed, *, count=3, attempt=1, finished=True):
    return dict(shard=shard, count=count, attempt=attempt, finished=finished, passed=passed)


class TestAssign(unittest.TestCase):
    def test_each_scenario_is_in_exactly_one_shard(self):
        plan = run.plan(run.scenario_names())
        for count in range(1, len(plan) + 2):
            with self.subTest(count=count):
                names = [name for shard in shards.assign(plan, count) for name in shard]
                self.assertCountEqual(names, plan)

    def test_a_new_scenario_joins_the_lightest_shard(self):
        plan = {"a": ["a"] * 7, "b": ["b"] * 6, "c": ["c"] * 5}
        self.assertEqual(shards.assign(plan, 3), [["a"], ["b"], ["c"]])
        self.assertEqual(shards.assign({**plan, "d": ["d"] * 4}, 3), [["a"], ["b"], ["c", "d"]])

    def test_the_result_does_not_depend_on_the_input_order(self):
        plan = {name: [name] * 5 for name in "abcdef"}
        self.assertEqual(shards.assign(plan, 3), shards.assign(dict(reversed(plan.items())), 3))

    def test_a_plan_includes_the_quit_variants(self):
        labels = run.plan(["two-workers"])["two-workers"]
        self.assertEqual(labels[:2], ["two-workers", "two-workers quit after 1"])
        self.assertEqual(len(labels), len(run.load_scenario("two-workers")["events"]) + 1)

    def test_the_index_starts_at_zero_and_is_below_the_count(self):
        self.assertEqual(shards.parse_shard("2/3"), (2, 3))
        for text in ("3/3", "0/0", "1", "-1/3", "a/b"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                shards.parse_shard(text)


class TestProblems(unittest.TestCase):
    plan = {"a": ["a", "a quit after 1"], "b": ["b"], "c": ["c"]}
    complete = [manifest(0, ["a", "a quit after 1"]), manifest(1, ["b"]), manifest(2, ["c"])]

    def test_a_complete_run_has_no_problem(self):
        self.assertEqual(shards.problems(self.plan, self.complete), [])

    def test_a_rerun_of_one_job_uses_the_newest_attempt_of_each_shard(self):
        failed = manifest(1, [], finished=False)
        rerun = manifest(1, ["b"], attempt=2)
        first = [self.complete[0], failed, self.complete[2]]
        self.assertEqual(shards.problems(self.plan, [rerun, *first]), [])
        # A shard that passed twice is not a duplicate.
        self.assertEqual(shards.problems(self.plan, [*self.complete, rerun]), [])

    def test_a_newer_failure_replaces_an_earlier_success(self):
        found = shards.problems(self.plan, [manifest(1, [], attempt=2, finished=False), *self.complete])
        self.assertEqual(len(found), 1)
        self.assertIn("Shard 1 did not finish in attempt 2", found[0])

    def test_an_unfinished_shard_is_not_reported_as_a_wrong_split(self):
        partial = manifest(0, ["a"], finished=False)
        found = shards.problems(self.plan, [partial, self.complete[2]])
        self.assertEqual([problem.split(":")[0] for problem in found],
                         ["Shard 0 did not finish in attempt 1", "Shard 1 did not finish"])

    def test_no_manifest_at_all(self):
        self.assertEqual(len(shards.problems(self.plan, [])), 1)

    def test_a_missing_repeated_or_unknown_run_is_a_problem(self):
        wrong = [manifest(0, ["a"]), manifest(1, ["b"]), manifest(2, ["b", "c", "d"])]
        self.assertEqual(shards.problems(self.plan, wrong), [
            "No shard ran: a quit after 1", "More than one shard ran: b", "Not in the plan: d"])

    def test_the_command_reads_downloaded_artifacts(self):
        plan = run.plan(run.scenario_names())
        script = Path(shards.__file__)
        with tempfile.TemporaryDirectory() as tmp:
            for index, names in enumerate(shards.assign(plan, 3)):
                folder = Path(tmp) / f"acceptance-logs-1-1-shard{index}"
                folder.mkdir()
                labels = [label for name in names for label in plan[name]]
                (folder / "manifest.json").write_text(json.dumps(manifest(index, labels)))
            passed = subprocess.run([sys.executable, script, tmp], capture_output=True, text=True)
            self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
            (folder / "manifest.json").unlink()
            failed = subprocess.run([sys.executable, script, tmp], capture_output=True, text=True)
            self.assertEqual(failed.returncode, 1)
            self.assertIn("::error title=Coordination acceptance::Shard 2 did not finish", failed.stdout)


class TestManifest(unittest.TestCase):
    def test_only_passed_runs_are_recorded_and_a_failure_leaves_it_unfinished(self):
        def scenario(bundle, output, stub, name, export, tag):
            yield name
            raise AssertionError("second run")

        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "compile_stub"), \
             patch.object(run, "run_scenario", scenario), patch.object(run, "Path", lambda path: Path(tmp) / path), \
             patch.dict(run.os.environ, {"GITHUB_RUN_ATTEMPT": "2"}):
            with self.assertRaisesRegex(AssertionError, "second run"):
                run.run_pack(Path("Debug.app"), run.scenario_names(), shard=(0, 3))
            record = json.loads((Path(tmp) / "build/acceptance/manifest.json").read_text())
        first = shards.assign(run.plan(run.scenario_names()), 3)[0][0]
        self.assertEqual(record, manifest(0, [first], attempt=2, finished=False))


class TestSample(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        with patch.object(run, "compile_stub"):
            self.app = run.Instance(Path("Debug.app"), Path(tmp.name), label="two-tasks quit after 3")
        self.app.logs.mkdir()
        self.process = Mock(pid=1234)
        self.process.poll.return_value = None
        self.timeout = subprocess.TimeoutExpired("prowl", 35)

    def launch(self, log):
        self.app.process = self.process

    def start(self, sample):
        with patch.object(run.ProwlInstance, "launch", lambda app, log: self.launch(log)), \
             patch.object(self.app, "run", side_effect=self.timeout), \
             patch.object(run.subprocess, "run", side_effect=sample) as commands, \
             redirect_stdout(io.StringIO()), \
             self.assertRaises(subprocess.TimeoutExpired) as raised:
            self.app.start()
        self.assertIs(raised.exception, self.timeout)
        return commands.call_args.args[0]

    def test_a_start_timeout_samples_the_app_into_a_safe_file_name(self):
        command = self.start([Mock(returncode=0)])
        self.assertEqual(command[:3], ["sample", "1234", "3"])
        self.assertEqual(command[-1], self.app.logs / "sample-two-tasks-quit-after-3-start-1234.txt")

    def test_a_failed_sample_keeps_the_first_error(self):
        for failure in ([Mock(returncode=1, stderr="denied")], FileNotFoundError("sample"),
                        subprocess.TimeoutExpired("sample", 30)):
            with self.subTest(failure=failure):
                self.start(failure)

    def test_a_failed_quit_samples_before_the_kill(self):
        self.app.process = self.process
        order = []

        def command(args, **kwargs):
            order.append(args[0])
            if args[0] != "sample":
                raise self.timeout
            return Mock(returncode=0)

        with patch.object(run, "descendants", return_value=set()), \
             patch.object(run.subprocess, "run", side_effect=command), \
             patch.object(run.os, "killpg", side_effect=lambda *_: order.append("kill")), \
             self.assertRaises(subprocess.TimeoutExpired):
            self.app.stop()
        self.assertEqual(order, [self.app.stub, "sample", "kill"])

    def test_an_app_that_already_exited_is_not_sampled(self):
        self.app.process = self.process
        self.process.poll.return_value = 1
        with patch.object(run.subprocess, "run") as commands:
            self.app.sample("quit")
        commands.assert_not_called()


if __name__ == "__main__":
    unittest.main()
