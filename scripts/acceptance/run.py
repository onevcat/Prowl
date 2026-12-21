#!/usr/bin/env python3
"""Run delivery-states and message-states in a private instance of Prowl Debug."""

from __future__ import annotations

from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent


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
    for line in path.read_text().splitlines():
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


class Instance:
    def __init__(self, app: Path, root: Path):
        self.root = root
        self.logs = root / "logs"
        home = root / "home"
        home.mkdir()
        (root / "data").mkdir()
        self.socket = root / "cli.sock"
        require(len(os.fsencode(self.socket)) < 104, "Use a shorter path for the acceptance directory")
        self.executable = app / "Contents/MacOS/ProwlApp"
        self.cli = app / "Contents/Resources/prowl-cli/prowl"
        self.stub = root / "prowl-stub"
        self.signal_before_input = {}
        self.process = None
        self.env = dict(
            USER=os.environ["USER"], LANG="en_US.UTF-8", SHELL="/bin/zsh",
            HOME=str(home), CFFIXED_USER_HOME=str(home), ZDOTDIR=str(home),
            TMPDIR=str(root) + "/", PATH=f"{root}:/usr/bin:/bin:/usr/sbin:/sbin",
            PROWL_DEBUG_DATA_DIRECTORY=str(root / "data"), PROWL_CLI_SOCKET=str(self.socket),
            PROWL_STUB_ROOT=str(root),
        )
        (home / ".zshrc").write_text('export PATH="$PROWL_STUB_ROOT:$PATH"\n')
        subprocess.run(["xcrun", "swiftc", "-D", "DEBUG", HERE / "stub.swift", "-o", self.stub], check=True)

    def start(self):
        require(not self.socket.exists(), "The previous socket is still present")
        # Each launch must write its own override. A file from the first launch proves nothing.
        overrides = self.root / "data/prowl-ghostty-term-program.conf"
        overrides.unlink(missing_ok=True)
        with (self.logs / "app.log").open("a") as log:
            self.process = subprocess.Popen(
                [self.executable, "-AppleLanguages", "(en)"], env=self.env, cwd=self.root,
                stdout=log, stderr=subprocess.STDOUT, start_new_session=True,
            )
        wait_for("Start the Debug instance", lambda: self.socket.exists() or self.process.poll() is not None, 60)
        require(self.process.poll() is None, "The app exited during startup")
        listing = self.run("list")
        require(overrides.is_file(), "The app did not isolate its Ghostty overrides")
        require("caller" not in listing, "The controller must be outside all panes")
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

    def launch(self, worktree, profile, script):
        created = self.run("create", "tab", "--worktree", worktree, "--profile", profile)
        pane = created["target"]["pane"]["id"]
        shutil.copyfile(script, self.root / f"{pane}.json")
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


