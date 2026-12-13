#!/usr/bin/env python3
"""Split the tests of an `xcodebuild -enumerate-tests` result into shards of whole suites.

Most suites run on the main actor, so one test process runs them nearly one at a time. Each
shard runs in its own process, with its own main thread. The list comes from the built test
bundle, so a new suite always runs. The costs file only balances the shards.
"""

import argparse
import json
from pathlib import Path

# The cost of a test in a suite that the costs file does not list. Most tests take about this.
DEFAULT_TEST_COST = 0.01


def is_excluded(identifier, excluded):
    return any(identifier == entry or identifier.startswith(f"{entry}/") for entry in excluded)


def suites_from(enumeration, excluded=()):
    """Return the number of selected tests of each suite, by suite path without the test target."""
    if enumeration.get("errors"):
        raise ValueError(f"test enumeration reported errors: {enumeration['errors']}")
    suites = {}
    for value in enumeration.get("values", []):
        for test in value.get("enabledTests", []):
            identifier = test["identifier"]
            if is_excluded(identifier, excluded):
                continue
            path = identifier.split("/")[1:]
            # A test outside a suite has a path of one part, and it is its own selection.
            suite = "/".join(path[:-1]) or path[0]
            suites[suite] = suites.get(suite, 0) + 1
    if not suites:
        raise ValueError("test enumeration selected no tests")
    return suites


def partition(suites, costs, shard_count):
    """Assign the most expensive suite first, always to the shard with the least cost so far."""

    def cost(suite):
        return costs.get(suite, suites[suite] * DEFAULT_TEST_COST)

    shards = [{"cost": 0.0, "suites": []} for _ in range(shard_count)]
    for suite in sorted(suites, key=lambda name: (-cost(name), name)):
        lightest = min(shards, key=lambda shard: shard["cost"])
        lightest["cost"] += cost(suite)
        lightest["suites"].append(suite)
    return [shard["suites"] for shard in shards if shard["suites"]]


# Real I/O deadlines must not share an executor with a TCA TestStore.
ISOLATED = {
    "mirror-tests": [
        "MirrorHostTests", "MirrorDevicePairingTests", "MirrorConnectionTests",
        "MirrorTerminalIntegrationTests", "MirrorReplicaInputTests",
    ],
    "event-monitor-tests": [
        "GitWorktreeRegistryMonitorTests",
        "CLISocketServerTests/disconnectMonitorActivatesDuringCreation()",
        "CLISocketServerTests/disconnectMonitorOutlivesOriginalDescriptor()",
    ],
    "process-cancellation-tests": [
        "ShellClientStreamingTests/cancellingRunStreamConsumerTerminatesProcessAfterItIsReady()",
        "ShellClientStreamingTests/runTerminatesReadyProcessWhenCallingTaskIsCancelled()",
        "CodexConfigReadProcessTests/cancellationTerminatesParserAndRemovesScratchHomeWithoutDispatchSleep()",
        "ShellClientProbeTests", "RemoteCommandRunnerTests", "CodexShellProbeProcessTests",
    ],
}


def write_plan(enumeration, costs, shard_count, output, isolated):
    """Use the same enumeration for selection and for each xcresult count check."""
    def write(name, selected, count, skipped=()):
        args = [f"-only-testing:ProwlTests/{item}" for item in selected]
        args.extend(f"-skip-testing:ProwlTests/{item}" for item in skipped)
        (output / f"{name}.args").write_text("".join(f"{arg}\n" for arg in args))
        (output / f"{name}.count").write_text(f"{count}\n")

    excluded = [item for group in isolated.values() for item in group]
    suites = suites_from(enumeration, [f"ProwlTests/{item}" for item in excluded])
    identifiers = [test["identifier"] for value in enumeration["values"] for test in value.get("enabledTests", [])]
    counts = {}
    for name, group in isolated.items():
        counts[name] = 0
        for item in group:
            selector = f"ProwlTests/{item}"
            count = sum(is_excluded(test, [selector]) for test in identifiers)
            if not count:
                raise ValueError(f"No tests match {selector}")
            counts[name] += count
        write(name, group, counts[name])
    if sum(suites.values()) + sum(counts.values()) != len(identifiers):
        raise ValueError("Overlapping test selections")

    shards = partition(suites, costs, shard_count)
    for index, shard in enumerate(shards):
        write(f"tests-shard{index}", shard, sum(suites[suite] for suite in shard), excluded)
    print(f"{len(identifiers)} test(s) in {len(shards)} bulk shard(s) and {len(isolated)} isolated groups.")


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--enumeration", type=Path, required=True)
    parser.add_argument("--costs", type=Path, required=True)
    parser.add_argument("--shards", type=int, required=True)
    parser.add_argument("--out", type=Path, required=True)
    options = parser.parse_args(arguments)
    if options.shards < 1:
        parser.error("--shards must be positive")

    options.out.mkdir(parents=True, exist_ok=True)
    write_plan(json.loads(options.enumeration.read_text()), json.loads(options.costs.read_text()),
               options.shards, options.out, ISOLATED)


if __name__ == "__main__":
    main()
