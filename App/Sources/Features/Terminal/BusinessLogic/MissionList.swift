import Foundation
import ProwlCLIShared

private let missionListLogger = ProwlLogger("MissionList")

/// Reads the Missions of the sidebar again after each commit of the store and each change of an agent.
@MainActor
final class MissionList {
  private let store: CoordinationStore?
  private let clock: any Clock<Duration>
  /// Nil until the first read after the start. Without the switch of Missions it never starts.
  private(set) var rows: [MissionRow]?
  /// The parents of these Missions that are in no Mission themselves, and each one from New Mission.
  private(set) var coordinators: [MissionCoordinator] = []
  /// The log has no index for a Mission, so each read takes only the events after the last one.
  private var lastEvents: [String: MissionLastEvent] = [:]
  private var lastSequence = 0
  private var isStarted = false
  private var isScheduled = false
  private var launchEnd: Task<Void, Never>?
  private var watch: Task<Void, Never>?
  private var timerWake: Task<Void, Never>?
  let timers = MissionCloseTimers()
  var idleClose: MissionIdleClose?

  var changed: ([MissionRow]) -> Void = { _ in }
  /// A pane of a Mission shows a prompt. Each read reports it, because an answer and the next prompt can come between
  /// two reads. The pane knows if the person got its reminder.
  var prompted: (MissionRow, MissionPrompt) -> Void = { _, _ in }
  /// The panes of the open Missions, and the ones that show a prompt.
  private(set) var panes: [UUID: MissionPaneRole] = [:]
  private(set) var prompts: Set<UUID> = []
  /// Nil when the pane is not open.
  var pane: (UUID) -> AgentPane? = { _ in nil }
  /// Prowl knows the session of the agent, and its runtime can continue one.
  var canResume: (_ agentID: String) -> Bool = { _ in false }
  /// The agent opened a new pane, and Prowl does not know yet that it continues there.
  var isResuming: (_ agentID: String) -> Bool = { _ in false }
  /// The person looks at this pane now.
  var isViewed: (AgentPane) -> Bool = { _ in false }
  /// The time until the next agent had its time to start. Nothing reports that no agent came.
  var timeToLaunchEnd: () -> TimeInterval? = { nil }

  init(store: CoordinationStore?, clock: any Clock<Duration> = ContinuousClock()) {
    self.store = store
    self.clock = clock
  }

  deinit {
    launchEnd?.cancel()
    watch?.cancel()
    timerWake?.cancel()
  }

  func start(offersCloseNotices: Bool = false) {
    guard !isStarted, let store else { return }
    isStarted = true
    timers.offersNotices = offersCloseNotices
    store.database.didCommit.append { [weak self] in self?.schedule() }
    refresh()
  }

  /// Without the row, the person cannot see a notice, so no idle Mission closes.
  func setOffersCloseNotices(_ offersNotices: Bool) {
    guard timers.offersNotices != offersNotices else { return }
    saveCloseTimers()
    timers.offersNotices = offersNotices
    refresh()
  }

  /// One command can commit more than one time, and a commit can be inside of a longer change.
  func schedule() {
    guard isStarted, !isScheduled else { return }
    isScheduled = true
    Task { [weak self] in
      self?.isScheduled = false
      self?.refresh()
    }
  }

  func refresh() {
    guard let store, isStarted else { return }
    waitForLaunchEnd()
    do {
      try readEvents(in: store)
      var quiet: Set<String> = []
      let missions = try store.openMissions().map { mission in
        let items = try store.needsYouWithoutText(in: mission.id)
        // Only the app has an item for an automatic pause.
        if !items.isEmpty, items.allSatisfy(\.isQuiet), !store.pauses.automatic.contains(mission.id) {
          quiet.insert(mission.id)
        }
        return (mission, try store.missionFacts(of: mission, needsYou: items))
      }
      let needed = missions.filter(\.1.needsParent).map(\.0.parent)
      timers.beginRead(missions.map(\.0))
      let current = try missions.compactMap { mission, facts in
        // An agent that one of its Missions needs does not wait, also when a different one still runs.
        var row = try row(
          for: mission, facts, waitingParent: needed.contains(mission.parent) ? nil : mission.parent, in: store)
        // A prompt in a pane calls the person, also when the reason of the row is the result.
        let hasPrompt = row?.prompts.isEmpty == false
        row?.isQuiet = quiet.contains(mission.id) && facts.gateAttention == nil && !hasPrompt
        return row
      }
      let parents = try coordinators(of: missions.map(\.0), in: store)
      scheduleCloseTimers()
      let isChanged = current != rows || parents != coordinators
      rows = current
      coordinators = parents
      panes = current.paneRoles
      prompts = current.prompts
      // First the notifications, so the number of the Dock does not count a prompt two times for a moment.
      for row in current {
        for prompt in row.prompts where try !store.holdsPromptReminder(in: prompt.surfaceID) { prompted(row, prompt) }
      }
      if let idleClose {
        for row in current where timers.due.contains(row.id) {
          guard let notice = row.closeNotice else { continue }
          idleClose.check(row.id, timerID: notice.timerID, in: store, timers: timers) { [weak self] in
            self?.scheduleCloseTimers()
          }
        }
      }
      guard isChanged else { return }
      changed(current)
      watchForLook()
    } catch {
      timers.readFailed()
      scheduleCloseTimers()
      missionListLogger.warning("Could not read the Missions for the sidebar.", error: error)
    }
  }

