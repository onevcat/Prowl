import AppKit
import Foundation
import GhosttyKit

@MainActor
final class GhosttyMirrorPaneSource: MirrorPaneSource {
  // TUI wheel events have no row unit. These internal defaults describe known
  // handlers; native Ghostty scrollback bypasses them entirely.
  private static let scrollProfiles: [DetectedAgent: (rowsPerEvent: Int, reservedRows: Int)] = [
    .codex: (rowsPerEvent: 3, reservedRows: 8)
  ]

  static func wheelEvents(paneRows: Int, agent: DetectedAgent?) -> Int {
    let profile = agent.flatMap { scrollProfiles[$0] } ?? (rowsPerEvent: 1, reservedRows: 0)
    return max(1, (max(1, paneRows) - profile.reservedRows - 3) / profile.rowsPerEvent)
  }

  private struct ArchiveCache {
    let id: UUID
    let frame: MirrorFrame
    let offset: Int
    let bytes: Data?
    let expires: ContinuousClock.Instant
  }
  private var cachedArchive: ArchiveCache?
  var supportsStyledScrollback: Bool { true }

  func snapshot(_ id: UUID, styledScrollback: Bool) throws -> MirrorFrame {
    var frame = try snapshot(id)
    guard styledScrollback, let text = frame.viewportText, let view = view(id),
      let terminal = view.surface, let scroll = view.bridge.mirrorScrollbar,
      scroll.total >= scroll.length, scroll.offset <= scroll.total - scroll.length
    else { return frame }
    let distance = scroll.total - scroll.length - scroll.offset
    // The public exporter is unbounded. Keep both the IO lock time and replica
    // retention bounded; larger buffers retain the established text fallback.
    guard distance > 0, scroll.total <= 5000, scroll.total * UInt64(frame.columns) <= 250_000 else {
      return frame
    }
    let offset = Int(scroll.offset)
    let archive: Data?
    if let cachedArchive, cachedArchive.id == id,
      cachedArchive.frame.columns == frame.columns, cachedArchive.frame.rows == frame.rows,
      cachedArchive.frame.viewportText == frame.viewportText,
      cachedArchive.offset == offset, ContinuousClock.now < cachedArchive.expires
    {
      archive = cachedArchive.bytes
    } else {
      archive = try Self.exportScrollback(view)
      let geometry = try captureGeometry(terminal)
      guard
        try Self.viewportText(
          terminal, columns: frame.columns, rows: frame.rows, preserveRows: true) == text,
        geometry.columns == frame.columns, geometry.rows == frame.rows
      else { throw MirrorPaneSourceError.captureChanged }
      cachedArchive = .init(
        id: id, frame: frame, offset: offset, bytes: archive, expires: .now.advanced(by: .milliseconds(500)))
    }
    if let archive { frame.styledScrollback = .init(bytes: archive, rowOffset: offset) }
    return frame
  }

  static func exportScrollback(_ view: GhosttySurfaceView) throws -> Data? {
    guard let terminal = view.surface, view.bridge.captureClipboard == nil else {
      throw MirrorProtocolError.invalidMessage
    }
    var exportedPath: String?
    view.bridge.captureClipboard = { items in
      if items.count == 1 { exportedPath = items[0].data }
    }
    defer { view.bridge.captureClipboard = nil }
    let action = "write_screen_file:copy,vt"
    guard ghostty_surface_binding_action(terminal, action, UInt(action.utf8.count)),
      let exportedPath
    else {
      throw MirrorProtocolError.invalidMessage
    }
    let url = URL(filePath: exportedPath)
    // Ghostty owns the temporary directory; only consume the file it just made.
    let handle = try FileHandle(forReadingFrom: url)
    let data: Data
    do {
      data = try handle.read(upToCount: MirrorStyledScrollback.maximumBytes + 1) ?? Data()
      try handle.close()
      try FileManager.default.removeItem(at: url)
      try FileManager.default.removeItem(at: url.deletingLastPathComponent())
    } catch {
      try? handle.close()
      throw error
    }
    return data.isEmpty || data.count > MirrorStyledScrollback.maximumBytes ? nil : data
  }

  let manager: WorktreeTerminalManager
  private let uptime: () -> TimeInterval

  init(
    manager: WorktreeTerminalManager, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    self.manager = manager
    self.uptime = uptime
  }

