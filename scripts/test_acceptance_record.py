"""The reducer and the guards of a live run. No test here starts an agent, an app or a model."""

import copy
from contextlib import nullcontext
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from acceptance import live, record, run

PANES = {role: f"{digit * 8}-0000-4000-8000-000000000000" for role, digit in (("one", "1"), ("two", "2"), ("lead", "3"))}
IDS = {"tests": "j670e54dcf581", "docs": "jcc902fd58057"}
ITEMS = {"tests": "E13F6227-1217-43DC-8D38-8980A149CFE2", "docs": "7E8EBFF2-624A-465F-BC3D-797E57722C14",
         "docs again": "0B7D2C11-93C5-4E0A-8C55-2F1D6A7E9B42"}


class Recording:
    """Builds the raw export of a run in which each agent uses its own words."""

    def __init__(self):
        self.events, self.commands = [], []

    def event(self, kind, record_id, actor="app"):
        self.events.append(dict(sequence=len(self.events) + 1, time="2026-12-22T07:24:10.113Z", actor=actor,
                                kind=kind, record_id=record_id))

    def command(self, role, name, case, value, data=None, events=(), error=None):
        caller = "pane:" + PANES[role] if role in PANES else "cli:9"
        after = len(self.events)
        for kind, record_id in events:
            self.event(kind, record_id, caller)
        response = {"ok": error is None, "command": name} | ({"error": {"code": error}} if error else {"data": data})
        self.commands.append(dict(caller=caller, command=name, input={case: {"_0": value}}, response=response,
                                  after=after, through=len(self.events)))

    def dispatch(self, alias, worker, notify=True):
        self.command("lead", "agents.dispatch", "agentsDispatch",
                     dict(pane=PANES[worker], prompt=f"Please run ./check-{alias} in /Users/me/repo", notify=notify),
                     dict(dispatch=dict(id=IDS[alias]), target=dict(pane=dict(id=PANES[worker], title="Working on it"))),
                     [("dispatch.bound", IDS[alias])])

    def done(self, alias, worker, summary, item=None):
        item = ITEMS[item or alias]
        self.command(worker, "task.read", "task", dict(id=IDS[alias], action="read"), dict(id=IDS[alias], prompt="Please"))
        self.command(worker, "task.done", "task", dict(id=IDS[alias], action="done", summary=summary),
                     dict(receipt=dict(id=IDS[alias], outcome="succeeded", summary=summary), replayed=False),
                     [("dispatch.completed", IDS[alias]), ("inbox.queued", item)])
        self.end(worker)
        self.event("inbox.delivered", item)

    def read(self, alias, again=False, item=None):
        item = ITEMS[item or alias]
        self.command("lead", "inbox.read", "inbox", dict(read=dict(_0=item)),
                     dict(item=dict(id=item, kind="submission", task=dict(id=IDS[alias])), body="Task succeeded."),
                     [] if again else [("inbox.read", item)])

    def inspect(self, alias):
        self.command("lead", "task.read", "task", dict(id=IDS[alias], action="read"), dict(id=IDS[alias]))

    def accept(self, alias):
        self.command("lead", "task.accept", "task", dict(id=IDS[alias], action="accept"),
                     dict(id=IDS[alias], replayed=False),
                     [("dispatch.accepted", IDS[alias]), ("inbox.queued", f"accepted {alias}")])

    def give_back(self, alias, reason):
        self.command("lead", "task.return", "task", dict(id=IDS[alias], action="return", reason=reason),
                     dict(id=IDS[alias], reason=reason, replayed=False), [("dispatch.returned", IDS[alias])])

    def end(self, role):
        self.command(role, "agents._hook", "agentsHook", dict(signal=dict(event="turn-ended")), {})

    def value(self):
        return copy.deepcopy(dict(panes=PANES, events=self.events, commands=self.commands))


def two_workers(returned=False):
    recording = Recording()
    recording.event("agent.started", "x")
    recording.command("driver", "list", "list", {}, {})
    recording.command("lead", "agents", "agents", {}, {})
    recording.dispatch("tests", "one")
    recording.dispatch("docs", "two")
    recording.end("lead")
    recording.done("docs", "two", "The last line was: Docs checked")
    recording.read("docs")
    recording.read("docs", again=True)
    recording.inspect("docs")
    if returned:
        recording.give_back("docs", "That is not the last line")
        recording.end("lead")
        recording.done("docs", "two", "Docs checked", item="docs again")
        recording.read("docs", item="docs again")
        recording.inspect("docs")
    recording.accept("docs")
    recording.end("lead")
    recording.done("tests", "one", "Tests checked.")
    recording.read("tests")
    recording.inspect("tests")
    recording.accept("tests")
    recording.end("lead")
    return recording


