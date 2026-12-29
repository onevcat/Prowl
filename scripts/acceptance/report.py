#!/usr/bin/env python3
"""Report the result of all shards of the daily acceptance run.

The job summary shows how many runs passed. A failure goes to one GitHub issue. A person closes it.
"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from acceptance import run, shards

TITLE = "Daily acceptance run failed on main"


def summary(plan, manifests):
    newest = shards.newest_manifests(manifests)[1] if manifests else {}
    expected = {label for labels in plan.values() for label in labels}
    passed = {label for manifest in newest.values() for label in manifest["passed"]}
    return f"{len(expected & passed)} of {len(expected)} runs passed"


def findings(plan, manifests):
    """Return the failed runs of all shards, then the shards that stopped. One does not hide the other."""
    if not manifests:
        return ["No shard left a manifest"]
    count, newest = shards.newest_manifests(manifests)
    failed = [f"Shard {shard} failed: {label}" for shard in sorted(newest) for label in newest[shard]["failed"]]
    stopped = []
    for shard, names in enumerate(shards.assign(plan, count, every=True)):
        total = sum(len(plan[name]) for name in names)
        manifest = newest.get(shard)
        if manifest is None:
            stopped.append(f"Shard {shard} left no manifest: {total} runs have no result")
        elif not manifest["finished"]:
            stopped.append(f"Shard {shard} did not finish: {len(manifest['passed'])} of {total} runs passed")
    return failed + stopped or shards.problems(plan, manifests)


def body(count, problems, commit, url):
    return "\n".join([f"The daily run of all acceptance restarts failed at {commit}.", "", f"{count}. Problems:", "",
                      *(f"- {problem}" for problem in problems), "", f"Log: {url}", "",
                      "Find the cause before you close this issue. A later run that passes does not show that a "
                      "rare failure is gone."])


def publish(text):
    listed = subprocess.check_output(["gh", "issue", "list", "--state", "open", "--author", "app/github-actions",
                                      "--limit", "100", "--json", "number,title"], text=True)
    number = next((issue["number"] for issue in json.loads(listed) if issue["title"] == TITLE), None)
    command = ["comment", str(number)] if number else ["create", "--title", TITLE]
    subprocess.run(["gh", "issue", *command, "--body-file", "-"], input=text, text=True, check=True)


def main(arguments):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="Directory with the artifacts of all shards")
    parser.add_argument("commit")
    parser.add_argument("url")
    parser.add_argument("--jobs", required=True, help="The result of the shard jobs together")
    parser.add_argument("--issue", action="store_true", help="Open an issue for a failure, or add a comment to it")
    args = parser.parse_args(arguments)
    plan = run.plan(run.scenario_names(), every=True)
    manifests = shards.read_manifests(args.root)
    count = summary(plan, manifests)
    found = findings(plan, manifests)
    if args.jobs != "success" and not found:
        # A job can fail before or after its runs. Its newest manifest can be from an earlier attempt.
        found = [f"The result of the shard jobs is {args.jobs}, but no manifest shows why. Read the job logs"]
    text = body(count, found, args.commit, args.url) if found else count
    print(text)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a") as log:
            print(text, file=log)
    if found and args.issue:
        publish(text)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
