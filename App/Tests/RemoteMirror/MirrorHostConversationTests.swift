import Foundation
import Network
import Observation
import Synchronization
import Testing

@testable import Prowl

/// `conversation-v1` over the real loopback Host: snapshot, acknowledged batches, resume by
/// sequence, representation switches, and transcript changes (docs-ai 087).
@MainActor
struct MirrorHostConversationTests {
  @Test(.timeLimit(.minutes(1))) func replaysThenStreamsOneBatchAtATime() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    let replay = try await fixture.collect(until: .userMessage, lease: lease)
    #expect(replay.map(\.kind).contains(.agentStatus))
    #expect(replay.map(\.kind).contains(.sessionStarted))
    #expect(replay.map(\.sequence) == replay.map(\.sequence).sorted())
    #expect(fixture.host.subscriberCount == 1)

    try fixture.append(Self.claudeUser("two"))
    let second = try #require(await fixture.next())
    #expect(second.kind == .conversationEvents)
    #expect(Self.texts(second) == ["two"])
    // Without an acknowledgement the Host holds the next batch; it arrives after the ack.
    try fixture.append(Self.claudeUser("three"))
    fixture.acknowledge(second, lease: lease)
    let third = try #require(await fixture.next())
    #expect(third.kind == .conversationEvents)
    #expect(Self.texts(third) == ["three"])
    #expect((third.sequence ?? 0) > (second.sequence ?? 0))
  }

  @Test(.timeLimit(.minutes(1))) func wrongAcknowledgementClosesTheConnection() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    _ = try await fixture.collect(until: .userMessage, lease: lease)
    try fixture.append(Self.claudeUser("two"))
    let batch = try #require(await fixture.next())
    fixture.peer.connection.send(.acknowledge(.init(sequence: (batch.sequence ?? 0) + 5, subscriptionID: lease)))
    let closed = await fixture.next()
    #expect(closed == nil)
  }

  @Test(.timeLimit(.minutes(1))) func unsupportedPaneFailsWithoutClosingAndTextStillWorks() async throws {
    let fixture = try await Fixture(transcript: [], agent: nil)
    defer { fixture.tearDown() }
    fixture.peer.connection.send(
      .subscribe(.init(paneID: fixture.source.id, representation: .conversation, intent: .ifFree)))
    let failure = try #require(await fixture.next())
    #expect(failure.kind == .failure && failure.error?.hasPrefix("CONVERSATION_UNSUPPORTED") == true)
    #expect(fixture.host.subscriberCount == 0)
    fixture.peer.connection.send(.subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .ifFree)))
    let subscribed = await fixture.next()
    #expect(subscribed?.kind == .subscribed)
    let frame = await fixture.next()
    #expect(frame?.kind == .textFrame)
  }

  @Test(.timeLimit(.minutes(1))) func sameConnectionSwitchesRepresentationAndKeepsSequences() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    fixture.peer.connection.send(.subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .ifFree)))
    let subscribedText = await fixture.next()
    #expect(subscribedText?.kind == .subscribed)
    let frame = await fixture.next()
    #expect(frame?.kind == .textFrame)
    let lease = try await fixture.subscribeConversation()
    let replay = try await fixture.collect(until: .userMessage, lease: lease)
    #expect(fixture.host.subscriberCount == 1)
    let latest = try #require(replay.last?.sequence)
    fixture.peer.connection.send(.subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .ifFree)))
    let subscribedAgain = await fixture.next()
    #expect(subscribedAgain?.kind == .subscribed)
    let frameAgain = await fixture.next()
    #expect(frameAgain?.kind == .textFrame)
    // Back to the conversation: the feed survived, so `since` resumes after the known sequence.
    fixture.peer.connection.send(
      .subscribe(
        .init(paneID: fixture.source.id, representation: .conversation, intent: .ifFree, since: latest)))
    let resubscribed = await fixture.next()
    #expect(resubscribed?.kind == .subscribed)
    let snapshot = try #require(await fixture.next())
    #expect(snapshot.kind == .conversationSnapshot && snapshot.gap == false)
    #expect((snapshot.conversationEvents ?? []).allSatisfy { $0.sequence > latest })
    guard case .conversationSnapshot(let payload) = snapshot else { return }
    #expect(payload.session?.id == "s1")
  }

  @Test(.timeLimit(.minutes(1)), arguments: [DetectedAgent.claude, .omp])
  func reconnectResumesBySequenceFromTheRetainedFeed(agent: DetectedAgent) async throws {
    let fixture = try await Fixture(transcript: [Self.user("hello", agent: agent)], agent: agent)
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    let replay = try await fixture.collect(until: .userMessage, lease: lease)
    let latest = try #require(replay.last?.sequence)
    fixture.peer.connection.close()
    try fixture.append(Self.user("after", agent: agent))
    let again = try await Peer(port: fixture.port, key: fixture.host.pairingKey)
    defer { again.connection.close() }
    again.connection.send(
      .subscribe(
        .init(paneID: fixture.source.id, representation: .conversation, intent: .ifFree, since: latest)))
    let subscribed = await again.next()
    #expect(subscribed?.kind == .subscribed)
    var received: [MirrorConversationEvent] = []
    while !received.contains(where: { event in
      if case .message(let message) = event.payload { return message.text.text == "after" }
      return false
    }) {
      let message = try #require(await again.next())
      #expect(message.kind == .conversationSnapshot || message.kind == .conversationEvents)
      #expect(message.gap != true)
      received += message.conversationEvents ?? []
      if let sequence = message.sequence, let subscription = message.subscriptionID,
        !(message.conversationEvents ?? []).isEmpty
      {
        again.connection.send(.acknowledge(.init(sequence: sequence, subscriptionID: subscription)))
      }
    }
    #expect(received.allSatisfy { $0.sequence > latest })
    #expect(!received.map(\.kind).contains(.sessionStarted))
  }

  @Test(.timeLimit(.minutes(1))) func transcriptChangeAnnouncesANewSession() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    _ = try await fixture.collect(until: .userMessage, lease: lease)
    let second = try Fixture.temporaryTranscript([Self.claudeUser("fresh", session: "s2")])
    defer { try? FileManager.default.removeItem(at: second) }
    fixture.source.setTranscript(second)
    let events = try await fixture.collect(until: .userMessage, lease: lease)
    let kinds = events.map(\.kind)
    #expect(kinds.contains(.sessionChanged) && kinds.contains(.sessionStarted))
    let sessionIDs = events.compactMap { event -> String? in
      if case .session(let session) = event.payload { return session.id }
      return nil
    }
    #expect(sessionIDs.contains("s2"))
  }

  @Test(.timeLimit(.minutes(1))) func ompWaitsForPaneEvidenceBeforeReadingARecentFile() async throws {
    let fixture = try await Fixture(transcript: [Self.user("other pane", agent: .omp)], agent: .omp)
    defer { fixture.tearDown() }
    fixture.source.setSession(.init(id: "other", transcriptPath: fixture.transcript, source: .recentFile))
    #expect(fixture.source.panes().first?.conversation == .pending)
    let lease = try await fixture.subscribeConversation()
    let snapshot = try #require(await fixture.next())
    #expect(snapshot.kind == .conversationSnapshot)
    #expect(snapshot.conversationEvents?.contains { $0.kind == .sessionPending } == true)
    #expect(Self.texts(snapshot).isEmpty)
    fixture.acknowledge(snapshot, lease: lease)

    let own = try Fixture.temporaryTranscript([Self.user("my pane", agent: .omp)])
    defer { try? FileManager.default.removeItem(at: own) }
    fixture.source.setSession(.init(id: "own", transcriptPath: own, source: .transcriptMatch, confidence: .high))
    #expect(fixture.source.panes().first?.conversation == .available)
    let replay = try await fixture.collect(until: .userMessage, lease: lease)
    let messages = replay.compactMap { event -> String? in
      if case .message(let message) = event.payload { return message.text.text }
      return nil
    }
    #expect(messages == ["my pane"])
  }

  @Test(.timeLimit(.minutes(1))) func ompStreamsToolResultsAndPaneStatus() async throws {
    let fixture = try await Fixture(
      transcript: [
        #"{"type":"session","id":"s","cwd":"/repo"}"#,
        #"{"type":"message","message":{"role":"user","content":"Where am I?"}}"#,
        #"{"type":"message","message":{"role":"assistant","stopReason":"toolUse","content":["#
          + #"{"type":"toolCall","id":"pwd","name":"bash","arguments":{"command":"pwd"}}]}}"#,
      ], agent: .omp)
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    let replay = try await fixture.collect(until: .toolStarted, lease: lease)
    #expect(replay.contains { $0.kind == .userMessage })
    #expect(
      replay.contains { event in
        if case .status(let status) = event.payload { return status.state == .working }
        return false
      })
    try fixture.append(
      #"{"type":"message","message":{"role":"toolResult","toolCallId":"pwd","toolName":"bash","isError":false,"#
        + #""content":[{"type":"text","text":"/repo"}]}}"#)
    let results = try await fixture.collect(until: .toolCompleted, lease: lease)
    guard case .toolEnd(let end) = try #require(results.last).payload else {
      Issue.record("expected a tool result")
      return
    }
    #expect(end.id == "pwd" && end.output?.text == "/repo")
    #expect(!results.contains { $0.kind == .agentStatus })
    fixture.source.setState(.idle, reason: .programStatus(.idle))
    let changes = try await fixture.collect(until: .agentStatus, lease: lease)
    guard case .status(let status) = try #require(changes.last).payload else {
      Issue.record("expected the pane status")
      return
    }
    #expect(status.state == .idle)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [DetectedAgent.claude, .omp])
  func statusChangesBecomeEvents(agent: DetectedAgent) async throws {
    let fixture = try await Fixture(transcript: [Self.user("hello", agent: agent)], agent: agent)
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    _ = try await fixture.collect(until: .userMessage, lease: lease)
    fixture.source.setState(.blocked, reason: .programStatus(.blocked(.permission)))
    let events = try await fixture.collect(until: .agentStatus, lease: lease)
    guard case .status(let status) = try #require(events.last(where: { $0.kind == .agentStatus })).payload else {
      Issue.record("expected a status payload")
      return
    }
    #expect(status.state == .blocked && status.kind == "permission")
  }

  /// The roster reply keeps the source's agent fields; it only decides `busy`.
  @Test(.timeLimit(.minutes(1))) func listPassesAgentAndConversationSupportThrough() async throws {
    let fixture = try await Fixture(transcript: [])
    defer { fixture.tearDown() }
    fixture.peer.connection.send(.list)
    let list = try #require(await fixture.next())
    #expect(list.kind == .panes)
    let pane = try #require(list.panes?.first)
    #expect(pane.agent == "claude")
    #expect(pane.agentState != nil)
    #expect(pane.conversation == .available)
    #expect(pane.busy == false)
    #expect(pane.displayState == .done && pane.stateChangedAt == "2026-11-05T12:00:00.000Z")
    #expect(pane.tabTitle == "Fixture tab" && pane.worktreeName == "main")
    #expect(pane.repositoryColor == "mint" && pane.projectOrder == 2 && pane.groupName == "Apps")
    #expect(list.hostName == MirrorHostAddresses.computerName)
  }

  /// docs-ai 089 S4: a blocked pane's screen menu is the open prompt; it resolves when it closes.
  @Test(.timeLimit(.minutes(1))) func blockedScreenMenuOpensAndResolvesAPrompt() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    let lease = try await fixture.subscribeConversation()
    _ = try await fixture.collect(until: .userMessage, lease: lease)
    let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: "Fixtures/MirrorScreenPrompt/claude-2.1.318-ask-user-question.txt")
    fixture.source.screen = try String(contentsOf: fixtures, encoding: .utf8)
    fixture.source.setState(.blocked, reason: .native(.blocked))
    let opened = try await fixture.collect(until: .promptOpened, lease: lease)
    guard case .prompt(let prompt) = try #require(opened.last(where: { $0.kind == .promptOpened })).payload else {
      Issue.record("expected a prompt payload")
      return
    }
    #expect(prompt.id.hasPrefix("screen:"))
    #expect(prompt.kind == .question && prompt.freeform)
    #expect(prompt.title == "Which image format do you prefer for icons?")
    #expect(prompt.choices?.map(\.id) == ["1", "2", "3"])
    #expect(prompt.choices?.map(\.label) == ["PNG", "WebP", "SVG"])
    fixture.source.screen = "shell"
    fixture.source.setState(.working, reason: .native(.working))
    let resolved = try await fixture.collect(until: .promptResolved, lease: lease)
    guard case .prompt(let resolution) = try #require(resolved.last(where: { $0.kind == .promptResolved })).payload
    else {
      Issue.record("expected a prompt resolution")
      return
    }
    #expect(resolution.id == prompt.id && resolution.outcome == .unknown)
  }

  @Test func feedResolvesAPhoneAnswerWithItsOutcome() throws {
    let feed = MirrorConversationFeed()
    let prompt = try Self.permissionPrompt()
    let now = Date()
    feed.observeScreen(prompt, now: now)
    feed.observeScreen(prompt, now: now)
    let id = try #require(feed.openScreenPromptID)
    feed.noteScreenAnswer(promptID: id, option: prompt.options[3], permission: true, now: now)
    // The answered menu can stay on screen for a moment; it does not open again.
    feed.observeScreen(prompt, now: now.addingTimeInterval(0.5))
    feed.observeScreen(nil, now: now.addingTimeInterval(1))
    let events = feed.log.snapshot(since: nil).events
    #expect(events.map(\.kind) == [.promptOpened, .promptResolved])
    guard case .prompt(let resolution) = events[1].payload else {
      Issue.record("expected a prompt resolution")
      return
    }
    #expect(resolution.id == id && resolution.outcome == .denied && resolution.decidedBy == "mirror")
    #expect(events[0].source == .screen)
    #expect(feed.openScreenPromptID == nil)
  }

  /// Checking a box keeps the prompt: the feed sends it again under the same id with the new
  /// boxes, and never resolves it (a new prompt per key press flooded the chat).
  @Test func feedSendsNewBoxesUnderTheSameID() throws {
    func parse(_ name: String) throws -> MirrorScreenPrompt {
      try #require(MirrorScreenPrompt.parse(try String(contentsOf: Self.fixture(name), encoding: .utf8)))
    }
    let plain = try parse("claude-2.1.319-multi-select.txt")
    let checked = try parse("claude-2.1.319-multi-select-checked.txt")
    let feed = MirrorConversationFeed()
    let now = Date()
    feed.observeScreen(plain, now: now)
    feed.observeScreen(checked, now: now)
    feed.observeScreen(checked, now: now)
    let events = feed.log.snapshot(since: nil).events
    #expect(events.map(\.kind) == [.promptOpened, .promptOpened])
    let prompts = events.compactMap { event -> MirrorConversationEvent.Prompt? in
      if case .prompt(let prompt) = event.payload { return prompt }
      return nil
    }
    #expect(prompts.map(\.id) == [feed.openScreenPromptID, feed.openScreenPromptID])
    #expect(prompts.map { $0.multiSelect } == [true, true])
    #expect(prompts.last?.choices?.map(\.checked) == [true, false, false])
  }

  /// Terminal view: a text subscription that asks for it gets the open menu, then nil when it
  /// closes (089 S4 follow-up). Text frames keep flowing and need no change.
  @Test(.timeLimit(.minutes(1))) func textSubscriptionGetsTheOpenScreenPrompt() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    fixture.peer.connection.send(
      .subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .ifFree, includeScreenPrompt: true)))
    let lease = try #require(await fixture.peer.next()?.subscriptionID)
    func nextPrompt() async throws -> MirrorMessage.ScreenPromptPayload {
      while true {
        let message = try #require(await fixture.peer.next())
        switch message {
        case .textFrame(let frame):
          fixture.peer.connection.send(.acknowledge(.init(sequence: frame.sequence, subscriptionID: lease)))
        case .screenPrompt(let payload):
          return payload
        default:
          continue
        }
      }
    }
    fixture.source.screen = try String(contentsOf: Self.fixture("claude-2.1.319-review-answers.txt"), encoding: .utf8)
    fixture.source.setState(.blocked, reason: .native(.blocked))
    let opened = try await nextPrompt()
    #expect(opened.subscriptionID == lease)
    #expect(opened.prompt?.title == "Ready to submit your answers?")
    #expect(opened.prompt?.choices?.map(\.label) == ["Submit answers", "Cancel"])
    fixture.source.screen = "shell"
    fixture.source.setState(.working, reason: .native(.working))
    let closed = try await nextPrompt()
    #expect(closed.prompt == nil)
  }

  /// The same menu shown twice is two prompts, so an answer to the first cannot answer the
  /// second (089 review S4-R1).
  @Test func feedGivesEveryOpeningItsOwnID() throws {
    let feed = MirrorConversationFeed()
    let prompt = try Self.permissionPrompt()
    let now = Date()
    feed.observeScreen(prompt, now: now)
    let first = try #require(feed.openScreenPromptID)
    feed.observeScreen(nil, now: now)
    feed.observeScreen(prompt, now: now)
    let second = try #require(feed.openScreenPromptID)
    #expect(first != second && first.hasPrefix("screen:") && second.hasPrefix("screen:"))
    // A menu still on screen long after an answer is a prompt again.
    feed.noteScreenAnswer(promptID: second, option: prompt.options[0], permission: true, now: now)
    feed.observeScreen(prompt, now: now.addingTimeInterval(10))
    let third = try #require(feed.openScreenPromptID)
    #expect(third != second)
  }

  /// Losing the pane stops an answer that is waiting between keys (089 review S4-R2).
  @Test(.timeLimit(.minutes(1))) func takeoverStopsAnAnswerBetweenKeys() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    fixture.host.commandService = MirrorCommandService(router: CLICommandRouter())
    let lease = try await fixture.subscribeConversation()
    _ = try await fixture.collect(until: .userMessage, lease: lease)
    fixture.source.screen = try String(
      contentsOf: Self.fixture("claude-2.1.318-ask-user-question.txt"), encoding: .utf8)
    fixture.source.setState(.blocked, reason: .native(.blocked))
    let opened = try await fixture.collect(until: .promptOpened, lease: lease)
    guard case .prompt(let prompt) = try #require(opened.last(where: { $0.kind == .promptOpened })).payload else {
      Issue.record("expected a prompt payload")
      return
    }
    let gate = AsyncStream.makeStream(of: Void.self)
    let entered = AsyncStream.makeStream(of: Void.self)
    fixture.source.answerGate = (gate.stream, entered.continuation)
    let request = MirrorCommandRequest(
      requestID: UUID(),
      request: .init(command: .promptRespond(.init(pane: fixture.source.id.uuidString, prompt: prompt.id, choice: "2")))
    )
    fixture.peer.connection.send(.command(.init(subscriptionID: lease, commandRequest: request)))
    var enteredIterator = entered.stream.makeAsyncIterator()
    _ = await enteredIterator.next()
    let next = try await Peer(port: fixture.port, key: fixture.host.pairingKey)
    defer { next.connection.close() }
    next.connection.send(.subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .takeover)))
    #expect(await next.next()?.kind == .subscribed)
    gate.continuation.yield(())
    _ = await enteredIterator.next()
    #expect(fixture.source.answerLiveness == [true, false])
  }

  /// Losing the pane stops a key sequence between keys (089 review S4-R2, for `agentKeys`).
  @Test(.timeLimit(.minutes(1))) func takeoverStopsKeysBetweenPresses() async throws {
    let fixture = try await Fixture(transcript: [Self.claudeUser("hello")])
    defer { fixture.tearDown() }
    fixture.host.commandService = MirrorCommandService(router: CLICommandRouter())
    let lease = try await fixture.subscribeConversation()
    _ = try await fixture.collect(until: .userMessage, lease: lease)
    let gate = AsyncStream.makeStream(of: Void.self)
    let entered = AsyncStream.makeStream(of: Void.self)
    fixture.source.answerGate = (gate.stream, entered.continuation)
    let request = MirrorCommandRequest(
      requestID: UUID(),
      request: .init(command: .agentKeys(.init(pane: fixture.source.id.uuidString, keys: ["down", "enter"]))))
    fixture.peer.connection.send(.command(.init(subscriptionID: lease, commandRequest: request)))
    var enteredIterator = entered.stream.makeAsyncIterator()
    _ = await enteredIterator.next()
    let next = try await Peer(port: fixture.port, key: fixture.host.pairingKey)
    defer { next.connection.close() }
    next.connection.send(.subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .takeover)))
    #expect(await next.next()?.kind == .subscribed)
    gate.continuation.yield(())
    _ = await enteredIterator.next()
    #expect(fixture.source.answerLiveness == [true, false])
  }

  static func fixture(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: "Fixtures/MirrorScreenPrompt/\(name)")
  }

  static func permissionPrompt() throws -> MirrorScreenPrompt {
    try #require(
      MirrorScreenPrompt.parse(
        try String(contentsOf: fixture("claude-2.1.318-command-permission.txt"), encoding: .utf8)))
  }

  /// A shell command from a mirror goes to the source, which checks the prompt; the result says
  /// what was sent, in the shape `send` reports (089 follow-up). Control characters never reach it.
  @Test(.timeLimit(.minutes(1))) func shellSendGoesToTheSourceAndReportsWhatWasSent() async throws {
    let fixture = try await Fixture(transcript: [], agent: nil)
    defer { fixture.tearDown() }
    fixture.host.commandService = MirrorCommandService(router: CLICommandRouter())
    fixture.peer.connection.send(.subscribe(.init(paneID: fixture.source.id, representation: .text, intent: .ifFree)))
    let lease = try #require(await fixture.next()?.subscriptionID)
    func run(_ text: String) async throws -> MirrorJSON {
      let request = MirrorCommandRequest(
        requestID: UUID(), request: .init(command: .send(.init(pane: fixture.source.id, text: text))))
      fixture.peer.connection.send(.command(.init(subscriptionID: lease, commandRequest: request)))
      while true {
        let message = try #require(await fixture.next())
        if case .commandResult(let result) = message, result.commandResponse.requestID == request.requestID {
          return result.commandResponse.response
        }
      }
    }
    func field(_ json: MirrorJSON, _ path: String...) -> MirrorJSON? {
      path.reduce(json) { value, key in
        guard case .object(let object) = value else { return nil }
        return object[key]
      }
    }
    let sent = try await run("echo hi")
    #expect(field(sent, "ok") == .bool(true) && field(sent, "command") == .string("send"))
    #expect(field(sent, "data", "input", "bytes") == .number(7))
    #expect(field(sent, "data", "input", "trailing_enter_sent") == .bool(true))
    fixture.source.shellRefusal = "vim is running in this pane."
    let refused = try await run("ls")
    #expect(field(refused, "ok") == .bool(false) && field(refused, "error", "code") == .string("SHELL_REFUSED"))
    #expect(field(try await run("echo \u{1B}[31mred"), "ok") == .bool(false))
    #expect(fixture.source.shellLines == ["echo hi", "ls"])
  }

  /// docs-ai 089 S5: only navigation and control keys, at most eight, pass.
  @Test func agentKeysAllowOnlyNavigationAndControlKeys() {
    #expect(MirrorCommandRequest.AgentKeys(pane: "p", keys: ["esc"]).isAllowed)
    #expect(MirrorCommandRequest.AgentKeys(pane: "p", keys: ["shift-tab", "enter", "ctrl-c"]).isAllowed)
    #expect(!MirrorCommandRequest.AgentKeys(pane: "p", keys: []).isAllowed)
    #expect(!MirrorCommandRequest.AgentKeys(pane: "p", keys: ["a"]).isAllowed)
    #expect(!MirrorCommandRequest.AgentKeys(pane: "p", keys: ["cmd-q"]).isAllowed)
    #expect(!MirrorCommandRequest.AgentKeys(pane: "p", keys: Array(repeating: "up", count: 9)).isAllowed)
    // Nothing may follow Control-C, which can end the agent (089 review S5-R3).
    #expect(MirrorCommandRequest.AgentKeys(pane: "p", keys: ["esc", "ctrl-c"]).isAllowed)
    #expect(!MirrorCommandRequest.AgentKeys(pane: "p", keys: ["ctrl-c", "enter"]).isAllowed)
  }

  @Test func rosterDecorationsFollowTheSidebarLayout() {
    var layout = SidebarLayout()
    layout.items = [
      .repository("/b/"),
      .group(.init(id: UUID(), title: "Apps", repositoryIDs: ["/a/", "/c/"])),
    ]
    let decorations = MirrorRosterDecorations(
      layout: layout,
      appearances: ["/a/": .init(color: .mint), "/c/": .init(color: .custom(.init(red: 1, green: 0.5, blue: 0)))],
      customTitles: ["/b/": " Bee ", "/c/": "  "])
    #expect(decorations.project(for: "/b/") == .init(title: "Bee", color: nil, order: 0, group: nil))
    #expect(decorations.project(for: "/a/") == .init(title: nil, color: "mint", order: 1, group: "Apps"))
    #expect(decorations.project(for: "/c/") == .init(title: nil, color: "#FF8000", order: 2, group: "Apps"))
    #expect(decorations.project(for: "/missing/") == nil)
  }

  @Test func rosterTitleReplacesTheLaunchCommand() {
    let command = "env -u PROWL_LAUNCH_DISPATCH -u PROWL_LAUNCH_HOOK_ARG_0 claude"
    #expect(GhosttyMirrorPaneSource.rosterTitle(paneTitle: command, profileName: "Opus", agent: .claude) == "Opus")
    #expect(GhosttyMirrorPaneSource.rosterTitle(paneTitle: command, profileName: nil, agent: .claude) == "claude")
    // A mirror launch has no dispatch; its command names only the prompt and hook carriers.
    let interactive = "env -u PROWL_LAUNCH_PROMPT -u PROWL_LAUNCH_HOOK_TOKEN codex"
    #expect(GhosttyMirrorPaneSource.rosterTitle(paneTitle: interactive, profileName: "Luna", agent: .codex) == "Luna")
    #expect(GhosttyMirrorPaneSource.rosterTitle(paneTitle: " ", profileName: nil, agent: nil) == "Shell")
    #expect(
      GhosttyMirrorPaneSource.rosterTitle(paneTitle: "Fix tests", profileName: "Opus", agent: .claude) == "Fix tests")
    #expect(
      GhosttyMirrorPaneSource.rosterTitle(paneTitle: "env | grep X", profileName: "Opus", agent: nil) == "env | grep X")
    #expect(
      GhosttyMirrorPaneSource.rosterTitle(paneTitle: "⠦ Run tests | Kingfisher", profileName: nil, agent: .codex)
        == "Run tests | Kingfisher")
    #expect(
      GhosttyMirrorPaneSource.rosterTitle(
        customTitle: "Release audit", paneTitle: "Fix tests", profileName: "Opus", agent: .claude) == "Release audit")
    #expect(
      GhosttyMirrorPaneSource.rosterTitle(customTitle: "  ", paneTitle: "Fix tests", profileName: nil, agent: nil)
        == "Fix tests")
  }

  @Test func displayStateMapsTheMacStates() {
    #expect(GhosttyMirrorPaneSource.displayState(.done) == .done)
    #expect(GhosttyMirrorPaneSource.displayState(.blocked) == .blocked)
  }

  @Test func paneDescriptorsCarryAgentAndConversationSupport() {
    let claude = PaneAgentState(
      detectedAgent: .claude,
      session: .init(id: "s", transcriptPath: URL(filePath: "/tmp/x.jsonl"), source: .commandLine),
      state: .working)
    #expect(GhosttyMirrorPaneSource.conversationSupport(claude) == .available)
    var omp = PaneAgentState(detectedAgent: .omp, state: .idle)
    #expect(GhosttyMirrorPaneSource.conversationSupport(omp) == .pending)
    omp.session = claude.session
    #expect(GhosttyMirrorPaneSource.conversationSupport(omp) == .available)
    #expect(
      GhosttyMirrorPaneSource.conversationSupport(PaneAgentState(detectedAgent: .pi, state: .idle)) == .unsupported)
    #expect(
      GhosttyMirrorPaneSource.conversationSupport(PaneAgentState(detectedAgent: .codex, state: .idle)) == .pending)
    #expect(
      GhosttyMirrorPaneSource.conversationSupport(PaneAgentState(detectedAgent: .gemini, state: .idle)) == .unsupported)
    #expect(GhosttyMirrorPaneSource.conversationSupport(nil) == .unsupported)
  }

  // MARK: - Fixture

  private static func user(_ text: String, agent: DetectedAgent) -> String {
    if agent == .omp { return #"{"type":"message","message":{"role":"user","content":"\#(text)"}}"# }
    return claudeUser(text)
  }

  static func claudeUser(_ text: String, session: String = "s1") -> String {
    #"{"type":"user","sessionId":"\#(session)","cwd":"/repo","timestamp":"2026-11-03T14:18:56.620Z","#
      + #""promptId":"p","origin":{"kind":"human"},"message":{"role":"user","content":"\#(text)"}}"#
  }

  static func texts(_ message: MirrorMessage) -> [String] {
    (message.conversationEvents ?? []).compactMap { event -> String? in
      if case .message(let message) = event.payload { return message.text.text }
      return nil
    }
  }

  @MainActor final class Source: MirrorPaneSource {
    let id = UUID()
    private(set) var state: PaneAgentState?
    func panes() -> [MirrorPaneDescriptor] {
      [
        MirrorPaneDescriptor(
          id: id, title: "Fixture", directory: "/", busy: false, agent: state?.detectedAgent?.rawValue,
          agentState: state.map { MirrorConversationEvent.AgentState(rawValue: $0.state.rawValue) ?? .unknown },
          conversation: GhosttyMirrorPaneSource.conversationSupport(state),
          displayState: .done, stateChangedAt: "2026-11-05T12:00:00.000Z", tabTitle: "Fixture tab",
          worktreeName: "main", repositoryColor: "mint", projectOrder: 2, groupName: "Apps")
      ]
    }
    func snapshot(_ id: UUID) throws -> MirrorFrame { MirrorFrame(columns: 80, rows: 24, bytes: Data("x".utf8)) }
    func write(_ bytes: Data, to id: UUID) throws {}
    var screen = "shell"
    func activeText(_ id: UUID) throws -> String { screen }
    /// Holds `answerPrompt` until the stream yields; tells the continuation when it starts and
    /// when it has checked liveness again.
    var answerGate: (AsyncStream<Void>, AsyncStream<Void>.Continuation)?
    private(set) var answerLiveness: [Bool] = []
    func answerPrompt(
      _ id: String, choice: MirrorScreenPrompt.Target, in pane: UUID, isLive: @escaping @MainActor () -> Bool
    ) async -> MirrorPromptAnswer {
      answerLiveness.append(isLive())
      if let (gate, entered) = answerGate {
        entered.yield(())
        for await _ in gate { break }
      }
      answerLiveness.append(isLive())
      answerGate?.1.yield(())
      return .refused(code: "PROMPT_CLOSED", message: "Test")
    }
    func pressKeys(_ keys: [String], in pane: UUID, isLive: @escaping @MainActor () -> Bool) async -> String? {
      answerLiveness.append(isLive())
      if let (gate, entered) = answerGate {
        entered.yield(())
        for await _ in gate { break }
      }
      answerLiveness.append(isLive())
      answerGate?.1.yield(())
      return nil
    }
    func agentState(_ id: UUID) -> PaneAgentState? { state }

    private(set) var shellLines: [String] = []
    var shellRefusal: String?
    func sendShellLine(_ text: String, in pane: UUID, isLive: @escaping @MainActor () -> Bool) -> String? {
      shellLines.append(text)
      return shellRefusal
    }

    func setAgent(_ agent: DetectedAgent?, transcript: URL?) {
      guard let agent else {
        state = nil
        return
      }
      state = PaneAgentState(
        detectedAgent: agent,
        session: transcript.map { .init(id: "s", transcriptPath: $0, source: .commandLine, confidence: .exact) },
        state: .working)
    }

    func setSession(_ session: AgentSession) {
      state?.session = session
    }

    func setTranscript(_ url: URL) {
      state?.session = .init(id: "s2", transcriptPath: url, source: .commandLine, confidence: .exact)
    }

    func setState(_ raw: AgentRawState, reason: AgentStateDecisionReason) {
      state?.state = raw
      state?.decision = .init(state: raw, reason: reason)
    }
  }

  private static let identity = MirrorHostIdentity(
    id: UUID(),
    devices: [
      .init(id: UUID(), name: "Test device", key: Data(repeating: 9, count: 32), pairedAt: Date())
    ])

  /// An authenticated client whose messages are read through `next()`.
  @MainActor final class Peer {
    let connection: MirrorConnection
    private let inbox = MirrorTestInbox()

    init(port: UInt16, key: String) async throws {
      let ready = AsyncStream.makeStream(of: Bool.self)
      let inbox = self.inbox
      let device = MirrorHostConversationTests.identity.devices[0]
      let peer = MirrorConnection(
        NWConnection(
          host: "127.0.0.1", port: .init(rawValue: port)!,
          using: try MirrorConnection.parameters(keys: [(device.id.uuidString, device.key)])))
      connection = peer
      peer.onMessage = { message in
        switch message {
        case .challenge(let challenge):
          peer.send(
            .authenticate(
              .init(
                deviceID: device.id,
                proof: MirrorAuthentication.proof(
                  key: device.key, host: challenge.hostID, nonce: challenge.nonce, purpose: "device",
                  identity: device.id.uuidString))))
        case .authenticated: ready.continuation.yield(true)
        default: inbox.push(message)
        }
      }
      peer.onClose = { _ in
        ready.continuation.yield(false)
        inbox.finish()
      }
      peer.start()
      var readiness = ready.stream.makeAsyncIterator()
      try #require(await readiness.next() == true)
      ready.continuation.finish()
    }

    func next() async -> MirrorMessage? { await inbox.next() }
  }

  @MainActor final class Fixture {
    let source = Source()
    let host: MirrorHost
    let port: UInt16
    let peer: Peer
    let transcript: URL
    private let suite = TestDefaultsSuite()

    init(transcript lines: [String], agent: DetectedAgent? = .claude) async throws {
      transcript = try Self.temporaryTranscript(lines)
      source.setAgent(agent, transcript: transcript)
      host = MirrorHost(
        source: source, defaults: suite.defaults, enabled: true, loadIdentity: { MirrorHostConversationTests.identity },
        saveIdentity: { _ in })
      host.address = "127.0.0.1"
      host.port = String(try MirrorTestPort.unusedPort())
      try await MirrorTestPort.startHost(host)
      port = UInt16(host.port)!
      peer = try await Peer(port: port, key: host.pairingKey)
    }

    func tearDown() {
      peer.connection.close()
      host.stop()
      suite.remove()
      try? FileManager.default.removeItem(at: transcript)
    }

    static func temporaryTranscript(_ lines: [String]) throws -> URL {
      let url = FileManager.default.temporaryDirectory.appending(path: "mirror-host-\(UUID().uuidString).jsonl")
      try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url, options: .atomic)
      return url
    }

    func append(_ line: String) throws {
      let handle = try FileHandle(forWritingTo: transcript)
      try handle.seekToEnd()
      try handle.write(contentsOf: Data((line + "\n").utf8))
      try handle.close()
    }

    func next() async -> MirrorMessage? { await peer.next() }

    func subscribeConversation() async throws -> UUID {
      peer.connection.send(.subscribe(.init(paneID: source.id, representation: .conversation, intent: .ifFree)))
      let subscribed = try #require(await peer.next())
      #expect(subscribed.kind == .subscribed)
      return try #require(subscribed.subscriptionID)
    }

    func acknowledge(_ message: MirrorMessage, lease: UUID) {
      guard let sequence = message.sequence, !(message.conversationEvents ?? []).isEmpty else { return }
      peer.connection.send(.acknowledge(.init(sequence: sequence, subscriptionID: lease)))
    }

    /// Reads snapshot and event batches, acknowledging each, until `kind` has been seen.
    func collect(until kind: MirrorConversationEvent.Kind, lease: UUID) async throws -> [MirrorConversationEvent] {
      var received: [MirrorConversationEvent] = []
      while !received.contains(where: { $0.kind == kind }) {
        let message = try #require(await peer.next())
        #expect(message.kind == .conversationSnapshot || message.kind == .conversationEvents)
        #expect(message.subscriptionID == lease)
        received += message.conversationEvents ?? []
        acknowledge(message, lease: lease)
      }
      return received
    }
  }
}

/// Messages a connection received, handed out one at a time. A plain queue under a lock
/// keeps the non-Sendable stream iterator out of the main-actor fixture.
private nonisolated final class MirrorTestInbox: Sendable {
  private struct State {
    var queue: [MirrorMessage] = []
    var waiters: [CheckedContinuation<MirrorMessage?, Never>] = []
    var finished = false
  }
  private let state = Mutex(State())

  func push(_ message: MirrorMessage) {
    let waiter = state.withLock { state -> CheckedContinuation<MirrorMessage?, Never>? in
      if state.waiters.isEmpty {
        state.queue.append(message)
        return nil
      }
      return state.waiters.removeFirst()
    }
    waiter?.resume(returning: message)
  }

  func finish() {
    let waiters = state.withLock { state in
      state.finished = true
      defer { state.waiters.removeAll() }
      return state.waiters
    }
    for waiter in waiters { waiter.resume(returning: nil) }
  }

  func next() async -> MirrorMessage? {
    await withCheckedContinuation { continuation in
      let ready = state.withLock { state -> MirrorMessage?? in
        if !state.queue.isEmpty { return .some(state.queue.removeFirst()) }
        if state.finished { return .some(nil) }
        state.waiters.append(continuation)
        return nil
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }
}
