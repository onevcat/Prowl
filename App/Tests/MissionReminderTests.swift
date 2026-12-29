import AppKit
import Foundation
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

/// The reminders of the panes of a Mission (docs-ai 103.039).
@MainActor
struct MissionReminderTests {
  @MainActor
  private final class Pane {
    let state: WorktreeTerminalState
    let view: GhosttySurfaceView
    let tab: TerminalTabID
    var role: MissionPaneRole? = .agent
    var received: [String] = []

    init() {
      state = WorktreeTerminalState(
        runtime: GhosttyRuntime(),
        worktree: Worktree(
          id: "/tmp/repo/wt", name: "wt", detail: "", workingDirectory: URL(filePath: "/tmp/repo/wt"),
          repositoryRootURL: URL(filePath: "/tmp/repo")))
      view = GhosttySurfaceView(
        runtime: state.runtime, workingDirectory: URL(filePath: "/tmp/repo/wt"), fontSize: nil,
        context: GHOSTTY_SURFACE_CONTEXT_TAB, skipsSurfaceCreationForTesting: true)
      tab = state.tabManager.createTab(title: "tab", icon: nil)
      state.surfaces[view.id] = view
      state.trees[tab] = SplitTree<GhosttySurfaceView>(view: view)
      state.configureSurfaceCallbacks(for: view, tabId: tab)
      state.missionPaneRole = { [weak self] _ in self?.role }
      state.onNotificationReceived = { [weak self] _, title, _, _ in self?.received.append(title) }
      state.surfaceAgentStates[view.id] = PaneAgentState(detectedAgent: .claude, state: .idle)
    }

    var display: AgentDisplayState? { state.surfaceAgentStates[view.id]?.displayState }
    var unread: Int { state.notifications.count { !$0.isRead } }

    func show(_ next: AgentRawState) throws {
      let previous = try #require(state.surfaceAgentStates[view.id])
      var new = previous
      new.state = next
      new.seen = state.resolvedSeen(
        view.id, previous: previous, decision: AgentStateDecision(state: next, reason: .native(next)))
      state.commitAgentState(new, previous: previous, surfaceID: view.id, tabId: tab)
    }

    /// A turn, with the notification that an agent sends at its end.
    func finishTurn() throws {
      try show(.idle)
      state.receiveNotification(title: "Agent", body: "It finished.", surfaceID: view.id)
    }

    func type(_ text: String) { view.recordLocalDraft { $0.typed(text) } }

    func pressReturn(origin: TerminalInputOrigin = .interactive) {
      view.isAutomaticSubmit = origin == .automated
      view.onKeyInput?()
      view.recordLocalDraft {
        $0.pressed(keyCode: 36, modifiers: [], text: "\r", characters: "\r", composing: false)
      }
      view.isAutomaticSubmit = false
      if origin == .automated { state.noteDelivery(surfaceID: view.id) }
    }
  }

