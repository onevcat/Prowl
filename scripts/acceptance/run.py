#!/usr/bin/env python3
"""Replay coordination scenarios in a private instance of Prowl Debug."""

from __future__ import annotations

from contextlib import contextmanager
import argparse
import json
import os
from pathlib import Path
import sqlite3
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from prowl_instance import ProwlInstance

FIXTURES = HERE.parents[1] / "App/Tests/Fixtures/Coordination"


def require(condition, detail):
    if not condition:
        raise AssertionError(detail)


def wait_for(description, observe, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = observe()
        if result:
            return result
        time.sleep(0.1)
    raise TimeoutError(description)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def descendants(root):
    children = {}
    for row in subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True).splitlines():
        pid, parent = map(int, row.split())
        children.setdefault(parent, []).append(pid)
    pending = [root]
    result = set()
    while pending:
        for child in children.get(pending.pop(), []):
            result.add(child)
            pending.append(child)
    return result


def command_results(path):
    # The CLI children write one compact JSON response per line. Skip all other output.
    results = []
    for line in path.read_text(errors="replace").splitlines():
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(record, dict) and record.get("ok") and isinstance(record.get("data"), dict):
            results.append(record["data"])
    return results


def remove_private_bundle(domain, preferences, app, cache):
    # Try every removal before any check, so that one failure does not keep the other files.
    def remove_tree(path):
        if os.path.lexists(path):
            shutil.rmtree(path)

    steps = (
        # The daemon can leave an empty plist after it removes the keys.
        lambda: subprocess.run(["defaults", "delete", domain], capture_output=True),
        lambda: preferences.unlink(missing_ok=True),
        lambda: remove_tree(app),
        lambda: remove_tree(cache),
    )
    problems = []
    for step in steps:
        try:
            step()
        except Exception as error:
            problems.append(f"{type(error).__name__}: {error}")
    for path, detail in ((preferences, "The preferences file survived quit"),
                         (app, "The app copy survived cleanup"), (cache, "The bundle cache survived quit")):
        if os.path.lexists(path):
            problems.append(detail)
    require(not problems, "; ".join(problems))


@contextmanager
def private_bundle(source, root):
    # cfprefsd can ignore HOME and CFFIXED_USER_HOME. Give it a disposable
    # domain for both launches, so it never reads or writes the developer's.
    domain = "com.onevcat.prowl.acceptance." + uuid.uuid4().hex
    preferences = Path.home() / "Library/Preferences" / f"{domain}.plist"
    require(not preferences.exists(), "The preferences domain is already in use")
    # Metal uses Darwin's per-user cache even with a private HOME and TMPDIR.
    cache_root = Path(subprocess.check_output(["getconf", "DARWIN_USER_CACHE_DIR"], text=True).strip())
    require(cache_root.is_absolute(), "Missing Darwin user cache directory")
    cache = cache_root / domain
    require(not os.path.lexists(cache), "The bundle cache is already in use")
    app = root / source.name
    try:
        subprocess.run(["cp", "-cR", source, app], check=True)
        subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", domain,
                        app / "Contents/Info.plist"], check=True)
        # A plain ad hoc signature drops the entitlements and the flags of the Debug build.
        subprocess.run(["codesign", "--force", "--sign", "-", "--preserve-metadata=entitlements,flags", app],
                       check=True)
        (root / "logs/domain").write_text(domain)
        yield app
    finally:
        remove_private_bundle(domain, preferences, app, cache)


def compile_stub(path):
    subprocess.run(["xcrun", "swiftc", "-D", "DEBUG", HERE / "stub.swift", "-o", path], check=True)


