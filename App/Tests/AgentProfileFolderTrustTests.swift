import Foundation
import IdentifiedCollections
import Testing

@testable import Prowl

/// Trust Project Folders (docs-ai 103/007): the option, the plan, and the decision at launch.
@MainActor
struct AgentProfileFolderTrustTests {
  private let homeBase = URL(fileURLWithPath: "/base", isDirectory: true)
  private let checkedFolder = URL(fileURLWithPath: "/work/wt", isDirectory: true)

  // MARK: - Mapping and the stored option

  @Test func onlyPiHasAVerifiedTrustMapping() {
    let mapped = AgentProfileRuntime.allCases.filter {
      AgentRuntimeAdapterRegistry.profileAdapter(for: $0)?.projectTrust != nil
    }
    #expect(mapped == [.pi])
    let piMapping = AgentRuntimeAdapterRegistry.profileAdapter(for: .pi)?.projectTrust
    #expect(piMapping == AgentProjectTrustMapping(arguments: ["--approve"], minimumVersion: "0.79.0"))
  }

  @Test func aStoredProfileWithoutTheFieldDoesNotTrust() throws {
    let id = UUID()
    let json = #"{"id":"\#(id.uuidString)","name":"Pi","runtime":"pi"}"#
    let decoded = try JSONDecoder().decode(AgentProfile.self, from: Data(json.utf8))
    #expect(!decoded.trustsProjectFolders)

    var profile = AgentProfile(name: "Pi", runtime: .pi)
    profile.trustsProjectFolders = true
    let roundTrip = try JSONDecoder().decode(AgentProfile.self, from: JSONEncoder().encode(profile))
    #expect(roundTrip == profile)
  }

  @Test func theOptionTakesEffectOnlyForARuntimeWithAMapping() {
    var piProfile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    #expect(piProfile.appliesProjectTrust)
    piProfile.trustsProjectFolders = false
    #expect(!piProfile.appliesProjectTrust)
    // A hand-edited settings file can carry the field for any runtime.
    let codex = AgentProfile(name: "Codex", runtime: .codex, trustsProjectFolders: true)
    #expect(!codex.appliesProjectTrust)
  }

  @Test func changingTheRuntimeTurnsTheOptionOff() {
    var profile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    profile.changeRuntime(to: .omp)
    #expect(!profile.trustsProjectFolders)
  }

  // MARK: - Plan

  @Test func thePlanKeepsTheTrustArgumentsUntilTheLaunchFolderIsKnown() throws {
    var profile = AgentProfile(name: "Pi", runtime: .pi, model: "sonnet", trustsProjectFolders: true)
    profile.extraArguments = "--verbose"

    let plan = try AgentProfileLaunchPlanner.plan(for: profile, homeBaseDirectory: homeBase)

    #expect(plan.pendingProjectTrustArguments == ["--approve"])
    #expect(plan.invocation.arguments == ["--model", "sonnet", "--verbose"])
    #expect(!plan.previewText.contains("--approve"))
  }

  @Test func aProfileThatDoesNotTrustOrCannotTrustHasNoPendingArguments() throws {
    let off = AgentProfile(name: "Pi", runtime: .pi)
    let unmapped = AgentProfile(name: "Codex", runtime: .codex, trustsProjectFolders: true)

    for profile in [off, unmapped] {
      let plan = try AgentProfileLaunchPlanner.plan(for: profile, homeBaseDirectory: homeBase)
      #expect(plan.pendingProjectTrustArguments.isEmpty, "\(profile.runtime)")
      #expect(plan.resolvingProjectTrust(trustedFolder: checkedFolder) == plan)
    }
  }

  @Test func aTrustedLaunchPutsTheArgumentsFirstAndKeepsThePromptLast() throws {
    let profile = AgentProfile(name: "Pi", runtime: .pi, model: "sonnet", trustsProjectFolders: true)
    let plan = try AgentProfileLaunchPlanner.plan(
      for: profile, intent: .prompt("Review the diff."), homeBaseDirectory: homeBase)

    let trusted = plan.resolvingProjectTrust(trustedFolder: checkedFolder)

    #expect(trusted.invocation.arguments == ["--approve", "--model", "sonnet", "Review the diff."])
    #expect(trusted.pendingProjectTrustArguments.isEmpty)
    #expect(trusted.surfaceEnvironment == plan.surfaceEnvironment)
    #expect(trusted.trustedLaunchFolder == checkedFolder)
    // The typed line changes to the checked folder first: the shell's startup files cannot
    // move the trusted launch elsewhere.
    #expect(trusted.terminalInput.hasPrefix("cd '/work/wt' && "))
    #expect(trusted.terminalInput.contains("'pi' '--approve' '--model' 'sonnet'"))
    // The prompt still rides its carrier: the last argument is replaced by it.
    #expect(!trusted.terminalInput.contains("Review the diff."))
  }

