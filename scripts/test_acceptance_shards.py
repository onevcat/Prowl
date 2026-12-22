from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

from acceptance import report, run, shards


def manifest(shard, passed, *, count=3, attempt=1, finished=True, failed=()):
    return dict(shard=shard, count=count, attempt=attempt, finished=finished, passed=passed, failed=list(failed))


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
        self.assertEqual(run.plan(["resume"])["resume"], [
            "resume", "resume quit after interrupted fix", "resume quit after resumed fix"])
        labels = run.plan(["two-workers"], every=True)["two-workers"]
        self.assertEqual(labels[:2], ["two-workers", "two-workers quit after bound tests"])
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
    def run_pack(self, error, **options):
        """Fail the second run of the pack, and return the manifest."""
        ran = []

        def scenario(bundle, output, stub, case, label, prefix, export, tag):
            ran.append(label)
            if len(ran) == 2:
                raise AssertionError("second run")
            return {"complete": 1} if label == "adjudicate" else {}

        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "compile_stub"), \
             patch.object(run, "run_scenario", scenario), patch.object(run, "Path", lambda path: Path(tmp) / path), \
             patch.dict(run.os.environ, {"GITHUB_RUN_ATTEMPT": "2", "GITHUB_STEP_SUMMARY": ""}), \
             redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            with self.assertRaisesRegex(AssertionError, error):
                run.run_pack(Path("Debug.app"), run.scenario_names(), **options)
            return ran, json.loads((Path(tmp) / "build/acceptance/manifest.json").read_text())

    def test_a_failure_stops_the_shard_and_leaves_it_unfinished(self):
        ran, record = self.run_pack("second run", shard=(0, 3))
        name = shards.assign(run.plan(run.scenario_names()), 3)[0][0]
        self.assertEqual(ran, run.plan([name])[name][:2])
        self.assertEqual(record, manifest(0, ran[:1], attempt=2, finished=False, failed=ran[1:]))

    def test_the_full_set_continues_after_a_failure_and_still_fails(self):
        ran, record = self.run_pack("Acceptance failed: ", shard=(0, 1), every=True)
        plan = run.plan(run.scenario_names(), every=True)
        self.assertCountEqual(ran, [label for labels in plan.values() for label in labels])
        self.assertEqual(record, manifest(0, [ran[0], *ran[2:]], count=1, attempt=2, failed=[ran[1]]))

    def test_an_unrelated_failure_keeps_the_facts_summary(self):
        for every in (False, True):
            with self.subTest(every=every), tempfile.TemporaryDirectory() as tmp:
                summary = Path(tmp) / "summary"
                names = ["adjudicate", "two-workers"]
                labels = run.plan(names, every)["adjudicate"]

                def scenario(bundle, output, stub, case, label, prefix, export, tag):
                    if label == "two-workers":
                        raise AssertionError("two-workers failed")
                    return {"complete": 1} if label in labels else {}

                with patch.object(run, "compile_stub"), patch.object(run, "run_scenario", scenario), \
                     patch.object(run, "Path", lambda path: Path(tmp) / path), \
                     patch.dict(run.os.environ, {"GITHUB_STEP_SUMMARY": str(summary)}), \
                     redirect_stdout(io.StringIO()) as output, redirect_stderr(io.StringIO()), \
                     self.assertRaisesRegex(AssertionError, "two-workers"):
                    run.run_pack(None, names, shard=(0, 1), every=every)
                expected = f"checked={len(labels)} unknown=0 complete={len(labels)}"
                self.assertIn(expected, output.getvalue())
                self.assertEqual(summary.read_text().strip(), "Git facts: " + expected)
                record = json.loads((Path(tmp) / "build/acceptance/manifest.json").read_text())
                self.assertEqual(record["failed"], ["two-workers"])
                self.assertEqual(record["finished"], every)

    def test_no_complete_sample_is_a_failed_check_in_a_finished_pack(self):
        names = ["adjudicate"]
        plan = run.plan(names, every=True)
        with tempfile.TemporaryDirectory() as tmp, patch.object(run, "compile_stub"), \
             patch.object(run, "run_scenario", return_value={"unknown": 1}), \
             patch.object(run, "Path", lambda path: Path(tmp) / path), \
             patch.dict(run.os.environ, {"GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary")}), \
             redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(AssertionError, "No complete Git facts"):
                run.run_pack(None, names, shard=(0, 1), every=True)
            record = json.loads((Path(tmp) / "build/acceptance/manifest.json").read_text())
        self.assertEqual(record["passed"], plan["adjudicate"])
        text = report.body(record, "abc123", "https://example.com/1")
        self.assertIn("No complete Git facts", text)
        self.assertNotIn("stopped", text)
        self.assertIn("No complete Git facts", str(shards.problems(plan, [record])))


class TestReport(unittest.TestCase):
    def test_the_text_names_the_failed_runs_the_commit_and_the_log(self):
        text = report.body(manifest(0, ["a"], failed=["b", "c quit after d"]), "abc123", "https://example.com/1")
        for part in ("- `b`\n- `c quit after d`", "abc123", "https://example.com/1"):
            self.assertIn(part, text)
        self.assertNotIn("stopped", text)

    def test_a_run_without_an_end_says_so(self):
        self.assertIn("stopped before the end", report.body(manifest(0, ["a"], finished=False), "abc", "url"))
        self.assertIn("No manifest was available", report.body(None, "abc", "url"))

    def test_an_open_issue_gets_a_comment_and_no_second_issue(self):
        for issues, command in (([dict(number=7, title=report.TITLE)], ["gh", "issue", "comment", "7"]),
                                ([dict(number=8, title=report.TITLE + " again")], ["gh", "issue", "create", "--title"]),
                                ([], ["gh", "issue", "create", "--title"])):
            with self.subTest(issues=issues), \
                 patch.object(report.subprocess, "check_output", return_value=json.dumps(issues)), \
                 patch.object(report.subprocess, "run") as send:
                report.publish("text")
                self.assertEqual(send.call_args.args[0][:4], command)
                self.assertEqual(send.call_args.kwargs["input"], "text")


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
