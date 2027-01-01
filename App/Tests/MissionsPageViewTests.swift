import AppKit
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import SwiftUI
import Testing

@testable import Prowl

/// The pages of the sidebar in a real window (docs-ai 103.045). The reducer tests do not see these failures.
@Suite(.dependencies)
@MainActor
struct MissionsPageViewTests {
  private static let size = CGSize(width: 260, height: 400)

  private func makeStore(missions ids: [String], page: SidebarPage = .missions) throws -> StoreOf<RepositoriesFeature> {
    let rows = try ids.map { id in
      MissionRow(
        id: id, name: id, worktreeID: "/tmp/repo/\(id)", summary: try #require(MissionSummary(MissionFacts())),
        leadPane: nil, agents: [.init(id: "\(id)-lead", name: "lead", state: .idle, pane: nil)])
    }
    var state = RepositoriesFeature.State()
    state.missions = .init(rows: rows)
    state.missions.select(page)
    return Store(initialState: state) { RepositoriesFeature() }
  }

  private func makeWindow(_ content: some View) -> NSWindow {
    let window = NSWindow(
      contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: content)
    return window
  }

  private func scrollView(in view: NSView?) -> NSScrollView? {
    guard let view else { return nil }
    return view as? NSScrollView ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
  }

  private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return false
  }

  private func page(_ store: StoreOf<RepositoriesFeature>) -> MissionsPageView {
    MissionsPageView(
      store: store, terminalManager: WorktreeTerminalManager(runtime: GhosttyRuntime()), bottomPadding: 0)
  }

  /// A row that reads an old copy of the state stays closed until something else draws the page.
  @Test func aRowOpensAndClosesAtOnce() async throws {
    let store = try makeStore(missions: ["a", "b"])
    let window = makeWindow(page(store))
    func height() -> CGFloat { scrollView(in: window.contentView)?.documentView?.frame.height ?? 0 }
    #expect(await eventually { height() > 0 })
    let closed = height()
    store.send(.missions(.chevronTapped("a")))
    #expect(await eventually { height() > closed })
    store.send(.missions(.chevronTapped("a")))
    #expect(await eventually { height() == closed })
  }

  @Test func recentlyClosedOpensAndClosesAtOnce() async throws {
    let worktree = MissionWorktree(id: "/r/w", path: "/r/w", root: "/r", branch: "w", created: nil)
    let mission = ClosedMission(id: "c", name: "c", worktree: worktree, sequence: 1, time: .now, reason: nil)
    let store = try withDependencies {
      $0[TerminalClient.self].closedMissions = { _ in .init(rows: [.init(mission: mission)]) }
    } operation: {
      try makeStore(missions: ["a"])
    }
    let window = makeWindow(page(store))
    func height() -> CGFloat { scrollView(in: window.contentView)?.documentView?.frame.height ?? 0 }
    #expect(await eventually { height() > 0 })
    let closed = height()
    store.send(.missions(.closed(.headerTapped)))
    // The title is there before the read ends, so the row itself must make the page longer.
    #expect(await eventually { height() > closed + 40 })
    store.send(.missions(.closed(.headerTapped)))
    #expect(await eventually { height() == closed })
  }

  private func result(
    in missionID: String, _ outcome: DispatchCompletionOutcome = .succeeded, id: String = "t"
  ) -> NeedsYouItem {
    NeedsYouItem(
      id: id, kind: .result(outcome), time: Date(timeIntervalSinceReferenceDate: 0), missionID: missionID,
      agentID: "lead", task: .init(id: id, assignment: 1, submission: 1), text: "Text", missionName: missionID,
      outcome: outcome)
  }

  private func makeNeedsYou(_ items: [NeedsYouItem]) -> StoreOf<NeedsYouFeature> {
    var state = NeedsYouFeature.State()
    state.items = items
    return Store(initialState: state) { NeedsYouFeature() }
  }

  /// The hotkeys of the sidebar are off for as long as the field has the focus, and never longer.
  @Test(arguments: ["escape", "button", "end", "close", "page"])
  func theFieldHasTheFocusUntilItGoesAway(_ end: String) async throws {
    let item = result(in: "a")
    let (store, needsYou) = (try makeStore(missions: ["a", "b"]), makeNeedsYou([item]))
    let window = makeWindow(page(store).environment(needsYou))
    var editor: NSTextView? { window.firstResponder as? NSTextView }
    store.send(.missions(.chevronTapped("a")))
    needsYou.send(.writingStarted(version: item.version))
    #expect(await eventually { store.missions.isWriting && editor != nil })
    editor?.insertText("Add a test", replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(await eventually { needsYou.drafts[item.version] == "Add a test" })

    switch end {
    case "escape": editor?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    case "button": needsYou.send(.writingEnded(version: item.version))
    case "end": needsYou.send(.itemsChanged([]))
    case "close": store.send(.missions(.chevronTapped("a")))
    default: window.contentView = nil
    }
    #expect(await eventually { !store.missions.isWriting })
    if end == "escape" { #expect(await eventually { needsYou.writing.isEmpty }) }
    // The text is never lost.
    #expect(needsYou.drafts[item.version] == "Add a test")
  }

  /// The menu command is off while the person writes, so AppKit gives its key to the field. There Command-Shift-Delete
  /// would delete the line, but Command-Delete is the usual key for that.
  @Test(arguments: [true, false]) func theKeyThatDeletesAWorktreeKeepsTheText(withShift: Bool) async throws {
    let item = result(in: "a")
    let (store, needsYou) = (try makeStore(missions: ["a"]), makeNeedsYou([item]))
    let window = makeWindow(page(store).environment(needsYou))
    var editor: NSTextView? { window.firstResponder as? NSTextView }
    store.send(.missions(.chevronTapped("a")))
    needsYou.send(.writingStarted(version: item.version))
    #expect(await eventually { store.missions.isWriting && editor != nil })
    editor?.insertText("Add a test", replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(await eventually { needsYou.drafts[item.version] == "Add a test" })
    let key = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: withShift ? [.command, .shift] : .command, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}",
        isARepeat: false, keyCode: 51))
    // As the app does: first the shortcuts, then the field.
    if !window.performKeyEquivalent(with: key) { window.sendEvent(key) }
    if withShift {
      try await Task.sleep(for: .milliseconds(200))
      #expect(needsYou.drafts[item.version] == "Add a test")
    } else {
      #expect(await eventually { needsYou.drafts[item.version] == nil })
    }
  }

  /// The second step of "Cancel Task" stays until the person answers it or closes the row.
  @Test func theRowAsksAgainBeforeItCancelsTheTask() async throws {
    let item = result(in: "a", .failed)
    let (store, needsYou) = (try makeStore(missions: ["a", "b"]), makeNeedsYou([item]))
    let window = makeWindow(page(store).environment(needsYou))
    func height() -> CGFloat { scrollView(in: window.contentView)?.documentView?.frame.height ?? 0 }
    store.send(.missions(.chevronTapped("a")))
    #expect(await eventually { height() > 0 })
    try await Task.sleep(for: .milliseconds(100))
    let before = height()
    needsYou.send(.rowAnswerTapped(.cancel, version: item.version))
    #expect(await eventually { height() > before })
    try await Task.sleep(for: .milliseconds(300))
    #expect(needsYou.confirming == [item.version])
    store.send(.missions(.chevronTapped("a")))
    #expect(await eventually { needsYou.confirming.isEmpty })
  }

  /// The popover gives the focus to its first field, so the answer to a later item would go to a different Mission.
  @Test func anAnswerFromTheRowGoesToItsItem() async throws {
    let items = [result(in: "a"), result(in: "b", id: "u")]
    let needsYou = makeNeedsYou(items)
    let window = makeWindow(
      ToolbarNotificationsPopoverView(
        groups: [], needsYou: needsYou, isPinned: true, onEdit: {}, onSelectNotification: { _, _ in },
        onDismissAll: {}))
    #expect(await eventually { scrollView(in: window.contentView) != nil })
    needsYou.send(.showTapped(version: items[1].version))
    #expect(await eventually { needsYou.shown == nil && window.firstResponder is NSTextView })
    (window.firstResponder as? NSTextView)?
      .insertText("Add a test", replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(await eventually { needsYou.drafts == [items[1].version: "Add a test"] })
  }

  @Test(arguments: [true, false])
  func openPaneClosesThePopoverOfTheBell(_ hasPane: Bool) async throws {
    let item = result(in: "a")
    let pane = AgentPane(worktreeID: "/tmp/wt", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    var state = NeedsYouFeature.State()
    state.items = [item]
    let needsYou = Store(initialState: state) {
      NeedsYouFeature()
    } withDependencies: {
      $0.terminalClient.agentPane = { _ in hasPane ? pane : nil }
    }
    let popovers = ToolbarPopoverCoordinator()
    let window = makeWindow(
      ToolbarNotificationsPopoverButton(
        groups: [], unseenWorktreeCount: 0, onSelectNotification: { _, _ in }, onDismissAll: {}
      )
      .environment(popovers)
      .environment(needsYou))
    window.contentView?.layoutSubtreeIfNeeded()
    popovers.showPinned(.notifications)
    await needsYou.send(.openPaneTapped(version: item.version)).finish()
    if hasPane {
      #expect(await eventually { popovers.presented == nil })
    } else {
      try await Task.sleep(for: .milliseconds(300))
      #expect(popovers.presented == .notifications)
    }
  }

  /// The text of the empty list is above the scroll view, and has the width of it.
  @Test func theEmptyListHasTheWidthOfThePage() async throws {
    let window = makeWindow(page(try makeStore(missions: [])))
    #expect(await eventually { scrollView(in: window.contentView)?.frame.width == Self.size.width })
  }

  /// No worktree is selected on the canvas, and its cards can be two tabs of one worktree.
  @Test func theFocusOnTheCanvasIsTheOneOfItsCard() throws {
    let root = URL(filePath: "/tmp/repo")
    let worktrees = ["one", "two"].map {
      Worktree(
        id: "/tmp/repo/\($0)", name: $0, detail: "", workingDirectory: root.appending(path: $0), repositoryRootURL: root
      )
    }
    let folder = Repository(
      id: "/tmp/plain", rootURL: URL(filePath: "/tmp/plain"), name: "plain", kind: .plain, worktrees: [])
    var state = RepositoriesFeature.State(repositories: [
      Repository(id: "/tmp/repo", rootURL: root, name: "repo", worktrees: .init(uniqueElements: worktrees)), folder,
    ])
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    func pane() -> UUID? { MissionsPageView.focusedPane(state: state, terminalManager: manager) }
    struct Card {
      let state: WorktreeTerminalState
      let tab: TerminalTabID
      let pane: UUID
    }
    var cards: [Card] = []
    for worktree in [worktrees[0], worktrees[0], worktrees[1], try #require(folder.terminalWorktree)] {
      let terminal = manager.state(for: worktree)
      let tab = try #require(terminal.createTab())
      cards.append(Card(state: terminal, tab: tab, pane: try #require(terminal.focusedSurfaceId(in: tab))))
    }

    state.selection = .canvas
    #expect(pane() == nil)
    for card in cards {
      card.state.tabManager.selectTab(card.tab)
      manager.canvasFocusedWorktreeID = card.state.worktreeID
      #expect(pane() == card.pane)
    }
    manager.canvasFocusedWorktreeID = nil
    #expect(pane() == nil)

    // The last card of the canvas is not the focus of the other views.
    manager.canvasFocusedWorktreeID = worktrees[1].id
    state.selection = .worktree(worktrees[0].id)
    #expect(pane() == cards[1].pane)
    state.selection = nil
    #expect(pane() == nil)
  }

  @Test(arguments: SidebarPage.allCases)
  func thePagerStartsOnTheSavedPageAndKeepsItForEachWidth(_ page: SidebarPage) async throws {
    let store = try makeStore(missions: [], page: page)
    let window = makeWindow(
      SidebarPager(store: store.scope(state: \.missions, action: \.missions)) {
        Color.red
      } missions: {
        Color.blue
      })
    func isOnPage() -> Bool {
      guard let clip = scrollView(in: window.contentView)?.contentView, clip.bounds.width == window.frame.width
      else { return false }
      return clip.bounds.minX == (page == .missions ? clip.bounds.width : 0)
    }
    #expect(await eventually(isOnPage))
    // The step from 220 to 320 is the one that the paging does not keep.
    for width in [220.0, 320, 260, 220, 320] {
      window.setContentSize(CGSize(width: width, height: Self.size.height))
      #expect(await eventually(isOnPage), "\(width)")
    }
    #expect(store.missions.selectedPage == page)
  }
}
