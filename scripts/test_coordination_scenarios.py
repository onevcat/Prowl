import copy
import io
import itertools
import json
from contextlib import redirect_stdout
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from acceptance import run
from prowl_instance import ProwlInstance


class MergeFixtureTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        (self.root / "logs").mkdir()
        (self.root / "merged-head").write_text("a" * 40)
        self.query = ["api", "graphql", 'query=r0_b0: pullRequests(headRefName: "team") '
                      'r0_b1: pullRequests(headRefName: "control")']

    def reply(self, *args):
        with redirect_stdout(io.StringIO()) as output:
            run.merged_worktree.respond(self.root, list(args))
        return output.getvalue()

    def test_slow_mission_preparation_finishes_before_the_first_query(self):
        cue = self.root / "merge"
        with patch.object(run.merged_worktree.time, "monotonic", side_effect=[0, 13, 14]), \
             patch.object(run.merged_worktree.time, "sleep", side_effect=lambda _: cue.touch()):
            self.assertIn("fixture", self.reply("repo", "view"))
            self.assertTrue(cue.exists())
            self.assertEqual(self.reply(*self.query).count('"MERGED"'), 2)
        self.assertTrue((self.root / "logs/both").exists())

    def test_detail_corresponds_to_the_original_team_request(self):
        (self.root / "merge").touch()
        batch = json.loads(self.reply(*self.query).split("\r\n\r\n")[1])
        team, = batch["data"]["r0"]["r0_b0"]["nodes"]
        query = f'query=request: pullRequest(number: {team["number"]})'
        detail = json.loads(self.reply("api", "graphql", query))["data"]["target"]
        request = detail["request"]
        self.assertEqual(request["source"]["path"], detail["path"])
        for name in ("number", "url", "state"):
            self.assertEqual(request[name], team[name])
        self.assertEqual(request["head"], team["headRefOid"])
        self.assertEqual(request["branch"], team["headRefName"])
        self.assertEqual((self.root / "logs/detail").read_text().splitlines(), ["team"])

    def test_missing_merge_signal_fails_repository_lookup_instead_of_reporting_no_pr(self):
        with patch.object(run.merged_worktree.time, "monotonic", side_effect=[0, 999]), \
             self.assertRaisesRegex(SystemExit, "repo view.*merge signal"):
            self.reply("repo", "view")
        self.assertIn("merge signal", (self.root / "logs/merge-error").read_text())

    def test_before_a_deferred_restart_the_first_app_does_not_wait_or_merge(self):
        (self.root / "defer").touch()
        with patch.object(run.merged_worktree.time, "sleep", side_effect=AssertionError):
            self.assertIn("fixture", self.reply("repo", "view"))
            self.assertNotIn('"MERGED"', self.reply(*self.query))
        self.assertFalse((self.root / "logs/both").exists())


class TaskFactsTests(unittest.TestCase):
    def setUp(self):
        self.replay = run.Replay(None, {"receipts": {}})
        self.replay.head = "abc"

    def check(self, facts, version=1):
        self.replay.check_facts({"id": "x", "submission": version, "facts": facts})

    def test_only_missing_fields_are_unknown(self):
        for version, facts in enumerate([{}, {"head": "abc"}, {"changed_files": 1},
                                         {"head": "abc", "changed_files": 1}], 1):
            self.check(facts, version)
            self.check(dict(facts), version)
        self.assertEqual(self.replay.fact_counts(), {"complete": 1, "unknown": 3})
        with self.assertRaises(AssertionError):
            self.check({"head": "abc"}, 1)

    def test_rejects_malformed_or_incorrect_facts(self):
        for facts in [None, [], {"head": None}, {"head": "wrong"}, {"changed_files": 0},
                      {"changed_files": True}, {"changed_files": 1.0}, {"changed_files": None},
                      {"head": "abc", "extra": 1}]:
            with self.subTest(facts=facts), self.assertRaises(AssertionError):
                self.check(facts)
        with self.assertRaises(AssertionError):
            self.replay.check_facts({"id": "x", "submission": 1})

    def test_pack_requires_one_complete_answer_and_reports_counts(self):
        with tempfile.TemporaryDirectory() as tmp:
            summary = Path(tmp) / "summary"
            with patch.dict(run.os.environ, {"GITHUB_STEP_SUMMARY": str(summary)}), \
                 patch.object(run, "compile_stub"), patch.object(run, "run_scenario") as scenario, \
                 redirect_stdout(io.StringIO()) as output:
                scenario.return_value = {}
                run.run_pack(None, ["two-workers"])
                self.assertFalse(summary.exists())
                # Test aggregation across three runs independent of the current PR restart list.
                with patch.object(run, "variants", return_value={None: None, "returned x": 3, "moved z": 9}):
                    for counts in [{}, {"unknown": 1}]:
                        scenario.return_value = counts
                        with self.assertRaisesRegex(AssertionError, "complete"):
                            run.run_pack(None, ["adjudicate"])
                    scenario.side_effect = [{}, {"unknown": 2}, {"unknown": 1, "complete": 1}]
                    run.run_pack(None, ["adjudicate"])
                for text in (output.getvalue(), summary.read_text()):
                    self.assertIn("checked=4 unknown=3 complete=1", text)
                    self.assertIn("checked=3 unknown=3 complete=0", text)