class Instance(ProwlInstance):
    def __init__(self, app: Path, root: Path, stub=None):
        self.root = root
        self.logs = root / "logs"
        home = root / "home"
        self.stub = root / "prowl-stub"
        self.signal_before_input = {}
        super().__init__(app, root, environment=dict(
            USER=os.environ["USER"], LANG="en_US.UTF-8", SHELL="/bin/zsh",
            ZDOTDIR=str(home),
            TMPDIR=str(root) + "/", PATH=f"{root}:/usr/bin:/bin:/usr/sbin:/sbin",
            PROWL_STUB_ROOT=str(root),
        ))
        (home / ".zshrc").write_text('export PATH="$PROWL_STUB_ROOT:$PATH"\n')
        if stub is None:
            compile_stub(self.stub)
        else:
            shutil.copy2(stub, self.stub)

    def start(self):
        require(not self.socket.exists(), "The previous socket is still present")
        # Each launch must write its own override. A file from the first launch proves nothing.
        overrides = self.root / "data/prowl-ghostty-term-program.conf"
        overrides.unlink(missing_ok=True)
        with (self.logs / "app.log").open("a") as log:
            super().launch(log)
        listing = self.run("list")
        require(overrides.is_file(), "The app did not isolate its Ghostty overrides")
        require("caller" not in listing, "The controller must be outside all panes")
        if self.env.get("PROWL_ACCEPTANCE_WINDOW") == "1":
            image = self.root / "windows" / f"{self.pid}.png"
            wait_for("Missing private window export", lambda: image.exists() and image.stat().st_size > 8)
            require(image.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"), image)
        return listing["items"]

    def stop(self):
        if self.process is None:
            return
        process = self.process
        try:
            children = descendants(process.pid)
        except (OSError, subprocess.CalledProcessError, ValueError):
            # Without the process list, the quit and the kill of the app must still run.
            children = set()
        try:
            require(process.poll() is None, "The app exited before quit")
            subprocess.run([self.stub, "--quit", str(process.pid)], check=True, timeout=10, env=self.env)
            require(process.wait(15) == 0, "The app did not quit normally")
            require(not self.socket.exists(), "Quit left a socket")
        finally:
            if process.poll() is None:
                # The normal quit failed. The app has its own process group, and the pane
                # shells have their own sessions.
                for pid, kill in ((process.pid, os.killpg), *((child, os.kill) for child in children)):
                    try:
                        kill(pid, signal.SIGKILL)
                    except OSError:
                        pass
                process.wait()
            self.process = None
        for name in ("pid", "job"):
            for path in self.logs.glob(f"*/{name}"):
                children.add(int(path.read_text()))
        wait_for(f"Processes survived quit among {children}", lambda: not any(map(alive, children)))

    def run(self, *args, text=None, error=None):
        result = subprocess.run(
            [self.cli, *args, "--json"], input=text, capture_output=True, text=True,
            env=self.env, cwd=self.root, timeout=35,
        )
        with (self.logs / "cli.jsonl").open("a") as log:
            log.write(json.dumps(dict(args=args, output=result.stdout, stderr=result.stderr)) + "\n")
        payload = json.loads(result.stdout)
        if error:
            require(result.returncode != 0 and not payload["ok"] and payload["error"]["code"] == error, payload)
            return payload["error"]
        require(result.returncode == 0 and payload["ok"], payload)
        return payload["data"]

    def launch_stub(self, worktree, profile):
        created = self.run("create", "tab", "--worktree", worktree, "--profile", profile)
        pane = created["target"]["pane"]["id"]
        self.state(pane, "idle", "idle", "session-start")
        return pane

    def signal_time(self, pane):
        for agent in self.run("agents")["agents"]:
            if agent["id"] == pane:
                at = agent["signals"]["last"]["at"]
                require(at, f"Missing signal timestamp for {pane}")
                return at
        raise AssertionError(f"No agent in {pane}")

    def state(self, pane, status, reason, event=None):
        def matches():
            for agent in self.run("agents")["agents"]:
                if agent["id"] != pane:
                    continue
                if agent["type"] != "prowl-stub" or agent["status"] != status:
                    continue
                if agent.get("detection_reason") != f"osc.{reason}" or agent.get("screen_reason") != "screen.delegated":
                    continue
                signals = agent["signals"]
                if event:
                    last = signals.get("last", {})
                    if (last.get("event") != event or last["source"] != "hook_prowl-stub"
                            or signals["last_binding"] != "current" or not last.get("at")):
                        continue
                    # OSC can report the new state while the hook still belongs to the previous turn.
                    if event != "session-start" and last["at"] <= self.signal_before_input[pane]:
                        continue
                if any(c["source"] == "hook_prowl-stub" and c["state"] == "verified_live"
                       and c["confidence"] == "exact" and "turn-ended" in c["events"] for c in signals["channels"]):
                    return agent
        try:
            return wait_for(f"{pane} must show {status} (osc.{reason}, {event})", matches)
        except TimeoutError:
            self.screen(pane)
            raise

    def send(self, pane, text):
        self.signal_before_input[pane] = self.signal_time(pane)
        # Supply a private pipe. A CI runner can leave readable data on inherited stdin.
        sent = self.run("send", "--no-wait", "--pane", pane, text=text)
        require(sent["input"]["source"] == "stdin" and sent["input"]["bytes"] == len(text.encode()), sent)

    def screen(self, pane):
        return self.run("read", "--pane", pane)["text"]

    def dispatch(self, pane, error=None):
        if not error:
            self.signal_before_input[pane] = self.signal_time(pane)
        return self.run("agents", "dispatch", pane, "--prompt", "-", text="check the fixture", error=error)

    def refusal(self, pane):
        # The edit guard runs before the draft and readiness checks. Every
        # attempt must fail and leave the byte stream unchanged.
        received = self.logs / pane / "input"
        before = received.read_bytes()
        signal = self.signal_time(pane)

        def check():
            error = self.dispatch(pane, "DISPATCH_TARGET_BUSY")
            require(received.read_bytes() == before, "Dispatch typed into a protected pane")
            details = error["details"]
            if details.get("input", {}).get("reason") != "editing":
                return details

        details = wait_for("The edit guard did not release the pane", check)
        require(self.signal_time(pane) == signal, "A refused dispatch changed the signal")
        return details


def load_scenario(name):
    scenario = json.loads((FIXTURES / f"{name}.json").read_text())
    validate(scenario)
    return scenario


def variants(scenario):
    yield None
    yield from range(1, len(scenario["events"]) + 1)


def validate(case):
    roles = case["roles"]
    require(case["version"] == 1 and len(set(roles)) == len(roles) and "driver" not in roles, roles)
    scripts = case["scripts"]
    require(set(scripts) - {"driver"} == set(roles), scripts.keys())
    events, bound, receipts, read = [], set(), {}, set()
    used = set()
    for role, trigger in case["steps"]:
        used.add((role, trigger))
        actions = scripts[role][trigger]
        require(actions and trigger and not trigger.startswith("[Prowl] "), trigger)
        require(role != "driver" or all(a[0] in ("reject", "dispatch", "wait") for a in actions), actions)
        for action in actions:
            op, *args = action
            if op == "dispatch":
                target, text = args
                require(target in roles and target not in bound and text, action)
                key = "[Prowl] " + text
                require(scripts[target][key] == [["state", "working"]], key)
                used.add((target, key))
                bound.add(target)
                events.append(["bound", target])
            elif op == "complete":
                require(role in bound and role not in receipts and len(args) == 1 and args[0], action)
                receipts[role] = args[0]
                events.append(["completed", role])
            elif op == "wait":
                require(len(args) == 1 and args[0] in receipts, action)
                read.add(args[0])
            elif op == "reject":
                require(role == "driver" and len(args) == 2 and args[0] in roles and args[1] in ("permission", "draft"), action)
            elif op == "state":
                require(len(args) == 1 and args[0] in ("working", "permission", "idle", "background", "error", "done"), action)
            elif op == "draft":
                require(len(args) == 1 and args[0], action)
            else:
                require(action in (["list"], ["exit"]), action)
        # A step may create at most one write, so every prefix is interruptible.
        require(sum(a[0] in ("dispatch", "complete") for a in actions) <= 1, actions)
    require(used == {(role, key) for role, script in scripts.items() for key in script}, used)
    require(events == case["events"] and receipts == case["receipts"] and read == bound, case)


class Replay:
    def __init__(self, app, case):
        self.app = app
        self.case = case
        self.panes = {}
        self.ids = {}
        self.receipts = {}
        self.expected = []
        self.jobs = {}
        self.drafts = {}
        self.senders = {}

    def setup(self):
        app = self.app
        require(not app.start(), "The test instance must start empty")
        self.repo = app.root / "repo"
        subprocess.run(["git", "init", "-q", "-b", "main", self.repo], check=True, env=app.env)
        subprocess.run(["git", "-C", self.repo, "-c", "user.name=Stub", "-c", "user.email=test@example.invalid",
                        "commit", "-qm", "Seed", "--allow-empty"], check=True, env=app.env)
        worktree = app.run("open", str(self.repo))["target"]["worktree"]["id"]
        app.run("profiles", "add", "--runtime", "prowl-stub", "--name", "Acceptance")
        for role in self.case["roles"]:
            pane = app.launch_stub(worktree, "Acceptance")
            require(pane not in self.panes.values(), "Expected separate panes")
            self.panes[role] = pane
            # The worker can react before dispatch returns. Install incoming triggers first.
            self.write_script(role)

    def write_script(self, role, trigger=None, actions=None):
        script = {key: value for key, value in self.case["scripts"][role].items() if key.startswith("[Prowl] ")}
        if trigger is not None:
            script[trigger] = actions
        path = self.app.root / f"{self.panes[role]}.json"
        path.with_suffix(".tmp").write_text(json.dumps(script))
        path.with_suffix(".tmp").replace(path)

    def check_store(self):
        path = self.app.data / "state/coordination.sqlite"
        db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
        try:
            log = db.execute("SELECT kind, record_id, actor FROM events ORDER BY sequence").fetchall()
            rows = dict(db.execute("SELECT id, state FROM dispatches"))
        finally:
            db.close()
        expected = [("dispatch." + kind, self.ids[role]) for kind, role in self.expected]
        require([(kind, key) for kind, key, _ in log] == expected, (log, expected))
        for (_, _, actor), (kind, role) in zip(log, self.expected):
            if kind == "interrupted":
                require(actor == "app.restart", log)
            elif kind == "bound" and self.senders[role] == "driver":
                require(actor.startswith("cli:"), log)
            else:
                source = self.senders[role] if kind == "bound" else role
                require(actor == "pane:" + self.panes[source], log)
        require(len(set(self.ids.values())) == len(self.ids), self.ids)
        states = {self.ids[role]: "pending" if kind == "bound" else kind for kind, role in self.expected}
        require(rows == states, (rows, states))

    def check_receipt(self, role, result):
        receipt = result["receipt"]
        require(receipt["id"] == self.ids[role] and receipt["state"] == "completed"
                and receipt["outcome"] == "succeeded" and receipt["summary"] == self.case["receipts"][role], result)
        require(self.receipts.setdefault(role, receipt) == receipt, result)

    def check_wait(self, role, result):
        self.check_receipt(role, result)
        require(result["target"]["pane"]["id"] == self.panes[role], result)

    def state(self, role, value):
        app, pane = self.app, self.panes[role]
        if value == "permission":
            app.state(pane, "blocked", "blocked.permission", "needs-input")
            require("Allow access?" in app.screen(pane), "Missing permission prompt")
        elif value in ("done", "background", "error"):
            app.state(pane, "done", "error" if value == "error" else "done", "turn-ended")
            if value == "background":
                job = app.logs / pane / "job"
                wait_for("No background job", job.exists)
                self.jobs[role] = int(job.read_text())
                require(alive(self.jobs[role]), "Background work must outlive the turn")
            elif role in self.jobs:
                require(not alive(self.jobs.pop(role)), "The job did not stop")
        else:
            app.state(pane, value, value)

    def step(self, role, trigger):
        app = self.app
        actions = self.case["scripts"][role][trigger]
        pane = self.panes.get(role)
        if pane:
            commands = []
            for op, *args in actions:
                if op == "dispatch":
                    target, prompt = args
                    commands.append(["dispatch", self.panes[target], prompt])
                elif op == "wait":
                    commands.append(["prowl", "agents", "wait", "--dispatch", self.ids[args[0]], "--timeout", "15"])
                elif op == "complete":
                    commands.append(["prowl", "agents", "dispatch-complete", "--outcome", "succeeded", "--summary", args[0]])
                elif op == "list":
                    commands.append(["prowl", "list"])
                else:
                    commands.append([op, *args])
            self.write_script(role, trigger, commands)
            path = app.logs / pane / "commands.jsonl"
            index = len(command_results(path)) if path.exists() else 0
            app.send(pane, trigger)

        for op, *args in actions:
            if pane and op in ("dispatch", "complete", "wait", "list"):
                responses = wait_for(f"{role} {op}", lambda: path.exists() and command_results(path)[index:])
                result = responses[0]
                index += 1
            if op == "dispatch":
                target, prompt = args
                worker = self.panes[target]
                if not pane:
                    panes = {item["pane"]["id"]: item["pane"] for item in app.run("list")["items"]}
                    require(not panes[worker]["focused"] and panes[self.panes[self.case["roles"][-1]]]["focused"],
                            "Expected the worker in the background")
                    result = app.run("agents", "dispatch", worker, "--prompt", "-", text=prompt)
                dispatch = result["dispatch"]
                require(dispatch["state"] == "pending" and result["target"]["pane"]["id"] == worker, result)
                self.senders[target] = role
                self.ids[target] = dispatch["id"]
                self.expected.append(["bound", target])
                self.state(target, "working")
            elif op == "list":
                require(result["caller"]["pane"]["id"] == pane, result)
            elif op == "complete":
                self.check_receipt(role, result)
                require(not result["replayed"], result)
                self.expected.append(["completed", role])
            elif op == "wait":
                target = args[0]
                if not pane:
                    result = app.run("agents", "wait", "--dispatch", self.ids[target], "--timeout", "15")
                self.check_wait(target, result)
            elif op == "state":
                self.state(role, args[0])
            elif op == "draft":
                self.drafts[role] = args[0]
                wait_for("The draft did not appear", lambda: app.screen(pane).rstrip().endswith("Stub> " + args[0]))
            elif op == "reject":
                target, reason = args
                worker = self.panes[target]
                details = app.refusal(worker)
                if reason == "permission":
                    require(details["observation"]["status"] == "blocked", details)
                    self.state(target, "permission")
                else:
                    draft = details["input"]
                    text = self.drafts[target]
                    require(draft["reason"] == "draft" and draft["draft"] == {"text": text, "is_complete": True}, draft)
                    require(app.screen(worker).rstrip().endswith("Stub> " + text), "The draft changed")
            elif op == "exit":
                wait_for("The agent did not exit", lambda: all(a["id"] != pane for a in app.run("agents")["agents"]))
            else:
                raise AssertionError(op)
        # The stub may already have submitted its receipt when we read the preceding
        # list response. A trigger contains at most one write, so check at its boundary.
        self.check_store()

    def play(self, stop_after):
        app = self.app
        self.setup()
        for role, trigger in self.case["steps"]:
            self.step(role, trigger)
            if len(self.expected) == stop_after:
                break
        require(self.expected == self.case["events"][:stop_after], self.expected)
        old = {entry["pane"]["id"] for entry in app.run("list")["items"]}
        require(old.intersection(self.panes.values()), "No live stub at quit")
        app.stop()
        restored = app.start()
        require(old.isdisjoint(entry["pane"]["id"] for entry in restored), restored)
        app.run("open", str(self.repo))
        current = app.run("list")["items"]
        require(current and old.isdisjoint(entry["pane"]["id"] for entry in current), current)
        require(not app.run("agents")["agents"], "A stub survived restart")
        for role, key in self.ids.items():
            args = ("agents", "wait", "--dispatch", key, "--timeout", "5")
            if role in self.receipts:
                self.check_wait(role, app.run(*args))
            else:
                details = app.run(*args, error="DISPATCH_INTERRUPTED")["details"]
                require(details["record"]["id"] == key and details["record"]["state"] == "interrupted"
                        and details["target"]["pane"]["id"] == self.panes[role], details)
                self.expected.append(["interrupted", role])
        self.check_store()


def message_states(app):
    # Runs after the full delivery-states replay, in the same instance: the repository and the
    # profile exist. The format stays the plain stub script until A4b unifies the two.
    tabs = {item["tab"]["id"] for item in app.run("list")["items"]}
    require(tabs, "delivery-states left no tab to restore")
    app.stop()
    app.start()
    worktree = app.run("open", str(app.root / "repo"))["target"]["worktree"]["id"]
    # The socket opens before the layout restore, and the restore closes the surfaces it finds,
    # including the tab that open may create. Wait for every restored tab before a new one.
    wait_for("The layout restore", lambda: tabs <= {item["tab"]["id"] for item in app.run("list")["items"]}, 30)
    pane = app.launch_stub(worktree, "Acceptance")
    shutil.copyfile(HERE / "message-states.json", app.root / f"{pane}.json")
    received = app.logs / pane / "input"

    def message(text, status):
        data = app.run("message", pane, "--text", "-", text=text)
        require(data["status"] == status and data["sender"] == "outside Prowl"
                and data["target"]["pane"]["id"] == pane, data)
        return data["message_id"]

    def arrives(line):
        # The paste shows up before Prowl confirms its echo; wait for the Enter after it, so the
        # next send does not land in the composer that still holds the line.
        submitted = f"[Prowl] outside Prowl: {line}\x1b[201~\r".encode()
        wait_for(f"{line} was not submitted", lambda: submitted in received.read_bytes())

    def stays_out(before, seconds=3):
        # Longer than the edit guard and several retries of the queue.
        time.sleep(seconds)
        require(received.read_bytes() == before, "A message was typed into a protected pane")

    app.send(pane, "work")
    app.state(pane, "working", "working")
    time.sleep(2.5)  # The edit guard of the last send.
    message("ping while working", "delivered")
    arrives("ping while working")
    print("PASS message to a working agent", flush=True)

    app.send(pane, "ask")
    app.state(pane, "blocked", "blocked.permission", "needs-input")
    before = received.read_bytes()
    held = message("after the prompt\nsecond line", "queued")
    stays_out(before)
    require("Allow access?" in app.screen(pane), "The permission prompt changed")
    app.send(pane, "answer")
    arrives("after the prompt ⏎ second line")
    app.state(pane, "idle", "idle")
    print("PASS queued behind a permission prompt, delivered after the answer", flush=True)

    app.send(pane, "edit")
    wait_for("The draft did not appear", lambda: "Stub> keep this" in app.screen(pane))
    before = received.read_bytes()
    dropped = message("behind the draft", "queued")
    stays_out(before)
    require(app.screen(pane).rstrip().endswith("Stub> keep this"), "The draft changed")
    app.run("message", pane, "--text", "-", text="x" * 4001, error="INVALID_ARGUMENT")
    print("PASS draft protection and body limit", flush=True)

    app.stop()
    app.start()
    app.stop()
    with sqlite3.connect(app.data / "state/coordination.sqlite") as database:
        require(not database.execute("SELECT id FROM held_messages").fetchall(), "A held message survived restart")
        events = database.execute(
            "SELECT kind, actor FROM events WHERE record_id IN (?, ?) ORDER BY sequence", (held, dropped)).fetchall()
    kinds = [kind for kind, _ in events]
    require(kinds == ["message.held", "message.delivered", "message.held", "message.dropped"], events)
    # The runner is outside all panes, so the store names it by process.
    require(events[0][1].startswith("cli:") and events[2][1].startswith("cli:"), events)
    require(events[1][1] == "app" and events[3][1] in ("app.pane-closed", "app.restart"), events)
    print("PASS message-states, quit drops what still waits", flush=True)


def run_pack(bundle, names, export_window=None):
    output = Path("build/acceptance").resolve()
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output) as build:
        stub = Path(build) / "prowl-stub"
        compile_stub(stub)
        for name in names:
            run_scenario(bundle, output, stub, name, export_window == name)


