#!/usr/bin/env python3
"""Build the CLI tests once and batch XCTest cases into a few processes."""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
import re
import shutil
import subprocess
import sys


def run(command, directory, cases=(), swift_count=0):
    process = subprocess.run(command, cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    output = process.stdout
    # Format each result separately. A concatenated stream reports only the last XCTest batch.
    report = subprocess.run(
        ["mise", "exec", "--", "xcsift", "-q", "-w", "-f", "toon"],
        input=output, stdout=subprocess.PIPE, text=True,
    )
    if process.returncode or report.returncode:
        return report.stdout or output, False
    if cases:
        # xctest can exit successfully when a selector matched nothing.
        finished = Counter(
            f"{suite}/{method}" for suite, method in re.findall(
                r"^Test Case '-\[([^ ]+) ([^\]]+)\]' (?:passed|skipped) ", output, re.MULTILINE
            )
        )
        expected = Counter(cases)
        if expected != finished:
            return f"error: Missing cases {expected - finished}, unexpected cases {finished - expected}\n", False
    if swift_count:
        match = re.search(r"Test run with (\d+) tests?\b.* passed after", output)
        if not match or int(match[1]) != swift_count:
            return f"error: Expected {swift_count} Swift Testing tests.\n{output[-1000:]}", False
    return report.stdout, True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package", type=Path, required=True)
    parser.add_argument("--scope", choices=("unit", "integration", "all"), required=True)
    parser.add_argument("--integration-filter", default="ProwlCLIIntegrationTests")
    parser.add_argument("--workers", type=int, required=True)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error("--workers must be positive")

    package = args.package.resolve()
    swift = ["swift", "test", "--package-path", str(package)]
    discovery = subprocess.run([*swift, "list"], text=True, stdout=subprocess.PIPE)
    if discovery.returncode:
        return 1
    tests = [line for line in discovery.stdout.splitlines() if line]
    pattern = re.compile(args.integration_filter)
    selected = []
    for scope in ("unit", "integration"):
        if args.scope not in ("all", scope):
            continue
        group = [test for test in tests if bool(pattern.search(test)) == (scope == "integration")]
        if not group:
            sys.exit(f"error: CLI {scope} filter matched zero tests")
        print(f"CLI {scope} filter matched {len(group)} test(s).", flush=True)
        selected.extend(group)

    filters = [] if args.scope == "all" else [
        "--skip" if args.scope == "unit" else "--filter", args.integration_filter,
    ]
    bundle = package / ".build/debug/ProwlCLITests.xctest"
    # Swift Testing identifiers have a parameter list. Leave them to SwiftPM.
    # Fall back to the package runner if its product layout or test names change.
    cases = [test for test in selected if not test.endswith(")")]
    if not bundle.is_dir() or not shutil.which("xcrun") or any(
        not re.fullmatch(r"ProwlCLITests\.\w+/test\w+", test) for test in cases
    ):
        output, passed = run([*swift, "--skip-build", *filters], None)
        print(output, end="")
        return 0 if passed else 1

    # Distribute slow neighboring methods from the same suite among workers.
    # SwiftPM --parallel launches a separate XCTest process for each method.
    ok = True
    swift_count = len(selected) - len(cases)
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        jobs = []
        if swift_count:
            command = [*swift, "--skip-build", "--disable-xctest", *filters]
            jobs.append(pool.submit(run, command, package, swift_count=swift_count))
        for index in range(min(args.workers, len(cases))):
            batch = cases[index::args.workers]
            command = ["xcrun", "xctest", "-XCTest", ",".join(batch), str(bundle)]
            jobs.append(pool.submit(run, command, package, batch))
        for job in as_completed(jobs):
            output, passed = job.result()
            print(output, end="", flush=True)
            ok &= passed
    if ok:
        print(f"Verified CLI tests: {len(cases)} XCTest, {swift_count} Swift Testing.")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