class TestReducer(unittest.TestCase):
    def test_a_recording_keeps_the_coordination_and_drops_the_text(self):
        scenario = record.reduce(two_workers().value())
        self.assertEqual(scenario["steps"], [
            ["lead", "notify tests"], ["lead", "notify docs"], ["two", "complete docs"], ["driver", "notice docs"],
            ["lead", "read-notice docs"], ["lead", "inspect docs"], ["lead", "accept docs"], ["one", "complete tests"],
            ["driver", "notice tests"], ["lead", "read-notice tests"], ["lead", "inspect tests"],
            ["lead", "accept tests"], ["driver", "receipts"]])
        self.assertEqual(scenario["scripts"]["lead"]["notify docs"],
                         [["notify", "docs", "two", "inspect docs"], ["state", "done"]])
        self.assertEqual(scenario["recorded"]["lead"], [
            "agents", "agents.dispatch tests", "agents.dispatch docs", "turn ended", "inbox.read docs",
            "inbox.read", "task.read docs", "task.accept docs", "turn ended", "inbox.read tests", "task.read tests",
            "task.accept tests", "turn ended"])
        text = record.render(scenario)
        self.assertEqual(json.loads(text), scenario)
        for raw in ("Please", "/Users", "last line", *PANES.values(), *IDS.values(), *ITEMS.values(), "2026"):
            self.assertNotIn(raw, text)

    def test_the_scenario_of_the_repository_has_the_form_of_the_reducer(self):
        # The recording is not in the repository. Its commands can differ from this one, but not the coordination.
        path = run.FIXTURES / "two-workers.json"
        saved = json.loads(path.read_text())
        self.assertEqual(path.read_text(), record.render(saved))
        new = record.reduce(two_workers().value())
        for key in ("roles", "events", "receipts", "restarts"):
            self.assertEqual(saved[key], new[key])

    def test_a_returned_answer_is_a_second_answer_with_its_own_notice(self):
        value = two_workers(returned=True).value()
        scenario = record.reduce(value)
        docs = [event for event, alias in scenario["events"] if alias == "docs"]
        self.assertEqual(docs, ["bound"] + ["completed", "inbox.delivered", "inbox.read", "returned"]
                         + ["completed", "inbox.delivered", "inbox.read", "accepted"])
        self.assertIn(["return", "docs", record.RETURN], scenario["scripts"]["lead"]["return docs"])
        self.assertNotIn("last line", record.render(scenario))

    def test_a_returned_task_is_open_until_the_next_answer(self):
        def recording(command):
            """The lead uses the task after its return, and before the worker answers again."""
            value = two_workers(returned=True).value()
            index = next(i for i, c in enumerate(value["commands"]) if c["command"] == "task.return")
            back = value["commands"][index]["through"]
            value["commands"].insert(index + 1, command | dict(caller="pane:" + PANES["lead"], after=back, through=back))
            return value

        plain = record.reduce(two_workers(returned=True).value())
        read = record.reduce(recording(dict(
            command="task.read", input=dict(task=dict(_0=dict(id=IDS["docs"], action="read"))),
            response=dict(ok=True, data=dict(id=IDS["docs"])))))
        self.assertEqual(read["steps"], plain["steps"])
        self.assertEqual(len(read["recorded"]["lead"]), len(plain["recorded"]["lead"]) + 1)
        wait = dict(command="agents.wait", input=dict(agentsWait=dict(_0=dict(dispatch_id=IDS["docs"]))),
                    response=dict(ok=True, data=dict(receipt=dict(id=IDS["docs"]))))
        with self.assertRaisesRegex(AssertionError, "while it was open"):
            record.reduce(recording(wait))

    def test_a_wait_before_a_return_does_not_check_the_last_receipt(self):
        value = two_workers(returned=True).value()
        index = next(i for i, c in enumerate(value["commands"]) if c["command"] == "task.return")
        before = value["commands"][index]["after"]
        value["commands"].insert(index, dict(
            caller="pane:" + PANES["lead"], command="agents.wait", after=before, through=before,
            input=dict(agentsWait=dict(_0=dict(dispatch_id=IDS["docs"]))),
            response=dict(ok=True, data=dict(receipt=dict(id=IDS["docs"])))))
        scenario = record.reduce(value)
        self.assertIn(["lead", "wait docs"], scenario["steps"])
        self.assertEqual(scenario["scripts"]["driver"]["receipts"], [["wait", "tests"], ["wait", "docs"]])

    def test_a_refused_command_is_only_in_the_trace(self):
        recording = two_workers()
        recording.command("lead", "task.read", "task", dict(id="jffffffffffff"), error="DISPATCH_NOT_FOUND")
        scenario = record.reduce(recording.value())
        self.assertEqual(scenario["recorded"]["lead"][-1], "task.read DISPATCH_NOT_FOUND")
        self.assertEqual(scenario["steps"][-1], ["driver", "receipts"])

    def test_a_run_that_did_something_else_is_refused(self):
        def no_notice(value):
            value["events"] = [e for e in value["events"] if e["kind"] != "inbox.delivered"]

        def wrong_answer(value):
            done = next(c for c in value["commands"] if c["command"] == "task.done")
            done["response"]["data"]["receipt"]["summary"] = "I could not run it"

        def other_event(value):
            value["events"].append(dict(value["events"][-1], sequence=99, kind="message.held"))

        def lost_command(value):
            value["commands"] = [c for c in value["commands"]
                                 if not (c["command"] == "task.done" and c["caller"].endswith(PANES["one"]))]

        def queued(value):
            return [e for e in value["events"] if e["kind"] == "inbox.queued" and e["record_id"] in ITEMS.values()]

        def other_notices(value):
            for number, event in enumerate(queued(value)):
                event["record_id"] = f"other {number}"

        def swapped_notices(value):
            first, second = queued(value)
            first["record_id"], second["record_id"] = second["record_id"], first["record_id"]

        def answer_without_notice(value):
            value["events"].remove(queued(value)[-1])

        def acceptance_without_notice(value):
            value["events"] = [e for e in value["events"] if e["record_id"] != "accepted docs"]

        for change in (no_notice, wrong_answer, other_event, lost_command, other_notices, swapped_notices,
                       answer_without_notice, acceptance_without_notice):
            value = two_workers().value()
            change(value)
            with self.subTest(change.__name__), self.assertRaises(AssertionError):
                record.reduce(value)

    def test_a_wait_during_the_work_is_refused(self):
        recording = Recording()
        recording.dispatch("tests", "one")
        recording.command("lead", "agents.wait", "agentsWait", dict(dispatch_id=IDS["tests"]),
                          dict(receipt=dict(id=IDS["tests"])))
        with self.assertRaisesRegex(AssertionError, "while it was open"):
            record.reduce(recording.value())

    def test_a_wait_that_started_before_the_answer_is_refused(self):
        def recording(early):
            value = two_workers().value()
            answer = next(e["sequence"] for e in value["events"]
                          if e["kind"] == "dispatch.completed" and e["record_id"] == IDS["docs"])
            done = next(i for i, c in enumerate(value["commands"]) if c["command"] == "task.done")
            value["commands"].insert(done + 1, dict(
                caller="pane:" + PANES["lead"], command="agents.wait",
                input=dict(agentsWait=dict(_0=dict(dispatch_id=IDS["docs"]))),
                response=dict(ok=True, data=dict(receipt=dict(id=IDS["docs"]))),
                after=answer - 1 if early else answer + 1, through=answer + 1))
            return value

        with self.assertRaisesRegex(AssertionError, "while it was open"):
            record.reduce(recording(early=True))
        self.assertIn(["lead", "wait docs"], record.reduce(recording(early=False))["steps"])

    def test_raw_data_fails(self):
        value = two_workers().value()
        clean = record.reduce(value)
        for raw in ("/Users/me", "~/repo", IDS["docs"], PANES["one"], "at 07:24", "2026-12-22", "Please", "Working on it",
                    "Please run ./check-docs in /Users/me/repo", "Task succeeded.", "x" * 81):
            for place in (lambda s: s["recorded"]["lead"].append(raw), lambda s: s["scripts"].update({raw: {}})):
                dirty = copy.deepcopy(clean)
                place(dirty)
                with self.subTest(raw), self.assertRaises(AssertionError):
                    record.check_clean(dirty, value)

    def test_compare_names_each_change(self):
        old = record.reduce(two_workers().value())
        self.assertEqual(record.compare(old, copy.deepcopy(old)), "")
        recording = two_workers()
        recording.command("lead", "agents", "agents", {}, {})
        report = record.compare(old, record.reduce(recording.value()))
        changed = [line for line in report.splitlines() if line[0] in "+-" and line[1:4] not in ("++ ", "-- ")]
        self.assertEqual(len(changed), 2)
        self.assertTrue(changed[1].endswith('"agents"]'))