class ScenarioTests(unittest.TestCase):
    def test_shared_launcher(self):
        self.assertTrue(issubclass(run.Instance, ProwlInstance))

    def test_review_loop_changes_and_questions(self):
        self.assertEqual(run.plan(["the-spike"])["the-spike"], ["the-spike"])
        self.assertEqual(run.plan(["the-spike"], every=True)["the-spike"],
                         ["the-spike (reviewer error)", "the-spike (question and retry)", "the-spike"])

    def test_gate_includes_recovery_on_pull_requests_and_force_close_daily(self):
        names = run.scenario_names()
        self.assertEqual(run.plan(names)["gate-run"], ["gate-run"])
        self.assertEqual(run.plan(names, every=True)["gate-run"], ["gate-run (force close)", "gate-run (new session)", "gate-run"])

    def test_every_write_has_a_quit_point(self):
        for name, writes in [("adjudicate", 10), ("two-tasks", 4), ("task-and-workflow", 6), ("delivery-states", 5), ("two-workers", 10), ("message-states", 3), ("resume", 8)]:
            scenario = run.load_scenario(name)
            self.assertEqual(len(scenario["events"]), writes)
            self.assertEqual(list(run.variants(scenario, every=True).values()), [None, *range(1, writes+1)])

    def test_merge_runs_while_working_waiting_completed_and_interrupted(self):
        case = run.load_scenario("merged-while-working")
        self.assertEqual(case["mergeAfterRestart"], ["mission.started mission", "mission.completed mission"])
        self.assertEqual(len(run.plan(["merged-while-working"])["merged-while-working"]), 8)
        self.assertEqual(run.variants(case), {
            None: None, "mission.started mission": 4, "task.read brief": 6, "completed brief": 7})
        self.assertEqual(run.variants(case, every=True), run.variants(case) | {"mission.completed mission": 9})

    def test_question_stops_are_transactions_and_the_reply_names_an_open_question(self):
        case = run.load_scenario("questions")
        self.assertEqual(run.variants(case), {None: None})
        daily = run.variants(case, every=True)
        self.assertEqual(len(daily), 14)
        self.assertEqual(len(run.stops(case)), 28)
        for key in ["question.forwarded up", "inbox.delivered nudge", "question.no_answer silence", "question.late late"]:
            self.assertIn(key, daily)
        for key in ["not a stop", "question.asked old"]:
            broken = copy.deepcopy(case)
            broken["coveredBy"]["inbox.delivered old"] = key
            with self.assertRaises(AssertionError):
                run.validate(broken)
        next(step for step in case["steps"] if step[0] == "reply")[2] = "unknown"
        with self.assertRaises(AssertionError):
            run.validate(case)

    def test_inbox_quits_after_every_transition_and_around_enter(self):
        case = run.load_scenario("inbox-states")
        self.assertEqual(list(run.variants(case, every=True).values()), [None, *range(1, 11), "pasted", "submitted"])
        for change in ("order", "alias", "stop"):
            broken = copy.deepcopy(case)
            if change == "order":
                broken["events"].reverse()
            elif change == "alias":
                next(step for step in broken["steps"] if step[0] == "release").reverse()
            else:
                broken["deliveryStops"].pop()
            with self.assertRaises(AssertionError):
                run.validate(broken)

    def test_only_listed_restarts_run_by_default(self):
        self.assertEqual(run.variants(run.load_scenario("two-workers")), {None: None, "completed docs": 3})
        self.assertEqual(run.variants(run.load_scenario("adjudicate")), {None: None})
        self.assertEqual(run.variants(run.load_scenario("inbox-states")), {
            None: None, "pasted": "pasted", "submitted": "submitted", "inbox.delivered one": 6})

    def test_daily_restarts_once_after_each_step_of_a_mission(self):
        for name in run.scenario_names():
            case = run.load_scenario(name)
            points, merged = run.stops(case), run.merged_stops(case)
            daily = run.variants(case, every=True)
            with self.subTest(name=name):
                if case.get("trace") != "mission" or "mergeAfterRestart" in case:
                    self.assertEqual(merged, {})
                    continue
                ends = set(itertools.accumulate(map(len, run.mission_effects(case["steps"])))) - {0}
                self.assertEqual(set(daily.values()), {None} | ends)
                self.assertEqual(len(daily), len(ends) + 1)
                # Each other event names the end of its own step.
                self.assertEqual(set(points), set(merged) | set(daily) - {None})
                for event, stop in merged.items():
                    self.assertEqual(points[stop], min(end for end in ends if end >= points[event]))
                for stop in case.get("restarts", {}):
                    self.assertIn(merged.get(stop, stop), daily)
        case = run.load_scenario("member-sessions") | {"mergeAfterRestart": []}
        self.assertEqual(run.merged_stops(case), {})

    def test_daily_keeps_the_restarts_outside_the_default_pack(self):
        daily_only = {
            "adhoc-mission": ["completed one"],
            "adjudicate": ["returned x", "moved z"],
            "delivery-states": ["bound check"],
            "forced-result": ["completed brief 2"],
            "inbox-states": ["inbox.queued ping"],
            "manual-start": ["returned first"],
            "reports": ["mission.progress mission"],
            "resume": ["interrupted fix", "resumed fix"],
        }
        for name, points in daily_only.items():
            case = run.load_scenario(name)
            default = run.variants(case)
            daily = run.variants(case, every=True)
            self.assertIn(None, default)
            for point in points:
                with self.subTest(name=name, point=point):
                    self.assertNotIn(point, default)
                    self.assertIn(run.merged_stops(case).get(point, point), daily)

    def test_a_repeated_event_has_its_own_name(self):
        points = run.stops(run.load_scenario("adjudicate"))
        self.assertEqual([points["completed x"], points["completed x 2"]], [2, 4])

    def test_a_listed_restart_needs_an_existing_point_and_a_reason(self):
        for restarts in ({"moved x": "No such event"}, {"returned x": ""}):
            case = run.load_scenario("adjudicate") | {"restarts": restarts}
            with self.subTest(restarts=restarts), self.assertRaisesRegex(AssertionError, "No such restart"):
                run.validate(case)

    def test_notices_require_opt_in_delivery_and_the_right_recipient(self):
        for change in ("no notify", "wrong recipient", "wrong delivery"):
            case = run.load_scenario("two-workers")
            if change == "no notify":
                case["scripts"]["lead"]["notify docs"][0][0] = "dispatch"
            elif change == "wrong recipient":
                case["scripts"]["two"]["read-notice docs"] = case["scripts"]["lead"].pop("read-notice docs")
                case["steps"][4][0] = "two"
            else:
                case["scripts"]["driver"]["notice docs"][0][1] = "tests"
            with self.subTest(change=change), self.assertRaises(AssertionError):
                run.validate(case)

    def test_only_a_silent_notice_can_stay_unread(self):
        case = run.load_scenario("two-workers")
        run.validate(case)  # No worker reads the notice that its answer was accepted.
        case["steps"].remove(["lead", "read-notice tests"])
        del case["scripts"]["lead"]["read-notice tests"]
        case["events"].remove(["inbox.read", "tests"])
        with self.assertRaises(AssertionError):
            run.validate(case)

    def test_an_unread_answer_cannot_be_replaced(self):
        case = run.load_scenario("two-workers")
        case["steps"][5:5] = [["lead", "return docs"], ["two", "again"], ["driver", "notice again"], ["lead", "read again"]]
        case["scripts"]["lead"] |= {"return docs": [["return", "docs", "Check again"]], "read again": [["read-notice", "docs"]]}
        case["scripts"]["two"]["again"] = [["complete", "docs", "Docs checked"]]
        case["scripts"]["driver"]["notice again"] = [["notice", "docs"]]
        case["events"][5:5] = [["returned", "docs"], ["completed", "docs"], ["inbox.delivered", "docs"], ["inbox.read", "docs"]]
        run.validate(case)
        case["steps"].remove(["lead", "read-notice docs"])
        del case["scripts"]["lead"]["read-notice docs"]
        case["events"].remove(["inbox.read", "docs"])
        with self.assertRaises(AssertionError):
            run.validate(case)

    def test_bad_script_or_receipt_fails_before_launch(self):
        fixture = run.load_scenario("two-workers")
        for change in ("unknown", "order", "duplicate", "summary"):
            case = copy.deepcopy(fixture)
            if change == "unknown":
                case["scripts"]["lead"]["notify tests"][0][0] = "unknown"
            elif change == "order":
                case["events"].reverse()
            elif change == "duplicate":
                case["events"].append(case["events"][0])
            else:
                case["receipts"]["tests"] = case["receipts"]["docs"]
            with self.subTest(change=change), self.assertRaises(AssertionError):
                run.validate(case)

    def test_task_aliases_are_unique_and_owned_by_the_right_role(self):
        for role, trigger, index, alias in [
            ("lead", "notify docs", 0, "tests"),
            ("two", "complete docs", 0, "tests"),
            ("driver", "receipts", 0, "one"),
        ]:
            case = run.load_scenario("two-workers")
            case["scripts"][role][trigger][index][1] = alias
            with self.subTest(role=role, trigger=trigger), self.assertRaises(AssertionError):
                run.validate(case)

    def test_a_lost_task_completes_only_after_its_resume(self):
        case = run.load_scenario("resume")
        self.assertEqual([event for event, _ in case["events"][:3]], ["bound", "interrupted", "resumed"])
        for change in ("skip-resume", "resume-other"):
            broken = copy.deepcopy(case)
            if change == "skip-resume":
                broken["steps"].remove(["driver", "resume"])
                del broken["scripts"]["driver"]["resume"]
            else:
                broken["scripts"]["driver"]["resume"] = [["resume", "other"]]
            with self.subTest(change=change), self.assertRaises((AssertionError, KeyError)):
                run.validate(broken)

    def test_review_needs_the_giver_and_the_current_answer(self):
        for trigger, action in [("revise", ["return", "x", ""]), ("approve", ["unauthorized", "x"]),
                                ("again", ["accept", "x"]), ("transfer", ["move", "z", "worker"]),
                                ("transfer", ["move", "z", "lead"])]:
            case = run.load_scenario("adjudicate")
            case["scripts"]["lead"][trigger][0] = action
            with self.subTest(trigger=trigger), self.assertRaises(AssertionError):
                run.validate(case)

    def test_inline_messages_need_an_unmanaged_pane(self):
        case = run.load_scenario("message-states")
        del case["trace"]
        with self.assertRaisesRegex(AssertionError, "unmanaged pane"):
            run.validate(case)

    def test_queued_message_must_arrive_on_the_right_step(self):
        case = run.load_scenario("message-states")
        case["scripts"]["worker"]["answer"][1][1] = "ping"
        with self.assertRaises(AssertionError):
            run.validate(case)


