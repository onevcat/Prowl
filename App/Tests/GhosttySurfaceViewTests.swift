import AppKit
import Clocks
import ConcurrencyExtras
import Foundation
import GhosttyKit
import Testing

@testable import Prowl

@MainActor
struct GhosttySurfaceViewTests {
  private func makeFocusTestWindow() -> NSWindow {
    NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
  }

  private func makeFocusTestSurface(runtime: GhosttyRuntime) -> GhosttySurfaceView {
    GhosttySurfaceView(
      runtime: runtime, workingDirectory: nil, context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
  }

  @Test func aPaneKeepsTheAgentThatMadeIt() {
    let runtime = GhosttyRuntime()
    let maker = PaneMaker(surfaceID: UUID(), agentID: "agent")
    let made = PaneMaker.$current.withValue(maker) { makeFocusTestSurface(runtime: runtime) }
    #expect(made.maker == maker)
    #expect(makeFocusTestSurface(runtime: runtime).maker == nil)
  }

  @Test func newerFocusRequestCancelsAnOlderRequestThatIsStillRetrying() async {
    let runtime = GhosttyRuntime()
    let clock = TestClock()
    let requests = GhosttySurfaceView.FocusRequests()
    let window = makeFocusTestWindow()
    let stale = makeFocusTestSurface(runtime: runtime)
    let latest = makeFocusTestSurface(runtime: runtime)
    window.contentView?.addSubview(latest)

    GhosttySurfaceView.moveFocus(to: stale, clock: clock, requests: requests)
    await Task.megaYield()
    GhosttySurfaceView.moveFocus(to: latest, clock: clock, requests: requests)
    await Task.megaYield()
    #expect(window.firstResponder === latest)

    window.contentView?.addSubview(stale)
    await clock.advance(by: .seconds(2))
    await Task.megaYield()

    #expect(window.firstResponder === latest)
  }

  @Test func focusRequestRetriesUntilTheSurfaceHasAWindow() async {
    let runtime = GhosttyRuntime()
    let clock = TestClock()
    let requests = GhosttySurfaceView.FocusRequests()
    let window = makeFocusTestWindow()
    let surface = makeFocusTestSurface(runtime: runtime)

    GhosttySurfaceView.moveFocus(to: surface, clock: clock, requests: requests)
    await Task.megaYield()
    #expect(window.firstResponder !== surface)

    window.contentView?.addSubview(surface)
    await clock.advance(by: .seconds(2))
    await Task.megaYield()

    #expect(window.firstResponder === surface)
  }

  @Test func editingAndCompositionAreLocalToEachSurface() {
    let runtime = GhosttyRuntime()
    let edited = GhosttySurfaceView(
      runtime: runtime, workingDirectory: nil, context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    let sibling = GhosttySurfaceView(
      runtime: runtime, workingDirectory: nil, context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    let state = WorktreeTerminalState(
      runtime: runtime,
      worktree: Worktree(
        id: "/tmp/input-test", name: "input-test", detail: "",
        workingDirectory: URL(fileURLWithPath: "/tmp/input-test"),
        repositoryRootURL: URL(fileURLWithPath: "/tmp")
      ),
      skipsSurfaceCreationForTesting: true
    )
    state.surfaces[edited.id] = edited
    state.surfaces[sibling.id] = sibling
    #expect(edited.lastEditingAt == nil)
    edited.setMarkedText("draft", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange())
    #expect(edited.hasMarkedText())
    #expect(edited.lastEditingAt != nil)
    #expect(sibling.lastEditingAt == nil)
    #expect(!sibling.hasMarkedText())
    let candidates = state.closeProtectionCandidates(surfaceIDs: [edited.id, sibling.id])
    #expect(candidates[0].hasMarkedText)
    #expect(candidates[0].editingAge != nil)
    #expect(candidates[1].editingAge == nil)
    #expect(TerminalCloseConfirmationPolicy.decision(for: candidates).protectedPaneCount == 1)
    edited.unmarkText()
    #expect(!edited.hasMarkedText())
    #expect(edited.lastEditingAt != nil)
  }

  @Test func mainMenuExactMatchRejectsShiftVariantOfCommandComma() throws {
    let menu = NSMenu()
    let item = NSMenuItem(title: "Settings", action: nil, keyEquivalent: ",")
    item.keyEquivalentModifierMask = [.command]
    menu.addItem(item)

    let event = try makeKeyEvent(
      characters: "<",
      charactersIgnoringModifiers: ",",
      modifiers: [.command, .shift],
      keyCode: 43
    )

    #expect(!GhosttySurfaceView.mainMenuHasMatchingItem(for: event, in: menu))
  }

  @Test func mainMenuExactMatchAcceptsExactCommandComma() throws {
    let menu = NSMenu()
    let item = NSMenuItem(title: "Settings", action: nil, keyEquivalent: ",")
    item.keyEquivalentModifierMask = [.command]
    menu.addItem(item)

    let event = try makeKeyEvent(
      characters: ",",
      charactersIgnoringModifiers: ",",
      modifiers: [.command],
      keyCode: 43
    )

    #expect(GhosttySurfaceView.mainMenuHasMatchingItem(for: event, in: menu))
  }

  @Test func mainMenuExactMatchAcceptsShiftedSymbolKeyEquivalent() throws {
    let menu = NSMenu()
    let item = NSMenuItem(title: "Help", action: nil, keyEquivalent: "?")
    item.keyEquivalentModifierMask = [.command]
    menu.addItem(item)

    let event = try makeKeyEvent(
      characters: "?",
      charactersIgnoringModifiers: "/",
      modifiers: [.command, .shift],
      keyCode: 44
    )

    #expect(GhosttySurfaceView.mainMenuHasMatchingItem(for: event, in: menu))
  }

  @Test func mainMenuExactMatchRejectsUnshiftedVariantOfShiftedSymbolKeyEquivalent() throws {
    let menu = NSMenu()
    let item = NSMenuItem(title: "Help", action: nil, keyEquivalent: "?")
    item.keyEquivalentModifierMask = [.command]
    menu.addItem(item)

    let event = try makeKeyEvent(
      characters: "/",
      charactersIgnoringModifiers: "/",
      modifiers: [.command],
      keyCode: 44
    )

    #expect(!GhosttySurfaceView.mainMenuHasMatchingItem(for: event, in: menu))
  }

  @Test func mainMenuExactMatchFindsSubmenuItems() throws {
    let menu = NSMenu()
    let parent = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    let item = NSMenuItem(title: "Show Diff", action: nil, keyEquivalent: "y")
    item.keyEquivalentModifierMask = [.command, .shift]
    submenu.addItem(item)
    parent.submenu = submenu
    menu.addItem(parent)

    let event = try makeKeyEvent(
      characters: "Y",
      charactersIgnoringModifiers: "y",
      modifiers: [.command, .shift],
      keyCode: 16
    )

    #expect(GhosttySurfaceView.mainMenuHasMatchingItem(for: event, in: menu))
  }

  @Test func performableBindingsDoNotGoToTheMenuFirst() {
    let surface = makeFocusTestSurface(runtime: GhosttyRuntime())
    let consumed = GHOSTTY_BINDING_FLAGS_CONSUMED.rawValue
    let performable = GHOSTTY_BINDING_FLAGS_PERFORMABLE.rawValue

    #expect(surface.shouldAttemptMenu(for: ghostty_binding_flags_e(consumed)))
    #expect(!surface.shouldAttemptMenu(for: ghostty_binding_flags_e(consumed | performable)))
  }

  @Test func copyMenuItemNeedsATerminalSelection() {
    let surface = makeFocusTestSurface(runtime: GhosttyRuntime())
    let copy = NSMenuItem(title: "Copy", action: #selector(GhosttySurfaceView.copy(_:)), keyEquivalent: "c")
    let paste = NSMenuItem(title: "Paste", action: #selector(GhosttySurfaceView.paste(_:)), keyEquivalent: "v")

    let validator = surface as Any as? NSMenuItemValidation
    #expect(validator?.validateMenuItem(copy) == false)
    #expect(validator?.validateMenuItem(paste) == true)
  }

  @Test func keyEquivalentFocusOwnershipRequiresActualFirstResponder() {
    #expect(GhosttySurfaceView.hasKeyEquivalentFocusOwnership(cachedFocused: true, isActualFirstResponder: true))
    #expect(!GhosttySurfaceView.hasKeyEquivalentFocusOwnership(cachedFocused: true, isActualFirstResponder: false))
    #expect(!GhosttySurfaceView.hasKeyEquivalentFocusOwnership(cachedFocused: false, isActualFirstResponder: true))
  }

  @Test func occlusionStateResendsDesiredValueAfterAttachmentChange() {
    var state = GhosttySurfaceView.OcclusionState()

    let firstApply = state.prepareToApply(true)
    let secondApply = state.prepareToApply(true)

    #expect(firstApply)
    #expect(!secondApply)
    let desired = state.invalidateForAttachmentChange()
    let reapply = state.prepareToApply(true)

    #expect(desired == true)
    #expect(reapply)
  }

  @Test func occlusionStateDoesNotResendBeforeAnyDesiredValueExists() {
    var state = GhosttySurfaceView.OcclusionState()

    let desired = state.invalidateForAttachmentChange()
    let firstApply = state.prepareToApply(false)
    let secondApply = state.prepareToApply(false)

    #expect(desired == nil)
    #expect(firstApply)
    #expect(!secondApply)
  }

  @Test func occlusionStateStoresDesiredValueWithoutMarkingItApplied() {
    var state = GhosttySurfaceView.OcclusionState()

    state.setDesired(true)
    let firstApply = state.prepareToApply(true)
    let secondApply = state.prepareToApply(true)

    #expect(firstApply)
    #expect(!secondApply)
  }

  @Test func occlusionStateUsesLatestDeferredDesiredValue() {
    var state = GhosttySurfaceView.OcclusionState()

    state.setDesired(true)
    state.setDesired(false)
    let applyDeferredValue = state.prepareToApply(false)
    let secondApply = state.prepareToApply(false)

    #expect(applyDeferredValue)
    #expect(!secondApply)
  }

  @Test func occlusionStateAppliesLatestValueAfterAttachmentInvalidation() {
    var state = GhosttySurfaceView.OcclusionState()

    let firstApply = state.prepareToApply(true)
    let desiredAfterAttachmentChange = state.invalidateForAttachmentChange()
    #expect(firstApply)
    #expect(desiredAfterAttachmentChange == true)

    state.setDesired(false)
    let applyLatestValue = state.prepareToApply(false)
    let duplicateApply = state.prepareToApply(false)

    #expect(applyLatestValue)
    #expect(!duplicateApply)
  }

  @Test func occlusionStateRetainsLatestDesiredValueAcrossMultipleAttachmentChanges() {
    var state = GhosttySurfaceView.OcclusionState()

    state.setDesired(true)
    let desiredAfterFirstAttachmentChange = state.invalidateForAttachmentChange()
    #expect(desiredAfterFirstAttachmentChange == true)
    state.setDesired(false)
    let desiredAfterSecondAttachmentChange = state.invalidateForAttachmentChange()
    #expect(desiredAfterSecondAttachmentChange == false)

    let applyLatestValue = state.prepareToApply(false)
    let duplicateApply = state.prepareToApply(false)

    #expect(applyLatestValue)
    #expect(!duplicateApply)
  }

  @Test func launchEnvironmentCarriesThePaneIdentity() {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
      environment: ["PROWL_WORKTREE_PATH": "/repo/wt", "PROWL_PANE_ID": "forged"],
      skipsSurfaceCreationForTesting: true
    )
    let sibling = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
      skipsSurfaceCreationForTesting: true
    )

    #expect(surfaceView.launchEnvironment["PROWL_PANE_ID"] == surfaceView.id.uuidString)
    #expect(surfaceView.launchEnvironment["PROWL_WORKTREE_PATH"] == "/repo/wt")
    #expect(sibling.launchEnvironment["PROWL_PANE_ID"] == sibling.id.uuidString)
    #expect(sibling.id != surfaceView.id)
  }

  @Test func launchEnvironmentRecordsACodexSessionLogPerPane() {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
      skipsSurfaceCreationForTesting: true
    )
    let explicit = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
      environment: ["CODEX_TUI_SESSION_LOG_PATH": "/custom.jsonl"],
      skipsSurfaceCreationForTesting: true
    )

    #expect(surfaceView.launchEnvironment["CODEX_TUI_RECORD_SESSION"] == "1")
    #expect(
      surfaceView.launchEnvironment["CODEX_TUI_SESSION_LOG_PATH"]
        == CodexTUISessionLog.url(for: surfaceView.id).path(percentEncoded: false))
    #expect(explicit.launchEnvironment["CODEX_TUI_SESSION_LOG_PATH"] == "/custom.jsonl")
  }

