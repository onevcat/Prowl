from contextlib import nullcontext
import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, call, patch

from acceptance import run


def observe_twice(description, observe):
    for _ in range(2):
        if result := observe():
            return result
    raise TimeoutError(description)


def roster(at, reason="done", event="turn-ended"):
    source = "hook_prowl-stub"
    last = {"source": source, "event": event, "at": at}
    channel = {"source": source, "state": "verified_live", "confidence": "exact", "events": ["turn-ended"]}
    return {"agents": [{
        "id": "worker", "type": "prowl-stub", "status": "done",
        "detection_reason": f"osc.{reason}", "screen_reason": "screen.delegated",
        "signals": {"last": last, "last_binding": "current", "channels": [channel]},
    }]}


class TestPause(unittest.TestCase):
    def test_only_continuing_the_team_delivers_its_queued_assignment(self):
        case = run.load_scenario("pause")
        run.validate(case)
        events = list(run.mission_effects(case["steps"]))
        self.assertEqual(events[3], [["bound", "two"]])
        self.assertEqual(events[4], [["completed", "one"]])
        self.assertEqual(events[5], [["mission.continued", "mission"], ["task.delivered", "two"], ["task.read", "two"]])
        for index in (2, 3, 5):
            with self.subTest(index=index), self.assertRaises(AssertionError):
                list(run.mission_effects(case["steps"][:index] + case["steps"][index + 1:]))


class TestMissionSignals(unittest.TestCase):
    def test_exchange_pauses_and_a_person_releases_it(self):
        case = run.load_scenario("message-loop")
        run.validate(case)
        self.assertEqual(case["events"][-5:-3], [["mission.paused", "mission"], ["mission.continued", "mission"]])
        with self.assertRaises(AssertionError):
            list(run.mission_effects(case["steps"][:-4] + [["release-loop"]]))

    def test_a_prompt_does_not_prevent_another_member_from_submitting(self):
        case = run.load_scenario("blocked-member")
        run.validate(case)
        steps = case["steps"]
        self.assertLess(steps.index(["permission", "dev-1"]), steps.index(["done", "two"]))
        self.assertLess(steps.index(["done", "two"]), steps.index(["prompt-again", "dev-1"]))
        with self.assertRaises(AssertionError):
            list(run.mission_effects([step for step in steps if step[0] != "permission"]))


class TestGateReplay(unittest.TestCase):
    def test_waits_for_a_complete_distinct_token(self):
        with tempfile.TemporaryDirectory() as tmp:
            replay = run.GateReplay(Mock(logs=Path(tmp)), run.load_scenario("the-spike"))
            replay.panes["dev-1"] = "member"
            path = Path(tmp) / "member" / "input"
            path.parent.mkdir()
            first = b"PROWL_WORKFLOW_TOKEN=first prowl workflow read "
            # The first step repeats its token in the completion command.
            stream = first + "— finish with: ".encode() + b"PROWL_WORKFLOW_TOKEN=first prowl workflow deliver\r"
            stream += b"PROWL_WORKFLOW_TOKEN=second"

            def poll(description, observe):
                for end in range(len(first), len(stream) + 1):
                    path.write_bytes(stream[:end])
                    self.assertFalse(observe())
                path.write_bytes(stream + b" prowl workflow read")
                return observe()

            with patch.object(run, "wait_for", poll):
                self.assertEqual(replay.token(2), "second")


