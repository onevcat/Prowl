#!/usr/bin/env python3
"""Turn the recording of a live run into a scenario file, or compare two such files.

A recording is raw: it has prompts, answers, paths and terminal text. A scenario has roles, aliases and fixed
text only, and `check_clean` refuses anything else. See docs-ai/103-agent-teams/018-t3-recorder.md.
"""

from __future__ import annotations

import argparse
import difflib
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from acceptance import run
from acceptance.run import require

# The task of each worker: its alias, and the fixed text that replaces the prompt and the answer.
TASKS = {"one": ("tests", "inspect tests", "Tests checked"), "two": ("docs", "inspect docs", "Docs checked")}
RESTARTS = {"completed docs": "The answer and notification commit together before the pointer is typed, "
                              "while the other task is pending."}
RETURN = "Check again"  # The fixed text that replaces the reason of a return.
FIXED = {text for _, *texts in TASKS.values() for text in texts} | {RETURN} | set(RESTARTS.values())
WORD = re.compile(r"\[Prowl\] Task|[A-Za-z][A-Za-z0-9 ._:-]{0,79}")
RAW = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-|\bj[0-9a-f]{12}\b|\d{4}-\d\d-\d\d|\d\d:\d\d", re.IGNORECASE)


def payload(value):
    """The arguments of a Swift enum case: {"name": {"_0": value}}."""
    (_, arguments), = value.items()
    return arguments.get("_0", {})