def run_scenario(bundle, output, stub, name, export):
    case = load_scenario(name)
    for prefix in variants(case):
        started = time.monotonic()
        root = Path(tempfile.mkdtemp(dir=output))
        label = f"{name} quit after {prefix}" if prefix else name
        print(f"{label}: {root}/logs", flush=True)
        (root / "logs").mkdir()
        (root / "logs/scenario").write_text(label)
        with private_bundle(bundle, root) as copy:
            instance = Instance(copy, root, stub)
            if export and prefix is None:
                (root / "windows").mkdir(mode=0o700)
                instance.env["PROWL_ACCEPTANCE_WINDOW"] = "1"
            try:
                Replay(instance, case).play(prefix)
                if name == "delivery-states" and prefix is None:
                    message_states(instance)
            finally:
                instance.stop()
        print(f"PASS {label} ({time.monotonic() - started:.1f}s)", flush=True)


def exit_on_signal(signum, frame):
    # The default action skips the cleanup in the finally blocks. Ignore a second signal,
    # so that it cannot stop the cleanup.
    for other in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(other, signal.SIG_IGN)
    raise SystemExit(128 + signum)


def install_signal_handlers():
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, exit_on_signal)


if __name__ == "__main__":
    install_signal_handlers()
    names = sorted(path.stem for path in FIXTURES.glob("*.json"))
    require({"delivery-states", "two-workers"}.issubset(names), "Missing required scenarios")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--scenario", choices=names)
    parser.add_argument("--export-window", choices=names, help="Local main-window evidence for a full scenario")
    args = parser.parse_args()
    if args.scenario and args.export_window and args.scenario != args.export_window:
        parser.error("The export must name a selected scenario")
    bundle = args.app.resolve()
    require(bundle.name == "Prowl Debug.app" and bundle.parent.name == "Debug", "Expected a Debug product")
    run_pack(bundle, [args.scenario] if args.scenario else names, args.export_window)
