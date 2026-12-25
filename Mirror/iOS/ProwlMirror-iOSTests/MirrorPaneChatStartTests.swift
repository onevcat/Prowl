import Testing

@testable import ProwlMirror_iOS

@MainActor
struct MirrorPaneChatStartTests {
  @Test func ohMyPiStartsInChatButPiOpensTheTerminal() {
    #expect(PaneView.startsInChat(agent: "omp"))
    #expect(!PaneView.startsInChat(agent: "pi"))
  }

  @Test func aKickoffWaitsForTheTranscript() {
    #expect(PaneView.chatIsReady(.available, waitsForFirstMessage: false, status: .live))
    #expect(!PaneView.chatIsReady(.pending, waitsForFirstMessage: false, status: .live))
    #expect(!PaneView.chatIsReady(.unsupported, waitsForFirstMessage: false, status: .live))
    #expect(!PaneView.chatIsReady(nil, waitsForFirstMessage: false, status: .live))
  }

  /// Without a first message the agent writes no transcript, so a detected agent opens Chat.
  @Test func anEmptyLaunchNeedsOnlyTheDetectedAgent() {
    #expect(PaneView.chatIsReady(.available, waitsForFirstMessage: true, status: .live))
    #expect(PaneView.chatIsReady(.pending, waitsForFirstMessage: true, status: .live))
    #expect(!PaneView.chatIsReady(.unsupported, waitsForFirstMessage: true, status: .live))
    #expect(!PaneView.chatIsReady(nil, waitsForFirstMessage: true, status: .live))
  }

  /// A Host can report the agent while the terminal subscription still opens. Chat waits for
  /// it: two subscriptions in flight cannot be told apart.
  @Test(arguments: [MirrorSession.Status.connecting, .subscribing, .disconnected, .takenOver])
  func chatWaitsForTheFirstSubscription(status: MirrorSession.Status) {
    #expect(!PaneView.chatIsReady(.available, waitsForFirstMessage: true, status: status))
    #expect(!PaneView.chatIsReady(.pending, waitsForFirstMessage: true, status: status))
  }

  /// The prompt to send the first message shows only while the Host has answered and the
  /// connection can send it.
  @Test func theFirstMessagePromptNeedsAUsableConnection() {
    var store = MirrorConversationStore()
    #expect(!ConversationView.asksForFirstMessage(store, status: .live))
    store.apply(events: [
      .init(.sessionPending, .session(.init()), at: nil, source: .transcript, sequence: 1)
    ], sequence: 1)
    #expect(ConversationView.asksForFirstMessage(store, status: .live))
    #expect(ConversationView.asksForFirstMessage(store, status: .subscribing))
    for status in [MirrorSession.Status.disconnected, .connecting, .takenOver, .hostStopped, .paneClosed] {
      #expect(!ConversationView.asksForFirstMessage(store, status: status))
    }
  }
}
