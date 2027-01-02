import ComposableArchitecture
import DependenciesTestSupport
import ProwlCLIShared
import SwiftUI
import Testing

@testable import Prowl

/// The form of New Mission and the acts in the row of a coordinator (docs-ai 103.045).
@Suite(.dependencies)
@MainActor
struct NewMissionFeatureTests {
  @Test func theOptionsStopOnlyAMultiClickThatStartedOutsideThem() {
    let shield = LateClickShieldView()
    #expect(shield.stops(clickCount: 2))
    #expect(shield.stops(clickCount: 3))
    #expect(!shield.stops(clickCount: 1))
    #expect(!shield.stops(clickCount: 2))
    shield.reset()
    #expect(shield.stops(clickCount: 2))
  }

  private static let repositories = [
    NewMissionRepository(id: "/a", name: "A"), NewMissionRepository(id: "/b", name: "B"),
  ]
  private static let claude = AgentProfile(name: "Claude", runtime: .claude)
  private static let codex = AgentProfile(name: "Codex", runtime: .codex)
  private static let pane = AgentPane(
    worktreeID: "/coordinator", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
  private static let endOfPause = MissionPauseCommand(missionID: nil, paused: false, title: "Resume All", detail: "")

  private func setProfiles(_ profiles: [AgentProfile]) {
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = profiles }
  }

  private func makeStore(
    _ form: NewMissionFeature.State? = nil, coordinators: [MissionCoordinator] = [],
    _ client: @escaping (inout TerminalClient) -> Void = { _ in }
  ) -> TestStoreOf<SidebarMissionsFeature> {
    var state = SidebarMissionsFeature.State(rows: [], coordinators: coordinators)
    state.newMission = form
    let store = TestStore(initialState: state) {
      SidebarMissionsFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      client(&$0[TerminalClient.self])
    }
    store.exhaustivity = .off
    return store
  }

  private static func coordinator(
    _ status: MissionCoordinatorStatus = .failed(.ended), actions: [MissionCoordinatorAction]
  ) -> MissionCoordinator {
    .init(
      id: "c", title: "Fix it", profileID: nil, runtime: nil, status: status, pane: nil, actions: actions)
  }

  // MARK: - The form

  @Test func onlyAFullRequestCanStart() {
    setProfiles([Self.claude])
    var form = NewMissionFeature.State(repositories: Self.repositories)
    #expect(!form.canStart)
    form.text = " \n "
    #expect(!form.canStart)
    form.text = "Fix it"
    #expect(form.request == .init(text: "Fix it", profileID: Self.claude.id.uuidString, repositories: nil))
    form.excluded = ["/a"]
    #expect(form.canStart && form.request?.repositories == ["/b"])
    form.excluded = ["/a", "/b"]
    #expect(form.hasNoRepository && !form.canStart)
    form.excluded = []
    form.endOfPause = Self.endOfPause
    #expect(!form.canStart)
  }

  @Test func onlyAProfileThatCanContinueCountsAndTheLastOneComesFirst() throws {
    var disabled = Self.codex
    disabled.isEnabled = false
    let runtime = try #require(AgentProfileRuntime.allCases.first { !AgentRuntimeAdapterRegistry.canResume($0) })
    setProfiles([disabled, AgentProfile(name: "Other", runtime: runtime)])
    var form = NewMissionFeature.State(repositories: Self.repositories, text: "Fix it")
    #expect(form.profiles.isEmpty && !form.canStart && form.codexProfiles.isEmpty)

    // The person adds them in Settings while the form is open.
    setProfiles([Self.claude, Self.codex])
    #expect(form.profile == Self.claude && form.canStart && form.codexProfiles == [Self.codex])
    form.$lastProfileID.withLock { $0 = Self.codex.id.uuidString }
    #expect(form.profile == Self.codex)
    form.chosenProfileID = Self.claude.id
    #expect(form.profile == Self.claude)
  }

  @Test func aRetryKeepsTheLimitOfTheFailedStart() {
    setProfiles([Self.claude, Self.codex])
    let request = NewMissionRequest(
      text: "Fix it", profileID: Self.codex.id.uuidString, repositories: ["/a/", "/gone"])
    let form = NewMissionFeature.State(repositories: Self.repositories, retrying: "c", request)
    #expect(form.profile == Self.codex && form.text == "Fix it" && form.excluded == ["/b"])
    #expect(form.request?.repositories == ["/a"])
    // All that is left was permitted. No limit would also permit each later one.
    let rest = NewMissionFeature.State(repositories: [Self.repositories[0]], retrying: "c", request)
    #expect(rest.excluded.isEmpty && rest.request?.repositories == ["/a"])
  }