  @Test func occlusionDoesNotApplyUntilViewHasSuperviewAndWindow() async {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    var appliedValues: [Bool] = []
    surfaceView.onOcclusionAppliedForTesting = { appliedValues.append($0) }
    var attachmentState = (hasSuperview: false, hasWindow: false)
    surfaceView.attachmentStateForTesting = { attachmentState }

    surfaceView.setOcclusion(true)
    await drainMainQueue()
    #expect(appliedValues.isEmpty)

    attachmentState = (hasSuperview: true, hasWindow: false)
    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()
    #expect(appliedValues.isEmpty)

    attachmentState = (hasSuperview: true, hasWindow: true)
    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()
    #expect(appliedValues == [true])
  }

  @Test func occlusionAppliesLatestDeferredValueAfterWindowReattachment() async {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    var appliedValues: [Bool] = []
    surfaceView.onOcclusionAppliedForTesting = { appliedValues.append($0) }
    var attachmentState = (hasSuperview: true, hasWindow: true)
    surfaceView.attachmentStateForTesting = { attachmentState }

    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()
    #expect(appliedValues.isEmpty)

    surfaceView.setOcclusion(true)
    await drainMainQueue()
    #expect(appliedValues == [true])

    attachmentState = (hasSuperview: false, hasWindow: false)
    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()

    // Occluding (false) applies immediately even while detached to stop
    // the render loop.  Un-occluding (true) is deferred until reattached.
    surfaceView.setOcclusion(false)
    surfaceView.setOcclusion(true)
    surfaceView.setOcclusion(false)
    await drainMainQueue()
    #expect(appliedValues == [true, false])

    attachmentState = (hasSuperview: true, hasWindow: true)
    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()
    // Reattachment re-applies the desired value (false) even though it
    // was already applied, because invalidateForAttachmentChange clears
    // the applied cache.
    #expect(appliedValues == [true, false, false])
  }

