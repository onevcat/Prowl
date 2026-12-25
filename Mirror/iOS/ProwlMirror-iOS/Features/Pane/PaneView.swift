import SwiftUI

/// One Host pane (docs-ai 089 S2): the agent's conversation when the Host can serve it, the
/// terminal screen otherwise. The title carries the pane's state; one toolbar button switches
/// Chat and Terminal; a floating composer sits underneath.
struct PaneView: View {
  private let host: MirrorHostRecord?
  private let pane: MirrorPaneDescriptor
  private let opensOnAppear: Bool
  private let launched: Bool
  /// The first message of an agent this device just started, when it has one.
  private let kickoff: String?
  @State private var session: MirrorSession
  /// A new agent opens in Chat, not on the terminal: with the kickoff while the Host finds its
  /// transcript, or empty while the Host detects it. After `chatStartTimeout` without the
  /// conversation, the terminal shows.
  @State private var startsInChat: Bool
  @State private var userChoseMode = false
  @State private var isComposing = false
  /// The whole pane's height, reader and bottom bar together.
  @State private var paneHeight: CGFloat = 0
  @Environment(MirrorHostSessions.self) private var sessions
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.scenePhase) private var scenePhase

  /// A pane reached from the roster; `session` is a fresh, unopened connection to its Host.
  init(route: MirrorPaneRoute, session: MirrorSession) {
    host = route.host
    pane = route.pane
    opensOnAppear = true
    launched = route.launched
    kickoff = route.kickoff
    _startsInChat = State(initialValue: route.launched && Self.startsInChat(agent: route.pane.agent))
    _session = State(initialValue: session)
  }

  /// A session that is already connected, for fixtures and tests.
  init(session: MirrorSession, pane: MirrorPaneDescriptor, host: MirrorHostRecord?) {
    self.host = host
    self.pane = pane
    opensOnAppear = false
    launched = false
    kickoff = nil
    _startsInChat = State(initialValue: false)
    _session = State(initialValue: session)
  }

  /// The agents whose Chat the Host serves (`MirrorConversationAdapters` on the Mac). Another
  /// agent never gets a conversation, so its pane opens on the terminal at once.
  static func startsInChat(agent: String?) -> Bool {
    agent == "claude" || agent == "codex" || agent == "omp"
  }

  /// How long Chat waits for a new agent's transcript. Measured on a Mac (2026-11-21): the Host
  /// has it about 3 s (Claude Code) and 4 s (Codex) after the launch, and the roster asks every
  /// second meanwhile. A startup dialog that holds the agent gets the terminal soon.
  static let chatStartTimeout: Duration = .seconds(10)

  /// Whether a new agent's Chat can replace the wait. An agent started without a first message
  /// writes no transcript until it gets one, so a detected agent (`pending`) is enough: the Host
  /// streams its status and startup menus, and the composer sends the first message. The first
  /// subscription must be live: a second one sent while it opens has no way to tell the two
  /// `subscribed` answers apart, and the session drops the connection.
  static func chatIsReady(
    _ support: MirrorPaneDescriptor.ConversationSupport?, waitsForFirstMessage: Bool,
    status: MirrorSession.Status
  ) -> Bool {
    guard status == .live else { return false }
    return switch support {
    case .available: true
    case .pending: waitsForFirstMessage
    case .unsupported, nil: false
    }
  }

  /// The roster keeps refreshing behind this screen; it knows first when an agent appears.
  private var rosterPane: MirrorPaneDescriptor? {
    host.flatMap { sessions.existing(for: $0)?.panes.first { $0.id == pane.id } }
  }

  private var support: MirrorPaneDescriptor.ConversationSupport? {
    rosterPane?.conversation ?? session.pane?.conversation ?? pane.conversation
  }

  private var shown: MirrorPaneDescriptor { session.pane ?? pane }
  private var chatAvailable: Bool { session.supportsConversation && support != .unsupported }
  /// The live status from the conversation when there is one; the roster's "done" otherwise.
  private var state: MirrorPaneState {
    if session.agentState != nil, shown.agent != nil {
      return MirrorPaneState(agentState: session.agentState, hasAgent: true)
    }
    return MirrorPaneState(rosterPane ?? shown)
  }

  private var compactWhileComposing: Bool { isComposing && verticalSizeClass == .compact }
  private var showsKeyBar: Bool {
    session.mode == .screen && !startsInChat && session.keysAvailable && !compactWhileComposing
  }
  /// The height of the floating button row, less the gap the chat already leaves at its end.
  @ScaledMetric(relativeTo: .body) private var floatingRowHeight: CGFloat = 36
  /// The composer's width; the floating buttons line up with its edges.
  private var barWidth: CGFloat {
    session.mode == .conversation || startsInChat ? ConversationView.readableWidth + 8 : .infinity
  }

  /// While Chat waits for a new agent: asks for the roster every second instead of every 3 s,
  /// moves to the conversation once it is ready, and gives up on it after `chatStartTimeout`.
  private func awaitChat() async {
    guard startsInChat else { return }
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: Self.chatStartTimeout)
    while clock.now < deadline {
      if Self.chatIsReady(support, waitsForFirstMessage: kickoff == nil, status: session.status),
        session.supportsConversation
      {
        session.switchMode(.conversation)
      }
      if session.mode == .conversation { break }
      if let host { sessions.existing(for: host)?.refresh() }
      do { try await clock.sleep(for: .seconds(1)) } catch { return }
    }
    withAnimation(.snappy) { startsInChat = false }
  }

  /// The menu the agent waits on: Chat reads it from the conversation, Terminal from the Host's
  /// `screenPrompt` (docs-ai 089 S4).
  private var openPrompt: MirrorConversationEvent.Prompt? {
    session.mode == .conversation ? session.conversation.openScreenPrompt : session.screenPrompt
  }

  var body: some View {
    Group {
      switch session.mode {
      case .conversation:
        ConversationView(
          session: session, showsLatest: !compactWhileComposing,
          endClearance: isComposing && !compactWhileComposing ? floatingRowHeight : 0)
      case .screen:
        if startsInChat {
          MirrorChatStartingView(kickoff: kickoff)
        } else {
          ScreenView(session: session, showsControls: !compactWhileComposing)
            .scrollEdgeEffectHidden(showsKeyBar, for: .bottom)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // Floats over the reader at the composer's leading edge, in one row with the reader's Latest
    // at the trailing edge; neither takes height from the reader. A phone on its side has no
    // reader left above the composer, so the button moves to the navigation bar there.
    .overlay(alignment: .bottom) {
      if isComposing, !compactWhileComposing {
        Button {
          isComposing = false
        } label: {
          MirrorFloatingIcon(systemName: "keyboard.chevron.compact.down")
        }
        .mirrorFloatingButton()
        .accessibilityLabel("Hide Keyboard")
        .accessibilityIdentifier("mirror-dismiss-keyboard")
        .help("Hide the keyboard")
        .mirrorFloatingRow(.leading, maxWidth: barWidth)
      }
    }
    .animation(.snappy, value: isComposing)
    .safeAreaInset(edge: .top, spacing: 0) {
      if let problem = connectionProblem {
        MirrorPaneConnectionBanner(problem: problem, session: session)
          .padding(.horizontal).padding(.top, 4)
      }
    }
    // The reader normally fades under the composer. With terminal keys, the bar draws its
    // own edge so scrolling the key row cannot move the boundary above it.
    .safeAreaBar(edge: .bottom, spacing: 0) {
      VStack(spacing: 8) {
        if session.status == .live, session.supportsPromptRespond, let prompt = openPrompt,
          !(prompt.choices ?? []).isEmpty
        {
          // At most half the pane, so the reader keeps the context of the question.
          MirrorPromptPanel(
            prompt: prompt, answer: session.promptAnswer, maxHeight: paneHeight > 0 ? paneHeight / 2 : .infinity
          ) { choice, toggles in
            session.answerPrompt(prompt.id, choice: choice, toggles: toggles)
          }
          .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if state == .blocked, session.status == .live {
          MirrorBlockedStrip(
            kind: session.conversation.status?.kind, answersWithKeys: session.keysAvailable,
            showTerminal: terminalAnswer)
        }
        if showsKeyBar {
          MirrorKeyBar(session: session)
        }
        ComposerBar(session: session, isEditing: $isComposing)
      }
      .animation(.snappy, value: openPrompt?.id)
      .frame(maxWidth: barWidth)
      .padding(.horizontal, 12)
      .padding(.bottom, 6)
      .padding(.top, showsKeyBar ? 4 : 0)
      .frame(maxWidth: .infinity)
      .background {
        if showsKeyBar {
          Rectangle().fill(.background).ignoresSafeArea(edges: .bottom)
            .overlay(alignment: .top) { Divider() }
        }
      }
    }
    // Measured outside the bar, so its own height does not feed back into the measure.
    .onGeometryChange(for: CGFloat.self) {
      $0.size.height
    } action: {
      paneHeight = $0
    }
    .navigationBarTitleDisplayMode(.inline)
    .navigationTitle(shown.displayTitle)
    .toolbarRole(.editor)
    .toolbar {
      ToolbarItem(placement: .principal) {
        if !compactWhileComposing {
          PaneTitle(title: shown.displayTitle, state: state, location: location, status: session.status)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      ToolbarItemGroup(placement: .topBarTrailing) {
        if compactWhileComposing {
          hideKeyboardButton
        }
        if chatAvailable || session.mode == .conversation || startsInChat {
          let showsChat = session.mode == .conversation || startsInChat
          Button {
            userChoseMode = true
            if startsInChat {
              startsInChat = false
            } else {
              session.switchMode(session.mode == .conversation ? .screen : .conversation)
            }
          } label: {
            Label(
              showsChat ? "Terminal" : "Chat",
              systemImage: showsChat ? "apple.terminal" : "text.bubble")
          }
          .accessibilityIdentifier("pane-mode")
          .help(showsChat ? "Show the terminal screen" : "Show the agent's conversation")
        }
        menu
      }
    }
    .task {
      guard opensOnAppear, session.pane == nil else { return }
      if launched { session.expectAgent(of: pane) }
      session.open(pane, mode: pane.conversation == .available ? .conversation : .screen)
    }
    .onDisappear {
      guard opensOnAppear else { return }
      session.disconnect()
      if let host { sessions.existing(for: host)?.paneReleased(pane.id) }
    }
    // The roster connection pauses with the app (`MirrorHostSessions`); so does this pane's.
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .background: session.suspend()
      case .active: session.foreground()
      default: break
      }
    }
    .onChange(of: rosterPane) { _, current in
      if let current { session.refreshDescriptor(current) }
    }
    .onChange(of: support) { _, new in
      // A Shell pane that starts an agent moves to the conversation unless the person chose the screen.
      if new == .available, session.mode == .screen, session.supportsConversation, !userChoseMode {
        session.switchMode(.conversation)
      }
    }
    .task(id: startsInChat) { await awaitChat() }
  }

  /// A prompt the Host could not read as a menu has no answer buttons. The terminal screen shows
  /// it as it is, with the key bar under it.
  private var terminalAnswer: (() -> Void)? {
    guard session.mode == .conversation, session.keysAvailable else { return nil }
    return {
      userChoseMode = true
      isComposing = false
      session.switchMode(.screen)
    }
  }

  /// Away from Send and Stop: a tap meant to close the keyboard must never stop the agent.
  private var hideKeyboardButton: some View {
    Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { isComposing = false }
      .labelStyle(.iconOnly)
      .accessibilityIdentifier("mirror-dismiss-keyboard")
      .help("Hide the keyboard")
  }

  private var location: String {
    [shown.projectName, shown.worktreeName].compactMap { $0 }.joined(separator: " / ")
  }

  private var connectionProblem: MirrorPaneConnectionBanner.Problem? {
    if session.isSuspended { return nil }
    return switch session.status {
    case .live, .connecting, .subscribing, .choosingPane: nil
    case .takenOver: .takenOver
    case .disconnected, .hostStopped, .paneClosed, .incompatible: .lost(session.status.label)
    }
  }

  private var menu: some View {
    Menu {
      if session.mode == .screen {
        Button(session.showsHistory ? "Live Output" : "History", systemImage: "clock.arrow.circlepath") {
          if session.showsHistory {
            session.showsHistory = false
          } else {
            session.loadHistory(refresh: true)
          }
        }
        .disabled(!session.showsHistory && (!session.supportsHistory || session.status != .live))
      }
      if session.status == .takenOver {
        Button("Take Over", systemImage: "hand.raised") { session.retry(takeover: true) }
      } else if session.status != .live && session.status != .connecting && session.status != .subscribing {
        Button("Reconnect", systemImage: "arrow.clockwise") { session.retry() }
      }
      Divider()
      Button("Disconnect", systemImage: "xmark.circle", role: .destructive) { session.disconnect() }
    } label: {
      Label("Pane actions", systemImage: "ellipsis")
    }
    .accessibilityIdentifier("pane-actions")
    .help("History, reconnect and disconnect")
  }
}

/// The navigation title: the pane's name, and under it its state and where it runs.
private struct PaneTitle: View {
  let title: String
  let state: MirrorPaneState
  let location: String
  let status: MirrorSession.Status

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(title).font(.headline).lineLimit(1)
      HStack(spacing: 5) {
        if status == .connecting || status == .subscribing {
          ProgressView().controlSize(.mini).fixedSize()
          Text(status.label).foregroundStyle(.secondary)
        } else {
          MirrorStateLabel(state: state, showsQuiet: true)
            .fixedSize(horizontal: true, vertical: false)
          if !location.isEmpty {
            Text("·").foregroundStyle(.tertiary)
            Text(location).foregroundStyle(.secondary).lineLimit(1)
          }
        }
      }
      .font(.caption)
    }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("pane-title")
  }
}

/// A lost or taken-over connection: the reason in red and the way back.
struct MirrorPaneConnectionBanner: View {
  enum Problem: Equatable {
    case lost(String)
    case takenOver
  }

  let problem: Problem
  @Bindable var session: MirrorSession

  var body: some View {
    HStack(spacing: 10) {
      switch problem {
      case .lost(let reason):
        MirrorFailureLabel(text: reason)
        Spacer(minLength: 8)
        Button("Reconnect") { session.retry() }
          .font(.subheadline.weight(.semibold))
          .help("Connect to the pane again")
      case .takenOver:
        MirrorFailureLabel(text: String(localized: "Mirrored on another device"))
        Spacer(minLength: 8)
        Button("Take Over") { session.retry(takeover: true) }
          .font(.subheadline.weight(.semibold))
          .help("Mirror this pane here and end the other mirror")
      }
    }
    .font(.subheadline)
    .padding(.horizontal, 14).padding(.vertical, 10)
    .glassEffect(.regular, in: Capsule())
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("pane-connection-banner")
  }
}

/// The agent waits for a person, and the prompt panel cannot show the question: the Host did not
/// read it as a menu (docs-ai 089 S4), or it takes no answers from here. With keys, the person
/// answers on the terminal screen; Chat gets a button that goes there.
struct MirrorBlockedStrip: View {
  let kind: String?
  var answersWithKeys = false
  var showTerminal: (() -> Void)?

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        .accessibilityHidden(true)
      Text(Self.text(kind: kind, answersWithKeys: answersWithKeys)).font(.subheadline).lineLimit(2)
        .accessibilityIdentifier("pane-blocked-text")
      Spacer(minLength: 0)
      if let showTerminal {
        Button("Answer in Terminal", systemImage: "apple.terminal", action: showTerminal)
          .labelStyle(.titleOnly)
          .buttonStyle(.bordered)
          .controlSize(.small)
          .lineLimit(1)
          .fixedSize()
          .accessibilityIdentifier("pane-blocked-terminal")
          .help("Show the terminal screen and answer with the keys under it")
      }
    }
    .padding(.horizontal, 14).padding(.vertical, 10)
    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("pane-blocked")
  }

  /// Without keys the answer is possible only on the Mac, and the text says so.
  static func text(kind: String?, answersWithKeys: Bool) -> String {
    switch (kind, answersWithKeys) {
    case ("permission", true): String(localized: "Blocked · Waiting for a permission decision")
    case ("question", true): String(localized: "Blocked · Waiting for your answer")
    case ("auth", true): String(localized: "Blocked · Waiting for sign-in")
    case (_, true): String(localized: "Blocked · Waiting for you")
    case ("permission", false): String(localized: "Blocked · Waiting for a permission decision on the Mac")
    case ("question", false): String(localized: "Blocked · Waiting for your answer on the Mac")
    case ("auth", false): String(localized: "Blocked · Waiting for sign-in on the Mac")
    case (_, false): String(localized: "Blocked · Waiting for you on the Mac")
    }
  }
}

