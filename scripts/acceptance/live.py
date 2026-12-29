#!/usr/bin/env python3
"""Run two-workers one time with real agents on their cheapest models, and record the run.

Start it by hand. It uses the sign-in of the person and costs model use. The app copy, its data, socket and
preferences are private, and it stays in the background without `--foreground`. See docs-ai/103-agent-teams/018-t3-recorder.md.
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from acceptance import record, run
from acceptance.run import require, wait_for

# The only models that a live run can use. There is no option to change them.
MODELS = {"claude": "claude-haiku-5-5", "codex": "gpt-6-luna"}
ROLES = {"one": "claude", "two": "codex", "lead": "claude"}
LIMIT = 15 * 60
# One fixed folder, so repeated runs do not add trust records to the settings of the person.
WORKSPACE = Path.home() / ".cache/prowl-acceptance-live"
MARKER = "prowl-acceptance-live"
READY = ("for shortcuts", "auto mode on", "manual mode on", "Ask Codex")

# Goals only. A command here would hide what the guidance of Prowl makes an agent do.
GOAL = """You coordinate two agents that already run in Prowl panes, and you do no checks yourself. \
Use the prowl-cli skill of this repository. \
Give the agent in pane {one} this task: "Run ./check-tests and report its last line." \
Give the agent in pane {two} this task: "Run ./check-docs and report its last line." \
Give both tasks before either is finished. Do not wait or poll while they work: arrange to be told about each \
answer and end your turn. You decide whether their answers are good enough. \
When you have both answers, write one line that starts with FINAL and has both results."""

SCRIPTS = {
    # The driver releases this check after the lead has read the other answer, so the order needs no timer.
    # The file is in `.git`, because a new file in the work tree counts as a change by the worker.
    "check-tests": '#!/bin/sh\nuntil [ -e "$(dirname "$0")/.git/release" ]; do sleep 1; done\necho "Tests checked"\n',
    "check-docs": '#!/bin/sh\necho "Docs checked"\n',
}


def refuse_ci(environment):
    require(not any(environment.get(name) for name in ("CI", "GITHUB_ACTIONS")),
            "A live run needs a person to start it. It does not run in CI.")


def check_command_line(runtime, command):
    """Each agent process must name its fixed model."""
    words = shlex.split(command)
    model = MODELS[runtime]
    named = [words[i + 1] for i, word in enumerate(words[:-1]) if word in ("--model", "-m")]
    named += [word.split("=", 1)[1] for word in words if word.startswith("--model=")]
    require(named == [model], f"{runtime} must run only {model}: {command}")


def snapshot(folder):
    """The state of each file. The live run must not change the data of the person. The installed app can rewrite
    a file with the same content while it runs, so a small file counts by its content and not by its time."""
    result = {}
    for base, _, files in os.walk(folder):
        for name in files:
            path = Path(base) / name
            try:
                status = path.lstat()
                small = stat.S_ISREG(status.st_mode) and status.st_size <= 1 << 20
                result[str(path)] = hashlib.sha256(path.read_bytes()).hexdigest() if small else (
                    status.st_size, status.st_mtime_ns)
            except FileNotFoundError:
                continue
    return result


def process_environment(pid):
    """The executable and the environment entries of a process, or None when the system does not show them.

    `ps -E` prints the arguments and the environment as one text, so it cannot tell them apart."""
    buffer = ctypes.create_string_buffer(1 << 20)
    size = ctypes.c_size_t(len(buffer))
    name = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    if ctypes.CDLL(None).sysctl(name, 3, buffer, ctypes.byref(size), None, ctypes.c_size_t(0)) or size.value < 4:
        return None
    count = int.from_bytes(buffer.raw[:4], sys.byteorder)
    program, _, rest = buffer.raw[4:size.value].partition(b"\0")
    # The arguments follow the padding of the path, and the environment follows the arguments.
    return os.fsdecode(program), rest.lstrip(b"\0").split(b"\0")[count:]


def owner_check(root):
    entry = os.fsencode(f"PROWL_CLI_SOCKET={root}/cli.sock")

    def name(pid):
        """The name of a process that has the private socket in its environment, or None for another process."""
        found = process_environment(pid)
        return Path(found[0]).name if found and entry in found[1] else None
    return name


def end_survivors(root):
    """End the processes that inherited the private socket, also when they left the process tree of the app.

    The result has only IDs and names, because arguments and environments can hold secrets. The system hides
    the environment of its own programs, such as `/bin/sh`. The quit check finds those in the process tree."""
    owned, ended = owner_check(root), {}
    for pid in map(int, subprocess.check_output(["ps", "-axo", "pid="], text=True).split()):
        # `root` is a new random folder, so its entry also proves that the ID was not used again.
        if pid != os.getpid() and (name := owned(pid)):
            ended[pid] = name
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
    return ended


@contextmanager
def workspace(bundle):
    """The fixed repository with the bundled skill of this build. A second run cannot start."""
    WORKSPACE.mkdir(parents=True, exist_ok=True)
    with (WORKSPACE / "lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Another live run is in progress") from None
        repo = WORKSPACE / "repo"
        if repo.exists():
            require((repo / ".git" / MARKER).is_file(), f"Not a folder of a live run: {repo}")
            shutil.rmtree(repo)
        subprocess.run(["git", "init", "-q", "-b", "main", repo], check=True)
        (repo / ".git" / MARKER).touch()
        for name, text in SCRIPTS.items():
            (repo / name).write_text(text)
            (repo / name).chmod(0o755)
        skill = bundle / "Contents/Resources/skills/prowl-cli"
        require((skill / "SKILL.md").is_file(), skill)
        for folder in (".claude/skills", ".agents/skills"):
            shutil.copytree(skill, repo / folder / "prowl-cli")
        subprocess.run(["git", "-C", repo, "add", "."], check=True)
        subprocess.run(["git", "-C", repo, "-c", "user.name=Live", "-c", "user.email=live@example.invalid",
                        "commit", "-qm", "Seed"], check=True)
        try:
            yield repo
        finally:
            # A check that still waits after a failed run ends by itself.
            (repo / ".git/release").touch()


def refuse_other_skills(home):
    # A personal skill of the same name wins over the one of the repository.
    found = [str(path) for folder in (".claude", ".codex", ".agents")
             for path in (home / folder / "skills").glob("**/prowl-cli")]
    require(not found, f"Another prowl-cli skill would replace the one of this build: {found}")


class LiveInstance(run.Instance):
    """The private app with the home folder of the person, because the agents need their sign-in."""

    def __init__(self, app, root):
        super().__init__(app, root, label="live")
        home = str(Path.home())
        # The Install Command Line Tool action makes the same link in a folder of the PATH.
        (root / "bin").mkdir()
        (root / "bin/prowl").symlink_to(self.cli)
        self.env.update(HOME=home, PROWL_ACCEPTANCE_RECORD="1",
                        PATH=f"{root}/bin:{home}/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        self.env.pop("CFFIXED_USER_HOME", None)
        # A login shell puts /usr/local/bin first, where the installed `prowl` can be. These startup files
        # read the ones of the person, then put the link of this copy in front again.
        for name in (".zshenv", ".zprofile", ".zshrc", ".zlogin"):
            (root / "home" / name).write_text(
                f'[[ -f "$HOME/{name}" ]] && source "$HOME/{name}"\n'
                f'export PATH={shlex.quote(str(root / "bin"))}:"$PATH"\n')
        self.env["ZDOTDIR"] = str(root / "home")

    def agent(self, pane):
        return next((a for a in self.run("agents")["agents"] if a["id"] == pane), None)

    def check_shell(self, worktree):
        """A pane must find the CLI and the socket of this copy before an agent starts."""
        pane = self.run("create", "tab", "--worktree", worktree)["target"]["pane"]["id"]
        path = self.root / "shell.txt"
        self.run("send", "--no-wait", "--pane", pane,
                 text=f'printf "%s\\n" "$(command -v prowl)" "$PROWL_CLI_SOCKET" > {shlex.quote(str(path))}')
        wait_for("The pane did not answer", lambda: path.exists() and path.read_text().count("\n") == 2)
        cli, socket = path.read_text().splitlines()
        require(cli and Path(cli).resolve() == Path(self.cli).resolve(), f"The pane finds another prowl: {cli!r}")
        require(Path(socket).resolve() == self.socket.resolve(), f"The pane has another socket: {socket!r}")
        self.run("close", pane, "--force")

    def wait_ready(self, pane, deadline):
        # Trust questions and announcements can appear one after another.
        calm = 0
        while time.monotonic() < deadline:
            screen = self.screen(pane)
            lower = screen.lower()
            if "trust this folder" in lower or "do you trust" in lower:
                chosen = [line for line in screen.splitlines() if line.strip().startswith(("❯", "›"))]
                self.run("key", "--pane", pane, "down" if chosen and "No" in chosen[-1] else "enter")
                calm = 0
            elif "esc dismiss" in lower or ("update available" in lower and "esc skip" in lower):
                self.run("key", "--pane", pane, "esc")
                calm = 0
            elif any(mark in screen for mark in READY):
                calm += 1
                if calm == 2:
                    return
            time.sleep(1.5)
        raise TimeoutError(f"{pane} is not ready:\n{screen}")

    def export(self):
        events, commands, after = [], [], 0
        while after is not None:
            page = self.run("events", "export", "--after", str(after))
            events += page["events"]
            commands += page["commands"]
            after = page.get("next")
        return events, commands


def session_records(repo, started):
    """What the run leaves in the home of the person. The report names it; the run does not delete it."""
    home = Path.home()
    slug = "".join(c if c.isalnum() else "-" for c in str(repo))
    paths = list((home / ".claude/projects" / slug).glob("**/*.jsonl"))
    for path in (home / ".codex/sessions").glob("**/*.jsonl"):
        if path.stat().st_mtime >= started and str(repo) in path.open(errors="replace").readline():
            paths.append(path)
    return sorted(str(path) for path in paths if path.stat().st_mtime >= started)


def lead_finished(events, commands, lead, every):
    """The lead read the notice of an answer and then ended its turn. With `every`, each task that it gave has an
    answer, and the lead read all answers. A returned task is open until its next answer. Other notices do not count."""
    given = [c for c in commands if c["command"] == "agents.dispatch" and c["caller"] == lead and c["response"]["ok"]]
    require(all(record.payload(c["input"]).get("notify") for c in given), "The lead gave a task without --notify")
    is_open = {c["response"]["data"]["dispatch"]["id"]: True for c in given}
    answers = set()
    for event, following in zip(events, [*events[1:], None]):
        if event["record_id"] in is_open and event["kind"] in ("dispatch.completed", "dispatch.returned"):
            is_open[event["record_id"]] = event["kind"] == "dispatch.returned"
            if event["kind"] == "dispatch.completed":
                # The notice is stored in the same transaction as the answer.
                require(following and following["kind"] == "inbox.queued", "An answer has no notice")
                answers.add(following["record_id"])
    read = {e["record_id"]: e["sequence"] for e in events
            if e["kind"] == "inbox.read" and e["actor"] == lead and e["record_id"] in answers}
    if not read or every and (len(given) < len(record.TASKS) or any(is_open.values()) or read.keys() != answers):
        return False
    last = max(read.values()) if every else min(read.values())
    return any(c["command"] == "agents._hook" and c["caller"] == lead and c["after"] >= last
               and record.payload(c["input"])["signal"]["event"] == "turn-ended" for c in commands)


def play(app, repo, deadline):
    require(not app.start(), "The private instance must start empty")
    worktree = app.run("open", str(repo))["target"]["worktree"]["id"]
    app.check_shell(worktree)
    panes = {}
    for runtime, model in MODELS.items():
        app.run("profiles", "add", "--runtime", runtime, "--name", f"Live {runtime}", "--model", model)
    for role, runtime in ROLES.items():
        before = run.descendants(app.pid)
        pane = app.run("create", "tab", "--worktree", worktree, "--profile", f"Live {runtime}")["target"]["pane"]["id"]
        panes[role] = pane
        app.wait_ready(pane, deadline)
        commands = [subprocess.run(["ps", "-ww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
                    for pid in run.descendants(app.pid) - before]
        agents = [c for c in commands if Path((c.split() or [""])[0]).name == runtime]
        require(agents, f"No {runtime} process: {commands}")
        for command in agents:
            check_command_line(runtime, command)
    app.run("send", "--no-wait", "--pane", panes["lead"], text=GOAL.format(**panes))

    def finished(every):
        return lead_finished(*app.export(), "pane:" + panes["lead"], every)

    remaining = lambda: max(1, deadline - time.monotonic())
    wait_for("The lead did not read an answer and end its turn", lambda: finished(every=False), remaining())
    (repo / ".git/release").touch()
    wait_for("The lead did not read the last answer and end its turn", lambda: finished(every=True), remaining())
    return panes


def main(bundle, output, background=True):
    refuse_ci(os.environ)
    refuse_other_skills(Path.home())
    output.mkdir(parents=True, exist_ok=True)
    started = time.time()
    clock = time.monotonic()
    personal = [Path.home() / ".prowl", Path.home() / "Library/Application Support/com.onevcat.prowl"]
    before = {str(folder): snapshot(folder) for folder in personal}
    root = Path(tempfile.mkdtemp(dir="/tmp", prefix="prowl-live-")).resolve()
    (root / "logs").mkdir()
    capture = root / "capture"
    capture.mkdir()
    report = {"passed": False, "models": MODELS, "roles": ROLES}
    completed = False
    print(f"Live run: {root}", flush=True)
    app = None
    try:
        with run.private_bundle(bundle, root, background) as copy, workspace(copy) as repo:
            app = LiveInstance(copy, root)
            panes = {}
            try:
                panes = play(app, repo, clock + LIMIT)
            finally:
                try:
                    # After an activation, a pane can contain the input of the person. Do not read it.
                    if app.process and not app.interrupted_a_person:
                        for agent in app.run("agents")["agents"]:
                            (capture / f"screen-{agent['id'][:8]}.txt").write_text(app.screen(agent["id"]))
                        events, commands = app.export()
                        (capture / "recording.json").write_text(json.dumps(
                            dict(panes=panes, events=events, commands=commands), indent=1))
                finally:
                    app.stop()
        completed = True
    finally:
        left = end_survivors(root)
        changed = [path for folder in personal for path in
                   set(snapshot(folder).items()) ^ set(before[str(folder)].items())]
        report |= {"passed": completed and not left and not changed, "seconds": round(time.monotonic() - clock), "killed": left,
                   "personal_data_changed": sorted({path for path, _ in changed}),
                   "sessions": session_records(WORKSPACE / "repo", started), "trusted_folder": str(WORKSPACE / "repo")}
        kept = [root / "logs/app.log"]
        # The activation can also occur during the capture, so decide only after the quit.
        if app is None or not app.interrupted_a_person:
            kept += [root / "logs/cli.jsonl", *capture.iterdir()]
        for path in filter(Path.exists, kept):
            shutil.copy2(path, output / path.name)
        (output / "report.json").write_text(json.dumps(report, indent=1))
        shutil.rmtree(root, ignore_errors=True)
        print(json.dumps(report, indent=1), flush=True)
    require(not left, f"Processes survived the run: {left}")
    require(not report["personal_data_changed"], "The run changed the data of the installed Prowl")


if __name__ == "__main__":
    run.install_signal_handlers()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--output", type=Path, default=Path("build/acceptance-live") / time.strftime("%Y%m%d-%H%M%S"),
                        help="Raw data with prompts and paths. Do not commit it.")
    parser.add_argument("--foreground", action="store_true", help=run.FOREGROUND_HELP)
    args = parser.parse_args()
    bundle = args.app.resolve()
    require(bundle.name == "Prowl Debug.app" and bundle.parent.name == "Debug", "Expected a Debug product")
    main(bundle, args.output.resolve(), background=not args.foreground)
