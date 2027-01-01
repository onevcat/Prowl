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

  /// The pane of a coordinator closed, and a resume brings its question back.
  @Test(arguments: [false, true])
  func theQuestionOfACoordinatorComesBackWithItsDraft(isDismissed: Bool) async {
    var item = Self.item(.question(.judgment))
    item.coordinatorID = "c"
    let store = makeStore([item])
    store.exhaustivity = .off
    await store.send(.draftChanged(version: "q", "Blue"))
    await store.send(.itemsChanged([]))
    #expect(store.state.isLost(item))
    #expect(item.lostAnswer != Self.item(.question(.judgment)).lostAnswer)
    if isDismissed { await store.send(.dismissTapped(version: "q")) }
    await store.send(.itemsChanged([item]))
    #expect(!store.state.isLost(item) && store.state.items == [item])
    #expect(store.state.drafts == (isDismissed ? [:] : ["q": "Blue"]))
  }

  private static func attempt(_ number: Int) -> NeedsYouItem {
    var item = item(.question(.returnLimit))
    item.attempt = number
    return item
  }

  /// The gate runs again while the person writes. Between the attempts the list has no such item.
  @Test(arguments: [true, false])
  func aNewAttemptTakesTheDraftOfTheOldOne(hasGap: Bool) async {
    let sent = LockIsolated<[NeedsYouDecision]>([])
    let (old, new) = (Self.attempt(1), Self.attempt(2))
    let store = makeStore([old], sent: sent)
    await store.send(.draftChanged(version: old.version, "Fix it")) { $0.drafts = [old.version: "Fix it"] }
    await store.send(.answerTapped(.cancel, version: old.version)) { $0.confirming = [old.version] }
    if hasGap {
      await store.send(.itemsChanged([])) {
        $0.ended = [old.version]
        $0.confirming = []
      }
    }
    await store.send(.itemsChanged([new])) {
      $0.items = [new]
      $0.ended = []
      $0.confirming = []
      $0.drafts = [new.version: "Fix it"]
      $0.renewed = [new.version]
    }
    #expect(sent.value.isEmpty && new.renewal.contains("attempt 2"))
    await store.send(.answerTapped(.return, version: old.version))
    await store.send(.answerTapped(.return, version: new.version)) { $0.sending = [new.version] }
    await store.receive(.answerFinished(version: new.version, nil)) {
      $0.sending = []
      $0.items = []
      $0.drafts = [:]
      $0.renewed = []
    }
    #expect(
      sent.value == [
        .task(
          .return, .init(id: "q", assignment: 1, submission: 1), attempt: 2, .question("q"), reason: "Fix it")
      ])
  }

  @Test func aNewVersionWithNoDraftIsOnlyANewItem() async {
    let (old, new) = (Self.item(.result(.succeeded)), Self.item(.result(.succeeded), submission: 2))
    let store = makeStore([old])
    await store.send(.itemsChanged([new])) { $0.items = [new] }
    #expect(new.renewal.contains("result 2"))
  }

  /// The answer about the old attempt is on its way when the new one comes. Two rows are only there until it ends.
  @Test(arguments: [true, false])
  func aNewAttemptWaitsForTheAnswerAboutTheOldOne(isRefused: Bool) async {
    let (old, new) = (Self.attempt(1), Self.attempt(2))
    let (store, answer) = makeSlowStore(old, draft: "Fix it")
    await store.send(.answerTapped(.return, version: old.version)) { $0.sending = [old.version] }
    await store.send(.itemsChanged([new])) {
      $0.items = [old, new]
      $0.ended = [old.version]
    }
    answer.yield(isRefused ? .changed : nil)
    await store.receive(.answerFinished(version: old.version, isRefused ? .changed : nil)) {
      $0.sending = []
      $0.items = [new]
      $0.ended = []
      $0.drafts = isRefused ? [new.version: "Fix it"] : [:]
      $0.renewed = isRefused ? [new.version] : []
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

  /// The popover closes only for a pane that opens. Without one, it would look as if the click worked.
  @Test(arguments: [true, false])
  func openPaneTellsThePopoverAboutAPaneThatOpens(_ hasPane: Bool) async {
    let item = Self.item(.question(.judgment))
    let pane = AgentPane(worktreeID: "/tmp/wt", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    let store = makeStore([item])
    store.dependencies.terminalClient.agentPane = { $0 == "lead" && hasPane ? pane : nil }
    await store.send(.openPaneTapped(version: item.version))
    if hasPane {
      await store.receive(.delegate(.openPane(pane))) { $0.openedPaneCount = 1 }
    }
    await store.finish()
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

  // MARK: - Old results

  private static func quiet(_ item: NeedsYouItem) -> NeedsYouItem {
    var item = item
    item.isQuiet = true
    return item
  }

  @Test func anOldResultMovesToItsSectionAndDoesNotCall() async {
    let (result, question) = (Self.item(.result(.succeeded), id: "t"), Self.item(.question(.judgment)))
    let store = makeStore([result])
    #expect(store.state.callsPerson && store.state.current == [result] && store.state.old.isEmpty)
    let old = Self.quiet(result)
    await store.send(.itemsChanged([old])) {
      $0.items = [old]
      $0.oldVersions = [old.version]
    }
    #expect(!store.state.callsPerson && store.state.current.isEmpty && store.state.old == [old])
    // The answers are the same as before.
    #expect(store.state.canSend(.accept, to: old))
    await store.send(.itemsChanged([old, question])) { $0.items = [old, question] }
    #expect(store.state.callsPerson && store.state.current == [question] && store.state.old == [old])
  }

  /// A row must not leave the place where the person writes, in either direction.
  @Test func aRowWithADraftStaysInItsSection() async {
    let result = Self.item(.result(.succeeded), id: "t")
    let (old, version) = (Self.quiet(result), result.version)
    let store = makeStore([result])
    await store.send(.draftChanged(version: version, "Add")) { $0.drafts = [version: "Add"] }
    await store.send(.itemsChanged([old])) { $0.items = [old] }
    #expect(store.state.current == [old] && !store.state.callsPerson)
    await store.send(.draftChanged(version: version, "")) { $0.drafts = [:] }
    await store.send(.itemsChanged([old])) { $0.oldVersions = [version] }
    await store.send(.draftChanged(version: version, "Add")) { $0.drafts = [version: "Add"] }
    await store.send(.itemsChanged([old]))
    #expect(store.state.old == [old])
  }

  /// The field of the Missions page is open, and it has no text yet.
  @Test func anItemWithAnOpenFieldInItsRowStaysInItsSection() async {
    let result = Self.item(.result(.succeeded), id: "t")
    let (old, version) = (Self.quiet(result), result.version)
    let store = makeStore([result])
    await store.send(.writingStarted(version: version)) { $0.writing = [version] }
    await store.send(.itemsChanged([old])) { $0.items = [old] }
    #expect(store.state.current == [old])
    await store.send(.writingEnded(version: version)) { $0.writing = [] }
    await store.send(.itemsChanged([old])) { $0.oldVersions = [version] }
  }

  /// The list can lose the item before the answer about it comes back.
  @Test(arguments: [nil, NeedsYouFailure.changed])
  func aRowThatSendsStaysInItsSection(_ failure: NeedsYouFailure?) async {
    let old = Self.quiet(Self.item(.result(.succeeded), id: "t"))
    let version = old.version
    let (store, answer) = makeSlowStore(old)
    await store.send(.itemsChanged([old])) { $0.oldVersions = [version] }
    await store.send(.answerTapped(.accept, version: version)) { $0.sending = [version] }
    await store.send(.itemsChanged([])) { $0.ended = [version] }
    #expect(store.state.old == [old] && store.state.current.isEmpty)
    answer.yield(failure)
    await store.receive(.answerFinished(version: version, failure)) {
      $0.sending = []
      if failure == nil {
        $0.items = []
        $0.ended = []
        $0.oldVersions = []
      } else {
        $0.failures = [version: .changed]
      }
    }
    // Nobody can answer it now. A closed section must not hide that.
    if failure != nil { await store.send(.itemsChanged([])) { $0.oldVersions = [] } }
  }

  @Test func aNewVersionOfAnOldResultIsCurrentAndTakesTheDraft() async {
    let old = Self.quiet(Self.item(.result(.succeeded), id: "t"))
    let new = Self.item(.result(.succeeded), id: "t", submission: 2)
    let store = makeStore([])
    await store.send(.itemsChanged([old])) {
      $0.items = [old]
      $0.oldVersions = [old.version]
    }
    await store.send(.draftChanged(version: old.version, "Add")) { $0.drafts = [old.version: "Add"] }
    await store.send(.itemsChanged([new])) {
      $0.items = [new]
      $0.oldVersions = []
      $0.drafts = [new.version: "Add"]
      $0.renewed = [new.version]
    }
    #expect(store.state.current == [new] && store.state.callsPerson)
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
    await store.receive(\.needsYou.itemsChanged) {
      $0.needsYou.items = [old, new]
      $0.repositories.missions.setCurrentIDs(["m"])
    }
    await store.send(
      .terminalEvent(.missionNotice(.init(kind: .noResult, missionName: "Work", agentID: "lead"))))
    await store.finish()
    #expect(banners.value.count == (isEnabled ? 2 : 0))
    if isEnabled {
      #expect(banners.value.first == "Work needs your approval: Text")
      #expect(banners.value.last?.hasPrefix("Work stopped without a result") == true)
    }
  }

  // MARK: - The row of the Missions page

  @Test func theFieldInTheRowOpensAndKeepsTheDraft() async {
    let item = Self.item(.result(.succeeded), id: "t")
    let version = item.version
    let store = makeStore([item])
    await store.send(.writingStarted(version: "gone"))
    await store.send(.writingStarted(version: version)) { $0.writing = [version] }
    await store.send(.draftChanged(version: version, "Add a test")) { $0.drafts = [version: "Add a test"] }
    await store.send(.writingEnded(version: version)) { $0.writing = [] }
    await store.send(.writingStarted(version: version)) { $0.writing = [version] }
    await store.send(.answerTapped(.return, version: version)) { $0.sending = [version] }
    await store.receive(.answerFinished(version: version, nil)) {
      $0 = .init()
    }
  }

  /// The field follows the draft to the new version of the result, and the person sends it again.
  @Test func theFieldInTheRowStaysForTheNextVersion() async {
    let (first, second) = (
      Self.item(.result(.succeeded), id: "t"), Self.item(.result(.succeeded), id: "t", submission: 2)
    )
    let store = makeStore([first])
    await store.send(.writingStarted(version: first.version)) { $0.writing = [first.version] }
    await store.send(.draftChanged(version: first.version, "Add a test")) {
      $0.drafts = [first.version: "Add a test"]
    }
    await store.send(.itemsChanged([second])) {
      $0.items = [second]
      $0.drafts = [second.version: "Add a test"]
      $0.writing = [second.version]
      $0.renewed = [second.version]
    }
    await store.send(.itemsChanged([])) {
      $0.items = [second]
      $0.ended = [second.version]
    }
    await store.send(.dismissTapped(version: second.version)) { $0 = .init() }
  }

  @Test func anEmptyFieldInTheRowEndsWithItsItem() async {
    let item = Self.item(.result(.succeeded), id: "t")
    let store = makeStore([item])
    await store.send(.writingStarted(version: item.version)) { $0.writing = [item.version] }
    await store.send(.itemsChanged([])) { $0 = .init() }
  }

  /// Only a reason can make this accept valid, so the row needs its field.
  @Test func anAcceptThatNeedsAReasonOpensTheField() async {
    var item = Self.item(.result(.succeeded), id: "t")
    item.attempt = 1
    let version = item.version
    let store = makeStore([item], failure: .gateReason(.notClean))
    // The popover has its own field. A field that opens in the row would take the focus of the window.
    await store.send(.answerTapped(.accept, version: version)) { $0.sending = [version] }
    await store.receive(.answerFinished(version: version, .gateReason(.notClean))) {
      $0.sending = []
      $0.failures = [version: .gateReason(.notClean)]
    }

    await store.send(.rowAnswerTapped(.accept, version: version)) { $0.answeredInRow = [version] }
    await store.receive(.answerTapped(.accept, version: version)) {
      $0.sending = [version]
      $0.failures = [:]
    }
    await store.receive(.answerFinished(version: version, .gateReason(.notClean))) {
      $0.sending = []
      $0.answeredInRow = []
      $0.failures = [version: .gateReason(.notClean)]
      $0.writing = [version]
    }
  }

  @Test func theRowAsksThePopoverForItsItem() async {
    let item = Self.item(.question(.judgment))
    let store = makeStore([item])
    await store.send(.showTapped(version: "gone"))
    await store.send(.showTapped(version: item.version)) { $0.shown = item.version }
    await store.send(.showEnded) { $0.shown = nil }
    // No popover came, and the question ended.
    await store.send(.showTapped(version: item.version)) { $0.shown = item.version }
    await store.send(.itemsChanged([])) {
      $0.items = []
      $0.shown = nil
    }
  }
}