extension MirrorSession.Status {
  var displayColor: Color {
    switch self {
    case .live: .green
    case .disconnected, .takenOver, .hostStopped, .paneClosed, .incompatible: .red
    case .connecting, .choosingPane, .subscribing: .secondary
    }
  }
}

/// The symbol of a floating button in one square for every symbol, so the round buttons in a row
/// have the same size whatever their symbols' own widths.
struct MirrorFloatingIcon: View {
  let systemName: String
  @ScaledMetric(relativeTo: .body) private var side: CGFloat = 28

  var body: some View {
    Image(systemName: systemName)
      .font(.body.weight(.semibold))
      .frame(width: side, height: side)
  }
}

extension View {
  /// A round glass button that floats over the reader, just above the composer: Hide Keyboard and
  /// Latest.
  func mirrorFloatingButton() -> some View {
    buttonStyle(.glass).buttonBorderShape(.circle)
  }

  /// Places a floating button at one edge of the composer, which is `maxWidth` wide (the chat's
  /// readable width, or the full width) with the pane's margins.
  func mirrorFloatingRow(_ edge: HorizontalAlignment, maxWidth: CGFloat) -> some View {
    frame(maxWidth: maxWidth, alignment: Alignment(horizontal: edge, vertical: .center))
      .padding(.horizontal, 12)
      .padding(.bottom, 8)
      .frame(maxWidth: .infinity)
      .transition(.scale(scale: 0.6, anchor: UnitPoint(x: edge == .leading ? 0 : 1, y: 1)).combined(with: .opacity))
  }
}