  private func scheduleCloseTimers() {
    timerWake?.cancel()
    guard let delay = timers.wakeIn else { return }
    timerWake = Task { [weak self, clock] in
      guard (try? await clock.sleep(for: .seconds(delay))) != nil, !Task.isCancelled else { return }
      self?.refresh()
    }
  }

  func saveCloseTimers() {
    guard isStarted, let store else { return }
    do {
      try timers.save(in: store)
    } catch {
      missionListLogger.warning("Could not save the close timers.", error: error)
    }
  }

  func keepOpen(_ id: String, notice: MissionCloseNotice) -> MissionKeepOpenResult {
    guard isStarted, let store else { return .stale }
    do {
      let result = try timers.keepOpen(id, notice: notice, in: store)
      if result != .retry { refresh() }
      return result
    } catch {
      missionListLogger.warning("Could not postpone the close of a Mission.", error: error)
      return .retry
    }
  }

  func surface(of agentID: String) -> UUID? { store?.inboxPane(for: agentID) }

  /// Nil when a close of this pane loses no question to the person.
  func coordinatorQuestions(at surfaceID: UUID) -> CoordinatorQuestions? {
    do {
      return try store?.coordinatorQuestions(at: surfaceID)
    } catch {
      missionListLogger.warning("Could not read the questions of a coordinator.", error: error)
      return nil
    }
  }

  /// A pane or an agent of an open Mission.
  func hasMember(_ maker: PaneMaker) -> Bool {
    guard let id = (try? store?.missionParty(of: maker))?.membership?.missionID else { return false }
    return rows?.contains { $0.id == id } == true
  }

  /// Only for an act of the person.
  func markSeen(_ id: String) {
    do {
      try store?.markMissionSeen(id)
    } catch {
      missionListLogger.warning("Could not save that the person saw a Mission.", error: error)
    }
  }

  /// A pane comes into view in many ways, and most report nothing: a different window becomes key, the canvas moves,
  /// or the focus returns to the same pane. Thus this asks each second, and only while the end of a Mission is unseen.
  private func watchForLook() {
    watch?.cancel()
    watch = nil
    guard !unseenEnds.isEmpty || !unseenCoordinators.isEmpty else { return }
    watch = Task { [weak self, clock] in
      while !Task.isCancelled {
        self?.markViewedEnds()
        guard (try? await clock.sleep(for: .seconds(1))) != nil else { return }
      }
    }
  }

  private var unseenCoordinators: [MissionCoordinator] { coordinators.filter { $0.rank == .new } }

  private var unseenEnds: [MissionRow] { (rows ?? []).filter { $0.summary.isSeen == false && $0.leadPane != nil } }

  private func markViewedEnds() {
    for row in unseenEnds where row.leadPane.map(isViewed) == true { markSeen(row.id) }
    for row in unseenCoordinators where row.pane.map(isViewed) == true {
      do {
        try store?.markCoordinatorSeen(row.id)
      } catch {
        missionListLogger.warning("Could not save that the person saw a coordinator.", error: error)
      }
    }
  }

  private func waitForLaunchEnd() {
    launchEnd?.cancel()
    guard let time = timeToLaunchEnd() else { return }
    launchEnd = Task { [weak self, clock] in
      try? await clock.sleep(for: .seconds(time))
      guard !Task.isCancelled else { return }
      self?.refresh()
    }
  }

  private func readEvents(in store: CoordinationStore) throws {
    let last = try store.lastEvent()
    guard last > lastSequence else { return }
    // The time of a Mission goes back to the event before the removed task.
    if try store.hasRemovedTask(after: lastSequence) { (lastEvents, lastSequence) = ([:], 0) }
    lastEvents.merge(try store.lastMissionEvents(after: lastSequence)) { $1 }
    lastSequence = last
  }

