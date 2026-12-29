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
  private var isStarted = false
  private var isScheduled = false
  private var launchEnd: Task<Void, Never>?
  private var watch: Task<Void, Never>?

  var changed: ([MissionRow]) -> Void = { _ in }
  /// A pane of a Mission shows a new prompt.
  var prompted: (MissionRow, MissionPrompt) -> Void = { _, _ in }
  /// The panes of the open Missions, and the ones that show a prompt.
  private(set) var panes: [UUID: MissionPaneRole] = [:]
  private(set) var prompts: Set<UUID> = []
  /// Nil when the pane is not open.
  var pane: (UUID) -> AgentPane? = { _ in nil }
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
  }

  func start() {
    guard !isStarted, let store else { return }
    isStarted = true
    store.database.didCommit.append { [weak self] in self?.schedule() }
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
      let current = try store.openMissions().compactMap { try row(for: $0, in: store) }
      guard current != rows else { return }
      rows = current
      panes = current.paneRoles
      let old = prompts
      prompts = current.prompts
      changed(current)
      watchForLook()
      for row in current {
        for prompt in row.prompts where !old.contains(prompt.surfaceID) { prompted(row, prompt) }
      }
    } catch {
      missionListLogger.warning("Could not read the Missions for the sidebar.", error: error)
    }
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
    guard !unseenEnds.isEmpty else { return }
    watch = Task { [weak self, clock] in
      while !Task.isCancelled {
        self?.markViewedEnds()
        guard (try? await clock.sleep(for: .seconds(1))) != nil else { return }
      }
    }
  }

  private var unseenEnds: [MissionRow] { (rows ?? []).filter { $0.summary.isSeen == false && $0.leadPane != nil } }

  private func markViewedEnds() {
    for row in unseenEnds where row.leadPane.map(isViewed) == true { markSeen(row.id) }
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

  private func row(for mission: MissionRecord, in store: CoordinationStore) throws -> MissionRow? {
    let facts = try store.missionFacts(of: mission, needsYou: store.needsYouWithoutText(in: mission.id))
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
    return MissionRow(
      id: mission.id, name: mission.name, worktreeID: mission.worktree.id, summary: summary,
      question: text.flatMap(MissionRow.firstLine), leadPane: members.first(where: \.isLead)?.pane.flatMap(pane),
      agents: agents + roles, coordinator: try coordinator(of: mission, facts, in: store))
  }

  private func coordinator(
    of mission: MissionRecord, _ facts: MissionFacts, in store: CoordinationStore
  ) throws -> PaneWait? {
    guard case .agent(let id) = mission.parent, facts.isParentWaiting else { return nil }
    let surfaceID = try store.inboxPane(for: id) ?? store.agent(id: id).flatMap { UUID(uuidString: $0.lastPane) }
    return surfaceID.map {
      .init(
        surfaceID: $0, reason: String(localized: "It waits for the result of the Mission “\(mission.name)”."),
        showsPrompt: store.memberActivity($0).isBlocked)
    }
  }
}
