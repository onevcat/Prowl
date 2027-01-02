#!/usr/bin/env python3
"""Plan disjoint test bundles and check what Xcode built and ran."""

import argparse
import hashlib
import json
import platform
import subprocess
from pathlib import Path
import re


# Only helpers are compiled more than once. A new file is a test by default.
SUPPORT = {
    "ArchiveTestSupport.swift",
    "CoordinationStore+TestSupport.swift", "GitExecutable+Testing.swift", "HeldLookup.swift",
    "MirrorTestDefaults.swift",
    "MirrorTestPort.swift", "MissionGuardWorld.swift", "MissionTeamFixture.swift", "MissionTrace.swift",
    "RemoteRepositoryFixtures.swift", "SettingsTestStorage.swift",
    "SkillInstallFixture.swift", "TemporaryProfileFolder.swift", "TemporaryProjectDirectory.swift",
    "TestDefaultsSuite.swift", "TestStoreRealWork.swift", "TestWaiting.swift",
    "WorkflowRunStore+TestSupport.swift", "WritableKeyPath+Sendable.swift",
}

# Keep files that share internal fixtures together. Spread the slow suites across
# the bundles. Hash the rest so adding a file does not invalidate other bundles.
GROUPS = (
    {
        "GitClientCreateWorktreeStreamTests", "GlobalCustomCommandsFeatureTests",
        "ProwlLoggerErrorIdentityTests", "RemoteRepositoryHostTests", "UserGlobalSettingsKeyTests",
        "WorkflowStartFeatureTests",
    },
    {
        "AgentDetectionPipelineTests", "AgentScreenFixtureCorpusTests", "AgentScreenRuleCoverageTests",
        "AgentSkillsFeatureTests", "AppFeatureAgentSkillsTests", "BenchmarkMeasurement", "ClaudeScreenProfileTests",
        "CodexScreenProfileTests", "CodexShellProbeProcessTests", "FingerprintNormalizeBenchmarks",
        "GitAutomaticBaseRefIntegrationTests", "GitClientLineChangesTests", "LineCountScanBenchmarks",
        "MirrorTranscriptLineBenchmarks", "RemoteConnectionOwnerTests", "RemoteLauncherTests", "RemoteProbeParserTests",
        "ScreenHeuristicsBenchmarks", "SessionScoringBenchmarks", "WorktreeDirectoryIndexBenchmarks",
    },
    {
        "MirrorHostTests", "ShellClientProbeTests",
    },
    {
        "RemoteAgentDetectionTests", "RemoteCommandRunnerTests", "WorkflowNativeActionsTests",
    },
    {
        "MissionCloseTests",  # Uses the fixtures of WorkflowRunMachineTests.
        "ReviewLoopWorkflowTests", "WorkflowDeliveryValidatorTests", "WorkflowRunAdmissionTests",
        "WorkflowRunHarnessTests", "WorkflowRunMachineTests", "WorkflowRunStoreTests", "WorkflowRunsFeatureTests",
        "WorkflowRuntimeCoordinatorTests",
    },
    {
        "AgentIslandHoverAnimationTests", "AppFeatureAppActivityTests", "AppFeatureSettingsSelectionTests",
        "CLIProjectsCommandHandlerTests", "CodexConfigReadProcessTests",
        "CodexGitAllowanceTests", "CodexSocketAllowanceTests",  # Share the launch of a member.
        "BackgroundWorktreeArchiveTests", "BackgroundWorktreeCreationTests", "RepositoriesBackgroundAddTests",
        "RepositoriesOpenReloadRaceTests",
        "WorkflowRoleBadgeTests", "WorkflowStartContextTests",
    },
    {
        "AgentDispatchStoreTests", "GitClientBranchRefsTests", "GitClientCommitIDTests", "GitClientRemoveWorktreeTests",
        "GitWorktreeRegistryMonitorTests",
        "GithubCLIClientTests", "MirrorHostConversationTests", "PullRequestCheckCountsTests",
    },
    {
        "AppFeatureCommandPaletteTests", "RepositoriesFeatureTests",
    },
    {
        "AgentProfilesFeatureTests", "AppFeatureAgentProfileTests", "AppFeatureDefaultEditorTests",
        "AppFeaturePlainFolderTerminalTests", "BatchedPullRequestRefreshReducerTests", "GithubRateLimitTests",
        "AgentRecordTests", "AgentRecoveryTests", "AgentResumeWaitTests", "AgentUndoCloseTests", "AnswerReminderTests",
        "CoordinationLockTests", "StoppedAgentsNoticeTests",  # Share RecordFixture.
        "CoordinationMachineTests", "MissionDismissTests", "MissionReportTests", "NudgeTests", "QuestionTests",
        "TaskAdjudicationTests",
        "MirrorTerminalIntegrationTests", "PullRequestRefreshCadenceTests", "PullRequestRefreshCoordinatorTests",
        "RepositorySettingsFeatureTests", "RepositorySettingsKeyTests", "UserRepositorySettingsKeyTests",
        "WorkflowStatusCenterPresentationTests",
    },
)

