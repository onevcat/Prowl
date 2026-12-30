from contextlib import nullcontext, redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import signal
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
        self.assertEqual(run.plan(["resume"])["resume"], ["resume"])
        self.assertEqual(run.plan(["resume"], every=True)["resume"][:4], [
            "resume", "resume quit after bound fix", "resume quit after interrupted fix", "resume quit after resumed fix"])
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


class TestManifest(unittest.TestCase):
    def run_pack(self, error, failure=AssertionError("second run"), **options):
        """Fail the second run of the pack, and return the manifest."""
        ran = []

        def scenario(bundle, output, stub, case, label, prefix, export, tag, background):
            ran.append(label)
            if len(ran) == 2:
                raise failure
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

    def test_the_full_set_stops_when_a_copy_came_to_the_front(self):
        ran, record = self.run_pack("came to the front", run.CameToFront("app.log"), shard=(0, 1), every=True)
        self.assertEqual(len(ran), 2)
        self.assertEqual(record, manifest(0, ran[:1], count=1, attempt=2, finished=False, failed=ran[1:]))

    def test_a_failed_quit_does_not_hide_that_a_copy_came_to_the_front(self):
        for front, expected in ((True, run.CameToFront), (False, TimeoutError)):
            with self.subTest(front=front), tempfile.TemporaryDirectory() as tmp:
                instance = Mock(interrupted_a_person=front, logs=Path(tmp))
                instance.stop.side_effect = TimeoutError("Processes survived quit")
                with patch.object(run, "private_bundle", return_value=nullcontext(Path(tmp))), \
                     patch.object(run, "Instance", return_value=instance), patch.object(run, "Replay"), \
                     redirect_stdout(io.StringIO()), self.assertRaises(expected):
                    run.run_scenario(None, Path(tmp), None, {}, "two-workers", None, False)

    def test_a_failed_bundle_removal_cannot_hide_an_activation(self):
        for front in (True, False):
            with self.subTest(front=front), tempfile.TemporaryDirectory() as tmp:
                instance = Mock(interrupted_a_person=front, logs=Path(tmp))
                instance.stop.side_effect = TimeoutError("quit failed")
                with patch.object(run, "compile_stub"), patch.object(run, "Replay"), \
                     patch.object(run, "Instance", return_value=instance), \
                     patch.object(run, "Path", wraps=Path) as path, \
                     patch.object(run.subprocess, "check_output", return_value=tmp), \
                     patch.object(run.subprocess, "run"), \
                     patch.object(run, "remove_private_bundle", side_effect=OSError("cleanup failed")) as remove, \
                     redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    path.side_effect = lambda value: Path(tmp) / value
                    path.home.return_value = Path(tmp)
                    with self.assertRaises(run.CameToFront if front else AssertionError) as caught:
                        run.run_pack(Path("Debug.app"), ["two-workers"], every=True)
                    expected = 1 if front else len(run.plan(["two-workers"], every=True)["two-workers"])
                    self.assertEqual(instance.stop.call_count, expected)
                    self.assertEqual(remove.call_count, expected)
                    if front:
                        self.assertIsInstance(caught.exception.__cause__, OSError)

    def test_a_failed_quit_cannot_start_another_run_after_a_signal(self):
        child = """
from contextlib import contextmanager
import os, signal, sys
from unittest.mock import Mock
from acceptance import run

@contextmanager
def bundle(*args):
    try:
        yield None
    finally:
        print("cleanup")
        if sys.argv[2] == "double":
            raise OSError("bundle cleanup failed")

def play(prefix):
    print("started")
    os.kill(os.getpid(), getattr(signal, sys.argv[1]))

def stop():
    print("quit")
    raise TimeoutError("quit failed")

os.chdir(sys.argv[3])
run.install_signal_handlers()
run.compile_stub = Mock()
run.private_bundle = bundle
run.Instance = Mock(return_value=Mock(interrupted_a_person=False, stop=stop))
run.Replay = Mock()
run.Replay.return_value.play.side_effect = play
run.run_pack(None, ["two-workers"], every=True)
"""
        for name, failure in (("SIGTERM", "quit"), ("SIGHUP", "double")):
            with self.subTest(signal=name), tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run([sys.executable, "-c", child, name, failure, tmp], capture_output=True,
                                        text=True, cwd=Path(__file__).resolve().parent, timeout=10)
                events = [line for line in result.stdout.splitlines() if line in ("started", "quit", "cleanup")]
                self.assertEqual(events, ["started", "quit", "cleanup"], result.stderr)
                self.assertEqual(result.returncode, 128 + getattr(signal, name), result.stderr)

    def test_the_shards_run_everything_once(self):
        for count, every in ((1, True), (2, True), (3, True), (4, False)):
            plan = run.plan(run.scenario_names(), every=every)
            ran, manifests = [], []

            def scenario(bundle, output, stub, case, label, prefix, export, tag, background):
                ran.append(label)
                return {"complete": 1}

            with self.subTest(count=count), tempfile.TemporaryDirectory() as tmp, \
                 patch.object(run, "compile_stub"), patch.object(run, "run_scenario", scenario), \
                 patch.object(run, "Path", lambda path: Path(tmp) / path), \
                 patch.dict(run.os.environ, {"GITHUB_STEP_SUMMARY": ""}), redirect_stdout(io.StringIO()):
                for index in range(count):
                    run.run_pack(None, run.scenario_names(), shard=(index, count), every=every)
                    manifests.append(json.loads((Path(tmp) / "build/acceptance/manifest.json").read_text()))
                self.assertCountEqual(ran, [label for labels in plan.values() for label in labels])
                self.assertEqual(shards.problems(plan, manifests), [])
                if every:
                    self.assertEqual(report.summary(plan, manifests), f"{len(ran)} of {len(ran)} runs passed")
                    self.assertEqual(report.findings(plan, manifests), [])

    def test_an_unrelated_failure_keeps_the_facts_summary(self):
        for every in (False, True):
            with self.subTest(every=every), tempfile.TemporaryDirectory() as tmp:
                summary = Path(tmp) / "summary"
                names = ["adjudicate", "two-tasks"]
                labels = run.plan(names, every)["adjudicate"]

                def scenario(bundle, output, stub, case, label, prefix, export, tag, background):
                    if label == "two-tasks":
                        raise AssertionError("two-tasks failed")
                    return {"complete": 1} if label in labels else {}

                with patch.object(run, "compile_stub"), patch.object(run, "run_scenario", scenario), \
                     patch.object(run, "Path", lambda path: Path(tmp) / path), \
                     patch.dict(run.os.environ, {"GITHUB_STEP_SUMMARY": str(summary)}), \
                     redirect_stdout(io.StringIO()) as output, redirect_stderr(io.StringIO()), \
                     self.assertRaisesRegex(AssertionError, "two-tasks"):
                    run.run_pack(None, names, shard=(0, 1), every=every)
                expected = f"checked={len(labels)} unknown=0 complete={len(labels)}"
                self.assertIn(expected, output.getvalue())
                self.assertEqual(summary.read_text().strip(), "Git facts: " + expected)
                record = json.loads((Path(tmp) / "build/acceptance/manifest.json").read_text())
                self.assertEqual(record["failed"], ["two-tasks"])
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
        self.assertEqual(report.findings(plan, [record]),
                         ["Shard 0 failed: No complete Git facts for any adjudicate submission"])
        self.assertIn("No complete Git facts", str(shards.problems(plan, [record])))