  @Test func occlusionFalseAppliesImmediatelyWithoutViewAttachment() async {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    var appliedValues: [Bool] = []
    surfaceView.onOcclusionAppliedForTesting = { appliedValues.append($0) }
    var attachmentState = (hasSuperview: false, hasWindow: false)
    surfaceView.attachmentStateForTesting = { attachmentState }

    // Occluding without a view hierarchy applies immediately (stops the
    // Metal render loop for restored surfaces that are never displayed).
    surfaceView.setOcclusion(false)
    await drainMainQueue()
    #expect(appliedValues == [false])

    // Un-occluding without a view hierarchy is deferred.
    surfaceView.setOcclusion(true)
    await drainMainQueue()
    #expect(appliedValues == [false])

    // Once attached, the deferred un-occlude is applied.
    attachmentState = (hasSuperview: true, hasWindow: true)
    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()
    #expect(appliedValues == [false, true])
  }

  @Test func occlusionCanRecoverWhenAttachmentCallbackIsMissedAfterReattachment() async {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    var appliedValues: [Bool] = []
    surfaceView.onOcclusionAppliedForTesting = { appliedValues.append($0) }
    var attachmentState = (hasSuperview: true, hasWindow: true)
    surfaceView.attachmentStateForTesting = { attachmentState }

    surfaceView.setOcclusion(true)
    await drainMainQueue()
    #expect(appliedValues == [true])

    attachmentState = (hasSuperview: false, hasWindow: false)
    surfaceView.handleAttachmentChangeForTesting()
    await drainMainQueue()

    attachmentState = (hasSuperview: true, hasWindow: true)
    surfaceView.resumeDeferredOcclusionIfNeededForTesting()
    await drainMainQueue()
    #expect(appliedValues == [true, true])
  }