  @Test(arguments: [true, false])
  func aRetryWithNoPermittedRepositoryCannotStart(isEmpty: Bool) {
    setProfiles([Self.claude])
    let request = NewMissionRequest(text: "Fix it", profileID: Self.claude.id.uuidString, repositories: ["/gone"])
    let form = NewMissionFeature.State(repositories: isEmpty ? [] : Self.repositories, retrying: "c", request)
    #expect(form.hasNoRepository && !form.canStart && form.showsOptions)
  }

  @Test func resumeAllEndsThePauseAndThenTheFormCanStart() async {
    setProfiles([Self.claude])
    let isPaused = LockIsolated(true)
    let store = makeStore(.init(repositories: [], text: "Fix it")) {
      $0.endOfFullPause = { isPaused.value ? Self.endOfPause : nil }
      $0.setMissionPause = { command in
        isPaused.setValue(command.paused)
        return true
      }
      $0.asksNewMissionTrust = { profile, worktree in profile == Self.claude && worktree == nil }
    }
    await store.send(.newMission(.presented(.profileShown)))
    await store.receive(\.newMission.presented.checked)
    #expect(store.state.newMission?.canStart == false && store.state.newMission?.asksTrust == true)
    await store.send(.newMission(.presented(.resumeAllTapped)))
    await store.skipReceivedActions()
    #expect(store.state.newMission?.canStart == true)
  }

