import AppKit
import GhosttyKit
import Testing

@testable import Prowl

/// Serialized: the gate is app-global, and the suspending tests hold it across a suspension.
@MainActor
@Suite(.serialized)
struct TerminalCloseConfirmationGateTests {
  @Test func runExecutesWhenGateIsFree() {
    let result = TerminalCloseConfirmationGate.run { true }
    #expect(result == true)
    #expect(TerminalCloseConfirmationGate.isPresenting == false)
  }

  @Test func nestedRunIsDropped() {
    var nestedResult: Bool? = false
    let outer = TerminalCloseConfirmationGate.run { () -> Bool in
      #expect(TerminalCloseConfirmationGate.isPresenting)
      nestedResult = TerminalCloseConfirmationGate.run { true }
      return true
    }
    #expect(outer == true)
    #expect(nestedResult == nil)
  }

  @Test func gateIsReleasedAfterRun() {
    _ = TerminalCloseConfirmationGate.run { true }
    let second = TerminalCloseConfirmationGate.run { false }
    #expect(second == false)
  }

  @Test func gateStaysHeldWhileASuspendingConfirmationWaits() async {
    let prompt = PendingPrompt()
    let outer = Task { @MainActor in
      await TerminalCloseConfirmationGate.runSuspending { await prompt.ask() }
    }
    await prompt.waitUntilShown()

    #expect(TerminalCloseConfirmationGate.isPresenting)
    #expect(TerminalCloseConfirmationGate.run { true } == nil)
    #expect(await TerminalCloseConfirmationGate.runSuspending { true } == nil)

    prompt.answer(true)
    #expect(await outer.value == true)
    #expect(TerminalCloseConfirmationGate.isPresenting == false)
  }

  // MARK: - Closes that suspend for the confirmation (the CLI socket)

  @Test func suspendingCloseLeavesTheMainActorFreeAndKeepsThePaneOnCancel() async {
    let (state, surface) = makeStateWithProtectedSurface()
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    let close = Task { @MainActor in await state.closeSurfaceSuspendingForConfirmation(id: surface.id) }
    await prompt.waitUntilShown()
    // The test body runs here, on the main actor, while the close waits.
    #expect(state.surfaces[surface.id] != nil)

    prompt.answer(false)
    #expect(await close.value == false)
    #expect(state.surfaces[surface.id] != nil)
  }

  @Test func suspendingCloseClosesThePaneOnceConfirmed() async {
    let (state, surface) = makeStateWithProtectedSurface()
    var shown: [TerminalCloseConfirmationAlert.Content] = []
    state.presentSuspendingCloseConfirmation = { content in
      shown.append(content)
      return true
    }

    #expect(await state.closeSurfaceSuspendingForConfirmation(id: surface.id))
    #expect(state.surfaces[surface.id] == nil)
    #expect(shown.map(\.messageText) == ["Close Terminal Pane?"])
    #expect(shown.map(\.confirmButtonTitle) == ["Close Pane"])
  }

  @Test func suspendingCloseFailsWhenThePaneWentAwayDuringTheConfirmation() async {
    let (state, surface) = makeStateWithProtectedSurface()
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    let close = Task { @MainActor in await state.closeSurfaceSuspendingForConfirmation(id: surface.id) }
    await prompt.waitUntilShown()
    #expect(state.closeSurface(id: surface.id, confirmation: .skip))

    prompt.answer(true)
    #expect(await close.value == false)
  }

  @Test func suspendingCloseDoesNotAskWhenForcedOrUnprotected() async {
    let (state, surface) = makeStateWithProtectedSurface()
    state.presentSuspendingCloseConfirmation = { _ in
      Issue.record("A forced close must not ask")
      return false
    }
    #expect(await state.closeSurfaceSuspendingForConfirmation(id: surface.id, confirmation: .skip))
    #expect(state.surfaces[surface.id] == nil)
    #expect(await state.closeSurfaceSuspendingForConfirmation(id: surface.id) == false)
  }

  @Test func secondProtectedCloseIsCancelledWhileAConfirmationWaits() async {
    let (state, surface) = makeStateWithProtectedSurface()
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    let first = Task { @MainActor in await state.closeSurfaceSuspendingForConfirmation(id: surface.id) }
    await prompt.waitUntilShown()
    #expect(await state.closeSurfaceSuspendingForConfirmation(id: surface.id) == false)
    #expect(state.closeSurface(id: surface.id) == false)
    #expect(state.surfaces[surface.id] != nil)

    prompt.answer(false)
    #expect(await first.value == false)
  }