  @Test func terminalHostReattachesSurfaceOnlyAfterItLeavesTheViewTree() {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    let terminalHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .terminal)
    let foreignHost = NSView()

    #expect(terminalHost.isSurfaceAttachedToDocumentView)

    foreignHost.addSubview(surfaceView)
    #expect(!terminalHost.isSurfaceAttachedToDocumentView)

    terminalHost.ensureSurfaceAttached(requiresLiveHost: false)

    #expect(!terminalHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.superview === foreignHost)

    surfaceView.removeFromSuperview()
    #expect(surfaceView.superview == nil)

    terminalHost.ensureSurfaceAttached(requiresLiveHost: false)

    #expect(terminalHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.scrollWrapper === terminalHost)
  }

  @Test func terminalHostDoesNotStealSurfaceFromCanvasHost() {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    let terminalHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .terminal)
    let canvasHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .canvas)

    #expect(!terminalHost.isSurfaceAttachedToDocumentView)
    #expect(canvasHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.scrollWrapper === canvasHost)

    terminalHost.ensureSurfaceAttached(requiresLiveHost: false)

    #expect(!terminalHost.isSurfaceAttachedToDocumentView)
    #expect(canvasHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.scrollWrapper === canvasHost)
  }

  @Test func canvasHostDoesNotStealDetachedSurfaceBack() {
    let runtime = GhosttyRuntime()
    let surfaceView = GhosttySurfaceView(
      runtime: runtime,
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
    let canvasHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .canvas)
    let foreignHost = NSView()

    #expect(canvasHost.isSurfaceAttachedToDocumentView)

    foreignHost.addSubview(surfaceView)
    #expect(!canvasHost.isSurfaceAttachedToDocumentView)

    canvasHost.ensureSurfaceAttached(requiresLiveHost: false)

    #expect(!canvasHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.superview === foreignHost)
  }

  /// Entering Canvas: the card's host takes the surface, then the leaving normal view
  /// builds one more terminal host that never joins a window and takes it back.
  @Test func canvasHostInWindowReclaimsSurfaceFromHostOutsideWindow() {
    let surfaceView = makeHostedSurfaceView()
    let window = makeHostWindow()
    let canvasHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .canvas)
    window.contentView?.addSubview(canvasHost)
    let leavingHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .terminal)

    #expect(leavingHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.window == nil)

    canvasHost.ensureSurfaceAttached()

    #expect(canvasHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.window === window)
    #expect(surfaceView.scrollWrapper === canvasHost)
  }

  @Test func surfaceReturnsToLiveHostAfterHostOutsideWindowTakesIt() async {
    let surfaceView = makeHostedSurfaceView()
    let window = makeHostWindow()
    let canvasHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .canvas)
    window.contentView?.addSubview(canvasHost)

    let leavingHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .terminal)
    #expect(surfaceView.window == nil)
    await drainMainQueue()

    #expect(canvasHost.isSurfaceAttachedToDocumentView)
    #expect(!leavingHost.isSurfaceAttachedToDocumentView)
    #expect(surfaceView.window === window)
  }

  @Test func hostInWindowDoesNotStealSurfaceFromAnotherHostInWindow() {
    let surfaceView = makeHostedSurfaceView()
    let window = makeHostWindow()
    let firstHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .canvas)
    window.contentView?.addSubview(firstHost)
    let secondHost = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .terminal)
    window.contentView?.addSubview(secondHost)

    firstHost.ensureSurfaceAttached()

    #expect(!firstHost.isSurfaceAttachedToDocumentView)
    #expect(secondHost.isSurfaceAttachedToDocumentView)
  }

  @Test func hostInWindowDoesNotReclaimSurfacePendingClose() async {
    let surfaceView = makeHostedSurfaceView()
    let window = makeHostWindow()
    let host = GhosttySurfaceScrollView(surfaceView: surfaceView, hostKind: .terminal)
    window.contentView?.addSubview(host)

    surfaceView.suspendForPendingClose()
    host.ensureSurfaceAttached()
    await drainMainQueue()

    #expect(surfaceView.superview == nil)
    #expect(!host.isSurfaceAttachedToDocumentView)
  }

  private func makeHostedSurfaceView() -> GhosttySurfaceView {
    GhosttySurfaceView(
      runtime: GhosttyRuntime(),
      workingDirectory: nil,
      context: GHOSTTY_SURFACE_CONTEXT_TAB,
      skipsSurfaceCreationForTesting: true
    )
  }

  private func makeHostWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.isReleasedWhenClosed = false
    return window
  }

  private func drainMainQueue() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async {
        continuation.resume()
      }
    }
  }

  @Test func normalizedWorkingDirectoryPathRemovesTrailingSlashForNonRootPath() {
    #expect(
      GhosttySurfaceView.normalizedWorkingDirectoryPath("/Users/onevcat/Sync/github/Prowl/")
        == "/Users/onevcat/Sync/github/Prowl"
    )
    #expect(
      GhosttySurfaceView.normalizedWorkingDirectoryPath("/Users/onevcat/Sync/github/Prowl///")
        == "/Users/onevcat/Sync/github/Prowl"
    )
  }

  @Test func normalizedWorkingDirectoryPathKeepsRootPath() {
    #expect(GhosttySurfaceView.normalizedWorkingDirectoryPath("/") == "/")
  }

  @Test func accessibilityLineCountsLineBreaksUpToIndex() {
    let content = "alpha\nbeta\ngamma"

    #expect(GhosttySurfaceView.accessibilityLine(for: 0, in: content) == 0)
    #expect(GhosttySurfaceView.accessibilityLine(for: 5, in: content) == 0)
    #expect(GhosttySurfaceView.accessibilityLine(for: 6, in: content) == 1)
    #expect(GhosttySurfaceView.accessibilityLine(for: content.count, in: content) == 2)
  }

  @Test func accessibilityStringReturnsSubstringForValidRange() {
    let content = "alpha\nbeta"

    #expect(
      GhosttySurfaceView.accessibilityString(
        for: NSRange(location: 6, length: 4),
        in: content
      ) == "beta"
    )
    #expect(
      GhosttySurfaceView.accessibilityString(
        for: NSRange(location: 99, length: 1),
        in: content
      ) == nil
    )
  }

  @Test func stringFromGhosttyTextUsesExplicitLength() {
    let bytes: [UInt8] = Array("alpha".utf8) + [0] + Array("omega".utf8)

    let decoded = bytes.withUnsafeBufferPointer { buffer in
      let pointer = UnsafeRawPointer(buffer.baseAddress!).assumingMemoryBound(to: CChar.self)
      return GhosttySurfaceView.stringFromGhosttyText(pointer: pointer, length: UInt(bytes.count))
    }

    #expect(Array(decoded.utf8) == bytes)
  }

  @Test func keyboardLayoutChangeKeyUpSuppressionSuppressesMatchingKeyUp() {
    let suppression = GhosttySurfaceView.KeyboardLayoutChangeKeyUpSuppression(
      keyCode: 49,
      timestamp: 10
    )

    #expect(suppression.suppresses(keyCode: 49, timestamp: 10.1))
    #expect(!suppression.isExpired(at: 10.1))
  }

  @Test func keyboardLayoutChangeKeyUpSuppressionIgnoresDifferentKeyUp() {
    let suppression = GhosttySurfaceView.KeyboardLayoutChangeKeyUpSuppression(
      keyCode: 49,
      timestamp: 10
    )

    #expect(!suppression.suppresses(keyCode: 50, timestamp: 10.1))
    #expect(suppression.suppresses(keyCode: 49, timestamp: 10.2))
    #expect(!suppression.isExpired(at: 10.1))
  }

  @Test func keyboardLayoutChangeKeyUpSuppressionExpires() {
    let suppression = GhosttySurfaceView.KeyboardLayoutChangeKeyUpSuppression(
      keyCode: 49,
      timestamp: 10
    )

    #expect(!suppression.suppresses(keyCode: 49, timestamp: 11.1))
    #expect(suppression.isExpired(at: 11.1))
  }

  private func makeKeyEvent(
    characters: String,
    charactersIgnoringModifiers: String,
    modifiers: NSEvent.ModifierFlags,
    keyCode: UInt16
  ) throws -> NSEvent {
    try #require(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: 1,
        windowNumber: 0,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: charactersIgnoringModifiers,
        isARepeat: false,
        keyCode: keyCode
      )
    )
  }
}
