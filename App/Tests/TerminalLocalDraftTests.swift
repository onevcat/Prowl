import AppKit
import Foundation
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct TerminalLocalDraftTests {
  @Test func typedTextIsADraftUntilItIsSubmittedOrDeleted() {
    var draft = TerminalLocalDraft()
    #expect(!draft.mayExist)
    draft.typed("你好")
    draft.deletedBackward()
    #expect(draft.mayExist)
    draft.deletedBackward()
    #expect(!draft.mayExist)
    draft.deletedBackward()
    draft.typed("a")
    #expect(draft.mayExist)
    draft.ended()
    #expect(!draft.mayExist)
  }

  /// Keys that build a composition go to the input method. Only the committed text reaches the
  /// program, so it takes one deletion for each committed character.
  @Test func compositionKeysDoNotCount() {
    var draft = TerminalLocalDraft()
    for key in ["n", "i", "h", "a", "o"] {
      draft.pressed(keyCode: 45, modifiers: [], text: key, characters: key, composing: true)
    }
    #expect(!draft.mayExist)
    draft.pressed(keyCode: 49, modifiers: [], text: "你好", characters: " ", composing: false)
    draft.pressed(keyCode: 45, modifiers: [], text: "n", characters: "n", composing: true)
    draft.pressed(keyCode: 51, modifiers: [], text: "\u{7F}", characters: "\u{7F}", composing: true)
    #expect(draft.mayExist)
    draft.pressed(keyCode: 51, modifiers: [], text: "\u{7F}", characters: "\u{7F}", composing: false)
    #expect(draft.mayExist)
    draft.pressed(keyCode: 51, modifiers: [], text: "\u{7F}", characters: "\u{7F}", composing: false)
    #expect(!draft.mayExist)
  }

  /// Return can commit a composition; the key event then carries the committed text.
  @Test func returnThatCommitsACompositionKeepsTheDraft() {
    var draft = TerminalLocalDraft()
    draft.pressed(keyCode: 36, modifiers: [], text: "nihao", characters: "\r", composing: false)
    #expect(draft.mayExist)
    draft.pressed(keyCode: 36, modifiers: [], text: nil, characters: "\r", composing: false)
    #expect(!draft.mayExist)
  }

  /// The size of a paste in the box is unknown (it can collapse to a marker), so deletions do
  /// not prove that it is gone.
  @Test func aPasteStaysADraftUntilTheLineEnds() {
    var draft = TerminalLocalDraft()
    draft.pasted()
    draft.deletedBackward()
    #expect(draft.mayExist)
    draft.ended()
    #expect(!draft.mayExist)
  }

  @Test func rawBytesFromAMirrorFollowTheSameRules() {
    var draft = TerminalLocalDraft()
    draft.wrote(Data("ls".utf8))
    #expect(draft.mayExist)
    draft.wrote(Data([0x7F]))
    draft.wrote(Data([0x7F]))
    #expect(!draft.mayExist)
    draft.wrote(Data([0x1B, 0x5B, 0x41]))
    #expect(!draft.mayExist)
    draft.wrote(Data("ls\r".utf8))
    #expect(!draft.mayExist)
    draft.wrote(Data("ls".utf8))
    draft.wrote(Data([0x03]))
    #expect(!draft.mayExist)
  }

  @Test(arguments: [
    (36, NSEvent.ModifierFlags(), "\r", true, true), (76, .numericPad, "\u{3}", true, true),
    (8, .control, "c", true, false), (36, .shift, "\r", false, false), (36, .option, "\r", false, false),
    (8, .command, "c", false, false), (53, NSEvent.ModifierFlags(), "\u{1b}", false, false),
  ])
  func onlyPlainReturnAndControlCEndTheLine(
    keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String, isEnd: Bool, isReturn: Bool
  ) {
    var draft = TerminalLocalDraft()
    draft.typed("ls")
    draft.pressed(keyCode: keyCode, modifiers: modifiers, text: characters, characters: characters, composing: false)
    #expect(draft.mayExist == !isEnd)
    #expect(draft.returns == (isReturn ? 1 : 0) && draft.lastReturnHadText == isReturn)
  }

  @Test func aReturnTellsWhetherTheLineHadText() {
    var draft = TerminalLocalDraft()
    draft.wrote(Data("ls\r\r".utf8))
    #expect(draft.returns == 2 && !draft.lastReturnHadText)
    draft.pasted()
    draft.wrote(Data("\r".utf8))
    #expect(draft.returns == 3 && draft.lastReturnHadText)
  }

  @Test func automaticLinesWaitForADraftInAnAgentWhoseBoxProwlCannotRead() async {
    let (state, surface) = makePane(agent: .pi)
    surface.recordLocalDraft { $0.typed("half a thought") }

    let held = await state.deliverAgentInput(
      "[Prowl] hello", surfaceID: surface.id, policy: .refuse, origin: .automated)
    guard case .refused(let refusal) = held else {
      Issue.record("Expected a refusal, got \(held)")
      return
    }
    #expect(refusal.details?.reason == .draft)

    surface.recordLocalDraft { $0.ended() }
    let sent = await state.deliverAgentInput(
      "[Prowl] hello", surfaceID: surface.id, policy: .refuse, origin: .automated)
    #expect(!isRefused(sent))
  }

  /// A person who sends a line on purpose is not held back by an estimate.
  @Test func aPersonCanStillSendOverTheEstimate() async {
    let (state, surface) = makePane(agent: .pi)
    surface.recordLocalDraft { $0.typed("x") }
    let sent = await state.deliverAgentInput("hello", surfaceID: surface.id, policy: .refuse)
    #expect(!isRefused(sent))
  }

  /// "1" in a permission prompt answers it and never reaches the input box.
  @Test func answersToAPromptAreNotADraft() {
    let (state, surface) = makePane(agent: .pi)
    state.surfaceAgentStates[surface.id]?.state = .blocked
    surface.recordLocalDraft { $0.typed("1") }
    #expect(!surface.localDraft.mayExist)
    state.surfaceAgentStates[surface.id]?.state = .idle
    surface.recordLocalDraft { $0.typed("1") }
    #expect(surface.localDraft.mayExist)
  }

  private func isRefused(_ outcome: AgentLineOutcome) -> Bool {
    if case .refused = outcome { return true }
    return false
  }

  private func makePane(agent: DetectedAgent) -> (WorktreeTerminalState, GhosttySurfaceView) {
    let state = WorktreeTerminalState(
      runtime: GhosttyRuntime(),
      worktree: Worktree(
        id: "/tmp/repo/worktree", name: "worktree", detail: "",
        workingDirectory: URL(fileURLWithPath: "/tmp/repo/worktree"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")),
      skipsSurfaceCreationForTesting: true)
    let tabID = state.tabManager.createTab(title: "worktree 1", icon: "terminal")
    let surface = GhosttySurfaceView(
      runtime: state.runtime, workingDirectory: URL(fileURLWithPath: "/tmp"), fontSize: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB, skipsSurfaceCreationForTesting: true)
    state.configureSurfaceCallbacks(for: surface, tabId: tabID)
    state.surfaces[surface.id] = surface
    state.surfaceAgentStates[surface.id] = PaneAgentState(
      detectedAgent: agent, state: .idle, lastChangedAt: Date())
    // Stops the detection loop from replacing the state above.
    state.agentDetectionTasks[surface.id] = Task {}
    return (state, surface)
  }
}