class Reducer:
    def __init__(self, recording):
        self.roles = {"pane:" + pane: role for role, pane in recording["panes"].items()}
        self.commands = recording["commands"]
        self.log = [e for e in recording["events"] if not e["kind"].startswith("agent.")]
        self.tasks, self.items, self.notified = {}, {}, set()
        self.name_records()

    def name_records(self):
        """Find the alias of each task and inbox item. A record that no command names is an error later."""
        panes = {caller.removeprefix("pane:"): role for caller, role in self.roles.items()}
        for command in self.commands:
            data = command["response"].get("data") or {}
            if command["command"] == "agents.dispatch" and command["response"]["ok"]:
                worker = panes[data["target"]["pane"]["id"]]
                require(worker in TASKS, f"The lead gave a task to {worker}")
                alias = TASKS[worker][0]
                require(alias not in self.tasks.values(), f"{worker} got a second task")
                self.tasks[data["dispatch"]["id"]] = alias
                if payload(command["input"]).get("notify"):
                    self.notified.add(alias)
            elif command["command"] == "inbox.read" and command["response"]["ok"]:
                item = data["item"]
                require("task" in item, f"A notice without a task: {item['kind']}")
                self.items[item["id"]] = self.tasks[item["task"]["id"]]

    def events(self):
        """The store's own order. `inbox.queued` shares the transaction of the event before it."""
        result, queued = [], {}
        for index, event in enumerate(self.log):
            kind, record = event["kind"], event["record_id"]
            if kind == "inbox.queued":
                before = self.log[index - 1] if index else {"kind": None}
                require(before["kind"] in ("dispatch.completed", "dispatch.accepted"), f"{kind} after {before['kind']}")
                require(record not in queued, f"{kind} {event['sequence']} has an old notice")
                queued[record] = self.tasks[before["record_id"]]
            elif kind.startswith("dispatch."):
                alias = self.tasks[record]
                if kind == "dispatch.accepted" or (kind == "dispatch.completed" and alias in self.notified):
                    after = self.log[index + 1]["kind"] if index + 1 < len(self.log) else None
                    require(after == "inbox.queued", f"{kind} of {alias} has no notice")
                result.append([kind.removeprefix("dispatch."), alias])
            else:
                require(kind in ("inbox.delivered", "inbox.read"), f"A scenario cannot show this event: {kind}")
                require(record in self.items, f"Nobody read the notice of {kind} {event['sequence']}")
                require(queued.get(record) == self.items[record],
                        f"{kind} {event['sequence']} is not the notice of {self.items[record]}")
                result.append([kind, self.items[record]])
        return result

    def answered(self, alias, command):
        """Whether the task had an answer when this command started. A long wait ends after the answer, and a return
        opens the task again."""
        kinds = [e["kind"] for e in self.log if e["kind"] in ("dispatch.completed", "dispatch.returned")
                 and self.tasks[e["record_id"]] == alias and e["sequence"] <= command["after"]]
        return kinds[-1:] == ["dispatch.completed"]

    def action(self, role, command):
        """The scenario action of a command, or None when it is only part of the trace."""
        name, response = command["command"], command["response"]
        if not response["ok"]:
            return None
        if name == "agents.dispatch":
            alias = self.tasks[response["data"]["dispatch"]["id"]]
            worker = next(worker for worker, task in TASKS.items() if task[0] == alias)
            notify = payload(command["input"]).get("notify")
            return ["notify" if notify else "dispatch", alias, worker, TASKS[worker][1]]
        if name == "inbox.read":
            alias = self.items[response["data"]["item"]["id"]]
            # Only the first read of an item writes an event.
            return ["read-notice", alias] if self.wrote(command, "inbox.read") else None
        if name == "agents.wait":
            receipt = response["data"].get("receipt")
            alias = receipt and self.tasks[receipt["id"]]
            require(not alias or self.answered(alias, command), f"{role} waited for {alias} while it was open")
            return ["wait", alias] if alias else None
        if not name.startswith("task."):
            return None
        alias = self.tasks[payload(command["input"])["id"]]
        if name == "task.done":
            _, _, text = TASKS[role]
            receipt = response["data"]["receipt"]
            require(alias == TASKS[role][0] and receipt["outcome"] == "succeeded", f"{role} answered {alias}")
            require(text.lower() in receipt["summary"].lower(), f"{role} did not report the result of its check")
            return None if response["data"]["replayed"] else ["complete", alias, text]
        if name == "task.read":
            # The worker's read is part of a delivery. The giver can inspect only an answer.
            return ["inspect", alias] if role not in TASKS and self.answered(alias, command) else None
        if name == "task.accept":
            return None if response["data"]["replayed"] else ["accept", alias]
        if name == "task.return":
            return None if response["data"]["replayed"] else ["return", alias, RETURN]
        raise AssertionError(f"A scenario cannot show {name} by {role}")

    def wrote(self, command, kind):
        return any(command["after"] < e["sequence"] <= command["through"] and e["kind"] == kind
                   and e["actor"] == command["caller"] for e in self.log)

    def trace(self, command, alias_of):
        """One word for each command, so that two runs can be compared. It has no text of the agent."""
        name, response = command["command"], command["response"]
        named = ("task.read", "task.done", "task.accept", "task.return", "agents.wait")
        given = payload(command["input"]) if name in named else {}
        task = given.get("id") or given.get("dispatch_id")
        alias = alias_of or self.tasks.get(task, "")
        error = "" if response["ok"] else response["error"]["code"]
        return " ".join(filter(None, (name, alias, error)))

    def reduce(self):
        lines = []  # (position in the log, order, role, action)
        trace = {role: [] for role in self.roles.values()}
        for index, command in enumerate(self.commands):
            role = self.roles.get(command["caller"])
            if role is None:
                continue
            if command["command"] == "agents._hook":
                if payload(command["input"])["signal"]["event"] == "turn-ended":
                    trace[role].append("turn ended")
                    lines.append((command["through"], index, role, None))
                continue
            action = self.action(role, command)
            trace[role].append(self.trace(command, action and action[1]))
            if action:
                lines.append((command["through"], index, role, action))
        # A pointer is typed by the app, so the driver checks it.
        lines += [(e["sequence"], -1, "driver", ["notice", self.items[e["record_id"]]])
                  for e in self.log if e["kind"] == "inbox.delivered" and e["record_id"] in self.items]
        return self.scenario(sorted(lines, key=lambda line: line[:2]), trace)

    def scenario(self, lines, trace):
        roles = list(self.roles.values())
        scripts = {role: {} for role in roles} | {"driver": {}}
        steps, last = [], {}
        for _, _, role, action in lines:
            if action is None:
                if role in last and last[role][-1] != ["state", "done"]:
                    last[role].append(["state", "done"])
                continue
            trigger = " ".join(action[:2])
            count = sum(key == trigger or key.startswith(trigger + " again") for key in scripts[role])
            trigger += f" again {count}" if count else ""
            scripts[role][trigger] = last[role] = [action]
            steps.append([role, trigger])
        for role in {action[2] for *_, action in lines if action and action[0] in ("notify", "dispatch")}:
            scripts[role] = {"[Prowl] Task": [["state", "working"]]} | scripts[role]
        # The agent decides how it reads an answer. This check of the receipt does not depend on that.
        waited = set()
        for *_, action in lines:
            if action and action[0] == "wait":
                waited.add(action[1])
            elif action and action[0] == "return":
                waited.discard(action[1])  # The next answer has a new receipt.
        rest = [alias for alias, *_ in TASKS.values() if alias not in waited]
        if rest:
            scripts["driver"]["receipts"] = [["wait", alias] for alias in rest]
            steps.append(["driver", "receipts"])
        return {"version": 2, "roles": roles, "scripts": scripts, "steps": steps, "restarts": RESTARTS,
                "events": self.events(), "receipts": {alias: text for alias, _, text in TASKS.values()},
                "recorded": trace}


