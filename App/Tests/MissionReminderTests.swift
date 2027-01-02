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

    /// A real surface needs a program. Prowl cannot read the input box of this agent, so the program shows none.
    init(program: String? = nil) {
      state = WorktreeTerminalState(
        runtime: GhosttyRuntime(),
        worktree: Worktree(
          id: "/tmp/repo/wt", name: "wt", detail: "", workingDirectory: URL(filePath: "/tmp/repo/wt"),
          repositoryRootURL: URL(filePath: "/tmp/repo")))
      view = GhosttySurfaceView(
        runtime: state.runtime, workingDirectory: URL(filePath: "/tmp"), fontSize: nil,
        context: GHOSTTY_SURFACE_CONTEXT_TAB, command: program, skipsSurfaceCreationForTesting: program == nil)
      tab = state.tabManager.createTab(title: "tab", icon: nil)
      state.surfaces[view.id] = view
      state.trees[tab] = SplitTree<GhosttySurfaceView>(view: view)
      state.configureSurfaceCallbacks(for: view, tabId: tab)
      state.missionPaneRole = { [weak self] _ in self?.role }
      state.onNotificationReceived = { [weak self] _, title, _, _ in self?.received.append(title) }
      state.surfaceAgentStates[view.id] = PaneAgentState(
        detectedAgent: program == nil ? .claude : .pi, state: .idle)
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

    func report(
      _ reporter: Reporter, _ subject: WorkflowRuntimeNotification.Subject = .prompt, at date: Date
    ) {
      let (title, body) = (reporter.rawValue, "Prompt")
      switch reporter {
      case .agent: state.receiveNotification(title: title, body: body, surfaceID: view.id, at: date)
      case .run:
        state.receiveNotification(
          .init(title: title, body: body, targetSurfaceID: view.id, subject: subject), surfaceID: view.id, at: date)
      case .mission: state.remindOfMissionPrompt(title: title, body: body, surfaceID: view.id, at: date)
      }
    }

    func type(_ text: String) { view.recordLocalDraft { $0.typed(text) } }

    func pressReturn(origin: TerminalInputOrigin = .interactive) {
      view.withInputOrigin(origin) {
        view.onKeyInput?()
        view.recordLocalDraft {
          $0.pressed(keyCode: 36, modifiers: [], text: "\r", characters: "\r", composing: false)
        }
      }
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

  /// The question itself called the person.
  @Test(arguments: [MissionPaneRole.coordinator, nil])
  func theTurnOfAQuestionEndsWithNoSecondSign(role: MissionPaneRole?) throws {
    let pane = Pane()
    pane.role = role
    try pane.show(.working)
    pane.state.noteQuestion(surfaceID: pane.view.id)
    try pane.finishTurn()
    #expect(pane.display == .idle && pane.received.isEmpty)
    // Only this turn is quiet, also while the question is open.
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .done && pane.received == ["Agent"])
  }

  @Test func thePersonWhoTypesAfterTheQuestionGetsTheEndOfTheTurn() throws {
    let pane = Pane()
    pane.role = nil
    try pane.show(.working)
    pane.state.noteQuestion(surfaceID: pane.view.id)
    pane.type("Wait")
    pane.pressReturn()
    try pane.finishTurn()
    #expect(pane.display == .done && pane.received == ["Agent"])
  }

  /// The agent can report its prompt before Prowl sees it.
  @Test(arguments: [true, false]) func aPromptAfterTheQuestionIsNotQuiet(isAgentFirst: Bool) throws {
    let pane = Pane()
    pane.role = nil
    try pane.show(.working)
    pane.state.noteQuestion(surfaceID: pane.view.id)
    if isAgentFirst { pane.report(.agent, at: .now) }
    #expect(pane.received.isEmpty)
    try pane.show(.blocked)
    if !isAgentFirst { pane.report(.agent, at: .now) }
    #expect(pane.received.count == 1)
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

  /// A coordinator can start a turn by itself, and a person can start one in a way that Prowl does not see.
  @Test func theTurnOfACoordinatorAfterADeliveryIsNotQuiet() throws {
    let pane = Pane()
    pane.role = .coordinator
    pane.pressReturn(origin: .automated)
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .idle && pane.received.isEmpty)
    try pane.show(.working)
    try pane.finishTurn()
    #expect(pane.display == .done && pane.received.count == 1)
  }

  /// The composer of the phone and Prowl use the same path, so only the origin tells them apart.
  @Test(arguments: [AgentRawState.idle, .working])
  func theComposerOfThePhoneKeepsTheReminder(_ state: AgentRawState) async throws {
    for origin in [TerminalInputOrigin.interactive, .automated] {
      let pane = Pane(program: "/bin/cat")
      defer { pane.view.closeSurface() }
      pane.pressReturn(origin: .automated)
      if state == .working { try pane.show(.working) }
      let sent = await pane.state.deliverAgentInput(
        "Go on", surfaceID: pane.view.id, policy: .refuse, origin: origin)
      guard case .submitted = sent else {
        Issue.record("Not sent: \(sent)")
        return
      }
      if state == .idle { try pane.show(.working) }
      try pane.finishTurn()
      let isPerson = origin == .interactive
      #expect(pane.display == (isPerson ? .done : .idle) && pane.received.count == (isPerson ? 1 : 0))
    }
  }

  /// Prowl does not wait for the echo in this agent. The sender must still know about Enter at once.
  @Test(arguments: [true, false])
  func aLineThatGoesInDirectlyTellsItsSenderOnce(isLive: Bool) async {
    let pane = Pane(program: "/bin/cat")
    defer { pane.view.closeSurface() }
    var calls: [String] = []
    _ = await pane.state.deliverAgentInput(
      "Go on", surfaceID: pane.view.id, policy: .refuse, origin: .automated,
      paste: .init(didInsert: { calls.append("insert") }, didSubmit: { calls.append("submit") }), isLive: { isLive })
    #expect(calls == (isLive ? ["insert", "submit"] : []))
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
    #expect((pane.state.turnAuthors[pane.view.id]?.textTime != nil) == (input != .recalled))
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

  nonisolated enum Reporter: String, CaseIterable, Sendable {
    case agent = "Agent"
    case run = "Run"
    case mission = "Mission"

    static let orders: [[Self]] = allCases.flatMap { first in
      allCases.filter { $0 != first }.map { second in
        [first, second] + allCases.filter { $0 != first && $0 != second }
      }
    }
  }

  /// In the turn of the person three parties report the prompt of a role. A run can do this before Prowl sees it.
  @Test(arguments: Reporter.orders, [true, false])
  func thePromptOfARoleGivesOneReminder(order: [Reporter], isSeenFirst: Bool) throws {
    for isPerson in [true, false] {
      let pane = Pane()
      let now = Date.now
      if isPerson { pane.type("Go on") }
      pane.pressReturn(origin: isPerson ? .interactive : .automated)
      try pane.show(.working)
      if isSeenFirst { try pane.show(.blocked) }
      for (index, reporter) in order.enumerated() {
        if reporter == .mission { try pane.show(.blocked) }
        pane.report(reporter, at: now + Double(index))
      }
      // The agent reports nothing in a quiet turn.
      let first = order.first { isPerson || $0 != .agent }
      #expect(pane.received == [first?.rawValue] && pane.unread == 1)
      // A phone gives the answer.
      try pane.show(.working)
      #expect(pane.unread == 0)
    }
  }

  /// A phone can answer before the Mission sees the prompt. An older notification stays unread.
  @Test(arguments: [true, false])
  func theAnswerReadsOnlyTheReminderOfARun(isSeenFirst: Bool) throws {
    let pane = Pane(program: "/bin/cat")
    defer { pane.view.closeSurface() }
    pane.state.appendNotification(title: "Old", body: "", surfaceId: pane.view.id)
    try pane.show(.working)
    if isSeenFirst { try pane.show(.blocked) }
    pane.report(.run, at: .now)
    try pane.show(.blocked)
    #expect(pane.state.sendPromptKey("enter", in: pane.view.id) && pane.unread == 2)
    try pane.show(.working)
    #expect(pane.state.notifications.filter { !$0.isRead }.map(\.title) == ["Old"])
  }

  /// A run can report a prompt that Prowl never sees, so no end of it comes.
  @Test func anUnseenPromptDoesNotHideALaterReminder() throws {
    let pane = Pane()
    let now = Date.now
    pane.type("Go on")
    pane.pressReturn()
    try pane.show(.working)
    pane.report(.run, at: now)
    pane.report(.agent, at: now + 1)
    #expect(pane.received == ["Run"])
    pane.report(.agent, at: now + 6)
    try pane.show(.blocked)
    pane.report(.mission, at: now + 60)
    #expect(pane.received == ["Run", "Agent", "Mission"])
  }

  @Test func onlyThePromptOfARoleInAMissionIsOneReminder() throws {
    let pane = Pane()
    let now = Date.now
    try pane.show(.working)
    try pane.show(.blocked)
    pane.report(.mission, at: now)
    // A message of the run is not about the prompt.
    pane.report(.run, .message, at: now + 1)
    #expect(pane.received == ["Mission", "Run"])
    try pane.show(.working)
    #expect(pane.unread == 1)
    pane.role = nil
    pane.report(.run, at: now + 2)
    pane.report(.run, at: now + 3)
    #expect(pane.received.count == 4)
  }

  /// A phone answers a prompt with raw bytes, and no key press marks the pane as read.
  @Test(arguments: [true, false])
  func theAnswerReadsOnlyTheReminderOfThePrompt(isAgentFirst: Bool) throws {
    let pane = Pane()
    let now = Date.now
    pane.type("Go on")
    pane.pressReturn()
    pane.state.receiveNotification(title: "Old", body: "News", surfaceID: pane.view.id, at: now - 60)
    try pane.show(.working)
    if isAgentFirst { pane.state.receiveNotification(title: "Agent", body: "Ask", surfaceID: pane.view.id, at: now) }
    try pane.show(.blocked)
    pane.state.remindOfMissionPrompt(title: "Mission", body: "Prompt", surfaceID: pane.view.id, at: now + 1)
    #expect(pane.unread == 2 && pane.received.count == 2)
    #expect(pane.state.missionPrompts[pane.view.id]?.sent == pane.state.notifications.first?.id)
    // The agent repeats it.
    pane.state.receiveNotification(title: "Agent", body: "Ask", surfaceID: pane.view.id, at: now + 2)
    #expect(pane.received.count == 2)
    try pane.show(.working)
    #expect(pane.state.notifications.filter { !$0.isRead }.map(\.title) == ["Old"])
  }

  /// A phone chooses an option with key presses.
  @Test func aKeyOfAPhoneInAPromptReadsOnlyItsReminder() throws {
    let pane = Pane(program: "/bin/cat")
    defer { pane.view.closeSurface() }
    func press(_ key: String) { #expect(pane.state.sendPromptKey(key, in: pane.view.id)) }
    pane.state.appendNotification(title: "Old", body: "", surfaceId: pane.view.id)
    try pane.show(.working)
    try pane.show(.blocked)
    pane.state.remindOfMissionPrompt(title: "Mission", body: "Prompt", surfaceID: pane.view.id)
    press("down")
    press("enter")
    #expect(pane.unread == 2)
    try pane.show(.working)
    #expect(pane.state.notifications.filter { !$0.isRead }.map(\.title) == ["Old"])
    // Outside of a Mission nothing else reads the notification of the prompt.
    pane.role = nil
    pane.state.receiveNotification(title: "Agent", body: "Ask", surfaceID: pane.view.id)
    try pane.show(.blocked)
    press("enter")
    #expect(pane.unread == 0)
  }

  /// The mark of the worktree stays, but the number of the Dock can change.
  @Test func eachChangeOfTheUnreadNotificationsIsReported() {
    let pane = Pane()
    var reports = 0
    pane.state.onNotificationIndicatorChanged = { reports += 1 }
    let other = UUID()
    pane.state.appendNotification(title: "Prompt", body: "", surfaceId: pane.view.id)
    pane.state.appendNotification(title: "News", body: "", surfaceId: other)
    #expect(reports == 2)
    pane.state.markNotificationsRead(forSurfaceID: other)
    pane.state.markNotificationsRead(forSurfaceID: other)
    #expect(reports == 3)
  }

  private static func gateItem(_ surfaceID: UUID?) -> NeedsYouItem {
    var item = NeedsYouItem(
      id: UUID().uuidString, kind: .gate("review", isPrompt: true), time: .now, missionID: "m", agentID: "dev",
      task: nil, text: "It waits.")
    item.surfaceID = surfaceID
    return item
  }

  /// The Mission and the gate of the role report the same prompt.
  @Test(arguments: [true, false], [true, false])
  func theGateAndTheMissionGiveOneReminder(isGateFirst: Bool, isSeenFirst: Bool) throws {
    let pane = Pane()
    let now = Date.now
    try pane.show(.working)
    if isSeenFirst || !isGateFirst { try pane.show(.blocked) }
    if isGateFirst {
      #expect(pane.state.takeGateReminder(surfaceID: pane.view.id, stoppedAt: now, at: now))
      try pane.show(.blocked)
      pane.report(.mission, at: now + 1)
      #expect(pane.received.isEmpty)
    } else {
      pane.report(.mission, at: now)
      #expect(!pane.state.takeGateReminder(surfaceID: pane.view.id, stoppedAt: now, at: now + 1))
      #expect(pane.received == ["Mission"])
    }
    // The next prompt is a new reminder.
    try pane.show(.working)
    #expect(pane.unread == 0)
    try pane.show(.blocked)
    pane.report(.mission, at: now + 60)
    #expect(pane.received.count == (isGateFirst ? 1 : 2))
  }

  /// The person answered the prompt in a pause, and the gate still waits for Retry. The next prompt is a new reminder.
  @Test(arguments: [true, false], [1.0, 60])
  func theReminderAboutRetryDoesNotHideTheNextPrompt(hasReminder: Bool, seconds: Double) throws {
    let pane = Pane()
    let now = Date.now
    let stop = now - seconds
    try pane.show(.blocked)
    if hasReminder { pane.report(.mission, at: stop) }
    try pane.show(.working)
    #expect(pane.state.takeGateReminder(surfaceID: pane.view.id, stoppedAt: stop, at: now))
    try pane.show(.blocked)
    pane.report(.mission, at: now + 1)
    #expect(pane.received.count == (hasReminder ? 2 : 1))
    // While the prompt is there, an old stop is about the same prompt.
    #expect(!pane.state.takeGateReminder(surfaceID: pane.view.id, stoppedAt: stop, at: now + 2))
  }

  /// The item stays in the list, but only the first of two reminders reaches the person.
  @Test(arguments: [true, false])
  func theItemOfAGateSkipsAReminderThatThePersonGot(isPrompt: Bool) async throws {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let worktree = Worktree(
      id: "/tmp/repo/wt", name: "wt", detail: "", workingDirectory: URL(filePath: "/tmp/repo/wt"),
      repositoryRootURL: URL(filePath: "/tmp/repo"))
    let state = manager.state(for: worktree)
    let tabID = try #require(state.createTab())
    let surfaceID = try #require(state.focusedSurfaceId(in: tabID))
    state.surfaceAgentStates[surfaceID] = PaneAgentState(detectedAgent: .claude, state: .blocked)
    state.remindOfMissionPrompt(title: "Mission", body: "Prompt", surfaceID: surfaceID)
    var item = NeedsYouItem(
      id: "gate", kind: .gate("review", isPrompt: isPrompt), time: .now, missionID: "m", agentID: "dev", task: nil,
      text: "It waits.")
    item.surfaceID = surfaceID
    var events = manager.eventStream().makeAsyncIterator()
    manager.needsYou.changed([item], [item])
    while let event = await events.next() {
      guard case .needsYouChanged(let items, let new) = event else { continue }
      #expect(items == [item] && new == (isPrompt ? [] : [item]))
      break
    }
  }

  @Test func theDockCountsEachReminderOneTime() {
    let (first, second, other) = (UUID(), UUID(), UUID())
    func count(_ unread: [[UUID]], prompts: Set<UUID> = [], items: [UUID?] = []) -> Int {
      WorktreeTerminalManager.dockCount(
        unread: unread, promptNotices: prompts, prompts: prompts, openItems: items.map(Self.gateItem))
    }
    #expect(count([[], [other, second], [first]]) == 2)
    // An older notification of the same pane is a different reminder.
    #expect(count([[other]]) == 1 && count([[first, other]], prompts: [first]) == 2)
    // The notification about the prompt is read or not: the prompt is one reminder.
    #expect(count([[first]], prompts: [first]) == 1 && count([[]], prompts: [first]) == 1)
    #expect(count([[first, second]], prompts: [first, second]) == 2)
    #expect(count([[first, other], [second]], prompts: [first], items: [nil, nil, nil]) == 6)
    // The gate waits for the prompt in the same pane.
    #expect(count([[first]], prompts: [first, second], items: [first]) == 2)
    #expect(count([[]], items: [first]) == 1)
  }

  @Test func theDockDoesNotCountAnOldResult() {
    let item = Self.gateItem(nil)
    var old = item
    old.isQuiet = true
    func count(_ items: [NeedsYouItem]) -> Int {
      WorktreeTerminalManager.dockCount(unread: [], promptNotices: [], prompts: [], openItems: items)
    }
    #expect(count([old]) == 0 && count([old, item]) == 1)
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