  @Test func theTurnOfADeliveryEndsWithNoSign() throws {
    let pane = Pane()
    pane.pressReturn(origin: .automated)
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .idle && pane.unread == 0 && pane.received.isEmpty)
    // Outside of a Mission the behavior does not change.
    pane.role = nil
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .done && pane.unread == 1 && pane.received == ["Agent"])
  }

  /// Prowl does not see each way in which a person starts a coordinator.
  @Test func aCoordinatorIsQuietOnlyInTheTurnOfADelivery() throws {
    let pane = Pane()
    pane.role = .coordinator
    try pane.show(.working)
    pane.pressReturn(origin: .automated)
    try pane.finishTurn()
    #expect(pane.display == .done && pane.received.count == 1)
    pane.state.markAllNotificationsRead()
    pane.state.surfaceAgentStates[pane.view.id]?.seen = true
    pane.pressReturn(origin: .automated)
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .idle && pane.received.count == 1 && pane.unread == 0)
    // The Mission needs nothing more, so this end is for the person.
    pane.pressReturn(origin: .automated)
    try pane.show(.working)
    pane.role = nil
    try pane.finishTurn()
    #expect(pane.display == .done && pane.received.count == 2)
  }

  enum Input: CaseIterable {
    case typed, pasted, recalled, phone
  }

  @Test(arguments: Input.allCases)
  func theTextOfThePersonKeepsTheReminder(_ input: Input) throws {
    let pane = Pane()
    switch input {
    case .typed:
      pane.type("Go on")
      pane.pressReturn()
    case .pasted:
      pane.view.recordLocalDraft { $0.pasted() }
      pane.pressReturn()
    // An arrow key shows the last prompt, and Prowl sees no typed text.
    case .recalled: pane.pressReturn()
    case .phone: pane.view.recordLocalDraft { $0.wrote(Data("Go on\r".utf8)) }
    }
    try pane.show(.working)
    pane.pressReturn(origin: .automated)
    try pane.finishTurn()
    #expect(pane.display == .done && pane.unread == 1 && pane.received == ["Agent"])
  }

  @Test func textInATurnOfADeliveryKeepsTheReminder() throws {
    let pane = Pane()
    pane.pressReturn(origin: .automated)
    try pane.show(.working)
    // Return in an empty line sends nothing.
    pane.pressReturn()
    #expect(pane.state.isQuietTurn(pane.view.id))
    pane.type("Also this")
    pane.pressReturn()
    try pane.finishTurn()
    #expect(pane.display == .done && pane.unread == 1)
  }

  @Test func theAnswerToAPromptIsNoText() throws {
    let pane = Pane()
    pane.pressReturn(origin: .automated)
    try pane.show(.working)
    try pane.show(.blocked)
    pane.type("1")
    pane.pressReturn()
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .idle && pane.unread == 0)
  }

  @Test func aLaterTurnOfADeliveryDoesNotHideTheReminder() throws {
    let pane = Pane()
    pane.type("Go on")
    pane.pressReturn()
    try pane.show(.working)
    try pane.finishTurn()
    pane.pressReturn(origin: .automated)
    #expect(pane.unread == 1)
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .done && pane.unread == 1 && pane.received.count == 1)
  }

  @Test func aPromptGivesOneReminderUntilItsAnswer() throws {
    let pane = Pane()
    func remind(at date: Date = .now) {
      pane.state.remindOfMissionPrompt(title: "Mission", body: "Prompt", surfaceID: pane.view.id, at: date)
    }
    try pane.show(.working)
    try pane.show(.blocked)
    remind()
    remind()
    pane.state.receiveNotification(title: "Agent", body: "Permission", surfaceID: pane.view.id)
    #expect(pane.received == ["Mission"] && pane.unread == 1)
    try pane.show(.working)
    #expect(pane.unread == 0)
    try pane.show(.blocked)
    remind()
    #expect(pane.received == ["Mission", "Mission"] && pane.unread == 1)
  }

  /// In a turn of the person the agent reports its prompt too, before or after Prowl sees it.
  @Test(arguments: [true, false])
  func thePromptInATurnOfThePersonGivesOneReminder(isAgentFirst: Bool) throws {
    let pane = Pane()
    let now = Date.now
    pane.type("Go on")
    pane.pressReturn()
    try pane.show(.working)
    let notice = { (date: Date) in
      pane.state.receiveNotification(title: "Agent", body: "Permission", surfaceID: pane.view.id, at: date)
    }
    if isAgentFirst { notice(now) }
    try pane.show(.blocked)
    pane.state.remindOfMissionPrompt(
      title: "Mission", body: "Prompt", surfaceID: pane.view.id, at: now.addingTimeInterval(1))
    if !isAgentFirst { notice(now.addingTimeInterval(2)) }
    #expect(pane.received == [isAgentFirst ? "Agent" : "Mission"])
    // An old notification is about something else.
    try pane.show(.working)
    notice(now)
    try pane.show(.blocked)
    pane.state.remindOfMissionPrompt(
      title: "Mission", body: "Prompt", surfaceID: pane.view.id, at: now.addingTimeInterval(60))
    #expect(pane.received.suffix(2) == ["Agent", "Mission"])
  }

  @Test func theDockCountsEachReminderOneTime() {
    let (first, second, other) = (UUID(), UUID(), UUID())
    func count(_ unread: [[UUID]], prompts: Set<UUID> = [], items: Int = 0) -> Int {
      WorktreeTerminalManager.dockCount(unread: unread, prompts: prompts, openItems: items)
    }
    #expect(count([[], [other, other], [first]]) == 2)
    // The notification about the prompt is read or not: the prompt is one reminder.
    #expect(count([[first]], prompts: [first]) == 1 && count([[]], prompts: [first]) == 1)
    #expect(count([[first, second]], prompts: [first, second]) == 2)
    #expect(count([[first, other], [second]], prompts: [first], items: 3) == 6)
  }

  @Test func theStateOfAWaitingAgentIsWaiting() {
    #expect(AgentWaitStatus(.idle, wait: nil) == nil && AgentWaitStatus(.working, wait: "It waits.") == nil)
    #expect(AgentWaitStatus(.blocked, wait: "It waits.") == nil)
    #expect(AgentWaitStatus(.idle, wait: "It waits.")?.isUnread == false)
    // The turn of the person ended: the label is not Done, but its end stays unread.
    let unread = AgentWaitStatus(.done, wait: "It waits.")
    #expect(unread?.isUnread == true && unread?.label == "Waiting" && unread?.reason == "It waits.")
  }
}