  @Test func anUntrustedLaunchDropsTheArguments() throws {
    let profile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    let plan = try AgentProfileLaunchPlanner.plan(for: profile, homeBaseDirectory: homeBase)

    let untrusted = plan.resolvingProjectTrust(trustedFolder: nil)

    #expect(untrusted.invocation == plan.invocation)
    #expect(untrusted.pendingProjectTrustArguments.isEmpty)
    #expect(untrusted.trustedLaunchFolder == nil)
    #expect(untrusted.terminalInput == plan.terminalInput)
    // A second decision changes nothing: the first one is final.
    #expect(untrusted.resolvingProjectTrust(trustedFolder: checkedFolder) == untrusted)
  }

  @Test func argumentCarriersMoveWithTheInsertedArguments() {
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Pi",
      runtime: .pi,
      invocation: AgentInvocation(executable: "pi", arguments: ["-e", "", "prompt"]),
      argumentCarriers: [1: "PROWL_LAUNCH_HOOK_ARG_0"],
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: ["PROWL_LAUNCH_HOOK_ARG_0": "/bundle/prowl-hooks.ts"],
      dedicatedHome: nil,
      pendingProjectTrustArguments: ["--approve"]
    )

    let trusted = plan.resolvingProjectTrust(trustedFolder: checkedFolder)