  private func coordinators(
    of missions: [MissionRecord], in store: CoordinationStore
  ) throws -> [MissionCoordinator] {
    try store.listedCoordinators().map { coordinator in
      let questions = try coordinator.agentID.map(store.questions(ofCoordinator:)) ?? []
      // A file that cannot be read must not hide the question.
      let question = questions.first.map { ((try? store.questionText(id: $0)) ?? nil) ?? "" }
      let agent = try coordinator.agentID.flatMap(store.agent(id:))
      let surfaceID = coordinator.agentID.flatMap(store.inboxPane)
      let isGone = agent?.state != .live
      let isResuming = coordinator.agentID.map(self.isResuming) == true
      var actions: [MissionCoordinatorAction] = []
      if coordinator.state == .interrupted { actions.append(.retry) }
      if coordinator.state == .running, isGone, !isResuming, let id = coordinator.agentID, canResume(id) {
        actions.append(.resume(agentID: id))
      }
      if coordinator.isFromNewMission, !coordinator.hasOpenMission, !isResuming { actions.append(.remove) }
      let events = missions.filter { $0.parentMissionID == coordinator.id }.map(\.id) + [coordinator.id]
      return MissionCoordinator(
        id: coordinator.id, title: coordinator.title, profileID: agent?.profileID ?? coordinator.profileID,
        runtime: agent?.runtime,
        status: .init(
          state: coordinator.state, failure: coordinator.failure,
          activity: surfaceID.map(store.memberActivity) ?? .init(), isGone: isGone,
          stoppedByQuit: agent?.goneReason == .restart, work: coordinator.work, question: question),
        isGone: isGone, pane: surfaceID.flatMap(pane),
        lastEvent: events.compactMap { lastEvents[$0] }.max { $0.sequence < $1.sequence },
        isSeen: coordinator.isSeen, questionCount: questions.count, actions: actions)
    }
  }

  private func row(
    for mission: MissionRecord, _ facts: MissionFacts, waitingParent: MissionParent?, in store: CoordinationStore
  ) throws -> MissionRow? {
    guard let summary = MissionSummary(facts) else { return nil }
    let profiles = Dictionary(mission.seats.map { ($0.name, $0.profileID) }, uniquingKeysWith: { first, _ in first })
    let members = try store.missionMembers(of: mission.id).filter { $0.state != .dismissed }
    let agents = try members.map { member in
      MissionRowAgent(
        member: member, in: facts, profileID: profiles[member.seat],
        runtime: try member.agentID.flatMap(store.agent(id:))?.runtime, pane: member.pane.flatMap(pane))
    }
    let roles = try store.missionWorkflowPanes(of: mission.id).compactMap { role, surfaceID -> MissionRowAgent? in
      guard let surfaceID, let pane = pane(surfaceID) else { return nil }
      let activity = try store.roleActivity(role, in: surfaceID)
      return .init(
        id: surfaceID.uuidString, name: role.role,
        state: .init(activity, isStarting: [.opening, .ready].contains(activity.launch)), pane: pane)
    }
    // A file that cannot be read must not hide the Mission.
    let text = summary.questionID.flatMap { try? store.questionText(id: $0) }
    let notice: MissionCloseNotice?
    do {
      notice = try timers.notice(for: mission.id, facts: facts, in: store)
    } catch {
      timers.retry(mission.id)
      notice = nil
      missionListLogger.warning("Could not update the close timer of a Mission.", error: error)
    }
    return MissionRow(
      id: mission.id, name: mission.name, worktreeID: mission.worktree.id, summary: summary,
      question: text.flatMap(MissionRow.firstLine), leadPane: members.first(where: \.isLead)?.pane.flatMap(pane),
      agents: agents + roles,
      coordinator: facts.isParentWaiting
        ? coordinator(waitingParent, of: mission, pause: facts.pause, in: store) : nil,
      recoveries: facts.recoveries, isParentGone: facts.isParentGone && mission.state != .starting,
      parentID: mission.parentMissionID, lastEvent: lastEvents[mission.id],
      isLeadWorking: facts.members.first { $0.party == .lead }?.activity.isWorking == true,
      resultBlocker: facts.resultBlocker?.text, closeNotice: notice)
  }

  /// The pane of an agent that ended can have a different agent now, so only a live one counts.
  private func coordinator(
    _ parent: MissionParent?, of mission: MissionRecord, pause: MissionStatusPause?, in store: CoordinationStore
  ) -> PaneWait? {
    guard case .agent(let id) = parent else { return nil }
    let reason =
      switch pause.map({ $0.individual ?? .person }) {
      case .automatic:
        String(localized: "It waits for the Mission “\(mission.name)”, which Prowl paused automatically.")
      case .person: String(localized: "It waits for the Mission “\(mission.name)”, which you paused.")
      case nil: String(localized: "It waits for the result of the Mission “\(mission.name)”.")
      }
    return store.inboxPane(for: id).map {
      .init(surfaceID: $0, reason: reason, showsPrompt: store.memberActivity($0).isBlocked)
    }
  }
}
