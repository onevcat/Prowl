#!/usr/bin/env python3
"""Split the acceptance runs over the CI jobs, and check that together they ran everything.

A scenario and its restarts stay together. Pull requests use measured times.
The daily pack has many more restarts and still uses the number of runs.
"""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import sys


def parse_shard(text):
    match = re.fullmatch(r"(\d+)/(\d+)", text)
    if not match or int(match[1]) >= int(match[2]):
        raise ValueError(f"Expected <index>/<count> with an index from 0, not {text!r}")
    return int(match[1]), int(match[2])


# Seconds for the first run and each additional run in the PR pack. Round the
# PASS times in the xcode-27 logs. New scenarios start with a typical pair.
# Update an entry when a longer trace or a new restart changes the estimate.
PR_SECONDS = {
    "adhoc-mission": (40, 23),
    "adjudicate": (30, 25),
    "blocked-member": (63, 20),  # Local run scaled by 1.61 until the first CI sample.
    "boundaries": (67, 20),
    "close-reopen": (100, 52),
    "delivery-states": (25, 17),
    "forced-result": (38, 32),
    "gate-run": (66, 19),  # Local runs scaled by 1.61 until the first CI sample.
    "inbox-states": (35, 20),
    "manual-start": (25, 21),
    "member-sessions": (88, 25),
    "message-loop": (59, 20),  # Local run scaled by 1.61 until the first CI sample.
    "merged-while-working": (23, 16),  # Includes both archive and delete in PR #1340.
    "nudges": (44, 20),
    "pause": (65, 30),  # Local runs scaled by 1.61 until the first CI sample.
    "reports": (90, 32),
    "restart-tree": (45, 20),
    "resume": (76, 21),
    "task-and-workflow": (19, 19),
    "the-spike": (39, 44),
    "two-tasks": (18, 20),
    "two-workers": (24, 17),
}


def estimated_seconds(name, runs):
    first, extra = PR_SECONDS.get(name, (32, 20))
    return first + (len(runs) - 1) * extra


def assign(plan, count, *, every=False):
    """Give each scenario of `plan` (name -> run labels) to the lightest shard, heaviest first."""
    weights = {name: len(runs) if every else estimated_seconds(name, runs) for name, runs in plan.items()}
    shards = [[] for _ in range(count)]
    loads = [0] * count
    for name in sorted(plan, key=lambda name: (-weights[name], name)):
        lightest = loads.index(min(loads))
        shards[lightest].append(name)
        loads[lightest] += weights[name]
    return shards


class Manifest:
    """The runs of one shard and their results. `finished` is set only after the last one."""

    def __init__(self, path, shard, count):
        self.path = path
        self.record = dict(shard=shard, count=count, attempt=int(os.environ.get("GITHUB_RUN_ATTEMPT", 1)),
                           finished=False, passed=[], failed=[])
        self.write()

    def add(self, label, result="passed"):
        self.record[result].append(label)
        self.write()

    def finish(self):
        self.record["finished"] = True
        self.write()

    def write(self):
        # A timeout can kill the runner during a write. Keep the last complete record.
        draft = self.path.with_suffix(".tmp")
        draft.write_text(json.dumps(self.record, indent=2) + "\n")
        draft.replace(self.path)


def newest_manifests(manifests):
    """Return the number of shards and the newest manifest of each one.

    "Re-run failed jobs" repeats only some shards. The others keep the manifest of an earlier
    attempt, so two attempts of one shard are not a duplicate.
    """
    count = max(manifests, key=lambda manifest: manifest["attempt"])["count"]
    newest = {}
    for manifest in sorted(manifests, key=lambda manifest: manifest["attempt"]):
        if manifest["count"] == count:
            newest[manifest["shard"]] = manifest
    return count, newest


def read_manifests(root):
    return [json.loads(path.read_text()) for path in Path(root).glob("**/manifest.json")]


def problems(plan, manifests, *, expected_count=None):
    """Compare the newest manifest of each shard with the plan."""
    if not manifests:
        return ["No shard left a manifest. Read the build jobs."]
    count, newest = newest_manifests(manifests)
    if expected_count is not None and count != expected_count:
        return [f"Expected {expected_count} shards, but the manifests specify {count}."]
    unfinished = []
    for shard in range(count):
        manifest = newest.get(shard)
        if manifest is None:
            unfinished.append(f"Shard {shard} did not finish: it left no manifest. Read job build ({shard}).")
        elif not manifest["finished"]:
            unfinished.append(f"Shard {shard} did not finish in attempt {manifest['attempt']}: "
                              f"{len(manifest['passed'])} runs passed. Read job build ({shard}).")
    if unfinished:
        return unfinished
    failures = [f"Shard {index} failed: {label}" for index, manifest in newest.items()
                for label in manifest["failed"]]
    if failures:
        return failures
    expected = {label for labels in plan.values() for label in labels}
    passed = Counter(label for manifest in newest.values() for label in manifest["passed"])
    return ([f"No shard ran: {label}" for label in sorted(expected - passed.keys())]
            + [f"More than one shard ran: {label}" for label in sorted(passed) if passed[label] > 1]
            + [f"Not in the plan: {label}" for label in sorted(passed.keys() - expected)])


def main():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from acceptance import run

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--expected-shards", type=int)
    args = parser.parse_args()
    plan = run.plan(run.scenario_names())
    found = problems(plan, read_manifests(args.root), expected_count=args.expected_shards)
    for problem in found:
        print(f"::error title=Coordination acceptance::{problem}")
    if not found:
        print(f"All {sum(map(len, plan.values()))} acceptance runs passed, each in one shard.")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