    #expect(trusted.invocation.arguments == ["--approve", "-e", "", "prompt"])
    #expect(trusted.argumentCarriers == [2: "PROWL_LAUNCH_HOOK_ARG_0"])
  }

  @Test func theTrustedLineRunsInTheCheckedFolderWhenTheShellMovedAway() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let worktree = try makeFolder(root, "wt", gitEntry: .file)
    let outside = try makeFolder(root, "elsewhere")
    let checked = try #require(AgentProfileLaunchPlanner.trustedProjectFolder(worktree, within: worktree))
    // `pwd -P` stands in for the runtime and its trust argument, to show the folder it starts in.
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(),
      profileName: "Pi",
      runtime: .pi,
      invocation: AgentInvocation(executable: "/bin/pwd", arguments: []),
      commandEnvironment: [],
      placement: .tab,
      splitDirection: .right,
      surfaceEnvironment: [:],
      dedicatedHome: nil,
      pendingProjectTrustArguments: ["-P"]
    ).resolvingProjectTrust(trustedFolder: checked)

    // A startup file that changes the folder runs before the typed line.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [
      "-c", "cd \(AgentInvocation.shellQuote(outside.path(percentEncoded: false))) && \(plan.terminalInput)",
    ]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    process.waitUntilExit()
    let printed = try #require(String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
      .trimmingCharacters(in: .whitespacesAndNewlines)

    #expect(process.terminationStatus == 0)
    // `pwd -P` prints `/private/var/...`; Foundation's resolved form drops `/private`.
    let printedFolder = URL(fileURLWithPath: printed, isDirectory: true).resolvingSymlinksInPath()
    #expect(AgentProfileLaunchPlanner.pathString(printedFolder) == AgentProfileLaunchPlanner.pathString(checked))
    #expect(AgentProfileLaunchPlanner.pathString(printedFolder) != AgentProfileLaunchPlanner.pathString(outside))
  }

  @Test func theManagedPiHookKeepsTheTrustArgumentFirst() throws {
    let profile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    let plan = try AgentProfileLaunchPlanner.plan(
      for: profile, intent: .prompt("Go."), homeBaseDirectory: homeBase
    ).resolvingProjectTrust(trustedFolder: checkedFolder)

    let prepared = ExtensionFlagHookRenderer.prepare(
      invocation: plan.invocation,
      option: "-e",
      extensionPath: "/bundle/prowl-hooks.ts",
      promptArgumentIndex: plan.invocation.arguments.count - 1
    )

    #expect(prepared.invocation.arguments.first == "--approve")
    #expect(prepared.invocation.arguments.last == "Go.")
  }

  // MARK: - The launch folder

  @Test func aRepositoryItsWorktreeAndTheirSubfoldersAreTrusted() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = try makeFolder(root, "repo", gitEntry: .folder)
    let worktree = try makeFolder(root, "wt-new", gitEntry: .file)
    let nested = try makeFolder(worktree, "Sources/App")

    #expect(AgentProfileLaunchPlanner.isTrustedProjectFolder(repository, within: repository))
    #expect(AgentProfileLaunchPlanner.isTrustedProjectFolder(worktree, within: worktree))
    #expect(AgentProfileLaunchPlanner.isTrustedProjectFolder(nested, within: worktree))
  }

  @Test func foldersOutsideTheProjectAndPlainFoldersAreNotTrusted() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let worktree = try makeFolder(root, "wt", gitEntry: .file)
    let sibling = try makeFolder(root, "wt-other")
    let plain = try makeFolder(root, "notes")
    let parent = root

    #expect(!AgentProfileLaunchPlanner.isTrustedProjectFolder(sibling, within: worktree))
    #expect(!AgentProfileLaunchPlanner.isTrustedProjectFolder(parent, within: worktree))
    #expect(!AgentProfileLaunchPlanner.isTrustedProjectFolder(plain, within: plain))
    let missing = worktree.appending(path: "gone", directoryHint: .isDirectory)
    #expect(!AgentProfileLaunchPlanner.isTrustedProjectFolder(missing, within: worktree))
  }

  @Test func aLinkInsideTheWorktreeThatPointsOutIsNotTrusted() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let worktree = try makeFolder(root, "wt", gitEntry: .file)
    let outside = try makeFolder(root, "outside")
    let inside = try makeFolder(worktree, "docs")
    let escaping = worktree.appending(path: "escape", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: escaping, withDestinationURL: outside)
    let staying = worktree.appending(path: "docs-link", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: staying, withDestinationURL: inside)

    #expect(!AgentProfileLaunchPlanner.isTrustedProjectFolder(escaping, within: worktree))
    #expect(AgentProfileLaunchPlanner.isTrustedProjectFolder(staying, within: worktree))
  }

  @Test func aProjectReachedThroughALinkIsComparedByItsRealPath() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let worktree = try makeFolder(root, "wt", gitEntry: .file)
    let alias = root.appending(path: "alias", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: worktree)

    #expect(AgentProfileLaunchPlanner.isTrustedProjectFolder(worktree, within: alias))
    #expect(AgentProfileLaunchPlanner.isTrustedProjectFolder(alias, within: worktree))
  }

  // MARK: - Launch boundary

  @Test func theFrozenLaunchTrustsOnlyAFolderOfItsWorktree() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = try makeFolder(root, "repo", gitEntry: .folder)
    let worktree = try makeFolder(root, "wt-1", gitEntry: .file)
    let outside = try makeFolder(root, "elsewhere")
    let state = WorktreeTerminalState(
      runtime: GhosttyRuntime(),
      worktree: Worktree(
        id: worktree.path(percentEncoded: false),
        name: "wt-1",
        detail: "",
        workingDirectory: worktree,
        repositoryRootURL: repository
      ),
      defaultFontSize: nil,
      skipsSurfaceCreationForTesting: true
    )
    let profile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    let plan = try AgentProfileLaunchPlanner.plan(for: profile, homeBaseDirectory: homeBase)

    func frozenArguments(_ folder: URL?) throws -> [String] {
      let request = AgentProfileLaunchRequest(
        plan: plan, placement: .tab(background: false), workingDirectoryOverride: folder)
      let frozen = try state.freezeAgentProfileLaunchContext(request, targetIsGitCheckout: true).get()
      #expect(frozen.request.plan.pendingProjectTrustArguments.isEmpty)
      return frozen.request.plan.invocation.arguments
    }

    #expect(try frozenArguments(nil) == ["--approve"])
    #expect(try frozenArguments(worktree) == ["--approve"])
    #expect(try frozenArguments(outside) == [])
    // The repository of the worktree is another Prowl worktree: only the target one counts.
    #expect(try frozenArguments(repository) == [])

    let request = AgentProfileLaunchRequest(
      plan: plan, placement: .tab(background: false), workingDirectoryOverride: worktree)
    let frozen = try state.freezeAgentProfileLaunchContext(request, targetIsGitCheckout: true).get()
    let checked = AgentProfileLaunchPlanner.pathString(worktree.resolvingSymlinksInPath())
    #expect(frozen.request.plan.terminalInput.hasPrefix("cd \(AgentInvocation.shellQuote(checked)) && "))
  }

  @Test func aPlainFolderProjectWithAGitEntryIsNotTrusted() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // `git init` in a folder that was added as a plain folder: the project stays plain.
    let folder = try makeFolder(root, "notes", gitEntry: .folder)
    let repository = Repository(
      id: folder.path(percentEncoded: false),
      location: .local(folder),
      name: "notes",
      kind: .plain,
      worktrees: []
    )
    let terminalWorktree = try #require(repository.terminalWorktree)
    #expect(!terminalWorktree.isGitCheckout)
    let state = WorktreeTerminalState(
      runtime: GhosttyRuntime(),
      worktree: terminalWorktree,
      defaultFontSize: nil,
      skipsSurfaceCreationForTesting: true
    )
    let profile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    let plan = try AgentProfileLaunchPlanner.plan(for: profile, homeBaseDirectory: homeBase)

    let frozen = try state.freezeAgentProfileLaunchContext(
      AgentProfileLaunchRequest(plan: plan, placement: .tab(background: false), workingDirectoryOverride: folder),
      targetIsGitCheckout: terminalWorktree.isGitCheckout
    ).get()

    #expect(frozen.request.plan.invocation.arguments.isEmpty)
    #expect(frozen.request.plan.trustedLaunchFolder == nil)
    #expect(frozen.request.plan.pendingProjectTrustArguments.isEmpty)
  }

  /// The terminal state of a path is cached with the `Worktree` it was made with. A refresh can
  /// change the project kind of the same path; the decision follows the target of this launch.
  @Test func theDecisionFollowsTheProjectKindOfThisLaunchNotOfTheCachedTerminal() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = try makeFolder(root, "project", gitEntry: .folder)
    let manager = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      hookResourcesProvider: { nil },
      skipsSurfaceCreationForTesting: true
    )
    func target(isGitCheckout: Bool) -> Worktree {
      Worktree(
        id: folder.path(percentEncoded: false),
        name: "project",
        detail: "",
        workingDirectory: folder,
        repositoryRootURL: folder,
        isGitCheckout: isGitCheckout
      )
    }
    let profile = AgentProfile(name: "Pi", runtime: .pi, trustsProjectFolders: true)
    let plan = try AgentProfileLaunchPlanner.plan(for: profile, homeBaseDirectory: homeBase)
    let request = AgentProfileLaunchRequest(
      plan: plan, placement: .tab(background: false), workingDirectoryOverride: folder)
    func preparedPlan(_ worktree: Worktree) async throws -> AgentProfileLaunchPlan {
      try await manager.prepareAgentProfileLaunch(request, in: worktree).get().context.request.plan
    }

    // A Git root that a refresh turned into a plain workspace: no longer trusted.
    let asGit = try await preparedPlan(target(isGitCheckout: true))
    #expect(asGit.invocation.arguments == ["--approve"])
    #expect(asGit.terminalInput.hasPrefix("cd "))
    let asPlain = try await preparedPlan(target(isGitCheckout: false))
    #expect(manager.state(for: target(isGitCheckout: false)).worktree.isGitCheckout)
    #expect(asPlain.invocation.arguments.isEmpty)
    #expect(!asPlain.terminalInput.hasPrefix("cd "))

    // A plain folder that `git init` and a refresh turned into a Git project: trusted.
    let reversed = WorktreeTerminalManager(
      runtime: GhosttyRuntime(),
      hookResourcesProvider: { nil },
      skipsSurfaceCreationForTesting: true
    )
    _ = reversed.state(for: target(isGitCheckout: false))
    let nowGit = try await reversed.prepareAgentProfileLaunch(request, in: target(isGitCheckout: true)).get()
    #expect(!reversed.state(for: target(isGitCheckout: true)).worktree.isGitCheckout)
    #expect(nowGit.context.request.plan.invocation.arguments == ["--approve"])
  }

  // MARK: - Helpers

  private enum GitEntry {
    case folder
    case file
  }

  private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appending(path: "prowl-folder-trust-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func makeFolder(_ base: URL, _ path: String, gitEntry: GitEntry? = nil) throws -> URL {
    let url = base.appending(path: path, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    switch gitEntry {
    case .folder:
      try FileManager.default.createDirectory(at: url.appending(path: ".git"), withIntermediateDirectories: true)
    case .file:
      try Data("gitdir: /elsewhere/.git/worktrees/x\n".utf8).write(to: url.appending(path: ".git"))
    case nil:
      break
    }
    return url
  }
}