  @Test func aPauseThatStopsTheStartIsSaidOnce() async {
    setProfiles([Self.claude])
    let store = makeStore(.init(repositories: [], text: "Fix it")) {
      $0.startCoordinator = { _, _ in .refused("All Missions are paused.") }
      $0.endOfFullPause = { Self.endOfPause }
    }
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMission.presented.checked)
    #expect(store.state.newMission?.endOfPause != nil && store.state.newMission?.failure == nil)
    // The test client cannot end it.
    await store.send(.newMission(.presented(.resumeAllTapped)))
    await store.receive(\.newMission.presented.resumeAllFailed)
    #expect(store.state.newMission?.failure != nil)
  }

  @Test func aWorktreeThatIsUsedAtTheStartIsSaidOnce() async {
    setProfiles([Self.claude])
    let isUsed = LockIsolated(false)
    let store = makeStore(.init(repositories: [], currentWorktree: Self.worktree, text: "Fix it")) {
      $0.missionUsing = { _ in isUsed.value ? "Old" : nil }
      $0.startMission = { _ in .refused("The Mission m1 uses this worktree. Use --new-worktree.") }
    }
    await store.send(.newMission(.presented(.binding(.set(\.usesCurrentWorktree, true)))))
    await store.receive(\.newMission.presented.checked)
    // A Mission takes the worktree while the form is open.
    isUsed.setValue(true)
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMission.presented.refused)
    await store.receive(\.newMission.presented.checked)
    #expect(store.state.newMission?.worktreeUser == "Old" && store.state.newMission?.failure == nil)
    #expect(store.state.newMission?.canStart == false)
  }

  // MARK: - The start

  @Test func aSavedStartClosesTheFormBeforeThePaneOpens() async {
    setProfiles([Self.claude])
    let launch = AsyncStream<Void>.makeStream()
    let requests = LockIsolated<[NewMissionRequest]>([])
    let store = makeStore(.init(repositories: Self.repositories)) {
      $0.startCoordinator = { request, id in
        #expect(id == nil)
        requests.withValue { $0.append(request) }
        return .saved {
          for await _ in launch.stream { break }
          return Self.pane
        }
      }
    }
    await store.send(.newMission(.presented(.binding(.set(\.text, "Fix it")))))
    #expect(store.state.newMissionDraft == "Fix it")
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMissionSaved)
    #expect(store.state.newMission == nil && store.state.newMissionDraft.isEmpty)
    #expect(requests.value.map(\.text) == ["Fix it"])
    launch.continuation.yield()
    await store.receive(\.delegate.newMissionLaunchFinished)
    @Shared(.appStorage("newMissionProfileID")) var last: String?
    #expect(last == Self.claude.id.uuidString)
  }

  @Test func aFormStartsOnceAndStaysOpenUntilTheAnswer() async {
    setProfiles([Self.claude])
    let store = TestStore(initialState: .init(repositories: [], text: "Fix it")) { NewMissionFeature() }
    await store.send(.startTapped) {
      $0.isStarting = true
      $0.$lastProfileID.withLock { $0 = Self.claude.id.uuidString }
    }
    await store.receive(\.delegate.start)
    #expect(!store.state.canStart)
    // The store fails for each action that it does not expect.
    await store.send(.startTapped)
    await store.send(.cancelTapped)
    await store.finish()
  }

  @Test func theTextThatCameAfterTheStartStays() async {
    let store = makeStore(.init(repositories: []))
    await store.send(.newMission(.presented(.binding(.set(\.text, "Fix it and more")))))
    let request = NewMissionRequest(text: "Fix it", profileID: "", repositories: nil)
    await store.send(.newMissionSaved(request, retrying: nil, start: 1))
    #expect(store.state.newMission == nil && store.state.newMissionDraft == "Fix it and more")
  }

  @Test func aRefusalStaysInTheFormAndAClosedFormKeepsItsText() async {
    setProfiles([Self.claude])
    let store = makeStore(.init(repositories: [])) { $0.startCoordinator = { _, _ in .refused("No") } }
    await store.send(.newMission(.presented(.binding(.set(\.text, "Fix it")))))
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMission.presented.refused)
    #expect(store.state.newMission?.failure == "No" && store.state.newMission?.text == "Fix it")
    #expect(store.state.newMission?.showsOptions == false && store.state.newMission?.canStart == true)
    await store.send(.newMission(.dismiss))
    await store.send(.newMissionOffered([], nil, retrying: nil))
    #expect(store.state.newMission?.text == "Fix it")
  }

  @Test func aStartThatNeedsADifferentProfileOpensTheOptions() async {
    setProfiles([Self.claude])
    let store = makeStore(.init(repositories: [], text: "Fix it")) {
      $0.startCoordinator = { _, _ in .refused("No", needsProfile: true) }
    }
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMission.presented.refused)
    #expect(store.state.newMission?.showsOptions == true)
  }

  @Test func eachProfileIsPermittedUntilThePersonRemovesOne() async {
    setProfiles([Self.claude, Self.codex])
    let store = TestStore(initialState: NewMissionFeature.State(repositories: [], text: "Fix it")) {
      NewMissionFeature()
    }
    store.exhaustivity = .off
    #expect(store.state.request?.profiles == nil && store.state.codexProfiles == [Self.codex])
    await store.send(.missionProfileToggled(Self.codex.id))
    #expect(store.state.request?.profiles == [Self.claude.id.uuidString] && store.state.codexProfiles.isEmpty)
    // A Profile that the person adds now needs a check mark.
    let new = AgentProfile(name: "New", runtime: .claude)
    setProfiles([Self.claude, Self.codex, new])
    #expect(!store.state.isPermitted(new))
    await store.send(.missionProfileToggled(new.id))
    // All of them are the same as no limit.
    await store.send(.missionProfileToggled(Self.codex.id))
    #expect(store.state.permittedProfiles == nil)
    for profile in [Self.claude, Self.codex, new] { await store.send(.missionProfileToggled(profile.id)) }
    #expect(store.state.hasNoProfile && !store.state.canStart)
  }

  @Test func theNetworkOfTheCoordinatorCountsAlsoWhenItsMissionsCannotUseItsProfile() {
    setProfiles([Self.claude, Self.codex])
    var form = NewMissionFeature.State(repositories: [], text: "Fix it")
    form.permittedProfiles = [Self.claude.id]
    form.chosenProfileID = Self.codex.id
    #expect(form.codexProfiles == [Self.codex] && form.request?.profiles == [Self.claude.id.uuidString])
    // The form says that this Profile is used all the same.
    #expect(form.coordinatorOutsideLimit == Self.codex)
    form.chosenProfileID = Self.claude.id
    #expect(form.codexProfiles.isEmpty && form.coordinatorOutsideLimit == nil)
    form.permittedProfiles = []
    #expect(form.hasNoProfile && form.coordinatorOutsideLimit == nil)
    form.permittedProfiles = nil
    #expect(form.codexProfiles == [Self.codex])
  }

  @Test func aListThatIsTooLongEndsInTheMiddleOfARow() {
    #expect(NewMissionView.listHeight(rows: [21, 21]) == 58)
    let height = NewMissionView.listHeight(rows: Array(repeating: 21, count: 9))
    #expect(height <= 150 && (height - 8).truncatingRemainder(dividingBy: 21) == 10.5)
  }

  @Test func theFormIsNeverHigherThanTheWindow() {
    setProfiles([Self.claude, Self.codex])
    var form = NewMissionFeature.State(repositories: Self.repositories, text: "Fix it")
    form.showsOptions = true
    let store = Store(initialState: form) { NewMissionFeature() }
    let full = NSHostingView(rootView: NewMissionView(store: store)).fittingSize.height
    #expect(full > 400)
    #expect(NSHostingView(rootView: NewMissionView(store: store, maximumHeight: 400)).fittingSize.height == 400)
    #expect(NSHostingView(rootView: NewMissionView(store: store, maximumHeight: 2_000)).fittingSize.height == full)
  }

  /// An open form would ask for a second Mission.
  @Test func aLeadThatStartedClosesTheFormAlsoWhenProwlCannotReadTheMission() async throws {
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime(), skipsSurfaceCreationForTesting: true)
    let state = manager.state(
      for: Worktree(
        id: "/w", name: "w", detail: "", workingDirectory: URL(filePath: "/w"), repositoryRootURL: URL(filePath: "/w")))
    let tab = try #require(state.createTab())
    let pane = try #require(state.focusedSurfaceId(in: tab))
    let client = TerminalClient.testValue.coordinators(manager)
    let lead = NewMissionLead(text: "Fix it", profileID: Self.claude.id.uuidString, worktreeID: "/w")
    manager.startMission = { throw MissionStartUnread(id: $0.id, pane: pane) }
    guard case .started(let shown) = await client.startMission(lead) else { return #expect(Bool(false), "refused") }
    #expect(shown == AgentPane(worktreeID: "/w", tabID: tab, surfaceID: pane))
    // The pane closed meanwhile.
    manager.startMission = { throw MissionStartUnread(id: $0.id, pane: UUID()) }
    guard case .started(nil) = await client.startMission(lead) else { return #expect(Bool(false), "refused") }
    manager.startMission = { _ in throw MissionRefusal.worktreeMissing }
    guard case .refused = await client.startMission(lead) else { return #expect(Bool(false), "started") }
  }

  @Test func aRetryKeepsTheLimitOfTheProfiles() {
    setProfiles([Self.claude, Self.codex])
    let request = NewMissionRequest(
      text: "Fix it", profileID: Self.codex.id.uuidString, profiles: [Self.claude.id.uuidString])
    let form = NewMissionFeature.State(repositories: [], retrying: "c", request)
    #expect(form.isPermitted(Self.claude) && !form.isPermitted(Self.codex) && form.profile == Self.codex)
    #expect(form.request == request && !form.showsOptions)
    // The permitted one is gone. This must not permit each other one.
    setProfiles([Self.codex])
    let empty = NewMissionFeature.State(repositories: [], retrying: "c", request)
    #expect(empty.hasNoProfile && empty.showsOptions && empty.request == nil)
  }

  // MARK: - One Mission in the current worktree

  private static let worktree = NewMissionWorktree(id: "/a/w/", name: "fix", path: "/a/w", root: "/a")

  @Test func theLeadCanBeAProfileThatACoordinatorCannotBe() throws {
    let runtime = try #require(AgentProfileRuntime.allCases.first { !AgentRuntimeAdapterRegistry.canResume($0) })
    let other = AgentProfile(name: "Other", runtime: runtime)
    setProfiles([other, Self.codex, Self.claude])
    var form = NewMissionFeature.State(
      repositories: Self.repositories, currentWorktree: Self.worktree, text: "\n  Fix\tit \nMore")
    form.chosenProfileID = other.id
    #expect(form.lead == nil && form.request?.profileID == Self.codex.id.uuidString)
    form.usesCurrentWorktree = true
    #expect(form.request == nil && form.canStart && form.codexProfiles.isEmpty)
    #expect(form.lead == .init(text: form.text, profileID: other.id.uuidString, worktreeID: "/a/w/"))
    #expect(form.lead?.name == "Fix it")
    let branch = "feature/" + String(repeating: "x", count: 60) + "-2"
    let long = NewMissionWorktree(id: "", name: branch, path: "", root: "")
    #expect(long.shortName.count <= 40 && long.shortName.hasPrefix("feature/") && long.shortName.hasSuffix("-2"))
    #expect(Self.worktree.shortName == "fix")
    // The repositories are the limit of a coordinator.
    form.excluded = ["/a", "/b"]
    #expect(form.canStart)
    form.worktreeUser = "Old"
    #expect(!form.canStart)
    form.usesCurrentWorktree = false
    form.excluded = []
    #expect(form.canStart)
  }

  @Test func withoutAProfileForACoordinatorTheWorktreeCanStillBeChosen() async throws {
    let runtime = try #require(AgentProfileRuntime.allCases.first { !AgentRuntimeAdapterRegistry.canResume($0) })
    let other = AgentProfile(name: "Other", runtime: runtime)
    setProfiles([other])
    let form = NewMissionFeature.State(repositories: [], currentWorktree: Self.worktree, text: "Fix it")
    #expect(form.profiles.isEmpty && !form.canStart)
    let store = TestStore(initialState: form) { NewMissionFeature() }
    store.exhaustivity = .off
    await store.send(.binding(.set(\.usesCurrentWorktree, true))).finish()
    // The menu is now in the options, so they are open.
    #expect(store.state.profile == other && store.state.canStart && store.state.showsOptions)
  }

  @Test func theChoiceOfTheWorktreeDropsTheAnswersForTheOtherPlace() async {
    setProfiles([Self.codex])
    var form = NewMissionFeature.State(repositories: [], currentWorktree: Self.worktree, text: "Fix it")
    (form.asksTrust, form.lacksNetwork) = (true, true)
    let store = TestStore(initialState: form) {
      NewMissionFeature()
    } withDependencies: {
      // This answer for the new place does not come.
      $0[TerminalClient.self].lacksNetwork = { _, _ in
        try? await Task.sleep(for: .seconds(60))
        return true
      }
    }
    store.exhaustivity = .off
    let first = await store.send(.binding(.set(\.usesCurrentWorktree, true))) {
      ($0.asksTrust, $0.lacksNetwork, $0.showsOptions) = (false, false, true)
    }
    await first.cancel()
  }

  @Test func aQuickStartOfALeadKeepsTheFormForASecondPress() async {
    setProfiles([Self.claude])
    let (clock, starts) = (TestClock(), LockIsolated(0))
    let store = makeStore(.init(repositories: [], currentWorktree: Self.worktree, text: "Fix it")) {
      $0.startMission = { _ in
        starts.withValue { $0 += 1 }
        return .started(Self.pane)
      }
    }
    store.dependencies.continuousClock = clock
    await store.send(.newMission(.presented(.binding(.set(\.usesCurrentWorktree, true)))))
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMission.presented.delegate.startLead)
    await clock.advance(by: .milliseconds(299))
    await store.send(.newMission(.presented(.startTapped)))
    #expect(store.state.newMission?.isStarting == true)
    await clock.advance(by: .milliseconds(1))
    await store.receive(\.newMissionStarted)
    #expect(store.state.newMission == nil && starts.value == 1)
  }

  @Test func theChoiceOfTheWorktreeChecksThatPlace() async {
    setProfiles([Self.codex])
    // Not in its sheet, because the effect of a sheet does not finish.
    let form = NewMissionFeature.State(repositories: [], currentWorktree: Self.worktree, text: "Fix it")
    let store = TestStore(initialState: form) {
      NewMissionFeature()
    } withDependencies: {
      $0[TerminalClient.self].missionUsing = { $0 == Self.worktree.id ? "Old" : nil }
      $0[TerminalClient.self].asksNewMissionTrust = { _, worktree in worktree == Self.worktree }
      $0[TerminalClient.self].lacksNetwork = { profiles, worktree in
        profiles == [Self.codex] && worktree == Self.worktree
      }
    }
    store.exhaustivity = .off
    for isWorktree in [true, false] {
      // The two checks can end in each order.
      await store.send(.binding(.set(\.usesCurrentWorktree, isWorktree))).finish()
      await store.skipReceivedActions(strict: false)
      let form = store.state
      #expect(form.worktreeUser == (isWorktree ? "Old" : nil) && form.canStart == !isWorktree)
      #expect(form.asksTrust == isWorktree && form.lacksNetwork == isWorktree)
    }
  }

  @Test(arguments: [true, false]) func aStartedLeadClosesTheFormAndARefusalKeepsIt(isRefused: Bool) async {
    setProfiles([Self.claude])
    let leads = LockIsolated<[NewMissionLead]>([])
    let store = makeStore(.init(repositories: [], currentWorktree: Self.worktree)) {
      $0.startMission = { lead in
        leads.withValue { $0.append(lead) }
        return isRefused ? .refused("No") : .started(Self.pane)
      }
    }
    await store.send(.newMission(.presented(.binding(.set(\.text, "Fix it")))))
    await store.send(.newMission(.presented(.binding(.set(\.usesCurrentWorktree, true)))))
    await store.send(.newMission(.presented(.startTapped)))
    if isRefused {
      await store.receive(\.newMission.presented.refused)
      #expect(store.state.newMission?.failure == "No" && store.state.newMissionDraft == "Fix it")
    } else {
      await store.receive(\.newMissionStarted)
      #expect(store.state.newMission == nil && store.state.newMissionDraft.isEmpty)
      await store.receive(\.delegate.openPane)
    }
    #expect(leads.value.map(\.worktreeID) == [Self.worktree.id])
  }

  // MARK: - The row

  @Test func aRetryHasTheTextOfItsRowAndLeavesTheDraft() async {
    setProfiles([Self.claude])
    let ids = LockIsolated<[String?]>([])
    let old = UUID()
    let store = makeStore(coordinators: [Self.coordinator(actions: [.retry, .remove])]) {
      $0.newMissionRequest = { _ in .init(text: "Old text", profileID: "", repositories: nil) }
      $0.startCoordinator = { _, id in
        ids.withValue { $0.append(id) }
        return .saved(replacing: old) { nil }
      }
    }
    await store.send(.newMissionOffered([], nil, retrying: nil))
    await store.send(.newMission(.presented(.binding(.set(\.text, "Draft")))))
    await store.send(.newMission(.dismiss))
    await store.send(.coordinatorActTapped("c", .retry))
    await store.receive(\.delegate.newMissionRequested)
    await store.send(.newMissionOffered([], nil, retrying: "c"))
    await store.receive(\.retryOffered)
    #expect(store.state.newMission?.text == "Old text")
    await store.send(.newMission(.presented(.binding(.set(\.text, "New text")))))
    await store.send(.newMission(.dismiss))
    await store.send(.newMissionOffered([], nil, retrying: "c"))
    await store.receive(\.retryOffered)
    #expect(store.state.newMission?.text == "New text")
    await store.send(.newMission(.presented(.startTapped)))
    await store.receive(\.newMissionSaved)
    await store.receive(.delegate(.newMissionLaunchFinished(nil, start: 1, replacing: old)))
    #expect(ids.value == ["c"] && store.state.newMissionDraft == "Draft" && store.state.retryDrafts.isEmpty)
    // The text goes away with its row.
    await store.send(.newMissionOffered([], nil, retrying: "c"))
    await store.receive(\.retryOffered)
    await store.send(.newMission(.presented(.binding(.set(\.text, "Newer text")))))
    await store.send(.rowsChanged([], coordinators: []))
    #expect(store.state.retryDrafts.isEmpty)
  }

  @Test func removeAsksFirstAndItsRefusalSurvivesAnUpdate() async {
    let removed = LockIsolated<[String]>([])
    let row = Self.coordinator(actions: [.remove])
    let store = makeStore(coordinators: [row]) {
      $0.removeCoordinator = { id in
        removed.withValue { $0.append(id) }
        return "A Mission is open"
      }
    }
    await store.send(.coordinatorActTapped("c", .remove))
    #expect(store.state.removal != nil && removed.value.isEmpty)
    var long = row
    long.title = String(repeating: "word ", count: 40)
    let title = AlertState.removal(of: long).title
    #expect(String(state: title).count < 80 && String(state: title).contains("…"))
    await store.send(.removal(.presented(.confirmed("c"))))
    await store.receive(\.coordinatorActFinished)
    #expect(removed.value == ["c"])
    await store.send(.rowsChanged([], coordinators: [row]))
    #expect(store.state.failures == ["c": "A Mission is open"])
    await store.send(.rowsChanged([], coordinators: []))
    #expect(store.state.failures.isEmpty)
  }

  @Test(arguments: [0, 1, 2]) func removeNamesTheQuestionsThatEnd(count: Int) throws {
    var row = Self.coordinator(actions: [.remove])
    row.questionCount = count
    let message = String(state: try #require(AlertState.removal(of: row).message))
    #expect(message.contains("withdrawn") == (count > 0) && message.contains("\(count) question") == (count > 0))
  }

  @Test func resumeRunsOnceAndOnlyWhenTheRowHasIt() async {
    let resumed = LockIsolated<[String]>([])
    let answer = AsyncStream<Void>.makeStream()
    let store = makeStore(coordinators: [Self.coordinator(.gone, actions: [.resume(agentID: "agent")])]) {
      $0.resumeAgent = { id in
        resumed.withValue { $0.append(id) }
        for await _ in answer.stream { break }
        return .worktreeMissing
      }
    }
    await store.send(.coordinatorActTapped("c", .retry))
    #expect(store.state.recovering.isEmpty)
    await store.send(.coordinatorActTapped("c", .resume(agentID: "agent")))
    #expect(store.state.recovering == ["c"])
    await store.send(.coordinatorActTapped("c", .resume(agentID: "agent")))
    answer.continuation.yield()
    await store.receive(\.coordinatorActFinished)
    #expect(resumed.value == ["agent"] && store.state.recovering.isEmpty)
    #expect(store.state.failures["c"] == AgentResumeFailure.worktreeMissing.coordinatorMessage)
  }

  @Test(arguments: [nil, AgentResumeFailure.other], [true, false])
  func aResumeFinishesTheStartEvenWithoutAPane(failure: AgentResumeFailure?, hasPane: Bool) async {
    let store = makeStore(coordinators: [Self.coordinator(.gone, actions: [.resume(agentID: "agent")])]) {
      $0.resumeAgent = { _ in failure }
      $0.agentPane = { $0 == "agent" && hasPane ? Self.pane : nil }
    }
    store.exhaustivity = .on
    await store.send(.coordinatorActTapped("c", .resume(agentID: "agent"))) {
      $0.recovering = ["c"]
      $0.newMissionStart = 1
    }
    await store.receive(\.delegate.newMissionSaved, 1)
    await store.receive(\.coordinatorActFinished) {
      $0.recovering = []
      $0.failures["c"] = failure?.coordinatorMessage
    }
    let pane = failure == nil && hasPane ? Self.pane : nil
    await store.receive(.delegate(.newMissionLaunchFinished(pane, start: 1)))
    await store.finish()
  }

  // MARK: - The focus

  @Test(arguments: [false, true])
  func thePaneOpensOnlyWhenThePersonStayedInOnePlace(movedAway: Bool) async {
    let surface = LockIsolated(UUID())
    let focused = LockIsolated<[UUID]>([])
    var state = RepositoriesFeature.State()
    state.selection = .canvas
    state.missions.newMissionStart = 1
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0[TerminalClient.self].canvasFocusedWorktreeID = { "/w" }
      $0[TerminalClient.self].selectedSurfaceID = { _ in surface.value }
      $0[TerminalClient.self].focusSurface = { _, id in
        focused.withValue { $0.append(id) }
        return true
      }
    }
    store.exhaustivity = .off
    await store.send(.missions(.delegate(.newMissionSaved(start: 1))))
    if movedAway { surface.setValue(UUID()) }
    await store.send(.missions(.delegate(.newMissionLaunchFinished(Self.pane, start: 1))))
    await store.finish()
    #expect(focused.value == (movedAway ? [] : [Self.pane.surfaceID]))
  }

  @Test(arguments: [true, false])
  func aRetryClosesTheOldPaneAfterRevealingTheNewOneUnlessThePersonMoved(movedAway: Bool) async {
    setProfiles([Self.claude])
    let old = UUID()
    let surface = LockIsolated(old)
    let actions = LockIsolated<[UUID]>([])
    let launch = AsyncStream<Void>.makeStream()
    let request = NewMissionRequest(text: "Fix it", profileID: Self.claude.id.uuidString)
    var state = RepositoriesFeature.State()
    state.selection = .canvas
    state.missions.newMission = .init(repositories: [], retrying: "c", request)
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0[TerminalClient.self].startCoordinator = { _, _ in
        .saved(replacing: old) {
          for await _ in launch.stream { break }
          return Self.pane
        }
      }
      $0[TerminalClient.self].canvasFocusedWorktreeID = { "/w" }
      $0[TerminalClient.self].selectedSurfaceID = { _ in surface.value }
      $0[TerminalClient.self].focusSurface = { _, id in
        actions.withValue { $0.append(id) }
        return true
      }
      $0[TerminalClient.self].closeReplacedPane = { id in actions.withValue { $0.append(id) } }
    }
    store.exhaustivity = .off
    await store.send(.missions(.newMission(.presented(.startTapped))))
    await store.receive(\.missions.delegate.newMissionSaved)
    #expect(actions.value.isEmpty)
    if movedAway { surface.setValue(UUID()) }
    launch.continuation.yield()
    await store.receive(\.missions.delegate.newMissionLaunchFinished)
    await store.finish()
    #expect(actions.value == (movedAway ? [old] : [Self.pane.surfaceID, old]))
  }

  @Test(arguments: [true, false], [true, false])
  func closingAnEarlierRetryDoesNotCountAsMovingAway(retryFirst: Bool, movedAway: Bool) async {
    await overlappingStarts(retryFirst: retryFirst, movedAway: movedAway, retry: Self.pane, latest: true)
  }

  @Test(arguments: [true, false])
  func aFailedStartStillReleasesTheEarlierPane(latestSucceeds: Bool) async {
    await overlappingStarts(retryFirst: true, movedAway: false, retry: nil, latest: latestSucceeds)
  }

  private func overlappingStarts(retryFirst: Bool, movedAway: Bool, retry: AgentPane?, latest: Bool) async {
    let old = UUID()
    let other = UUID()
    let neighbor = Self.pane.surfaceID
    let surface = LockIsolated(old)
    let focused = LockIsolated<[UUID]>([])
    let closed = LockIsolated<[UUID]>([])
    let second = AgentPane(worktreeID: "/coordinator", tabID: TerminalTabID(), surfaceID: UUID())
    var state = RepositoriesFeature.State()
    state.selection = .canvas
    state.missions.newMissionStart = 2
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0[TerminalClient.self].canvasFocusedWorktreeID = { "/coordinator" }
      $0[TerminalClient.self].selectedSurfaceID = { _ in surface.value }
      $0[TerminalClient.self].focusSurface = { _, id in
        surface.setValue(id)
        focused.withValue { $0.append(id) }
        return true
      }
      $0[TerminalClient.self].closeReplacedPane = { id in
        closed.withValue { $0.append(id) }
        // Closing the selected tab automatically selects a neighbor.
        if surface.value == id { surface.setValue(neighbor) }
      }
    }
    store.exhaustivity = .off
    for start in 1...2 {
      await store.send(.missions(.delegate(.newMissionSaved(start: start))))
    }
    if movedAway { surface.setValue(other) }
    for start in retryFirst ? [1, 2] : [2, 1] {
      let pane = start == 1 ? retry : (latest ? second : nil)
      await store.send(
        .missions(.delegate(.newMissionLaunchFinished(pane, start: start, replacing: start == 1 ? old : nil))))
      await store.finish()
    }
    #expect(closed.value == [old])
    #expect(focused.value == (movedAway || !latest ? [] : [second.surfaceID]))
    #expect(surface.value == (movedAway ? other : (latest ? second.surfaceID : neighbor)))
    #expect(store.state.newMissionOrigin == nil)
  }

  @Test func onlyTheLastOfTwoStartsOpensItsPane() async {
    let surface = LockIsolated(UUID())
    let focused = LockIsolated<[UUID]>([])
    var state = RepositoriesFeature.State()
    state.selection = .canvas
    state.missions.newMissionStart = 2
    let store = TestStore(initialState: state) {
      RepositoriesFeature()
    } withDependencies: {
      $0[TerminalClient.self].canvasFocusedWorktreeID = { "/w" }
      $0[TerminalClient.self].selectedSurfaceID = { _ in surface.value }
      $0[TerminalClient.self].focusSurface = { _, id in
        focused.withValue { $0.append(id) }
        return true
      }
    }
    store.exhaustivity = .off
    let second = AgentPane(worktreeID: "/coordinator", tabID: TerminalTabID(rawValue: UUID()), surfaceID: UUID())
    await store.send(.missions(.delegate(.newMissionSaved(start: 1))))
    surface.setValue(UUID())
    await store.send(.missions(.delegate(.newMissionSaved(start: 2))))
    for (pane, start) in [(Self.pane, 1), (second, 2)] {
      await store.send(.missions(.delegate(.newMissionLaunchFinished(pane, start: start))))
    }
    await store.finish()
    #expect(focused.value == [second.surfaceID])
  }
}
