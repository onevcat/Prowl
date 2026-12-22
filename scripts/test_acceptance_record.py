"""The reducer and the guards of a live run. No test here starts an agent, an app or a model."""

import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from acceptance import live, record, run

PANES = {role: f"{digit * 8}-0000-4000-8000-000000000000" for role, digit in (("one", "1"), ("two", "2"), ("lead", "3"))}
IDS = {"tests": "j670e54dcf581", "docs": "jcc902fd58057"}
ITEMS = {"tests": "E13F6227-1217-43DC-8D38-8980A149CFE2", "docs": "7E8EBFF2-624A-465F-BC3D-797E57722C14"}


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

    def done(self, alias, worker, summary):
        self.command(worker, "task.read", "task", dict(id=IDS[alias], action="read"), dict(id=IDS[alias], prompt="Please"))
        self.command(worker, "task.done", "task", dict(id=IDS[alias], action="done", summary=summary),
                     dict(receipt=dict(id=IDS[alias], outcome="succeeded", summary=summary), replayed=False),
                     [("dispatch.completed", IDS[alias]), ("inbox.queued", ITEMS[alias])])
        self.end(worker)
        self.event("inbox.delivered", ITEMS[alias])

    def read(self, alias, again=False):
        self.command("lead", "inbox.read", "inbox", dict(read=dict(_0=ITEMS[alias])),
                     dict(item=dict(id=ITEMS[alias], kind="submission", task=dict(id=IDS[alias])), body="Task succeeded."),
                     [] if again else [("inbox.read", ITEMS[alias])])

    def inspect(self, alias):
        self.command("lead", "task.read", "task", dict(id=IDS[alias], action="read"), dict(id=IDS[alias]))

    def end(self, role):
        self.command(role, "agents._hook", "agentsHook", dict(signal=dict(event="turn-ended")), {})

    def value(self):
        return copy.deepcopy(dict(panes=PANES, events=self.events, commands=self.commands))


def two_workers():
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
    recording.end("lead")
    recording.done("tests", "one", "Tests checked.")
    recording.read("tests")
    recording.inspect("tests")
    recording.end("lead")
    return recording


class TestReducer(unittest.TestCase):
    def test_a_recording_keeps_the_coordination_and_drops_the_text(self):
        scenario = record.reduce(two_workers().value())
        self.assertEqual(scenario["steps"], [
            ["lead", "notify tests"], ["lead", "notify docs"], ["two", "complete docs"], ["driver", "notice docs"],
            ["lead", "read-notice docs"], ["lead", "inspect docs"], ["one", "complete tests"],
            ["driver", "notice tests"], ["lead", "read-notice tests"], ["lead", "inspect tests"],
            ["driver", "receipts"]])
        self.assertEqual(scenario["scripts"]["lead"]["notify docs"],
                         [["notify", "docs", "two", "inspect docs"], ["state", "done"]])
        self.assertEqual(scenario["recorded"]["lead"], [
            "agents", "agents.dispatch tests", "agents.dispatch docs", "turn ended", "inbox.read docs",
            "inbox.read", "task.read docs", "turn ended", "inbox.read tests", "task.read tests", "turn ended"])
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

        for change in (no_notice, wrong_answer, other_event, lost_command):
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
                        with self.assertRaisesRegex(RuntimeError, "in progress"), live.workspace(bundle):
                            pass

    def test_a_personal_skill_stops_the_run(self):
        with tempfile.TemporaryDirectory() as folder:
            live.refuse_other_skills(Path(folder))
            (Path(folder) / ".claude/skills/prowl-cli").mkdir(parents=True)
            with self.assertRaises(AssertionError):
                live.refuse_other_skills(Path(folder))


if __name__ == "__main__":
    unittest.main()