class TestLiveGuards(unittest.TestCase):
    def finished(self, recording, every):
        value = recording.value()
        return live.lead_finished(value["events"], value["commands"], "pane:" + PANES["lead"], every)

    def test_a_run_ends_only_after_the_last_answer(self):
        for returned in (False, True):
            recording = two_workers(returned)
            with self.subTest(returned=returned):
                self.assertTrue(self.finished(recording, every=True))
                # Without its last turn the lead is not finished, also when it read each notice.
                self.assertEqual(recording.commands.pop()["command"], "agents._hook")
                self.assertTrue(self.finished(recording, every=False))
                self.assertFalse(self.finished(recording, every=True))

    def test_another_notice_is_not_an_answer(self):
        recording = Recording()
        recording.dispatch("tests", "one")
        recording.dispatch("docs", "two")

        def read_other(name):
            recording.event("inbox.queued", name)
            recording.command("lead", "inbox.read", "inbox", dict(read=dict(_0=name)), {}, [("inbox.read", name)])
            recording.end("lead")

        read_other("other 1")
        self.assertFalse(self.finished(recording, every=False))
        recording.done("docs", "two", "Docs checked")
        recording.read("docs")
        recording.give_back("docs", "Again")
        recording.end("lead")
        self.assertTrue(self.finished(recording, every=False))
        recording.done("docs", "two", "Docs checked", item="docs again")
        recording.read("docs", item="docs again")
        read_other("other 2")
        self.assertFalse(self.finished(recording, every=True))
        recording.done("tests", "one", "Tests checked")
        recording.end("lead")
        self.assertFalse(self.finished(recording, every=True))
        recording.read("tests")
        recording.end("lead")
        self.assertTrue(self.finished(recording, every=True))

    def test_ci_cannot_start_a_live_run(self):
        for name in ("CI", "GITHUB_ACTIONS"):
            with self.assertRaisesRegex(AssertionError, "does not run in CI"):
                live.refuse_ci({name: "true"})
        live.refuse_ci({})

    def test_an_agent_can_run_only_its_fixed_model(self):
        live.check_command_line("claude", "/bin/claude --model claude-haiku-5-5 --settings {}")
        live.check_command_line("codex", "codex -m gpt-6-luna --no-daemon")
        for runtime, command in (("claude", "claude"), ("claude", "claude --model claude-opus-5-6"),
                                 ("codex", "codex -m gpt-6-luna --model=other"), ("codex", "codex -m")):
            with self.subTest(command), self.assertRaises(AssertionError):
                live.check_command_line(runtime, command)

    def test_only_a_folder_of_a_live_run_is_replaced(self):
        with tempfile.TemporaryDirectory() as folder:
            home, bundle = Path(folder) / "work", Path(folder) / "app"
            skill = bundle / "Contents/Resources/skills/prowl-cli"
            skill.mkdir(parents=True)
            (skill / "SKILL.md").touch()
            (home / "repo").mkdir(parents=True)
            (home / "repo/mine.txt").write_text("keep")
            with patch.object(live, "WORKSPACE", home):
                with self.assertRaisesRegex(AssertionError, "Not a folder of a live run"), live.workspace(bundle):
                    pass
                self.assertEqual((home / "repo/mine.txt").read_text(), "keep")
                (home / "repo/mine.txt").unlink()
                (home / "repo").rmdir()
                for _ in range(2):
                    with live.workspace(bundle) as repo:
                        self.assertTrue((repo / ".agents/skills/prowl-cli/SKILL.md").exists())
                        self.assertFalse((repo / ".release").exists())
                        with self.assertRaisesRegex(RuntimeError, "in progress"), live.workspace(bundle):
                            pass

    def test_only_processes_with_the_private_socket_are_ended(self):
        root = Path("/tmp/prowl-live-test-" + os.urandom(8).hex())
        entry = f"PROWL_CLI_SOCKET={root}/cli.sock"
        code = "import time; print(1, flush=True); time.sleep(60)"

        def start(argument, **extra):
            process = subprocess.Popen([sys.executable, "-c", code, argument], stdout=subprocess.PIPE,
                                       env=dict(os.environ, **extra))
            self.addCleanup(process.stdout.close)
            self.addCleanup(process.wait)
            self.addCleanup(process.kill)
            process.stdout.readline()
            return process

        owned = start("secret-argument", PROWL_CLI_SOCKET=f"{root}/cli.sock", TOKEN="secret-value")
        others = [start(entry), start("x", NOTE=entry), start("x", PROWL_CLI_SOCKET=f"{root}/cli.sock2")]
        ended = live.end_survivors(root)
        self.assertEqual(list(ended), [owned.pid])
        self.assertNotIn("secret", json.dumps(ended))
        self.assertEqual(owned.wait(5), -signal.SIGKILL)
        self.assertEqual([process.poll() for process in others], [None] * 3)

    def test_a_run_that_came_to_the_front_keeps_no_input_of_the_person(self):
        for front in (None, "play", "screen", "stop"):
            with self.subTest(front=front), tempfile.TemporaryDirectory() as folder:
                app = MagicMock(interrupted_a_person=front == "play")
                app.run.return_value = {"agents": [{"id": "pane"}]}
                app.export.return_value = ([], [])

                def at(step, answer=None):
                    def answered(*args):
                        app.interrupted_a_person |= front == step
                        return answer
                    return answered

                app.screen.side_effect = at("screen", "typed by a person")
                app.stop.side_effect = at("stop")

                def play(app, repo, deadline):
                    for name in ("cli.jsonl", "app.log"):
                        (logs / name).write_text(name)
                    raise run.CameToFront("app.log")

                def private_bundle(bundle, root, background):
                    nonlocal logs
                    logs = root / "logs"
                    return nullcontext(root)

                logs = None
                with patch.object(live, "refuse_ci"), patch.object(live, "refuse_other_skills"), \
                        patch.object(live, "snapshot", return_value={}), \
                        patch.object(live, "session_records", return_value=[]), \
                        patch.object(live, "workspace", return_value=nullcontext(Path(folder))), \
                        patch.object(live.run, "private_bundle", private_bundle), \
                        patch.object(live, "LiveInstance", return_value=app), patch.object(live, "play", play), \
                        patch.object(live, "end_survivors", return_value={}), patch("sys.stdout", io.StringIO()), \
                        self.assertRaises(run.CameToFront):
                    live.main(Path(folder), Path(folder) / "out")
                self.assertEqual(app.screen.called, front != "play")
                kept = {path.name for path in (Path(folder) / "out").iterdir()}
                content = {"screen-pane.txt", "recording.json", "cli.jsonl"}
                self.assertEqual(kept, {"report.json", "app.log"} | (set() if front else content))
                app.stop.assert_called_once()

    def test_a_report_passes_only_after_the_export_and_the_checks(self):
        def report(export=((), ()), stop=None, left=None, change=False):
            with tempfile.TemporaryDirectory() as folder:
                app = MagicMock(interrupted_a_person=False)
                app.run.return_value = {"agents": []}
                app.export.side_effect = [export]
                app.stop.side_effect = stop
                snapshots = [{}, {}, {"x": 1} if change else {}, {}]
                with patch.object(live, "refuse_ci"), patch.object(live, "refuse_other_skills"), \
                        patch.object(live, "snapshot", side_effect=snapshots), \
                        patch.object(live, "session_records", return_value=[]), \
                        patch.object(live, "workspace", return_value=nullcontext(Path(folder))), \
                        patch.object(live.run, "private_bundle", return_value=nullcontext(Path(folder))), \
                        patch.object(live, "LiveInstance", return_value=app), \
                        patch.object(live, "play", return_value={}), \
                        patch.object(live, "end_survivors", return_value=left or {}), \
                        patch("sys.stdout", io.StringIO()):
                    try:
                        live.main(Path(folder), Path(folder) / "out")
                        failed = False
                    except (AssertionError, RuntimeError):
                        failed = True
                passed = json.loads((Path(folder) / "out/report.json").read_text())["passed"]
                self.assertNotEqual(passed, failed)
                return passed

        self.assertTrue(report())
        self.assertFalse(report(export=RuntimeError("export")))
        self.assertFalse(report(stop=RuntimeError("quit")))
        self.assertFalse(report(left={1: "claude"}))
        self.assertFalse(report(change=True))

    def test_a_personal_skill_stops_the_run(self):
        with tempfile.TemporaryDirectory() as folder:
            live.refuse_other_skills(Path(folder))
            (Path(folder) / ".claude/skills/prowl-cli").mkdir(parents=True)
            with self.assertRaises(AssertionError):
                live.refuse_other_skills(Path(folder))


if __name__ == "__main__":
    unittest.main()
