#!/usr/bin/env python3
"""Compile disjoint parts of ProwlTests on separate CI runners."""

import argparse
import hashlib
from pathlib import Path
import re


# Only helpers are compiled more than once. A new file is a test by default.
SUPPORT = {
    "BenchmarkMeasurement.swift", "GitExecutable+Testing.swift", "MirrorTestDefaults.swift",
    "MirrorTestPort.swift", "RemoteRepositoryFixtures.swift", "SettingsTestStorage.swift",
    "SkillInstallFixture.swift", "TemporaryProjectDirectory.swift", "TestStoreRealWork.swift",
    "TestWaiting.swift", "WritableKeyPath+Sendable.swift",
}

# Keep files that share internal fixtures together. Spread the slow suites across
# the runners. Hash the rest so adding a file does not invalidate other slices.
GROUPS = (
    {
        "AgentClassifierTests", "AgentIslandHoverAnimationTests", "GitWorktreeRegistryMonitorTests",
        "RemoteAgentDetectionTests", "WorkflowNativeActionsTests",
        "AppFeatureAppActivityTests", "RepositoriesBackgroundAddTests", "RepositoriesOpenReloadRaceTests",
        "AgentProfilesFeatureTests", "AppFeatureAgentProfileTests", "AppFeatureDefaultEditorTests",
        "AppFeaturePlainFolderTerminalTests", "RepositorySettingsFeatureTests", "RepositorySettingsKeyTests",
        "UserRepositorySettingsKeyTests",
        "ReviewLoopWorkflowTests", "WorkflowDeliveryValidatorTests", "WorkflowRunAdmissionTests",
        "WorkflowRunHarnessTests", "WorkflowRunMachineTests", "WorkflowRunStoreTests",
        "WorkflowRunsFeatureTests", "WorkflowRuntimeCoordinatorTests",
        "GlobalCustomCommandsFeatureTests", "UserGlobalSettingsKeyTests", "WorkflowStartFeatureTests",
    },
    {
        "CommandPaletteFeatureTests", "MirrorHostTests", "RemoteCommandRunnerTests",
        "RemoteRepositoryHostTests", "ShelfFeatureTests", "ShellClientStreamingTests",
        "BatchedPullRequestRefreshReducerTests", "GithubRateLimitTests", "WorkflowStatusCenterPresentationTests",
        "PullRequestRefreshCadenceTests", "PullRequestRefreshCoordinatorTests",
        "AppFeatureSettingsSelectionTests", "WorkflowRoleBadgeTests", "WorkflowStartContextTests",
    },
    {
        "MirrorTerminalIntegrationTests", "RemoteLauncherTests", "ScreenHeuristicsTests",
        "AppFeatureTerminalLayoutRestoreTests", "AppFeatureCommandPaletteTests", "RepositoriesFeatureTests",
        "AgentDetectionPipelineTests", "AgentScreenFixtureCorpusTests", "AgentScreenRuleCoverageTests",
        "ClaudeScreenProfileTests", "CodexScreenProfileTests", "ScreenHeuristicsBenchmarks",
        "AgentSkillsFeatureTests", "AppFeatureAgentSkillsTests",
        "GithubCLIClientTests", "PullRequestCheckCountsTests",
        "RemoteConnectionOwnerTests", "RemoteProbeParserTests",
    },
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=int, choices=range(len(GROUPS)))
    output = parser.add_mutually_exclusive_group(required=True)
    output.add_argument("--config", type=Path)
    output.add_argument("--verify", type=Path)
    args = parser.parse_args()

    root = Path("App/Tests").resolve()
    names = [path.name for path in root.rglob("*.swift")]
    selected = partition(names)[args.index]
    if not selected - SUPPORT:
        parser.error("Empty test slice")
    if args.verify:
        verify(root, args.verify, selected)
        print(f"Verified {len(selected)} Swift inputs in slice {args.index}.")
    else:
        excluded = " ".join(sorted(set(names) - selected))
        args.config.write_text(
            f"PROWL_SKIP_ProwlTests = {excluded}\n"
            "EXCLUDED_SOURCE_FILE_NAMES = $(inherited) $(PROWL_SKIP_$(TARGET_NAME))\n"
        )


if __name__ == "__main__":
    main()
