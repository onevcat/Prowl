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
    #expect(sent.value == [.task(.return, .init(id: "t", assignment: 2, submission: 2), reason: "Add a test")])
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
    // A change of a different item keeps the draft. The end of this item removes it.
    let other = Self.item(.question(.judgment), id: "p")
    await store.send(.itemsChanged([item, other])) { $0.items = [item, other] }
    await store.send(.itemsChanged([other])) {
      $0.items = [other]
      $0.drafts = [:]
      $0.failures = [:]
    }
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
    let pane = AgentPane(worktreeID: "/w", surfaceID: UUID())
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