class LauncherTests(unittest.TestCase):
    def test_input_is_readable_before_the_cli_starts(self):
        import subprocess
        import tempfile
        from pathlib import Path
        from unittest.mock import patch

        def launch(args, *, stdin, **kwargs):
            self.assertEqual(stdin.read(), "start".encode())
            return subprocess.CompletedProcess(args, 0, '{"ok":true,"data":{}}', "")

        with tempfile.TemporaryDirectory(dir="/tmp") as temp:
            root = Path(temp)
            (root / "logs").mkdir()
            with patch.object(run, "compile_stub"):
                app = run.Instance(root / "Prowl Debug.app", root)
            with patch.object(run.subprocess, "run", side_effect=launch):
                app.run("send", "--no-wait", "--pane", "p1", text="start")


    def test_environment_and_pid_belong_to_the_private_copy(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch

        with tempfile.TemporaryDirectory(dir="/tmp") as temp:
            root = Path(temp)
            app = ProwlInstance(root / "Prowl Debug.app", root, "ja",
                                ["PROWL_TEST_SETTING=on", "PROWL_CLI_SOCKET=/unrelated"])
            with patch("prowl_instance.subprocess.Popen") as spawn:
                process = spawn.return_value
                process.poll.side_effect = lambda: app.socket.touch()
                process.pid = 101
                self.assertEqual(app.launch(), 101)
                args, kwargs = spawn.call_args
                self.assertEqual(args[0][-1], "(ja)")
                env = kwargs["env"]
                self.assertEqual(env["PROWL_TEST_SETTING"], "on")
                self.assertEqual(env["HOME"], env["CFFIXED_USER_HOME"])
                self.assertEqual(env["PROWL_CLI_SOCKET"], str(root / "cli.sock"))
                self.assertEqual(env["PROWL_DEBUG_DATA_DIRECTORY"], str(root / "data"))
                app.terminate()
                process.terminate.assert_called_once()
                with self.assertRaises(RuntimeError):
                    app.launch()
                spawn.assert_called_once()