  @Test func suspendingTabCloseClosesTheTabWhenItsPanesDidNotChange() async throws {
    let fixture = try makeStateWithProtectedTab()
    let (state, tab) = (fixture.state, fixture.tab)
    state.presentSuspendingCloseConfirmation = { _ in true }

    #expect(await state.closeTabSuspendingForConfirmation(tab, confirmation: .prompt(.tab)))
    #expect(state.tabManager.tabs.isEmpty)
  }

  @Test func suspendingTabCloseKeepsEverythingWhenAPaneWasAddedDuringTheConfirmation() async throws {
    let fixture = try makeStateWithProtectedTab()
    let (state, tab) = (fixture.state, fixture.tab)
    let protected = fixture.pane
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    let close = Task { @MainActor in
      await state.closeTabSuspendingForConfirmation(tab, confirmation: .prompt(.tab))
    }
    await prompt.waitUntilShown()
    let added = try state.createSplit(of: protected, direction: .right, initialInput: nil).get()

    prompt.answer(true)
    #expect(await close.value == false)
    #expect(state.tabManager.tabs.map(\.id) == [tab])
    #expect(Set(state.splitTree(for: tab).leaves().map(\.id)) == [protected, added])
  }

  @Test func suspendingTabCloseFailsWhenTheTabWentAwayDuringTheConfirmation() async throws {
    let fixture = try makeStateWithProtectedTab()
    let (state, tab) = (fixture.state, fixture.tab)
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    let close = Task { @MainActor in
      await state.closeTabSuspendingForConfirmation(tab, confirmation: .prompt(.tab))
    }
    await prompt.waitUntilShown()
    #expect(state.closeTab(tab, confirmation: .skip))

    prompt.answer(true)
    #expect(await close.value == false)
  }

  // MARK: - Requests from a menu item, a palette command, or Ghostty

  /// Each request returns before the answer: it can come from a main-actor job, and that job must end.
  @Test(arguments: Request.allCases, [true, false])
  func aRequestDoesNotWaitForTheAnswer(_ request: Request, confirmed: Bool) async throws {
    let fixture = try makeStateWithProtectedTab()
    let (state, tab) = (fixture.state, fixture.tab)
    let other = try #require(state.createTab())
    if request.closesTheOtherTab { state.tabManager.reorderTabs([other, tab]) } else { state.selectTab(tab) }
    let sender = request.closesTheOtherTab ? other : tab
    let view = try #require(state.focusedSurfaceId(in: sender).flatMap { state.surfaceView(for: $0) })
    let prompt = PendingPrompt()
    var title: String?
    state.presentSuspendingCloseConfirmation = { content in
      title = content.messageText
      return await prompt.ask()
    }

    request.send(to: state, view: view)
    await prompt.waitUntilShown()
    #expect(title == request.title)
    #expect(state.surfaces[fixture.pane] != nil)

    prompt.answer(confirmed)
    while TerminalCloseConfirmationGate.isPresenting { await Task.yield() }
    await Task.yield()
    #expect(state.tabManager.tabs.contains { $0.id == tab } != confirmed)
    #expect(state.tabManager.tabs.contains { $0.id == other })
  }

  @Test func aRequestKeepsAllItsTabsWhenOneOfThemGetsAPaneDuringThePrompt() async throws {
    let fixture = try makeStateWithProtectedTab()
    let state = fixture.state
    let second = try #require(state.createTab())
    let sender = try #require(state.createTab())
    let secondPane = try #require(state.focusedSurfaceId(in: second))
    let view = try #require(state.focusedSurfaceId(in: sender).flatMap { state.surfaceView(for: $0) })
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    Request.ghosttyOtherTabs.send(to: state, view: view)
    await prompt.waitUntilShown()
    let added = try state.createSplit(of: secondPane, direction: .right, initialInput: nil).get()

    prompt.answer(true)
    while TerminalCloseConfirmationGate.isPresenting { await Task.yield() }
    await Task.yield()
    #expect(state.tabManager.tabs.map(\.id) == [fixture.tab, second, sender])
    #expect(Set(state.splitTree(for: second).leaves().map(\.id)) == [secondPane, added])
  }