  /// The worktree folder shown on the mirror. A remote worktree shows its path on its host;
  /// the `host` field joins it in docs-ai 084 C2.
  private static func directoryPath(of worktree: Worktree) -> String {
    worktree.location.displayPath
  }

  /// The repository folder name shown as the pane's project.
  private static func projectName(of worktree: Worktree) -> String {
    URL(filePath: worktree.repositoryLocation.path, directoryHint: .isDirectory).lastPathComponent
  }

  /// The sidebar's names, colors and order, pushed from the repositories state (docs-ai 089).
  var decorations = MirrorRosterDecorations()

  /// Agent display states by pane, for push events (docs-ai 095). It reads only the agent
  /// states, so observing it does not follow title or layout changes.
  func pushPaneStates() -> [UUID: MirrorPushPlanner.PaneState] {
    var result: [UUID: MirrorPushPlanner.PaneState] = [:]
    // Not `activeWorktreeStates`: its tab filter would make tab changes wake the sender.
    for state in manager.allWorktreeStates {
      for (surfaceID, agent) in state.surfaceAgentStates where agent.detectedAgent != nil {
        // Completion, not the display state: a finished turn in a pane the Mac shows as seen
        // is still a finished turn while the user is away. But a quiet turn of a Mission is no news.
        result[surfaceID] =
          switch agent.state {
          case .working: .working
          case .blocked: .blocked
          case .idle: agent.isCompletedTurn && !state.isQuietTurn(surfaceID) ? .completed : .idle
          case .unknown: .idle
          }
      }
    }
    return result
  }

  func panes() -> [MirrorPaneDescriptor] {
    manager.activeWorktreeStates.flatMap { state in
      let decoration = decorations.project(for: state.worktree.repositoryLocation.id)
      let project = decoration?.title ?? Self.projectName(of: state.worktree)
      return state.tabManager.tabs.flatMap { tab in
        let leaves = state.trees[tab.id]?.leaves() ?? []
        return leaves.enumerated().compactMap { paneIndex, view -> MirrorPaneDescriptor? in
          guard view.surface != nil else { return nil }
          let name = tab.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
          let agentState = state.surfaceAgentStates[view.id]
          let agent = agentState?.detectedAgent?.rawValue.capitalized
          let terminal = name.isEmpty || name == "Terminal" ? (agent ?? "Shell") : name
          let launchProfile = state.launchProfilesBySurface[view.id]
          var location = [terminal, state.worktree.name]
          var title = [project, terminal, state.worktree.name]
          if leaves.count > 1 {
            let label = "Pane \(paneIndex + 1)"
            location.append(label)
            title.append(label)
          }
          var descriptor = MirrorPaneDescriptor(
            id: view.id, title: title.joined(separator: " · "),
            directory: Self.directoryPath(of: state.worktree), busy: false,
            projectName: project,
            subtitle: location.joined(separator: " · "),
            agent: agentState?.detectedAgent?.rawValue,
            agentState: agentState.map { MirrorConversationEvent.AgentState(rawValue: $0.state.rawValue) ?? .unknown },
            conversation: Self.conversationSupport(agentState))
          if let agentState, agentState.detectedAgent != nil {
            descriptor.displayState = Self.displayState(agentState.displayState)
            descriptor.stateChangedAt = MirrorConversationEvent.formatTimestamp(agentState.lastChangedAt)
          }
          descriptor.tabTitle = Self.rosterTitle(
            customTitle: tab.customTitle,
            paneTitle: state.paneTitle(surfaceID: view.id, fallbackTabTitle: name),
            profileName: launchProfile?.name, agent: agentState?.detectedAgent)
          descriptor.worktreeName = state.worktree.name
          descriptor.repositoryColor = decoration?.color
          descriptor.projectOrder = decoration?.order
          descriptor.groupName = decoration?.group
          return descriptor
        }
      }
    }.sorted { $0.title < $1.title }
  }

