import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct NeedsYouFeatureTests {
  private static func item(_ kind: NeedsYouItem.Kind, id: String = "q", submission: Int = 1) -> NeedsYouItem {
    NeedsYouItem(
      id: id, kind: kind, time: Date(timeIntervalSinceReferenceDate: 0), missionID: "m", agentID: "lead",
      task: .init(id: id, assignment: submission, submission: submission), text: "Text", missionName: "Work",
      outcome: .succeeded)
  }

  private func makeStore(
    _ items: [NeedsYouItem], failure: NeedsYouFailure? = nil, sent: LockIsolated<[NeedsYouDecision]> = .init([])
  ) -> TestStoreOf<NeedsYouFeature> {
    var state = NeedsYouFeature.State()
    state.items = items
    return TestStore(initialState: state) {
      NeedsYouFeature()
    } withDependencies: {
      $0.terminalClient.answerNeedsYou = { decision in
        sent.withValue { $0.append(decision) }
        return failure
      }
    }
  }

  /// The answer ends when the test says so.
  private func makeSlowStore(
    _ item: NeedsYouItem, draft: String? = nil
  ) -> (TestStoreOf<NeedsYouFeature>, AsyncStream<NeedsYouFailure?>.Continuation) {
    var state = NeedsYouFeature.State()
    state.items = [item]
    if let draft { state.drafts = [item.version: draft] }
    let (answers, answer) = AsyncStream.makeStream(of: NeedsYouFailure?.self)
    let store = TestStore(initialState: state) {
      NeedsYouFeature()
    } withDependencies: {
      $0.terminalClient.answerNeedsYou = { _ in
        for await failure in answers { return failure }
        return nil
      }
    }
    return (store, answer)
  }

  @Test func anAnswerSendsTheVersionThatTheListShowed() async {
    let sent = LockIsolated<[NeedsYouDecision]>([])
    let item = Self.item(.result(.succeeded), id: "t", submission: 2)
    let store = makeStore([item], sent: sent)
    let version = item.version
    // A return with no reason does nothing.
    await store.send(.answerTapped(.return, version: version))
    await store.send(.draftChanged(version: version, "Add a test")) { $0.drafts = [version: "Add a test"] }
    await store.send(.answerTapped(.return, version: version)) { $0.sending = [version] }
    await store.receive(.answerFinished(version: version, nil)) {
      $0.sending = []
      $0.items = []
      $0.drafts = [:]
    }
    #expect(
      sent.value == [
        .task(
          .return, .init(id: "t", assignment: 2, submission: 2), attempt: nil, .result, reason: "Add a test")
      ])
  }

  /// The lead came back and is gone again before the app got the answer about the first loss.
  @Test func anAnswerAboutALossOfTheLeadDoesNotTouchTheNextLoss() async {
    let (first, second) = (Self.item(.leadGone(event: 1, [.newSession])), Self.item(.leadGone(event: 2, [.newSession])))
    let (store, answer) = makeSlowStore(first)
    await store.send(.answerTapped(.recover(.newSession), version: first.version)) { $0.sending = [first.version] }
    await store.send(.itemsChanged([second])) {
      $0.items = [first, second]
      $0.ended = [first.version]
    }
    answer.yield(nil)
    await store.receive(.answerFinished(version: first.version, nil)) {
      $0.items = [second]
      $0.ended = []
      $0.sending = []
    }
    // A click on the old button.
    await store.send(.answerTapped(.recover(.newSession), version: first.version))
  }

  @Test func aSecondTapWaitsForTheFirstAnswer() async {
    let sent = LockIsolated<[NeedsYouDecision]>([])
    let item = Self.item(.question(.approval))
    let store = makeStore([item], sent: sent)
    store.exhaustivity = .off
    await store.send(.answerTapped(.approve, version: "q"))
    await store.send(.answerTapped(.decline, version: "q"))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(sent.value == [.text(question: "q", "Approved.")])
  }

  @Test func aFailureKeepsTheItemAndTheDraft() async {
    let item = Self.item(.question(.judgment))
    let store = makeStore([item], failure: .other)
    await store.send(.draftChanged(version: "q", "Blue")) { $0.drafts = ["q": "Blue"] }
    await store.send(.answerTapped(.reply, version: "q")) { $0.sending = ["q"] }
    await store.receive(.answerFinished(version: "q", .other)) {
      $0.sending = []
      $0.failures = ["q": .other]
    }
    // A change of a different item keeps the draft.
    let other = Self.item(.question(.judgment), id: "p")
    await store.send(.itemsChanged([item, other])) { $0.items = [item, other] }
  }

  /// The item ends while the person writes. The text does not go away without a word.
  @Test func aDraftStaysUntilThePersonDismissesIt() async {
    let (item, other) = (Self.item(.question(.judgment)), Self.item(.question(.judgment), id: "p"))
    let store = makeStore([item, other])
    await store.send(.draftChanged(version: "q", "Blue")) { $0.drafts = ["q": "Blue"] }
    await store.send(.itemsChanged([])) {
      $0.items = [item]
      $0.ended = ["q"]
    }
    #expect(store.state.isLost(item) && !store.state.canSend(.reply, to: item))
    await store.send(.dismissTapped(version: "q")) {
      $0.items = []
      $0.ended = []
      $0.drafts = [:]
    }
  }

  @Test func aCancelNeedsASecondStep() async {
    let sent = LockIsolated<[NeedsYouDecision]>([])
    let item = Self.item(.result(.failed), id: "t")
    let version = item.version
    let store = makeStore([item], sent: sent)
    await store.send(.cancelConfirmed(version: version))
    await store.send(.answerTapped(.cancel, version: version)) { $0.confirming = [version] }
    await store.send(.answerTapped(.cancel, version: version))
    await store.send(.cancelKept(version: version)) { $0.confirming = [] }
    // The confirmation is about one version of the item.
    await store.send(.answerTapped(.cancel, version: version)) { $0.confirming = [version] }
    let new = Self.item(.result(.failed), id: "t", submission: 2)
    await store.send(.itemsChanged([new])) {
      $0.items = [new]
      $0.confirming = []
    }
    #expect(sent.value.isEmpty)
    await store.send(.answerTapped(.cancel, version: new.version)) { $0.confirming = [new.version] }
    await store.send(.cancelConfirmed(version: new.version)) {
      $0.confirming = []
      $0.sending = [new.version]
    }
    await store.receive(.answerFinished(version: new.version, nil)) {
      $0.sending = []
      $0.items = []
    }
    #expect(sent.value.count == 1)
  }

  /// Later, the last step would be at the place where the person expects "Return".
  @Test func aCloseOfThePopoverEndsTheConfirmationAndKeepsTheDraft() async {
    let sent = LockIsolated<[NeedsYouDecision]>([])
    let item = Self.item(.result(.failed), id: "t")
    let version = item.version
    let store = makeStore([item], sent: sent)
    await store.send(.draftChanged(version: version, "Add a test")) { $0.drafts = [version: "Add a test"] }
    await store.send(.answerTapped(.cancel, version: version)) { $0.confirming = [version] }
    await store.send(.popoverClosed) { $0.confirming = [] }
    await store.send(.cancelConfirmed(version: version))
    #expect(sent.value.isEmpty)
  }

  /// The store ends the item, and the failure of the answer comes before or after the new list.
  @Test(arguments: [true, false])
  func anAnswerToAnItemThatEndedIsNotLost(listIsFirst: Bool) async {
    let item = Self.item(.question(.approval))
    let other = Self.item(.question(.judgment), id: "p")
    let (store, answer) = makeSlowStore(item, draft: "Only today")
    await store.send(.answerTapped(.approve, version: "q")) { $0.sending = ["q"] }
    if listIsFirst {
      await store.send(.itemsChanged([other])) {
        $0.items = [item, other]
        $0.ended = ["q"]
      }
      // The answer is on its way.
      #expect(!store.state.isLost(item) && !store.state.canSend(.approve, to: item))
    }
    answer.yield(.changed)
    await store.receive(.answerFinished(version: "q", .changed)) {
      $0.sending = []
      $0.failures = ["q": .changed]
    }
    if !listIsFirst {
      await store.send(.itemsChanged([other])) {
        $0.items = [item, other]
        $0.ended = ["q"]
      }
    }
    #expect(store.state.isLost(item) && !store.state.canSend(.approve, to: item))
    // The next change keeps it. Only the person removes it.
    await store.send(.itemsChanged([])) { $0.items = [item] }
    await store.send(.dismissTapped(version: "q")) {
      $0.items = []
      $0.ended = []
      $0.drafts = [:]
      $0.failures = [:]
    }
  }

  @Test func anAnswerThatWorkedLeavesNothing() async {
    let (store, answer) = makeSlowStore(Self.item(.question(.approval)))
    await store.send(.answerTapped(.approve, version: "q")) { $0.sending = ["q"] }
    await store.send(.itemsChanged([])) { $0.ended = ["q"] }
    answer.yield(nil)
    await store.receive(.answerFinished(version: "q", nil)) {
      $0.sending = []
      $0.items = []
      $0.ended = []
    }
  }

  @Test func aTextIsLongByItsLinesOnTheScreen() {
    func isLong(_ text: String) -> Bool { NeedsYouText.isLong(text, width: NeedsYouSection.width) }
    #expect(isLong(String(repeating: "汉", count: 300)))
    #expect(!isLong(String(repeating: "汉", count: 150)))
    #expect(isLong(String(repeating: "wide words ", count: 60)))
    #expect(!isLong("Which one?\nBlue\nGreen\n\nRed\nNone"))
    #expect(isLong("Which one?\nBlue\nGreen\n\nRed\nNone\nAll"))
    #expect(isLong(String(repeating: "i", count: 5_000)))
  }

  @Test func theAnswersFitTheItem() {
    #expect(Self.item(.question(.judgment)).answers == [.reply])
    #expect(Self.item(.question(.approval)).answers == [.decline, .approve])
    #expect(Self.item(.result(.failed)).answers == [.cancel, .return])
    var limit = Self.item(.question(.returnLimit))
    #expect(limit.answers == [.cancel, .return, .accept])
    limit.outcome = .failed
    #expect(limit.answers == [.cancel, .return])
    #expect(NeedsYouDecision(.accept, to: limit, text: "") == nil)
  }

  /// Only a new item makes a banner. It opens the pane of the agent.
  @Test(.dependencies, arguments: [true, false])
  func eachNewItemMakesOneBanner(isEnabled: Bool) async {
    var settings = GlobalSettings.default
    settings.systemNotificationsEnabled = isEnabled
    settings.notificationSound = .never
    settings.dockBounceMode = .off
    let banners = LockIsolated<[String]>([])
    let pane = AgentPane(worktreeID: "/w", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    let state = AppFeature.State(
      repositories: RepositoriesFeature.State(), settings: SettingsFeature.State(settings: settings))
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalClient.agentPane = { $0 == "lead" ? pane : nil }
      $0.systemNotificationClient.send = { title, body, worktreeID, surfaceID in
        #expect(worktreeID == pane.worktreeID && surfaceID == pane.surfaceID)
        banners.withValue { $0.append("\(title): \(body)") }
      }
    }
    let (old, new) = (Self.item(.question(.judgment), id: "old"), Self.item(.question(.approval)))
    await store.send(.terminalEvent(.needsYouChanged([old, new], new: [new])))
    await store.receive(\.needsYou.itemsChanged) { $0.needsYou.items = [old, new] }
    await store.send(
      .terminalEvent(.missionNotice(.init(kind: .noResult, missionName: "Work", agentID: "lead"))))
    await store.finish()
    #expect(banners.value.count == (isEnabled ? 2 : 0))
    if isEnabled {
      #expect(banners.value.first == "Work needs your approval: Text")
      #expect(banners.value.last?.hasPrefix("Work stopped without a result") == true)
    }
  }
}
