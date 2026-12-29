import Foundation
import ProwlCLIShared

/// One line can contain several obligations. Retain their IDs, never the text of the work.
nonisolated struct MissionWakes: Codable, Equatable {
  #if DEBUG
    static let limit = MissionPausePlayback.isMessageLoop ? 4 : 20
  #else
    static let limit = 20
  #endif
  static let minutes = 60

  private struct Wake: Codable, Equatable {
    let time: Date
    let obligations: [String]
    var progress = false
  }

  private var recent: [Wake] = []
  private var lastProgress: Date?

  mutating func madeProgress() {
    lastProgress = .now
    guard !recent.isEmpty else { return }
    recent[recent.count - 1].progress = true
  }

  mutating func append(_ obligations: [String], at time: Date) -> Bool {
    // A write can arrive after a later wake or a task submission. Count in delivery order.
    guard lastProgress.map({ time >= $0 }) ?? true else { return false }
    let latest = max(time, recent.last?.time ?? time)
    let cutoff = latest.addingTimeInterval(-Double(Self.minutes * 60))
    guard time >= cutoff else { return false }
    recent.removeAll { $0.time < cutoff }
    recent.append(Wake(time: time, obligations: obligations))
    recent.sort { $0.time < $1.time }
    if recent.count > Self.limit { recent.removeFirst(recent.count - Self.limit) }
    return recent.count == Self.limit && !recent.contains(where: \.progress)
  }
}

/// The two holds are independent of the lifecycle. Closing or resuming a Mission is not permission to work.
nonisolated struct MissionPauses: Equatable {
  private(set) var all = false
  private(set) var individual: Set<String> = []

  private(set) var automatic: Set<String> = []

  var isEmpty: Bool { !all && individual.isEmpty }

  mutating func apply(_ kind: String, id: String, automatic: Bool = false) {
    switch kind {
    case "missions.paused": all = true
    case "missions.continued": all = false
    case "mission.paused":
      individual.insert(id)
      if automatic { self.automatic.insert(id) }
    case "mission.continued":
      individual.remove(id)
      self.automatic.remove(id)
    default: break
    }
  }

  func holds(_ id: String) -> Bool {
    all || individual.contains(id)
  }

  func holds(_ task: AgentDispatchBinding.Assignment) -> Bool {
    task.mission.map(holds) == true || task.sourceMissionID.map(holds) == true
  }

  func checkLaunch(in id: String? = nil) throws {
    if all { throw MissionRefusal.allPaused }
    if let id, individual.contains(id) { throw MissionRefusal.paused(id) }
  }
}

extension CoordinationStore {
  /// Replay once on open, not on each delivery. Only the owner of the store can write the log.
  func restorePauses() throws {
    for row in try database.run(
      """
      SELECT kind, record_id, actor FROM events
      WHERE kind IN ('missions.paused', 'missions.continued', 'mission.paused', 'mission.continued')
      ORDER BY sequence
      """)
    {
      pauses.apply(row[0], id: row[1], automatic: row[2] == "app")
    }
  }

  /// Only the app controls call this. A nil ID selects the switch for all Missions.
  func setPaused(_ paused: Bool, missionID: String? = nil) throws {
    if let missionID {
      guard let mission = try mission(id: missionID) else { throw MissionRefusal.notFound }
      guard mission.state != .closed, mission.state != .starting else { throw MissionRefusal.wrongState(mission.state) }
      guard pauses.individual.contains(missionID) != paused else { return }
    } else if pauses.all == paused {
      return
    }
    let kind = (missionID == nil ? "missions." : "mission.") + (paused ? "paused" : "continued")
    let id = missionID ?? ""
    try database.transaction {
      if !paused && pauses.automatic.contains(id) { try resetWakes(in: id) }
      try event(kind, id: id, actor: "person")
    }
    pauses.apply(kind, id: id)
    pausesChanged()
    if !paused {
      for (run, wait) in gateWaiters where !pauses.holds(wait.mission) {
        wakeGate(run)
      }
      gatesChanged()
    }
  }
}

extension CoordinationStore {
  /// A result points to its brief, whereas a question or progress report names the Mission directly.
  func holdsDelivery(of item: InboxItem) throws -> Bool {
    guard !pauses.isEmpty else { return false }
    // Prowl sends a close notice. The closed Mission is its subject, not its sender.
    // The queue still checks the receiving pane before delivery.
    if item.kind == .missionClosed { return false }
    if let id = item.missionID, pauses.holds(id) { return true }
    if let task = item.task, try holdsTask(task.id) { return true }
    if let sender = item.senderAgentID, let member = try openMissionMember(agentID: sender) {
      return pauses.holds(member.missionID)
    }
    return false
  }

  func holdsInbox(_ id: String, for owner: String) throws -> Bool {
    guard !pauses.isEmpty, let (item, _) = try inboxEntry(id: id, for: owner) else { return false }
    return try holdsDelivery(of: item)
  }

  func holdsTask(_ id: String) throws -> Bool {
    guard !pauses.isEmpty, let task = try dispatch(id: id)?.binding?.task else { return false }
    return pauses.holds(task)
  }

  func holdsObligation(_ item: Obligation, for agent: String) throws -> Bool {
    switch item.kind {
    case .question: try holdsInbox(item.record, for: agent)
    case .held, .submission: try holdsTask(item.record)
    }
  }
}

extension CoordinationStore {
  func pauseStatus(of mission: MissionRecord) throws -> MissionStatusPause? {
    guard mission.state != .closed, pauses.holds(mission.id) else { return nil }
    let individual = pauses.individual.contains(mission.id)
    let count = try waitingReports(of: mission)
    var parts: [String] = []
    if pauses.all { parts.append(String(localized: "All Missions are paused.")) }
    let automatic = pauses.automatic.contains(mission.id)
    if automatic {
      let count = MissionWakes.limit
      let minutes = MissionWakes.minutes
      parts.append(String(localized: "Prowl paused “\(mission.name)”."))
      parts.append(String(localized: "Prowl woke its agents \(count) times in \(minutes) minutes without progress."))
      parts.append(String(localized: "Check the open tasks before you resume the Mission."))
    } else if individual {
      parts.append(String(localized: "The person paused this Mission."))
    }
    if count == 1 { parts.append(String(localized: "One report is waiting for delivery.")) }
    if count > 1 { parts.append(String(localized: "\(count) reports are waiting for delivery.")) }
    parts.append(
      pauses.all && individual
        ? String(localized: "Only the person can end both pauses in Active Agents or the Command Palette.")
        : String(localized: "Only the person can end the pause in Active Agents or the Command Palette."))
    return .init(
      all: pauses.all, individual: automatic ? .automatic : (individual ? .person : nil), waitingReports: count,
      reason: parts.joined(separator: " "))
  }

  private func waitingReports(of mission: MissionRecord) throws -> Int {
    // A person sees questions and results directly in Needs You. No automatic delivery is due.
    guard case .agent(let parent) = mission.parent else { return 0 }
    let brief = try currentBrief(of: mission.id)?.record.id
    return try unreadInbox(for: parent, forDelivery: true).count { item in
      guard item.state == .queued else { return false }
      switch item.kind {
      case .submission: return brief != nil && item.task?.id == brief
      case .question, .progress: return item.missionID == mission.id
      default: return false
      }
    }
  }
}
