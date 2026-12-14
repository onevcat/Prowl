import AppKit
import ConcurrencyExtras
import Testing

@testable import Prowl

@MainActor
struct SplitTreeTests {
  @Test func activeSurfaceTracksClickAndGotoSplitPaths() throws {
    let state = makeWorktreeTerminalState()
    let tabId = try #require(state.createTab())
    let firstID = try #require(state.focusedSurfaceId(in: tabId))
    let first = try #require(state.surfaceView(for: firstID))

    #expect(state.performSplitAction(.newSplit(direction: .right), for: firstID))
    let secondID = try #require(state.focusedSurfaceId(in: tabId))
    let second = try #require(state.surfaceView(for: secondID))

    var emissions: [UUID] = []
    state.onFocusChanged = { emissions.append($0) }

    #expect(state.activeSurfaceID(for: tabId) == second.id)

    first.onFocusChange?(true)
    #expect(state.activeSurfaceID(for: tabId) == first.id)

    first.onFocusChange?(true)
    #expect(state.activeSurfaceID(for: tabId) == first.id)

    #expect(state.performSplitAction(.gotoSplit(direction: .next), for: first.id))
    #expect(state.activeSurfaceID(for: tabId) == second.id)

    #expect(state.focusSurface(id: second.id))
    #expect(state.activeSurfaceID(for: tabId) == second.id)

    second.onFocusChange?(false)
    #expect(state.activeSurfaceID(for: tabId) == second.id)

    #expect(emissions == [first.id, second.id])
  }

  @Test func closeOperationRemovesThePaneLikeTheTabBarCloseButton() throws {
    let state = makeWorktreeTerminalState()
    let tabId = try #require(state.createTab())
    let firstID = try #require(state.focusedSurfaceId(in: tabId))
    #expect(state.performSplitAction(.newSplit(direction: .right), for: firstID))
    let secondID = try #require(state.focusedSurfaceId(in: tabId))
    #expect(secondID != firstID)

    state.performSplitOperation(.close(surfaceId: secondID), in: tabId)

    #expect(state.splitTree(for: tabId).leaves().map(\.id) == [firstID])
    #expect(state.surfaceView(for: secondID) == nil)
    #expect(state.focusedSurfaceId(in: tabId) == firstID)
    #expect(state.tabManager.tabs.count == 1)

    // Closing a pane that is already gone changes nothing.
    state.performSplitOperation(.close(surfaceId: secondID), in: tabId)
    #expect(state.splitTree(for: tabId).leaves().map(\.id) == [firstID])
  }

  @Test func explicitAnchorSplitDoesNotUseTheFocusedSurface() throws {
    let state = makeWorktreeTerminalState()
    let tabID = try #require(state.createTab())
    let anchorID = try #require(state.focusedSurfaceId(in: tabID))

    #expect(state.performSplitAction(.newSplit(direction: .right), for: anchorID))
    let previouslyFocusedID = try #require(state.focusedSurfaceId(in: tabID))
    #expect(previouslyFocusedID != anchorID)

    let createdID = try state.createSplit(
      of: anchorID,
      direction: .left,
      initialInput: nil,
      additionalEnvironment: [:],
      focusing: true
    ).get()

    #expect(state.trees[tabID]?.leaves().map(\.id) == [createdID, anchorID, previouslyFocusedID])
    #expect(state.focusedSurfaceId(in: tabID) == createdID)
  }

  @Test func explicitAnchorSplitCanPreserveFocus() throws {
    let state = makeWorktreeTerminalState()
    let tabID = try #require(state.createTab())
    let anchorID = try #require(state.focusedSurfaceId(in: tabID))

    #expect(state.performSplitAction(.newSplit(direction: .right), for: anchorID))
    let focusedID = try #require(state.focusedSurfaceId(in: tabID))

    _ = try state.createSplit(
      of: anchorID,
      direction: .left,
      initialInput: nil,
      additionalEnvironment: [:],
      focusing: false
    ).get()

    #expect(state.focusedSurfaceId(in: tabID) == focusedID)
  }

  @Test func explicitAnchorSplitReportsMissingAnchor() throws {
    let state = makeWorktreeTerminalState()
    _ = try #require(state.createTab())
    let missingID = UUID()

    switch state.createSplit(
      of: missingID,
      direction: .right,
      initialInput: nil,
      additionalEnvironment: [:],
      focusing: true
    ) {
    case .success:
      Issue.record("Expected the split to reject an unknown anchor")
    case .failure(let error):
      #expect(error == .anchorNotFound(missingID))
    }
  }

  @Test func focusTargetAfterClosingUsesNextForLeftmostLeaf() throws {
    let first = SplitTreeTestView()
    let second = SplitTreeTestView()
    let third = SplitTreeTestView()

    let tree = try SplitTree(view: first)
      .inserting(view: second, at: first, direction: .right)
      .inserting(view: third, at: second, direction: .right)

    let node = try #require(tree.find(id: first.id))
    #expect(tree.focusTargetAfterClosing(node) === second)
  }