class TestAcceptanceSignals(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        with patch.object(run.subprocess, "run"):
            self.app = run.Instance(Path("Debug.app"), Path(tmp.name))
        self.before = "2026-12-20T13:57:31.464Z"
        self.after = "2026-12-20T13:57:32.063Z"
        self.wait = patch.object(run, "wait_for", observe_twice)
        self.wait.start()
        self.addCleanup(self.wait.stop)

    def send_and_wait(self, command, reason, *samples):
        times = iter((self.before, *samples))

        def reply(*args, **kwargs):
            if args == ("agents",):
                return roster(next(times), reason)
            if args[0] == "read":
                return {"text": "Stub>"}
            self.assertEqual(args[0], "send")
            return {"input": {"source": "stdin", "bytes": len(command)}}

        with patch.object(self.app, "run", reply):
            self.app.send("worker", command)
            return self.app.state("worker", "done", reason, "turn-ended")

    def test_missing_hook_cannot_reuse_an_earlier_turn(self):
        for command, reason in (("job", "done"), ("fail", "error")):
            with self.subTest(command=command), self.assertRaises(TimeoutError):
                self.send_and_wait(command, reason, self.before, self.before)

    def test_osc_can_arrive_before_the_hook(self):
        result = self.send_and_wait("fail", "error", self.before, self.after)
        self.assertEqual(result["signals"]["last"]["at"], self.after)

    def test_a_first_turn_can_end_before_the_app_sees_the_agent(self):
        # The daily run of 2026-12-29: the turn ended before the first detection, so the pane never showed `done`.
        self.app.signal_before_input["worker"] = self.before
        for event, ended in (("turn-ended", True), ("session-start", False)):
            idle = roster(self.after, event=event)
            idle["agents"][0]["status"] = "idle"
            with self.subTest(event=event), patch.object(self.app, "run", lambda *args, **kwargs: (
                    idle if args == ("agents",) else {"text": "Stub>"})):
                if ended:
                    self.app.state("worker", ("done", "idle"), "done", "turn-ended")
                with self.assertRaises(TimeoutError):
                    self.app.state("worker", "done" if ended else ("done", "idle"), "done", "turn-ended")

    def test_missing_timestamp_is_not_a_new_signal(self):
        with self.assertRaises(TimeoutError):
            self.send_and_wait("job", "done", None, None)

    def test_dispatch_also_requires_a_fresh_signal(self):
        def reply(*args, **kwargs):
            if args == ("agents",):
                return roster(self.before)
            if args[0] == "read":
                return {"text": "Stub>"}
            return {"dispatch": {"state": "pending"}}

        with patch.object(self.app, "run", reply):
            self.app.dispatch("worker", "check the fixture")
            with self.assertRaises(TimeoutError):
                self.app.state("worker", "done", "done", "turn-ended")

    def test_queued_pointer_must_keep_the_same_signal(self):
        pane = self.app.logs / "worker"
        pane.mkdir(parents=True)
        (pane / "input").write_bytes(b"")
        times = iter((self.before, self.after))

        def reply(*args, **kwargs):
            if args == ("agents",):
                return roster(next(times), event="needs-input")
            return {"status": "queued"}

        with patch.object(self.app, "run", reply), self.assertRaisesRegex(AssertionError, "signal"):
            self.app.dispatch("worker", "check the fixture", protected=True)


class TestInstance(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        with patch.object(run.subprocess, "run"):
            self.app = run.Instance(Path("Debug.app"), Path(tmp.name))
        self.app.logs.mkdir()

    def test_failed_quit_kills_the_process_group_and_the_panes(self):
        process = Mock(pid=1234)
        process.poll.return_value = None
        self.app.process = process
        quit = subprocess.TimeoutExpired("prowl-stub", 10)
        with patch.object(run, "descendants", return_value={2000, 2001}), \
             patch.object(run.subprocess, "run", side_effect=quit), \
             patch.object(run.os, "killpg") as killpg, \
             patch.object(run.os, "kill", side_effect=[None, ProcessLookupError()]) as kill, \
             self.assertRaises(subprocess.TimeoutExpired):
            self.app.stop()
        killpg.assert_called_once_with(1234, signal.SIGKILL)
        self.assertCountEqual(kill.call_args_list, [call(2000, signal.SIGKILL), call(2001, signal.SIGKILL)])
        process.wait.assert_called_once_with()
        self.assertIsNone(self.app.process)

    def test_a_failed_process_list_still_quits_the_app(self):
        process = Mock(pid=1234)
        process.poll.side_effect = [None, 0, 0]
        process.wait.return_value = 0
        self.app.process = process
        failure = subprocess.CalledProcessError(1, "ps")
        with patch.object(run, "descendants", side_effect=failure), \
             patch.object(run.subprocess, "run") as quit, \
             patch.object(run.os, "killpg") as killpg:
            self.app.stop()
        quit.assert_called_once()
        killpg.assert_not_called()
        self.assertIsNone(self.app.process)

    def test_a_pane_process_that_survives_quit_is_named_and_recorded(self):
        process = Mock(pid=1234)
        process.poll.side_effect = [None, 0]
        process.wait.return_value = 0
        self.app.process = process
        self.app.label = "two-workers quit after 1"
        with patch.object(run, "descendants", return_value={2000, 2001}), \
             patch.object(run, "alive", side_effect=lambda pid: pid == 2001), \
             patch.object(run.time, "monotonic", side_effect=[0, 0, 21]), \
             patch.object(run.time, "sleep"), \
             patch.object(run.subprocess, "run", return_value=Mock(returncode=0, stdout="2001 1 Es zsh\n")) as command, \
             self.assertRaisesRegex(TimeoutError, r"survived quit: \[2001\]"):
            self.app.stop()
        table = self.app.logs / "survivors-two-workers-quit-after-1.txt"
        self.assertEqual(table.read_text(), "2001 1 Es zsh\n")
        sampled = [c.args[0][1] for c in command.call_args_list if c.args[0][0] == "sample"]
        self.assertEqual(sampled, ["2001"])

    def launch_for_list(self, log):
        (self.app.data / "prowl-ghostty-term-program.conf").touch()
        self.app.process = Mock()
        self.app.process.poll.return_value = None

    def unavailable(self, reason="ECONNREFUSED"):
        error = {"code": "APP_NOT_RUNNING", "message": f"Cannot connect ({reason}: not ready)"}
        return subprocess.CompletedProcess([], 1, json.dumps({"ok": False, "error": error}))

    def test_only_the_initial_list_retries_a_refused_connection(self):
        listing = subprocess.CompletedProcess([], 0, json.dumps({"ok": True, "data": {"items": ["restored"]}}))
        with patch.object(run.ProwlInstance, "launch", side_effect=self.launch_for_list), \
             patch.object(run.time, "sleep"), patch.object(run.subprocess, "run",
                 side_effect=[self.unavailable(), listing, self.unavailable()]) as cli:
            self.assertEqual(self.app.start(), ["restored"])
            with self.assertRaisesRegex(AssertionError, "ECONNREFUSED"):
                self.app.run("list")
            self.assertEqual(cli.call_count, 3)

    def test_startup_does_not_retry_other_errors(self):
        with patch.object(run.ProwlInstance, "launch", side_effect=self.launch_for_list), \
             patch.object(run.subprocess, "run", side_effect=[self.unavailable("ENOENT")]), \
             self.assertRaisesRegex(AssertionError, "ENOENT"):
            self.app.start()

    def test_refused_connections_share_the_launch_deadline(self):
        with patch.object(run.ProwlInstance, "launch", side_effect=self.launch_for_list), \
             patch.object(run.time, "monotonic", side_effect=[0, 59, 60]), patch.object(run.time, "sleep"), \
             patch.object(run.subprocess, "run", return_value=self.unavailable()) as cli, \
             patch.object(self.app, "sample") as sample, self.assertRaises(TimeoutError):
            self.app.start()
        self.assertEqual(cli.call_count, 1)
        self.assertEqual(cli.call_args.kwargs["timeout"], 1)
        sample.assert_called_once_with("start")

    def test_restart_cannot_reuse_the_first_override_file(self):
        overrides = self.app.root / "data/prowl-ghostty-term-program.conf"
        overrides.write_text("first launch")

        def launch(*args, **kwargs):
            self.app.socket.touch()
            process = Mock()
            process.poll.return_value = None
            return process

        with patch.object(run.subprocess, "Popen", side_effect=launch), \
             patch.object(self.app, "run", return_value={"items": []}), \
             self.assertRaisesRegex(AssertionError, "Ghostty overrides"):
            self.app.start()

    def test_a_command_stops_the_run_when_the_app_came_to_the_front(self):
        (self.app.logs / "app.log").write_text("applicationDidFinishLaunching\n")
        answer = subprocess.CompletedProcess([], 0, json.dumps({"ok": True, "data": {}}))
        with patch.object(run.subprocess, "run", return_value=answer) as cli:
            self.app.run("list")
            with (self.app.logs / "app.log").open("a") as log:
                log.write(run.ACTIVATION + "true\n")
            with self.assertRaisesRegex(AssertionError, "came to the front"):
                self.app.run("send", text="next line")
            self.assertEqual(cli.call_count, 1)

    def test_a_copy_that_may_come_to_the_front_keeps_running(self):
        (self.app.logs / "app.log").write_text(run.ACTIVATION + "true\n")
        (self.app.logs / "foreground").touch()
        self.app.require_background()

    def test_the_app_still_writes_the_line_that_shows_an_activation(self):
        source = (Path(__file__).parents[1] / "App/Sources/App/ProwlApp.swift").read_text()
        body = source.split("func applicationDidBecomeActive(", 1)[1].split("\n  }\n", 1)[0]
        self.assertIn(f'"{run.ACTIVATION}', body)

    def test_an_activation_is_visible_while_the_app_runs(self):
        # The app logs with `print`, which keeps the lines in a buffer when stdout is a file.
        source = self.app.root / "child.swift"
        source.write_text('import Foundation\nprint("' + run.ACTIVATION + '")\n'
                          'FileHandle.standardError.write(Data([10]))\n_ = readLine()\n')
        child = self.app.root / "child"
        subprocess.run(["xcrun", "swiftc", source, "-o", child], check=True)
        with (self.app.logs / "app.log").open("wb") as log, \
             subprocess.Popen([child], env=self.app.env, stdin=subprocess.PIPE, stdout=log,
                              stderr=subprocess.PIPE) as process:
            process.stderr.read(1)
            with self.assertRaisesRegex(AssertionError, "came to the front"):
                self.app.require_background()
            self.assertIsNone(process.poll())

    def test_in_front_the_result_of_the_focused_pane_is_always_seen(self):
        roster = lambda status: {"text": "", "agents": [{"id": "pane", "type": "prowl-stub", "status": status,
                                                         "detection_reason": "osc.done", "screen_reason": "screen.delegated"}]}
        self.app.inline_panes.add("pane")
        for background, status, valid in ((True, "done", True), (True, "idle", True),
                                          (False, "idle", True), (False, "done", False)):
            if not background:
                (self.app.logs / "foreground").touch()
            with self.subTest(background=background, status=status), patch.object(run, "wait_for", observe_twice), \
                 patch.object(self.app, "run", return_value=roster(status)), \
                 nullcontext() if valid else self.assertRaises(TimeoutError):
                self.app.state("pane", run.FOCUSED_REST, "done")

    def test_stop_reports_that_the_app_came_to_the_front_after_the_cleanup(self):
        process = Mock(pid=1234)
        process.poll.side_effect = [None, 0]
        process.wait.return_value = 0
        self.app.process = process
        (self.app.logs / "app.log").write_text(run.ACTIVATION + "true\n")
        with patch.object(run, "descendants", return_value=set()), patch.object(run.subprocess, "run"), \
             self.assertRaisesRegex(AssertionError, "came to the front"):
            self.app.stop()
        self.assertIsNone(self.app.process)
        self.app.require_background()  # One report is sufficient.

    def test_command_results_skip_other_output(self):
        log = self.app.root / "commands.jsonl"
        caller = {"caller": {"pane": {"id": "worker"}}}
        completion = {"receipt": {"id": "d1"}, "replayed": False}
        error = json.dumps({"ok": False, "error": {"code": "X"}}, indent=2)
        log.write_text("\n".join([
            "hook bridge text", json.dumps({"ok": True, "data": caller}), "", error, "[1, 2]",
            json.dumps({"ok": True, "data": completion}),
        ]) + "\n")
        self.assertEqual(run.command_results(log), [caller, completion])


class TestSignals(unittest.TestCase):
    def test_terminate_and_hangup_run_the_cleanup(self):
        child = """
import os, signal, sys
from acceptance import run
run.install_signal_handlers()
try:
    os.kill(os.getpid(), getattr(signal, sys.argv[1]))
    signal.pause()
finally:
    sys.stdout.write("cleaned")
"""
        for name in ("SIGTERM", "SIGHUP"):
            with self.subTest(signal=name):
                result = subprocess.run([sys.executable, "-c", child, name], capture_output=True, text=True,
                                        cwd=Path(__file__).resolve().parent, timeout=10)
                self.assertEqual(result.returncode, 128 + getattr(signal, name))
                self.assertEqual(result.stdout, "cleaned")


class TestPrivateBundle(unittest.TestCase):
    def test_preexisting_cache_is_not_owned_by_this_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "logs").mkdir()
            cache = root / "cache"
            with patch.object(run.uuid, "uuid4") as uuid4, \
                 patch.object(run.subprocess, "check_output", return_value=str(cache) + "\n"), \
                 patch.object(run.subprocess, "run"), patch.object(run.Path, "home", return_value=root):
                uuid4.return_value.hex = "a" * 32
                existing = cache / ("com.onevcat.prowl.acceptance." + uuid4.return_value.hex)
                existing.mkdir(parents=True)
                with self.assertRaisesRegex(AssertionError, "cache"):
                    with run.private_bundle(Path("Debug.app"), root) as app:
                        app.mkdir()
                self.assertTrue(existing.is_dir())

    def test_only_this_runs_cache_is_removed_even_after_a_failure(self):
        for fail in (False, True):
            with self.subTest(fail=fail), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "logs").mkdir()
                cache = root / "cache"
                neighbor = cache / "com.onevcat.prowl.acceptance.other"
                neighbor.mkdir(parents=True)
                (neighbor / "marker").write_text("keep")
                with patch.object(run.subprocess, "check_output", return_value=str(cache) + "\n"), \
                     patch.object(run.subprocess, "run"), patch.object(run.Path, "home", return_value=root):
                    with self.assertRaisesRegex(RuntimeError, "scenario") if fail else nullcontext():
                        with run.private_bundle(Path("Debug.app"), root) as app:
                            app.mkdir()
                            domain = (root / "logs/domain").read_text()
                            owned = cache / domain
                            (owned / "com.apple.metal").mkdir(parents=True)
                            if fail:
                                raise RuntimeError("scenario")
                self.assertFalse(owned.exists())
                self.assertEqual((neighbor / "marker").read_text(), "keep")

    def test_the_copy_can_come_to_the_front_only_on_request(self):
        for options, background in (({}, True), ({"background": False}, False)):
            with self.subTest(options=options), tempfile.TemporaryDirectory() as tmp:
                commands = self.run_bundle(Path(tmp), Path.mkdir, **options)
                edits = [c.args[0] for c in commands.call_args_list if "LSBackgroundOnly" in c.args[0]]
                self.assertEqual(bool(edits), background)
                self.assertEqual((Path(tmp) / "logs/foreground").exists(), not background)

    def bundle_paths(self, root):
        cache = root / "cache"
        domain = (root / "logs/domain").read_text()
        return root / "Library/Preferences" / f"{domain}.plist", root / "Debug.app", cache / domain

    def run_bundle(self, root, body, run_side_effect=None, **options):
        (root / "logs").mkdir()
        cache = root / "cache"
        cache.mkdir()
        with patch.object(run.subprocess, "check_output", return_value=str(cache) + "\n"), \
             patch.object(run.subprocess, "run", side_effect=run_side_effect) as commands, \
             patch.object(run.Path, "home", return_value=root):
            with run.private_bundle(Path("Debug.app"), root, **options) as app:
                body(app)
        return commands

    def test_a_failed_check_still_removes_everything(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = []

            def body(app):
                preferences, app_copy, cache = self.bundle_paths(root)
                paths.extend((preferences, app_copy, cache))
                # A directory cannot be unlinked, so the preferences check fails.
                preferences.mkdir(parents=True)
                app_copy.mkdir()
                (cache / "com.apple.metal").mkdir(parents=True)

            with self.assertRaisesRegex(AssertionError, "preferences file survived") as raised:
                self.run_bundle(root, body)
            preferences, app_copy, cache = paths
            self.assertNotIn("app copy", str(raised.exception))
            self.assertTrue(preferences.is_dir())
            self.assertFalse(app_copy.exists())
            self.assertFalse(cache.exists())

    def test_one_failed_removal_does_not_keep_the_others(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = []
            remove = run.shutil.rmtree

            def body(app):
                preferences, app_copy, cache = self.bundle_paths(root)
                paths.extend((preferences, app_copy, cache))
                preferences.parent.mkdir(parents=True)
                preferences.write_text("")
                app_copy.mkdir()
                cache.mkdir()

            def rmtree(path):
                if Path(path).name == "Debug.app":
                    raise PermissionError("busy")
                remove(path)

            with patch.object(run.shutil, "rmtree", side_effect=rmtree), \
                 self.assertRaisesRegex(AssertionError, "PermissionError: busy; The app copy survived"):
                self.run_bundle(root, body)
            preferences, app_copy, cache = paths
            self.assertFalse(preferences.exists())
            self.assertTrue(app_copy.is_dir())
            self.assertFalse(cache.exists())

    def test_a_failed_signature_removes_the_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def command(args, **kwargs):
                if args[0] == "cp":
                    Path(args[-1]).mkdir()
                if args[0] == "codesign":
                    raise subprocess.CalledProcessError(1, args)

            with self.assertRaises(subprocess.CalledProcessError):
                self.run_bundle(root, lambda app: self.fail("The body must not run"), command)
            self.assertFalse((root / "Debug.app").exists())

    def test_the_signature_keeps_the_entitlements_and_flags(self):
        with tempfile.TemporaryDirectory() as tmp:
            commands = self.run_bundle(Path(tmp), lambda app: None)
            signature = next(c.args[0] for c in commands.call_args_list if c.args[0][0] == "codesign")
            self.assertIn("--preserve-metadata=entitlements,flags", signature)
