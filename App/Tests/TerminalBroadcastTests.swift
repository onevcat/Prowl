import AppKit
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct TerminalBroadcastTests {
  @Test func onlyThePersonCanSubmitAnotherPanesDraft() async throws {
    try await withPanes { pair in
      try #require(pair.primary.submitLine(origin: .automated))
      pair.expectUntouchedDraft()
      try #require(pair.primary.submitLine(origin: .interactive))
      pair.expectManualSubmit()
    }
  }

  @Test func aPhoneKeyStillBroadcasts() async throws {
    try await withPanes { pair in
      try #require(pair.state.sendPromptKey("enter", in: pair.primary.id))
      pair.expectManualSubmit()
    }
  }

  @Test func aCLIKeyStaysInItsTargetPane() async throws {
    try await withPanes { pair in
      try #require(pair.state.sendKeyToken("a", in: pair.primary.id, origin: .targeted))
      try #require(pair.state.sendKeyToken("enter", in: pair.primary.id, origin: .targeted))
      pair.expectTargetSubmit()
      pair.expectUntouchedDraft()
    }
  }

  @Test(arguments: [false, true])
  func sendStaysInItsTargetPane(waitForEcho: Bool) async throws {
    try await withPanes(waitForEcho: waitForEcho) { pair in
      if waitForEcho {
        try await pair.waitForComposer()
        pair.state.surfaceAgentStates[pair.primary.id] = PaneAgentState(detectedAgent: .devin)
      }
      let result = await pair.state.submitAgentLine("sample", surfaceID: pair.primary.id, purpose: .send)
      try #require(result == .submitted)
      pair.expectTargetSubmit()
      pair.expectUntouchedDraft()
    }
  }

  @Test func aPhoneMessageStaysInItsTargetPane() async throws {
    try await withPanes(script: Self.composer()) { pair in
      try await pair.waitForClaudeComposer("")
      #expect(await pair.sendFromPhone("sample", policy: .refuse).ok)
      pair.expectTargetSubmit()
      pair.expectUntouchedDraft()
    }
  }

  /// The key that clears the target must not clear the drafts of the other panes.
  @Test func aPhoneMessageReplacesOnlyTheDraftOfItsTarget() async throws {
    try await withPanes(script: Self.composer(draft: "old draft")) { pair in
      try await pair.waitForClaudeComposer("old draft")
      #expect(await pair.sendFromPhone("sample", policy: .replace).ok)
      pair.expectTargetSubmit()
      pair.expectUntouchedDraft()
    }
  }

  /// A Claude input box. It takes one key to clear a draft, and then the terminal echoes the text.
  private static func composer(draft: String = "") -> String {
    let clear = #"dd bs=1 count=1 >/dev/null 2>&1; printf '\r\033[2K❯ '; "#
    return #"stty raw -echo; printf '───\r\n❯ \#(draft)\r\n───\r\nfooter\033[2A\r\033[2C'; "#
      + (draft.isEmpty ? "" : clear) + "stty sane; exec /bin/cat"
  }

  private func withPanes(waitForEcho: Bool = false, _ run: (Pair) async throws -> Void) async throws {
    // Show an empty Devin composer. The terminal echoes the inserted text on the prompt line.
    let devin = #"printf '───\n❭ \n───\nfooter\033[2A\r\033[2C'; exec /bin/cat"#
    try await withPanes(script: waitForEcho ? devin : nil, run)
  }

  private func withPanes(script: String?, _ run: (Pair) async throws -> Void) async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    if let script {
      try script.write(to: home.appendingPathComponent("prompt.sh"), atomically: true, encoding: .utf8)
    }
    let runtime = GhosttyRuntime(configSource: .file(path: "/dev/null"))
    let state = WorktreeTerminalState(
      runtime: runtime,
      worktree: Worktree(
        id: home.path, name: "test", detail: "", workingDirectory: home, repositoryRootURL: home),
      skipsSurfaceCreationForTesting: true)
    func pane(_ command: String) -> GhosttySurfaceView {
      let view = GhosttySurfaceView(
        runtime: runtime, workingDirectory: home, context: GHOSTTY_SURFACE_CONTEXT_TAB,
        environment: ["HOME": home.path, "ZDOTDIR": home.path], command: command)
      let tab = state.tabManager.createTab(title: "test", icon: nil)
      state.surfaces[view.id] = view
      state.agentDetectionTasks[view.id] = Task {}
      state.configureSurfaceCallbacks(for: view, tabId: tab)
      return view
    }
    let primary = pane(script != nil ? "/bin/sh prompt.sh" : "/bin/cat")
    let follower = pane("/bin/cat")
    defer {
      primary.closeSurface()
      follower.closeSurface()
    }
    try #require(primary.surface != nil && follower.surface != nil)
    follower.insertCommittedTextForBroadcast("unfinished")
    try #require(follower.localDraft.mayExist)
    let pair = Pair(state: state, primary: primary, follower: follower)
    primary.onCommittedText = { [weak pair] text in
      pair?.deliveries.append { follower.insertCommittedTextForBroadcast(text) }
    }
    primary.onMirroredKey = { [weak pair] key in
      pair?.deliveries.append { _ = follower.applyMirroredKeyForBroadcast(key) }
    }
    try await run(pair)
  }

  @MainActor
  private final class Pair {
    let state: WorktreeTerminalState
    let primary: GhosttySurfaceView
    let follower: GhosttySurfaceView
    var deliveries: [() -> Void] = []

    init(state: WorktreeTerminalState, primary: GhosttySurfaceView, follower: GhosttySurfaceView) {
      self.state = state
      self.primary = primary
      self.follower = follower
    }

    func waitForComposer() async throws {
      for _ in 0..<200 {
        if let screen = primary.readActiveContentsForCLI(),
          DevinScreenProfile.composerContents(in: AgentScreenSnapshot(text: screen)) == ""
        {
          return
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(Bool(false), "The empty composer did not appear")
    }

    func waitForClaudeComposer(_ text: String) async throws {
      state.surfaceAgentStates[primary.id] = PaneAgentState(detectedAgent: .claude)
      for _ in 0..<200 {
        if let screen = primary.readActiveContentsForCLI(),
          ClaudeScreenProfile.composerContents(in: AgentScreenSnapshot(text: screen)) == text
        {
          return
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(Bool(false), "The composer did not appear")
    }

    /// `agents.input`, the command of a whole message from a phone.
    func sendFromPhone(_ text: String, policy: AgentDraftPolicy) async -> CommandResponse {
      let id = primary.id
      let target = TabResolvedTarget(
        worktreeID: "w", worktreeName: "w", worktreePath: "/w", worktreeRootPath: "/w", worktreeKind: "worktree",
        tabID: "t", tabTitle: "t", tabSelected: true, paneID: id.uuidString, paneTitle: "p", paneCWD: nil,
        paneFocused: true)
      let agent = ActiveAgentEntry(
        id: id, worktreeID: "w", worktreeName: "w", workingDirectory: URL(fileURLWithPath: "/w"),
        tabID: TerminalTabID(rawValue: UUID()), paneTitle: "p", surfaceID: id, paneIndex: 0,
        iconLookupToken: "claude", agent: .claude, rawState: .idle, displayState: .idle, lastChangedAt: .now)
      let handler = AgentDispatchCommandHandler(
        resolveTarget: { _ in .success(target) },
        conditionSnapshot: { _ in .init(agent: agent, signal: nil, revision: 0, isLive: true, signals: .empty) },
        deliverPrompt: { [state] _, text, policy, origin in
          await state.deliverAgentInput(text, surfaceID: id, policy: policy, origin: origin)
        })
      let input = DispatchInput(pane: id.uuidString, prompt: text, onDraft: policy)
      return await handler.handle(envelope: .init(output: .json, command: .agentsInput(input)))
    }

    func expectTargetSubmit() {
      #expect(primary.localDraft.returns == 1)
      #expect(primary.localDraft.lastReturnHadText)
      #expect(state.turnAuthors[primary.id]?.textTime != nil)
    }

    func expectUntouchedDraft() {
      #expect(deliveries.isEmpty)
      deliver()
      #expect(follower.localDraft.mayExist)
      #expect(follower.localDraft.returns == 0)
      #expect(state.turnAuthors[follower.id]?.textTime == nil)
    }

    func expectManualSubmit() {
      #expect(deliveries.count == 1)
      deliver()
      #expect(follower.localDraft.returns == 1)
      #expect(follower.localDraft.lastReturnHadText)
      #expect(!follower.localDraft.mayExist)
      #expect(state.turnAuthors[follower.id]?.textTime != nil)
    }

    private func deliver() {
      for delivery in deliveries { delivery() }
      deliveries.removeAll()
    }
  }
}
