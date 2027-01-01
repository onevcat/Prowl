import Foundation
import GhosttyKit
import Testing

@testable import Prowl

/// `archiveCloseCheck` names each pane that the close confirmation protects, over each tab
/// and each split, so that an archive from the CLI protects what a close protects. The one
/// exception is an agent result that nobody saw: it is a warning (docs-ai 013.003).
@MainActor
struct TerminalCloseProtectedPanesTests {
  @Test func aWorktreeWithoutTerminalWorkHasNoProtectedPane() throws {
    let state = makeState()
    _ = try addTab(to: state, panes: 2)
    _ = try addTab(to: state, panes: 1)

    #expect(state.archiveCloseCheck() == TerminalUnattendedCloseCheck())
    #expect(makeState().archiveCloseCheck() == TerminalUnattendedCloseCheck())
  }

  /// The selected tab has no work. A tab that is not selected has a split with a command
  /// that runs for a long time, and a third tab has an agent that works.
  @Test func eachTabAndEachSplitIsChecked() throws {
    let state = makeState()
    let selected = try addTab(to: state, panes: 1)
    let background = try addTab(to: state, panes: 2)
    let agents = try addTab(to: state, panes: 2)
    state.tabManager.selectTab(selected.tabID)
    let command = background.surfaces[1]
    state.surfaceRunningStartedAtById[command.id] = Date().addingTimeInterval(-60)
    // A command that started now is not protected yet.
    state.surfaceRunningStartedAtById[background.surfaces[0].id] = Date()
    let agent = agents.surfaces[0]
    state.surfaceAgentStates[agent.id] = PaneAgentState(detectedAgent: .claude, state: .working, seen: true)
    // An agent that is idle is not protected.
    state.surfaceAgentStates[agents.surfaces[1].id] = PaneAgentState(detectedAgent: .codex, state: .idle, seen: true)

    let check = state.archiveCloseCheck()
    let protected = check.protectedPanes

    #expect(
      protected == [
        TerminalCloseProtectedPane(surfaceID: command.id, tabID: background.tabID, reasons: [.longRunningCommand]),
        TerminalCloseProtectedPane(surfaceID: agent.id, tabID: agents.tabID, reasons: [.agentActive]),
      ])
    // The same policy as the close confirmation of the whole worktree.
    let all = (selected.surfaces + background.surfaces + agents.surfaces).map(\.id)
    let decision = TerminalCloseConfirmationPolicy.decision(for: state.closeProtectionCandidates(surfaceIDs: all))
    #expect(decision.protectedPaneCount == protected.count)
    #expect(decision.reasons == Set(protected.flatMap(\.reasons)))
    #expect(check.unseenResultPanes.isEmpty)
  }

  /// An agent that is done, with a result that nobody viewed, does not stop the archive:
  /// `prowl read` and `prowl agents wait` do not mark a result as seen, so an orchestrator
  /// could never archive without `--force`. The check names the pane for a warning. An agent
  /// that works or waits still protects its pane, and the close confirmation is as before.
  @Test func anUnseenResultIsAWarningAndNotAProtection() throws {
    let state = makeState()
    let tab = try addTab(to: state, panes: 4)
    let (done, working, blocked, seenDone) = (tab.surfaces[0], tab.surfaces[1], tab.surfaces[2], tab.surfaces[3])
    state.surfaceAgentStates[done.id] = PaneAgentState(detectedAgent: .claude, state: .idle, seen: false)
    state.surfaceAgentStates[working.id] = PaneAgentState(detectedAgent: .codex, state: .working, seen: false)
    state.surfaceAgentStates[blocked.id] = PaneAgentState(detectedAgent: .claude, state: .blocked, seen: false)
    state.surfaceAgentStates[seenDone.id] = PaneAgentState(detectedAgent: .codex, state: .idle, seen: true)
    #expect(state.surfaceAgentStates[done.id]?.displayState == .done)

    let check = state.archiveCloseCheck()

    #expect(
      check.protectedPanes == [
        TerminalCloseProtectedPane(surfaceID: working.id, tabID: tab.tabID, reasons: [.agentActive]),
        TerminalCloseProtectedPane(surfaceID: blocked.id, tabID: tab.tabID, reasons: [.agentActive]),
      ])
    #expect(check.unseenResultPanes == [.init(surfaceID: done.id, tabID: tab.tabID)])
    // The close confirmation of the app still asks for the unseen result.
    let decision = TerminalCloseConfirmationPolicy.decision(
      for: state.closeProtectionCandidates(surfaceIDs: [done.id]))
    #expect(decision.reasons == [.agentActive])
  }

  /// Recent input protects a pane with an unseen result, so an archive without `--force`
  /// stops. With `--force` the archive closes the pane, so the check still names it for the
  /// `unseen_result` warning.
  @Test func anUnseenResultWithRecentInputIsProtectedAndAWarning() throws {
    let state = makeState()
    let tab = try addTab(to: state, panes: 1)
    let done = tab.surfaces[0]
    state.surfaceAgentStates[done.id] = PaneAgentState(detectedAgent: .claude, state: .idle, seen: false)
    done.recordEditingActivity()

    let check = state.archiveCloseCheck()

    #expect(
      check.protectedPanes == [
        TerminalCloseProtectedPane(surfaceID: done.id, tabID: tab.tabID, reasons: [.recentInput])
      ])
    #expect(check.unseenResultPanes == [.init(surfaceID: done.id, tabID: tab.tabID)])
  }

  /// A close from an agent looks only at what it closes: one pane, or each split of one tab.
  @Test func aCloseLooksOnlyAtItsTarget() throws {
    let state = makeState()
    let tab = try addTab(to: state, panes: 3)
    let other = try addTab(to: state, panes: 1)
    let (working, done, idle) = (tab.surfaces[0], tab.surfaces[1], tab.surfaces[2])
    for surface in [working, other.surfaces[0]] {
      state.surfaceAgentStates[surface.id] = PaneAgentState(detectedAgent: .codex, state: .working, seen: true)
    }
    state.surfaceAgentStates[done.id] = PaneAgentState(detectedAgent: .claude, state: .idle, seen: false)

    let all = state.unattendedCloseCheck(of: [tab.tabID])
    #expect(all.protectedPanes.map(\.surfaceID) == [working.id])
    #expect(all.unseenResultPanes.map(\.surfaceID) == [done.id])
    let one = state.unattendedCloseCheck(of: [tab.tabID], pane: done.id)
    #expect(one.protectedPanes.isEmpty && one.unseenResultPanes.map(\.surfaceID) == [done.id])
    #expect(state.unattendedCloseCheck(of: [tab.tabID], pane: idle.id) == TerminalUnattendedCloseCheck())
  }

  /// Only the person gets this question: an agent and the CLI have their own rules for a close.
  @Test func anUnansweredQuestionStopsOnlyACloseOfThePerson() throws {
    let state = makeState()
    let tab = try addTab(to: state, panes: 2)
    let asking = tab.surfaces[0].id
    state.coordinatorQuestions = { $0 == asking ? .init(count: 1, keepsRow: false) : nil }

    let content = state.closeConfirmationContent(surfaceIDs: [asking], mode: .prompt(.pane))
    #expect(content?.informativeText.contains("1 question without an answer") == true)
    #expect(state.closeConfirmationContent(surfaceIDs: tab.surfaces.map(\.id), mode: .prompt(.tab)) != nil)
    #expect(state.closeConfirmationContent(surfaceIDs: [tab.surfaces[1].id], mode: .prompt(.pane)) == nil)
    #expect(state.closeConfirmationContent(surfaceIDs: [asking], mode: .skip) == nil)
    #expect(state.archiveCloseCheck() == TerminalUnattendedCloseCheck())
  }

  private struct Tab {
    let tabID: TerminalTabID
    let surfaces: [GhosttySurfaceView]
  }

  private func makeState() -> WorktreeTerminalState {
    WorktreeTerminalState(
      runtime: GhosttyRuntime(),
      worktree: Worktree(
        id: "/tmp/repo/wt-1",
        name: "wt-1",
        detail: "",
        workingDirectory: URL(fileURLWithPath: "/tmp/repo/wt-1"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")
      )
    )
  }

  /// A tab with `panes` panes in one split.
  private func addTab(to state: WorktreeTerminalState, panes: Int) throws -> Tab {
    let surfaces = (0..<panes).map { _ in
      GhosttySurfaceView(
        runtime: state.runtime,
        workingDirectory: state.worktree.localURL!,
        fontSize: nil,
        context: GHOSTTY_SURFACE_CONTEXT_TAB,
        skipsSurfaceCreationForTesting: true
      )
    }
    let tabID = state.tabManager.createTab(title: "tab", icon: nil)
    var tree = SplitTree<GhosttySurfaceView>(view: surfaces[0])
    for (previous, surface) in zip(surfaces, surfaces.dropFirst()) {
      tree = try tree.inserting(view: surface, at: previous, direction: .right)
    }
    for surface in surfaces {
      state.surfaces[surface.id] = surface
    }
    state.trees[tabID] = tree
    state.focusedSurfaceIdByTab[tabID] = surfaces[0].id
    return Tab(tabID: tabID, surfaces: surfaces)
  }
}