def strings(value):
    if isinstance(value, dict):
        for key, item in value.items():
            yield key
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, str):
        yield value


def check_clean(scenario, recording):
    """Fail on a path, an ID, a time, or any text that an agent or the driver wrote."""
    raw = set()
    for command in recording["commands"]:
        for source in (command["input"], command["response"].get("data") or {}):
            stack = [source]
            while stack:
                value = stack.pop()
                if isinstance(value, dict):
                    raw |= {text for key in ("prompt", "summary", "body", "text", "title", "reason")
                            if isinstance(text := value.get(key), str)}
                    stack += value.values()
                elif isinstance(value, list):
                    stack += value
    for text in strings(scenario):
        if text in FIXED:
            continue
        require(WORD.fullmatch(text) and not RAW.search(text), f"Raw data in the scenario: {text!r}")
        require(text not in raw, f"Recorded text in the scenario: {text!r}")


def reduce(recording):
    scenario = Reducer(recording).reduce()
    check_clean(scenario, recording)
    # The steps come from the commands and the events from the store. This checks them against each other.
    run.validate(scenario)
    return scenario


def render(scenario):
    """JSON with one line for each action or step."""
    text = json.dumps(scenario, indent=2, ensure_ascii=False)
    flat = re.compile(r"\[\s*((?:\"(?:[^\"\\]|\\.)*\",?\s*)+)\]")
    return flat.sub(lambda match: "[" + re.sub(r"\",\s+\"", '", "', match[1].strip()) + "]", text) + "\n"


def compare(old, new):
    """The changed lines of two scenarios. Empty when they are the same."""
    return "".join(difflib.unified_diff(render(old).splitlines(True), render(new).splitlines(True), "old", "new", n=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    one = commands.add_parser("reduce")
    one.add_argument("recording", type=Path)
    one.add_argument("scenario", type=Path)
    two = commands.add_parser("compare")
    two.add_argument("old", type=Path)
    two.add_argument("new", type=Path)
    args = parser.parse_args()
    if args.command == "reduce":
        args.scenario.write_text(render(reduce(json.loads(args.recording.read_text()))))
        return 0
    report = compare(json.loads(args.old.read_text()), json.loads(args.new.read_text()))
    print(report or "The two scenarios are the same.")
    return 1 if report else 0


if __name__ == "__main__":
    sys.exit(main())