# Each CI runner has about three cores, so it hosts three bundles. Join the groups to balance
# both the compile time (source size) and the slowest host of each runner. The largest group is
# already the slowest host, so it stays alone.
CI_SLICES = (
    ((8,), (4, 7), (5,)),
    ((6,), (0, 1), (2, 3)),
)


def partition(names):
    parts = [set() for _ in GROUPS]
    seen = set()
    for name in names:
        if name in seen or not re.fullmatch(r"[a-zA-Z0-9_.+-]+\.swift", name):
            raise ValueError(f"Need an unambiguous source name for Xcode: {name}")
        seen.add(name)
        if name in SUPPORT:
            for part in parts:
                part.add(name)
            continue
        stem = Path(name).stem
        key = int(hashlib.sha256(stem.encode()).hexdigest(), 16)
        index = next((i for i, group in enumerate(GROUPS) if stem in group), key % len(parts))
        parts[index].add(name)
    return parts


def verify(root, inputs, expected):
    actual = {
        path.name for path in map(Path, inputs.read_text().splitlines())
        if root in path.parents
    }
    if actual != expected:
        raise ValueError(f"Unexpected Xcode test inputs: missing {expected - actual}, extra {actual - expected}")


def bundles(names, index):
    parts = partition(names)
    if index is not None:
        parts = [set().union(*(parts[group] for group in groups)) for groups in CI_SLICES[index]]
    return {"ProwlTests" if i == 0 else f"ProwlTests{i}": part for i, part in enumerate(parts)}


def write_config(path, names, selected):
    # The compiler runs the macro tools each time it emits the app module.
    # Optimize those executables and SwiftSyntax. Keep the app and tests in Debug.
    lines = [
        "PROWL_TEST_FLAGS = -driver-batch-count 2",
        "SWIFT_ENABLE_INCREMENTAL_SCAN = YES",
        "PROWL_OPT_swift_syntax = -O",
        "PROWL_OPT_ComposableArchitectureMacros = -O",
        "PROWL_OPT_DependenciesMacrosPlugin = -O",
        "PROWL_OPT_PerceptionMacros = -O",
        "PROWL_OPT_CasePathsMacrosSupport = -O",
        "PROWL_OPT_CasePathsMacros = -O",
        "PROWL_OPT_SwiftNavigationMacros = -O",
        "SWIFT_OPTIMIZATION_LEVEL = $(PROWL_OPT_$(PROJECT_NAME:c99extidentifier)"
        ":default=$(PROWL_OPT_$(TARGET_NAME):default=$(inherited)))",
    ]
    for target, part in selected.items():
        if not part - SUPPORT:
            raise ValueError(f"No tests for {target}")
        excluded = " ".join(sorted(set(names) - part))
        lines.append(f"PROWL_SKIP_{target} = {excluded}")
    config = "\n".join(lines) + "\n"
    if not path.is_file() or path.read_text() != config:
        path.write_text(config)
    # Xcode can reuse a build description after only the contents of the
    # command-line xcconfig change. Include its digest in the build request.
    return hashlib.sha256(config.encode()).hexdigest()


def verify_results(report, selected):
    def cases(node):
        if node["nodeType"] == "Test Case":
            yield node["nodeIdentifier"]
        else:
            for child in node.get("children", []):
                yield from cases(child)

    # Xcode reports success, and leaves out the bundles, when a filter matches no test.
    results = [bundle for plan in report["testNodes"] for bundle in plan.get("children", [])]
    if not any(True for bundle in results for _ in cases(bundle)):
        raise SystemExit("This run executed 0 tests. Check that -only-testing names the right test bundle.")
    identifiers = []
    found = set()
    for bundle in results:
        name = bundle["name"]
        tests = list(cases(bundle))
        if not tests or bundle.get("result") != "Passed" or name in found:
            raise ValueError(f"Empty, unsuccessful or repeated test bundle: {name}")
        found.add(name)
        identifiers.extend(tests)
    if found != set(selected):
        raise ValueError(f"Unexpected test bundles: {found} (expected {set(selected)})")
    if len(set(identifiers)) != len(identifiers):
        raise ValueError("Duplicate test identifiers")
    return sorted(identifiers)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--slice", type=int, choices=range(len(CI_SLICES)))
    parser.add_argument("--config", type=Path)
    parser.add_argument("--derived-data", type=Path)
    parser.add_argument("--result", type=Path)
    args = parser.parse_args()
    root = Path("App/Tests").resolve()
    names = [p.name for p in root.rglob("*.swift") if root / "Fixtures" not in p.parents]
    selected = bundles(names, args.slice)
    if args.config:
        print(write_config(args.config, names, selected))
        return
    if not args.derived_data or not args.result:
        parser.error("Verification needs --derived-data and --result")
    build = args.derived_data / "Build/Intermediates.noindex/Prowl.build/Debug"
    for target, part in selected.items():
        inputs = build / f"{target}.build/Objects-normal" / platform.machine() / f"{target}.SwiftFileList"
        verify(root, inputs, part)
    report = subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", args.result, "--compact",
    ])
    identifiers = verify_results(json.loads(report), selected)
    Path(f"{args.result}.ids").write_text("".join(f"{test}\n" for test in identifiers))
    print(f"Verified the Swift inputs and results of {len(selected)} test bundles.")


if __name__ == "__main__":
    main()