  @Test func focusTargetAfterClosingUsesPreviousForNonLeftmostLeaf() throws {
    let first = SplitTreeTestView()
    let second = SplitTreeTestView()
    let third = SplitTreeTestView()

    let tree = try SplitTree(view: first)
      .inserting(view: second, at: first, direction: .right)
      .inserting(view: third, at: second, direction: .right)

    let node = try #require(tree.find(id: third.id))
    #expect(tree.focusTargetAfterClosing(node) === second)
  }

  @Test func visibleLeavesOnlyReturnZoomedPane() throws {
    let first = SplitTreeTestView()
    let second = SplitTreeTestView()

    let tree = try SplitTree(view: first)
      .inserting(view: second, at: first, direction: .right)

    let zoomed = tree.settingZoomed(tree.find(id: second.id))
    let visibleLeaves = zoomed.visibleLeaves()

    #expect(visibleLeaves.count == 1)
    #expect(visibleLeaves.first === second)
  }

  @Test(arguments: [nil, GhosttySurfaceState.SearchFocusRequest.find])
  func splitZoomKeepsFocusInTheTargetSearchField(
    pendingRequest: GhosttySurfaceState.SearchFocusRequest?
  ) async throws {
    let state = makeWorktreeTerminalState()
    let tabID = try #require(state.createTab())
    let firstID = try #require(state.focusedSurfaceId(in: tabID))
    #expect(state.performSplitAction(.newSplit(direction: .right), for: firstID))
    let targetID = try #require(state.focusedSurfaceId(in: tabID))
    let target = try #require(state.surfaceView(for: targetID))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
      styleMask: [.titled], backing: .buffered, defer: true
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView?.addSubview(target)
    target.bridge.state.searchNeedle = "query"
    let field = GhosttySearchField.SearchField(frame: NSRect(x: 0, y: 40, width: 180, height: 24))
    field.owner = target.bridge.state
    field.stringValue = "query"
    window.contentView?.addSubview(field)
    try #require(window.makeFirstResponder(field))
    let editor = try #require(field.currentEditor() as? NSTextView)
    let selection = NSRange(location: 1, length: 2)
    editor.setSelectedRange(selection)
    if let pendingRequest {
      switch pendingRequest {
      case .find:
        target.bridge.state.transitionSearchFocus(.findRequested)
      case .restore:
        target.bridge.state.transitionSearchFocus(.restoreRequested)
      }
    }

    #expect(state.performSplitAction(.toggleSplitZoom, for: targetID))
    #expect(target.bridge.state.searchFocusRequest == (pendingRequest ?? .restore))
    // SwiftUI updates the Find field after the layout change.
    field.takePendingFocus(for: pendingRequest ?? .restore)
    await Task.megaYield()

    #expect(window.firstResponder === editor)
    #expect(editor.selectedRange() == (pendingRequest == .find ? NSRange(location: 0, length: 5) : selection))
    #expect(target.bridge.state.searchFocusRequest == nil)
    #expect(state.activeSurfaceID(for: tabID) == targetID)
    #expect(state.splitTree(for: tabID).zoomed == state.splitTree(for: tabID).find(id: targetID))
  }

  @Test func splitZoomDoesNotRequestSearchFocusWhenItsFieldIsNotFocused() async throws {
    let state = makeWorktreeTerminalState()
    let tabID = try #require(state.createTab())
    let firstID = try #require(state.focusedSurfaceId(in: tabID))
    #expect(state.performSplitAction(.newSplit(direction: .right), for: firstID))
    let targetID = try #require(state.focusedSurfaceId(in: tabID))
    let target = try #require(state.surfaceView(for: targetID))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
      styleMask: [.titled], backing: .buffered, defer: true
    )
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView?.addSubview(target)
    target.bridge.state.searchNeedle = "query"
    let field = GhosttySearchField.SearchField(frame: NSRect(x: 0, y: 40, width: 180, height: 24))
    field.owner = target.bridge.state
    window.contentView?.addSubview(field)

    #expect(state.performSplitAction(.toggleSplitZoom, for: targetID))
    await Task.megaYield()

    #expect(target.bridge.state.searchFocusRequest == nil)
    #expect(state.activeSurfaceID(for: tabID) == targetID)
  }

  private func makeWorktreeTerminalState() -> WorktreeTerminalState {
    WorktreeTerminalState(
      runtime: GhosttyRuntime(),
      worktree: Worktree(
        id: "/tmp/repo/wt-1",
        name: "wt-1",
        detail: "",
        workingDirectory: URL(fileURLWithPath: "/tmp/repo/wt-1"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp/repo")
      ),
      skipsSurfaceCreationForTesting: true
    )
  }
}

private final class SplitTreeTestView: NSView, Identifiable {
  let id = UUID()
}
