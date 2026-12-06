import Testing

@testable import ProwlMirror_iOS

struct MirrorPaneChatStartTests {
  @Test func aKickoffWaitsForTheTranscript() {
    #expect(PaneView.chatIsReady(.available, waitsForFirstMessage: false))
    #expect(!PaneView.chatIsReady(.pending, waitsForFirstMessage: false))
    #expect(!PaneView.chatIsReady(.unsupported, waitsForFirstMessage: false))
    #expect(!PaneView.chatIsReady(nil, waitsForFirstMessage: false))
  }

  /// Without a first message the agent writes no transcript, so a detected agent opens Chat.
  @Test func anEmptyLaunchNeedsOnlyTheDetectedAgent() {
    #expect(PaneView.chatIsReady(.available, waitsForFirstMessage: true))
    #expect(PaneView.chatIsReady(.pending, waitsForFirstMessage: true))
    #expect(!PaneView.chatIsReady(.unsupported, waitsForFirstMessage: true))
    #expect(!PaneView.chatIsReady(nil, waitsForFirstMessage: true))
  }
}
