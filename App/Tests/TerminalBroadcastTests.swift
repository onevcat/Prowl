import AppKit
import GhosttyKit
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

  private func withPanes(waitForEcho: Bool = false, _ run: (Pair) async throws -> Void) async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    if waitForEcho {
      // Show an empty Devin composer. The terminal echoes the inserted text on the prompt line.
      let script = #"printf '───\n❭ \n───\nfooter\033[2A\r\033[2C'; exec /bin/cat"#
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
    let primary = pane(waitForEcho ? "/bin/sh prompt.sh" : "/bin/cat")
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