class TestReport(unittest.TestCase):
    # Two shards: "a" and its restart in shard 0, "b" and "c" in shard 1.
    plan = {"a": ["a", "a quit after 1"], "b": ["b"], "c": ["c"]}
    first, second = manifest(0, ["a", "a quit after 1"], count=2), manifest(1, ["b", "c"], count=2)

    def test_the_text_names_the_count_the_problems_the_commit_and_the_log(self):
        text = report.body("3 of 4 runs passed", ["Shard 1 failed: c"], "abc123", "https://example.com/1")
        for part in ("3 of 4 runs passed", "- Shard 1 failed: c", "abc123", "https://example.com/1"):
            self.assertIn(part, text)

    def test_failures_of_all_shards_are_in_one_list(self):
        manifests = [manifest(1, ["b"], count=2, failed=["c"]),
                     manifest(0, ["a"], count=2, failed=["a quit after 1"])]
        self.assertEqual(report.findings(self.plan, manifests),
                         ["Shard 0 failed: a quit after 1", "Shard 1 failed: c"])
        self.assertEqual(report.summary(self.plan, manifests), "2 of 4 runs passed")

    def test_a_shard_that_stopped_does_not_hide_a_failure(self):
        stopped = manifest(1, [], count=2, finished=False, failed=["b"])
        self.assertEqual(report.findings(self.plan, [self.first, stopped]), [
            "Shard 1 failed: b", "Shard 1 did not finish: 0 of 2 runs passed"])

    def test_a_shard_without_a_manifest_is_named(self):
        self.assertEqual(report.findings(self.plan, [self.first]),
                         ["Shard 1 left no manifest: 2 runs have no result"])
        self.assertEqual(report.summary(self.plan, [self.first]), "2 of 4 runs passed")
        self.assertEqual(report.findings(self.plan, []), ["No shard left a manifest"])
        self.assertEqual(report.summary(self.plan, []), "0 of 4 runs passed")

    def test_a_rerun_of_one_shard_replaces_only_its_earlier_result(self):
        failed = manifest(1, ["b"], count=2, failed=["c"])
        rerun = manifest(1, ["b", "c"], count=2, attempt=2)
        self.assertEqual(report.findings(self.plan, [rerun, self.first, failed]), [])
        self.assertEqual(report.summary(self.plan, [rerun, self.first, failed]), "4 of 4 runs passed")

    def test_a_wrong_split_is_a_problem(self):
        self.assertEqual(report.findings(self.plan, [self.first, manifest(1, ["b"], count=2)]),
                         ["No shard ran: c"])

    def main(self, manifests, *options):
        """Run the command on downloaded artifacts. Return its exit code, the job summary and the issue text."""
        with tempfile.TemporaryDirectory() as tmp, patch.object(report, "publish") as publish, \
             patch.object(report.run, "plan", return_value=self.plan) as plan, \
             patch.dict(report.os.environ, {"GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary")}), \
             redirect_stdout(io.StringIO()):
            for index, record in enumerate(manifests):
                folder = Path(tmp) / "logs" / str(index)
                folder.mkdir(parents=True)
                (folder / "manifest.json").write_text(json.dumps(record))
            code = report.main([str(Path(tmp) / "logs"), "abc123", "https://example.com/1", *options])
            self.assertTrue(plan.call_args.kwargs["every"])
            return code, (Path(tmp) / "summary").read_text(), publish.call_args and publish.call_args.args[0]

    def test_a_run_that_passed_writes_only_the_count(self):
        self.assertEqual(self.main([self.first, self.second], "--jobs", "success", "--issue"),
                         (0, "4 of 4 runs passed\n", None))

    def test_a_failed_run_is_published_only_with_the_issue_option(self):
        manifests = [self.first, manifest(1, ["b"], count=2, failed=["c"])]
        code, summary, issue = self.main(manifests, "--jobs", "failure", "--issue")
        self.assertEqual(code, 1)
        self.assertIn("- Shard 1 failed: c", issue)
        self.assertEqual(summary.strip(), issue.strip())
        self.assertEqual(self.main(manifests, "--jobs", "failure")[::2], (1, None))

    def test_a_failed_job_without_a_recorded_failure_is_not_a_success(self):
        # A rerun can fail in its build. Then the manifest of the earlier attempt is the newest.
        for result in ("failure", "cancelled"):
            with self.subTest(result=result):
                code, _, issue = self.main([self.first, self.second], "--jobs", result, "--issue")
                self.assertEqual(code, 1)
                self.assertIn("Read the job logs", issue)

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