  /// The name the phone shows for a pane (docs-ai 089). A tab renamed on the Mac keeps its
  /// name. Otherwise a Profile launch titles its pane with
  /// the launch command (`env -u PROWL_LAUNCH_PROMPT …`) until the agent sets a title;
  /// that, an empty title or the default "Terminal" falls back to the Profile, then the agent.
  static func rosterTitle(
    customTitle: String? = nil, paneTitle: String, profileName: String?, agent: DetectedAgent?
  ) -> String {
    // A name the person gave the tab on the Mac wins over anything the terminal reports.
    if let custom = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
      return custom
    }
    // Agents animate a Braille spinner in front of their title (`⠦ Run tests`); the phone has
    // its own working indicator, and a title that changes every frame would churn the roster.
    let title = String(
      paneTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        .drop { $0.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) } || $0 == " " })
    let isPlaceholder =
      title.isEmpty || title == "Terminal"
      || (title.hasPrefix("env ") && title.contains(AgentProfileLaunchPlanner.carrierNamePrefix))
    guard isPlaceholder else { return title }
    return profileName ?? agent?.displayName ?? String(localized: "Shell")
  }

  static func displayState(_ state: AgentDisplayState) -> MirrorPaneDescriptor.DisplayState {
    switch state {
    case .working: .working
    case .blocked: .blocked
    case .done: .done
    case .idle: .idle
    }
  }

  static func conversationSupport(_ pane: PaneAgentState?) -> MirrorPaneDescriptor.ConversationSupport {
    guard let pane, let agent = pane.detectedAgent, MirrorConversationAdapters.supports(agent) else {
      return .unsupported
    }
    return pane.session?.transcriptPath != nil ? .available : .pending
  }

  /// Answers the screen prompt `id` with `choice` (docs-ai 089 S4). Before every key the mirror
  /// must still own the pane (`isLive`), the agent must still be blocked, nobody may be editing
  /// on the Mac, and a fresh read of the screen must still show this prompt; a move key must
  /// have moved the highlight one row before the next key goes. Enter goes only on the chosen
  /// row. In a multi-select menu, Enter on an option toggles its box and the menu stays open.
  func answerPrompt(
    _ id: String, choice: MirrorScreenPrompt.Target, in pane: UUID, isLive: @escaping @MainActor () -> Bool
  ) async -> MirrorPromptAnswer {
    let closed = MirrorPromptAnswer.refused(
      code: "PROMPT_CLOSED", message: String(localized: "The prompt is no longer open on the Mac."))
    guard let surface = view(pane),
      let state = manager.activeWorktreeStates.first(where: { $0.surfaceAgentStates[pane] != nil })
    else { return closed }
    var guardrail = AgentKeySequenceGuard(
      hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt,
      now: uptime())
    if let refusal = guardrail.refusal { return .refused(code: "HOST_EDITING", message: refusal) }
    var moved = false
    var prompt = (try? activeText(pane)).flatMap(MirrorScreenPrompt.parse)
    for _ in 0..<Self.maximumPromptKeys {
      // Stopping after the highlight moved leaves the menu open on another row; say so.
      func stopped(_ code: String, _ message: String) -> MirrorPromptAnswer {
        guard moved else { return .refused(code: code, message: message) }
        return .refused(
          code: code,
          message: message + " " + String(localized: "The selection may have moved; nothing was chosen."))
      }
      guard isLive(), agentState(pane)?.state == .blocked else {
        return stopped("PROMPT_CLOSED", String(localized: "The prompt is no longer open on the Mac."))
      }
      if let refusal = guardrail.check(hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt) {
        return stopped("HOST_EDITING", refusal)
      }
      guard let current = prompt else {
        return stopped("PROMPT_CLOSED", String(localized: "The prompt is no longer open on the Mac."))
      }
      guard current.id == id else {
        return stopped("PROMPT_CHANGED", String(localized: "The prompt changed on the Mac. Check it again."))
      }
      let option: MirrorScreenPrompt.Option?
      switch choice {
      case .option(let number): option = current.answers.first { $0.number == number }
      case .submit: option = nil
      }
      guard option != nil || (choice == .submit && current.isMultiSelect),
        let key = current.nextKey(toward: choice)
      else {
        return .refused(
          code: "PROMPT_CHOICE_INVALID", message: String(localized: "That answer is not offered on the Mac."))
      }
      guard state.sendPromptKey(key, in: pane) else { return closed }
      guardrail.noteSent(lastEditingAt: surface.lastEditingAt)
      if key == "enter" {
        guard let option else { return .submitted }
        return current.isMultiSelect ? .toggled(option) : .delivered(option, permission: current.isPermission)
      }
      moved = true
      guard let expected = current.target(after: key) else { return closed }
      prompt = await waitForHighlight(expected, of: id, in: pane)
      guard prompt?.highlighted == expected else {
        return .refused(
          code: "DELIVERY_UNCERTAIN",
          message: String(localized: "The Mac did not move the selection as expected. Check the prompt there."))
      }
    }
    return .refused(
      code: "DELIVERY_UNCERTAIN", message: String(localized: "The answer needed too many steps. Answer on the Mac."))
  }

  private static let maximumPromptKeys = 16

  /// Presses keys from a mirror's key bar or Stop (docs-ai 089 S5), one key at a time. Before
  /// every key the mirror must still own the pane, nobody may be editing on the Mac
  /// (`AgentKeySequenceGuard`), and the pane must still run the agent it ran at the first key, or still
  /// none: an agent's keys must not reach the shell after it exits, and a shell pane's keys must
  /// not reach an agent that started since.
  func pressKeys(_ keys: [String], in pane: UUID, isLive: @escaping @MainActor () -> Bool) async -> String? {
    guard let surface = view(pane), let state = worktreeState(of: pane) else {
      return String(localized: "The pane is no longer open on the Mac.")
    }
    let agent = agentState(pane)?.detectedAgent
    var guardrail = AgentKeySequenceGuard(
      hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt,
      now: uptime())
    if let refusal = guardrail.refusal { return refusal }
    for (index, key) in keys.enumerated() {
      if index > 0 { try? await Task.sleep(for: .milliseconds(60)) }
      let partial = index > 0 ? " " + String(localized: "Only the first \(index) keys were pressed.") : ""
      guard isLive() else { return String(localized: "The mirror no longer owns this pane.") + partial }
      guard agentState(pane)?.detectedAgent == agent else {
        return
          (agent == nil
          ? String(localized: "An agent started in this pane.")
          : String(localized: "The agent in this pane is no longer running.")) + partial
      }
      if let refusal = guardrail.check(hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt) {
        return refusal + partial
      }
      guard state.sendKeyToken(key, in: pane) else {
        return String(localized: "The Mac did not accept the key.") + partial
      }
      guardrail.noteSent(lastEditingAt: surface.lastEditingAt)
    }
    return nil
  }

  /// Runs a command from a mirror in a shell pane (docs-ai 089 follow-up): only while the shell
  /// alone is in front and the cursor is on the input line of a primary prompt
  /// (`MirrorShellPrompt`), with nobody editing on the Mac. It clears that line first
  /// (Control-E, Control-U), so an old draft cannot join the command; the shell keeps the
  /// cleared text in its kill ring. A one-line command is typed as plain bytes: zsh pushes pasted
  /// text onto the kill ring too, which would hide the draft from Control-Y. A command with
  /// newlines or tabs is pasted, and only while the shell takes bracketed paste.
  func sendShellLine(_ text: String, in pane: UUID, isLive: @escaping @MainActor () -> Bool) -> String? {
    guard let surface = view(pane), let state = worktreeState(of: pane) else {
      return String(localized: "The pane is no longer open on the Mac.")
    }
    guard agentState(pane)?.detectedAgent == nil else {
      return String(localized: "An agent runs in this pane. Send your message to the agent instead.")
    }
    var guardrail = AgentKeySequenceGuard(
      hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt,
      now: uptime())
    if let refusal = guardrail.refusal { return refusal }
    func shellRefusal() -> String? {
      MirrorShellPrompt.refusal(
        for: surface.bridge.foregroundProcessGroupID().flatMap { ProcessDetection.foregroundJob(processGroupID: $0) },
        input: surface.bridge.inputState(), text: text)
    }
    if let refusal = shellRefusal() { return refusal }
    let cleared = String(
      localized: "The prompt line was cleared and nothing ran. ⌃Y on the Mac brings the old text back.")
    for (index, key) in ["ctrl-e", "ctrl-u"].enumerated() {
      let note = index > 0 ? " " + cleared : ""
      guard isLive() else { return String(localized: "The mirror no longer owns this pane.") + note }
      if let refusal = guardrail.check(hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt) {
        return refusal + note
      }
      guard state.sendKeyToken(key, in: pane, origin: .targeted) else {
        return String(localized: "The Mac did not accept the key.") + note
      }
      guardrail.noteSent(lastEditingAt: surface.lastEditingAt)
    }
    guard isLive() else { return String(localized: "The mirror no longer owns this pane.") + " " + cleared }
    if let refusal = guardrail.check(hasMarkedText: surface.hasMarkedText(), lastEditingAt: surface.lastEditingAt) {
      return refusal + " " + cleared
    }
    // The keys may not have reached the shell yet, but nothing else may have moved it off its prompt.
    if let refusal = shellRefusal() { return refusal + " " + cleared }
    let inserted =
      MirrorShellPrompt.needsPaste(text)
      ? state.insertCommittedText(text, in: pane, origin: .targeted) : (try? write(Data(text.utf8), to: pane)) != nil
    guard inserted else { return String(localized: "The Mac did not accept the text.") + " " + cleared }
    guardrail.noteSent(lastEditingAt: surface.lastEditingAt)
    guard isLive(), state.submitLine(in: pane, origin: .targeted) else {
      return String(localized: "The command is on the prompt line on the Mac but did not run.")
    }
    return nil
  }

  private func worktreeState(of pane: UUID) -> WorktreeTerminalState? {
    manager.activeWorktreeStates.first { $0.surfaces[pane] != nil }
  }

  /// Re-reads the screen until the highlight sits on `expected`, the prompt changes, or about a
  /// second passes.
  private func waitForHighlight(
    _ expected: MirrorScreenPrompt.Target, of id: String, in pane: UUID
  ) async -> MirrorScreenPrompt? {
    var latest: MirrorScreenPrompt?
    for _ in 0..<10 {
      try? await Task.sleep(for: .milliseconds(100))
      latest = (try? activeText(pane)).flatMap(MirrorScreenPrompt.parse)
      if latest?.id != id || latest?.highlighted == expected { return latest }
    }
    return latest
  }

  func agentState(_ id: UUID) -> PaneAgentState? {
    manager.activeWorktreeStates.lazy.compactMap { $0.surfaceAgentStates[id] }.first
  }

  var supportsViewportText: Bool { true }
  var supportsScrollState: Bool { true }

  func snapshot(_ id: UUID) throws -> MirrorFrame {
    guard let terminal = view(id)?.surface else { throw MirrorProtocolError.invalidMessage }
    let geometry = try captureGeometry(terminal)
    var text = ghostty_text_s()
    guard ghostty_surface_read_snapshot(terminal, &text) else {
      throw MirrorProtocolError.invalidMessage
    }
    defer { ghostty_surface_free_text(terminal, &text) }
    guard text.text_len <= MirrorWire.maximumPayload / 2, let bytes = text.text else {
      throw MirrorProtocolError.messageTooLarge
    }
    let viewportText =
      geometry.active.isScrolled
      ? try Self.viewportText(
        terminal, columns: geometry.columns, rows: geometry.rows, preserveRows: true) : nil
    guard try captureGeometry(terminal) == geometry else {
      throw MirrorPaneSourceError.captureChanged
    }
    return MirrorFrame(
      columns: geometry.columns, rows: geometry.rows,
      bytes: Data(bytes: bytes, count: Int(text.text_len)), viewportText: viewportText,
      scrollBounds: geometry.scrollBounds)
  }

  func write(_ bytes: Data, to id: UUID) throws {
    guard let view = view(id), let terminal = view.surface else {
      throw MirrorProtocolError.invalidMessage
    }
    view.recordEditingActivity()
    view.recordLocalDraft { $0.wrote(bytes) }
    // The text action accepts a length-delimited byte buffer. Its escape parser
    // UTF-8-encodes \xNN, so preserve bytes (even split UTF-8) and escape only '\'.
    // The surface text API is unsuitable here because it applies paste encoding again.
    var action = Data("text:".utf8)
    for byte in bytes {
      action.append(byte)
      if byte == 0x5C { action.append(byte) }
    }
    let written = action.withUnsafeBytes {
      ghostty_surface_binding_action(
        terminal, $0.baseAddress!.assumingMemoryBound(to: CChar.self), UInt($0.count))
    }
    guard written else {
      throw MirrorProtocolError.invalidMessage
    }
    // Binding actions bypass keyboard callbacks. A remote command must wake
    // detection too, otherwise an Agent launched from an idle shell stays unknown.
    manager.activeWorktreeStates.first { $0.surfaces[id] != nil }?
      .wakeAgentDetection(forSurfaceID: id)
  }

  var supportsRemoteScroll: Bool { true }

  func scroll(_ direction: MirrorMessage.ScrollDirection, to id: UUID) throws {
    guard let view = view(id), let terminal = view.surface else { throw MirrorProtocolError.invalidMessage }
    let size = ghostty_surface_size(terminal)
    guard size.columns > 0, (1...1000).contains(size.rows), size.cell_height_px > 0 else {
      throw MirrorProtocolError.invalidMessage
    }
    let rows = max(1, Int(size.rows) - 3)
    if try captureGeometry(terminal).scrollBounds != nil {
      let lines = direction == .upward ? -rows : rows
      let action = "scroll_page_lines:\(lines)"
      guard ghostty_surface_binding_action(terminal, action, UInt(action.utf8.count)) else {
        throw MirrorProtocolError.invalidMessage
      }
      return
    }
    let localPoint = view.window.map { view.convert($0.mouseLocationOutsideOfEventStream, from: nil) }
    let localMods = view.ghosttyMods(NSEvent.modifierFlags)
    defer {
      if let localPoint, view.bounds.contains(localPoint) {
        ghostty_surface_mouse_pos(terminal, localPoint.x, view.bounds.height - localPoint.y, localMods)
      } else {
        ghostty_surface_mouse_pos(terminal, -1, -1, localMods)
      }
    }
    // Move through the outside position so an unchanged center cannot retain
    // local modifier keys. Precision pixels avoid the discrete wheel multiplier;
    // applications still decide how many rows each resulting mouse event moves.
    ghostty_surface_mouse_pos(terminal, -1, -1, GHOSTTY_MODS_NONE)
    ghostty_surface_mouse_pos(terminal, view.bounds.midX, view.bounds.midY, GHOSTTY_MODS_NONE)
    let agent = manager.activeWorktreeStates.first { $0.surfaces[id] != nil }?
      .surfaceAgentStates[id]?.detectedAgent
    let events = Self.wheelEvents(paneRows: Int(size.rows), agent: agent)
    let pixels = Double(events) * Double(size.cell_height_px)
    ghostty_surface_mouse_scroll(terminal, 0, direction == .upward ? pixels : -pixels, 1)
  }

  var supportsBoundedHistory: Bool { true }

  func boundedRetainedText(_ id: UUID) throws -> MirrorRetainedText {
    try boundedText(id, active: false, maximumBytes: MirrorHistory.maximumBytes)
  }

  func textSnapshot(_ id: UUID) throws -> MirrorTextSnapshot {
    guard let terminal = view(id)?.surface else { throw MirrorProtocolError.invalidMessage }
    let geometry = try captureGeometry(terminal)
    let text = try Self.viewportText(
      terminal, columns: geometry.columns, rows: geometry.rows, preserveRows: false)
    guard try captureGeometry(terminal) == geometry else {
      throw MirrorPaneSourceError.captureChanged
    }
    return .init(
      text: text, columns: geometry.columns, rows: geometry.rows,
      scrollBounds: geometry.scrollBounds)
  }

  private struct Probe: Equatable {
    let pixelY: Double
    let offset: UInt32
    var isScrolled: Bool { pixelY < 0 || offset > 0 }
  }

  private struct CaptureGeometry: Equatable {
    let columns: UInt32
    let rows: UInt32
    let active: Probe
    let screen: Probe
    let mouseCaptured: Bool

    var scrollBounds: MirrorScrollBounds? {
      // Only native scrollback has a provable range. An unscrolled screen with
      // no retained rows may be an alternate-screen TUI with its own history.
      guard !mouseCaptured, active.isScrolled || screen.pixelY < 0 else { return nil }
      return .init(atTop: screen.pixelY >= 0 && screen.offset == 0, atBottom: !active.isScrolled)
    }
  }

  private func captureGeometry(_ terminal: ghostty_surface_t) throws -> CaptureGeometry {
    let size = ghostty_surface_size(terminal)
    guard (1...1000).contains(size.columns), (1...1000).contains(size.rows) else {
      throw MirrorProtocolError.invalidMessage
    }
    let active = try Self.probe(terminal, tag: GHOSTTY_POINT_ACTIVE, coordinate: GHOSTTY_POINT_COORD_EXACT)
    let screen = try Self.probe(terminal, tag: GHOSTTY_POINT_SCREEN, coordinate: GHOSTTY_POINT_COORD_EXACT)
    let columns = UInt32(size.columns)
    let rows = UInt32(size.rows)
    guard try Self.gridMatches(terminal, columns: columns, rows: rows) else {
      throw MirrorPaneSourceError.captureChanged
    }
    return .init(
      columns: columns, rows: rows, active: active, screen: screen,
      mouseCaptured: ghostty_surface_mouse_captured(terminal))
  }

  // The surface can resize before the IO thread. The last viewport cell gives the
  // area. On equal-area grids, only the matching shape puts our last cell there.
  static func gridMatches(_ terminal: ghostty_surface_t, columns: UInt32, rows: UInt32) throws -> Bool {
    let bottom = try probe(terminal, tag: GHOSTTY_POINT_VIEWPORT, coordinate: GHOSTTY_POINT_COORD_BOTTOM_RIGHT)
    guard bottom.pixelY >= 0, UInt64(bottom.offset) + 1 == UInt64(columns) * UInt64(rows) else { return false }
    let last = try probe(
      terminal, tag: GHOSTTY_POINT_VIEWPORT, coordinate: GHOSTTY_POINT_COORD_EXACT, column: columns - 1, row: rows - 1)
    return last.offset == bottom.offset
  }

  private static func probe(
    _ terminal: ghostty_surface_t, tag: ghostty_point_tag_e, coordinate: ghostty_point_coord_e,
    column: UInt32 = 0, row: UInt32 = 0
  ) throws -> Probe {
    let point = ghostty_point_s(tag: tag, coord: coordinate, x: column, y: row)
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(terminal, .init(top_left: point, bottom_right: point, rectangle: false), &text)
    else {
      throw MirrorProtocolError.invalidMessage
    }
    defer { ghostty_surface_free_text(terminal, &text) }
    // Geometry remains valid for a blank cell; text length is not a mode probe.
    guard text.tl_px_y.isFinite else { throw MirrorProtocolError.invalidMessage }
    return .init(pixelY: text.tl_px_y, offset: text.offset_start)
  }

  static func viewportText(
    _ terminal: ghostty_surface_t, columns: UInt32, rows: UInt32, preserveRows: Bool
  ) throws -> String {
    if !preserveRows {
      return try Self.readText(
        terminal,
        selection: .init(
          top_left: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
          bottom_right: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
          rectangle: false))
    }
    // The existing text API unwraps soft lines. Read physical rows separately
    // so the Mac overlay preserves the Host grid without interpreting VT text.
    var lines: [String] = []
    var byteCount = 0
    for row in 0..<rows {
      let line = try Self.readText(
        terminal,
        selection: .init(
          top_left: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: row),
          bottom_right: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: columns - 1, y: row),
          rectangle: true))
      byteCount += line.utf8.count + (row > 0 ? 1 : 0)
      guard byteCount <= MirrorWire.maximumPayload / 8 else { throw MirrorProtocolError.messageTooLarge }
      lines.append(line)
    }
    return lines.joined(separator: "\n")
  }

  private static func readText(_ terminal: ghostty_surface_t, selection: ghostty_selection_s) throws
    -> String
  {
    var result = ghostty_text_s()
    guard ghostty_surface_read_text(terminal, selection, &result) else { throw MirrorProtocolError.invalidMessage }
    defer { ghostty_surface_free_text(terminal, &result) }
    guard result.text_len <= MirrorWire.maximumPayload / 8 else { throw MirrorProtocolError.messageTooLarge }
    guard let bytes = result.text,
      let text = String(bytes: UnsafeRawBufferPointer(start: bytes, count: Int(result.text_len)), encoding: .utf8)
    else { throw MirrorProtocolError.invalidMessage }
    return text
  }

  func activeText(_ id: UUID) throws -> String {
    try boundedText(id, active: true, maximumBytes: MirrorWire.maximumPayload / 8).text
  }

  private func boundedText(_ id: UUID, active: Bool, maximumBytes: Int) throws -> MirrorRetainedText {
    guard let terminal = view(id)?.surface else { throw MirrorProtocolError.invalidMessage }
    var result = ghostty_text_s()
    var truncated = false
    guard
      ghostty_surface_read_text_bounded(
        terminal, active, 10_000, UInt(maximumBytes), &result, &truncated)
    else {
      throw MirrorProtocolError.messageTooLarge
    }
    defer { ghostty_surface_free_text(terminal, &result) }
    guard let bytes = result.text, result.text_len <= maximumBytes,
      let text = String(
        bytes: UnsafeRawBufferPointer(start: bytes, count: Int(result.text_len)), encoding: .utf8)
    else { throw MirrorProtocolError.invalidMessage }
    return MirrorRetainedText(text: text, truncated: truncated)
  }

  func view(_ id: UUID) -> GhosttySurfaceView? {
    manager.activeWorktreeStates.lazy.compactMap { $0.surfaces[id] }.first
  }
}