def delivery_states(app):
    require(not app.start(), "The test instance must start empty")
    repo = app.root / "repo"
    subprocess.run(["git", "init", "-q", "-b", "main", repo], check=True, env=app.env)
    subprocess.run(["git", "-C", repo, "-c", "user.name=Stub", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "Seed", "--allow-empty"], check=True, env=app.env)
    target = app.run("open", str(repo))["target"]
    worktree = target["worktree"]["id"]
    profile = "Acceptance"
    app.run("profiles", "add", "--runtime", "prowl-stub", "--name", profile)
    script = HERE / "delivery-states.json"
    worker = app.launch(worktree, profile, script)
    other = app.launch(worktree, profile, script)
    require(worker != other, "Expected separate panes")

    app.send(other, "work")
    app.state(other, "working", "working")
    app.send(other, "ask")
    app.state(other, "blocked", "blocked.permission", "needs-input")
    require("Allow access?" in app.screen(other), "Missing permission prompt")
    blocked = app.refusal(other)
    require(blocked["observation"]["status"] == "blocked", blocked)
    app.state(other, "blocked", "blocked.permission", "needs-input")
    print("PASS working and permission prompt", flush=True)

    panes = {entry["pane"]["id"]: entry["pane"] for entry in app.run("list")["items"]}
    require(panes[other]["focused"] and not panes[worker]["focused"], "Expected the worker in the background")
    dispatch = app.dispatch(worker)["dispatch"]
    require(dispatch["state"] == "pending", dispatch)
    result = app.run("agents", "wait", "--dispatch", dispatch["id"], "--timeout", "15")
    receipt = result["receipt"]
    require(receipt["id"] == dispatch["id"] and receipt["state"] == "completed"
            and receipt["outcome"] == "succeeded" and receipt["summary"] == "Fixture checked", result)
    app.state(worker, "done", "done", "turn-ended")
    results = command_results(app.logs / worker / "commands.jsonl")
    callers = [result for result in results if "caller" in result]
    completions = [result for result in results if "receipt" in result]
    require(len(callers) == 1 and len(completions) == 1, results)
    caller, completion = callers[0], completions[0]
    require(caller["caller"]["pane"]["id"] == worker, caller)
    require(completion["receipt"] == receipt and not completion["replayed"], completion)
    require(result["target"]["pane"]["id"] == worker, result)
    print("PASS dispatch, process ancestry, verified turn and receipt", flush=True)

    app.send(other, "answer")
    app.state(other, "idle", "idle")
    app.send(other, "edit")
    wait_for("The draft did not appear", lambda: "Stub> keep this" in app.screen(other))
    draft = app.refusal(other)["input"]
    require(draft["reason"] == "draft" and draft["draft"] == {"text": "keep this", "is_complete": True}, draft)
    require(app.screen(other).rstrip().endswith("Stub> keep this"), "The draft changed")
    print("PASS draft protection", flush=True)

    app.send(worker, "work")
    app.state(worker, "working", "working")
    app.send(worker, "job")
    job = app.logs / worker / "job"
    wait_for("No background job", job.exists)
    app.state(worker, "done", "done", "turn-ended")
    require(alive(int(job.read_text())), "Background work must outlive the turn")
    app.send(worker, "work")
    app.state(worker, "working", "working")
    app.send(worker, "fail")
    app.state(worker, "done", "error", "turn-ended")
    require(not alive(int(job.read_text())), "The job did not stop")
    app.send(worker, "exit")
    wait_for("The agent did not exit", lambda: all(a["id"] != worker for a in app.run("agents")["agents"]))
    print("PASS background job, error and exit", flush=True)

    old = {entry["pane"]["id"] for entry in app.run("list")["items"]}
    require(other in old, "No live stub at quit")
    app.stop()
    restored = app.start()
    require(old.isdisjoint(entry["pane"]["id"] for entry in restored), restored)
    app.run("open", str(repo))
    current = app.run("list")["items"]
    require(current and old.isdisjoint(entry["pane"]["id"] for entry in current), current)
    require(not app.run("agents")["agents"], "A stub survived restart")
    app.stop()
    print("PASS delivery-states, quit and restart", flush=True)


def message_states(app):
    # Runs after delivery-states, on the same data folder: the repository and the profile exist.
    app.start()
    worktree = app.run("open", str(app.root / "repo"))["target"]["worktree"]["id"]
    # delivery-states quit with tabs open. Their restore closes the surfaces it finds, so a tab
    # created before it would disappear: wait for the restored tabs first.
    wait_for("The layout restore", lambda: app.run("list")["items"], 30)
    pane = app.launch(worktree, "Acceptance", HERE / "message-states.json")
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
    with sqlite3.connect(app.root / "data/state/coordination.sqlite") as database:
        require(not database.execute("SELECT id FROM held_messages").fetchall(), "A held message survived restart")
        events = database.execute(
            "SELECT kind, actor FROM events WHERE record_id IN (?, ?) ORDER BY sequence", (held, dropped)).fetchall()
    kinds = [kind for kind, _ in events]
    require(kinds == ["message.held", "message.delivered", "message.held", "message.dropped"], events)
    # The runner is outside all panes, so the store names it by process.
    require(events[0][1].startswith("cli:") and events[2][1].startswith("cli:"), events)
    require(events[1][1] == "app" and events[3][1] in ("app.pane-closed", "app.restart"), events)
    print("PASS message-states, quit drops what still waits", flush=True)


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
    bundle = Path(sys.argv[1]).resolve()
    require(bundle.name == "Prowl Debug.app" and bundle.parent.name == "Debug", "Expected a Debug product")
    output = Path("build/acceptance").resolve()
    output.mkdir(parents=True, exist_ok=True)
    root = Path(tempfile.mkdtemp(dir=output))
    print(f"Acceptance logs in {root}/logs", flush=True)
    (root / "logs").mkdir()
    with private_bundle(bundle, root) as copy:
        instance = Instance(copy, root)
        try:
            delivery_states(instance)
            message_states(instance)
        finally:
            instance.stop()
