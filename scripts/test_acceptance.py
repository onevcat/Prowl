from contextlib import nullcontext
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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
            self.app.dispatch("worker")
            with self.assertRaises(TimeoutError):
                self.app.state("worker", "done", "done", "turn-ended")

    def test_refusal_must_keep_the_same_signal(self):
        pane = self.app.logs / "worker"
        pane.mkdir(parents=True)
        (pane / "input").write_bytes(b"")
        times = iter((self.before, self.after))

        def reply(*args, **kwargs):
            if args == ("agents",):
                return roster(next(times), event="needs-input")
            return {"details": {"observation": {"status": "blocked"}}}

        with patch.object(self.app, "run", reply), self.assertRaisesRegex(AssertionError, "signal"):
            self.app.refusal("worker")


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