  /// An archive or a removal of the worktree clears its state, but the request still holds that state.
  @Test(arguments: Request.allCases)
  func aRequestDoesNothingWhenItsWorktreeWentAwayDuringThePrompt(_ request: Request) async throws {
    let fixture = try makeStateWithProtectedTab()
    let (state, tab) = (fixture.state, fixture.tab)
    let other = try #require(state.createTab())
    if request.closesTheOtherTab { state.tabManager.reorderTabs([other, tab]) } else { state.selectTab(tab) }
    let sender = request.closesTheOtherTab ? other : tab
    let view = try #require(state.focusedSurfaceId(in: sender).flatMap { state.surfaceView(for: $0) })
    let prompt = PendingPrompt()
    state.presentSuspendingCloseConfirmation = { _ in await prompt.ask() }

    request.send(to: state, view: view)
    await prompt.waitUntilShown()
    state.closeAllSurfaces()
    state.onTabClosed = { Issue.record("The tab went away before the answer") }
    state.onCloseRecorded = { _ in Issue.record("Nothing is left to restore") }

    prompt.answer(true)
    while TerminalCloseConfirmationGate.isPresenting { await Task.yield() }
    await Task.yield()
    #expect(state.tabManager.tabs.isEmpty)
    #expect(state.surfaces.isEmpty)
  }

  @Test func aRequestWithNoPromptClosesAtOnce() throws {
    let fixture = try makeStateWithProtectedTab()
    let state = fixture.state
    state.presentSuspendingCloseConfirmation = { _ in
      Issue.record("Nothing here is protected")
      return false
    }
    let idle = try #require(state.createTab())
    state.selectTab(idle)
    #expect(state.closeFocusedTab())
    #expect(state.tabManager.tabs.map(\.id) == [fixture.tab])
  }

  enum Request: CaseIterable {
    case focusedTab, ghosttySurface, ghosttyTab, ghosttyOtherTabs, ghosttyTabsToRight

    var closesTheOtherTab: Bool { self == .ghosttyOtherTabs || self == .ghosttyTabsToRight }

    var title: String {
      switch self {
      case .ghosttySurface: "Close Terminal Pane?"
      default: "Close Terminal Tab?"
      }
    }

    @MainActor
    func send(to state: WorktreeTerminalState, view: GhosttySurfaceView) {
      switch self {
      case .focusedTab: state.closeFocusedTab()
      case .ghosttySurface: view.bridge.closeSurface(processAlive: true)
      case .ghosttyTab: _ = view.bridge.onCloseTab?(GHOSTTY_ACTION_CLOSE_TAB_MODE_THIS)
      case .ghosttyOtherTabs: _ = view.bridge.onCloseTab?(GHOSTTY_ACTION_CLOSE_TAB_MODE_OTHER)
      case .ghosttyTabsToRight: _ = view.bridge.onCloseTab?(GHOSTTY_ACTION_CLOSE_TAB_MODE_RIGHT)
      }
    }
  }

  /// A tab whose only pane has marked text, so closing the tab asks first.
  private func makeStateWithProtectedTab() throws -> ProtectedTab {
    let state = WorktreeTerminalState(
      runtime: GhosttyRuntime(),
      worktree: Worktree(
        id: "/tmp/close-test", name: "close-test", detail: "",
        workingDirectory: URL(fileURLWithPath: "/tmp/close-test"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp")
      ),
      skipsSurfaceCreationForTesting: true
    )
    let tab = try #require(state.createTab())
    let surfaceID = try #require(state.focusedSurfaceId(in: tab))
    let surface = try #require(state.surfaceView(for: surfaceID))
    surface.setMarkedText("draft", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange())
    return ProtectedTab(state: state, tab: tab, pane: surfaceID)
  }

  private struct ProtectedTab {
    let state: WorktreeTerminalState
    let tab: TerminalTabID
    let pane: UUID
  }

  /// A pane with marked text is protected, so closing it asks first.
  private func makeStateWithProtectedSurface() -> (WorktreeTerminalState, GhosttySurfaceView) {
    let runtime = GhosttyRuntime()
    let surface = GhosttySurfaceView(
      runtime: runtime, workingDirectory: nil, context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    let state = WorktreeTerminalState(
      runtime: runtime,
      worktree: Worktree(
        id: "/tmp/close-test", name: "close-test", detail: "",
        workingDirectory: URL(fileURLWithPath: "/tmp/close-test"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp")
      ),
      skipsSurfaceCreationForTesting: true
    )
    state.surfaces[surface.id] = surface
    surface.setMarkedText("draft", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange())
    return (state, surface)
  }
}

/// A confirmation that stays open until the test answers it.
@MainActor
private final class PendingPrompt {
  private let shown = AsyncStream<Void>.makeStream()
  private let answers = AsyncStream<Bool>.makeStream()

  func ask() async -> Bool {
    shown.continuation.yield()
    for await answer in answers.stream {
      return answer
    }
    return false
  }

  func waitUntilShown() async {
    for await _ in shown.stream {
      return
    }
  }

  func answer(_ confirmed: Bool) {
    answers.continuation.yield(confirmed)
  }
}
