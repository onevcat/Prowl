import Foundation
import ProwlCLIShared

/// The JSON `body` of a `missions` row of the kind `team`. `CoordinationCoordinators` has the body of a coordinator.
nonisolated private struct MissionBody: Codable, Equatable {
  let name: String
  let worktree: MissionWorktree
  let seats: [MissionSeat]
  var submitGates: [String: String]?
  var protocolBody: String?
  var startCommit: String?
  /// Set at each accept. A new task leaves it.
  var isSeen: Bool?
  /// The IDs of the dismissed members.
  var dismissed: [String]?
  /// The IDs of the members that ran at the last close. A reopen starts only them and the lead.
  var membersAtClose: [String]?
  /// The IDs of the members that ran at the last quit and did not get a pane after it.
  var membersAtQuit: [String]?
  /// The agents that were its parent before the person gave it a different one.
  var formerParents: [String]?
  var closeReasons: [String: MissionCloseReason]?
  var wakes: MissionWakes?
  var reportLink: MissionReportLink?
  var activity: MissionActivity?
  var closeTimer: MissionCloseTimer?
  var resultReminder: ResultReminder?
  var blockedMerge: BlockedMerge?

  func nextActivity(person: Bool = false) -> MissionActivity {
    var next = activity ?? MissionActivity()
    next.record(person: person)
    return next
  }
}

/// Missions, their members and their panes (docs-ai 103.029).
///
/// `mission_panes` has one row for each launch of this app process and is the only count of live members.
/// A row with the state `ended` counts no more, but its pane keeps its identity: it can hold a shell, and
/// Undo Close can bring it back.
extension CoordinationStore {
  func submitGate(for member: MissionMember) throws -> String? {
    guard let row = try database.run("SELECT body FROM missions WHERE id = ?", [member.missionID]).first else {
      throw Failure.invalidRecord
    }
    return try JSONDecoder().decode(MissionBody.self, from: Data(row[0].utf8)).submitGates?[member.seat]
  }

  // MARK: - Start and close

  /// Registers the use of the worktree and reserves the place of the lead, in one step without a suspension.
  /// `release` of that place undoes all of it.
  func registerMission(_ request: MissionRegistration) throws -> MissionReservation {
    if let mission = try mission(id: request.id) {
      guard mission.name == request.name, mission.parent == request.parent, mission.seats == request.seats,
        mission.submitGates == request.submitGates,
        mission.worktree.id == Self.missionWorktreeID(request.worktree.id),
        try mission.protocolBody.map(readBody) == request.protocolText
      else { throw MissionRefusal.duplicateID }
      return MissionReservation(mission: mission, lead: nil)
    }
    try pauses.checkLaunch()
    guard request.seats.contains(where: { $0.name == MissionSeat.lead }) else {
      throw MissionRefusal.unknownSeat(MissionSeat.lead)
    }
    guard !Repository.isCoordinatorFolder(request.worktree.id) else { throw MissionRefusal.coordinatorFolder }
    let worktree = try Self.currentWorktree(request.worktree)
    try checkRepository(worktree.root, parent: request.parent)
    let users = try missions(using: worktree.id)
    guard users.isEmpty else { throw MissionRefusal.worktreeInUse(users) }
    if let refusal = worktreeRefusal(worktree) { throw refusal }

    let now = Date()
    let lead = MissionLaunch(
      id: UUID().uuidString, missionID: request.id, memberID: UUID().uuidString, memberName: MissionSeat.lead)
    let protocolBody = request.protocolText.map { _ in UUID().uuidString }
    guard
      let body = String(
        data: try JSONEncoder().encode(
          MissionBody(
            name: request.name, worktree: worktree, seats: request.seats, submitGates: request.submitGates,
            protocolBody: protocolBody, startCommit: request.startCommit, activity: MissionActivity())),
        encoding: .utf8)
    else { throw Failure.invalidRecord }
    // A failed launch can leave no task. Keep the original words independently of the task's lifetime.
    var brief: String?
    var registered: MissionRecord?
    func save() throws {
      let parentMission: String
      let parentAgent: String
      switch request.parent {
      case .person: (parentMission, parentAgent) = ("", "")
      case .agent(let agentID):
        parentMission = try missionID(ofParent: agentID, at: now)
        parentAgent = agentID
      }
      try pauses.checkLaunch(in: parentMission)
      guard try missionDepth(parentMission) < MissionLimits.depth else { throw MissionRefusal.depthLimit }
      try requireLivePlace()
      do {
        try database.run(
          "INSERT INTO missions VALUES (?1, ?2, ?2, 'team', 'starting', ?3, ?4, ?5, ?6)",
          [
            request.id, String(now.timeIntervalSinceReferenceDate), parentMission, parentAgent, worktree.id, body,
          ])
      } catch let failure as SQLiteFailure where failure.isConstraint {
        // The ID of a coordinator.
        throw MissionRefusal.duplicateID
      }
      try insertMember(id: lead.memberID ?? "", of: request.id, name: MissionSeat.lead, seat: MissionSeat.lead)
      try insertLaunch(lead)
      try event(
        "mission.registered", id: request.id, actor: Self.actor, at: now,
        history: .init(brief: brief))
      // A read after the commit could fail. The caller then has no launch to release.
      registered = try mission(id: request.id)
      guard registered != nil else { throw Failure.invalidRecord }
    }
    func register() throws {
      if let text = request.initialBrief, case .agent(let agent) = request.parent,
        try missionMember(agentID: agent) == nil
      {
        try writeBody(text) { file in
          brief = file
          try save()
        }
      } else {
        try database.transaction(save)
      }
    }
    if let protocolBody, let text = request.protocolText {
      try stageBody(text, name: protocolBody, commit: register)
    } else {
      try register()
    }
    guard let registered else { throw Failure.invalidRecord }
    return MissionReservation(mission: registered, lead: lead)
  }

  /// The refusals of a start that do not depend on the worktree. It writes nothing, so a start can ask before it
  /// makes a worktree. `registerMission` decides.
  func checkStart(parent: MissionParent) throws {
    try pauses.checkLaunch()
    try requireLivePlace()
    guard case .agent(let agentID) = parent else { return }
    let row = try database.run(
      """
      SELECT m.id, m.state, m.kind FROM mission_members a JOIN missions m ON m.id = a.mission_id WHERE a.agent_id = ?
      """, [agentID]
    ).first
    guard let row else { return try requireDurable(agentID) }
    guard row[1] != MissionState.closed.rawValue else { throw MissionRefusal.wrongState(.closed) }
    if row[2] == "coordinator" { try requireDurable(agentID) }
    try pauses.checkLaunch(in: row[0])
    guard try missionDepth(row[0]) < MissionLimits.depth else { throw MissionRefusal.depthLimit }
  }

  func setState(
    _ state: MissionState, of id: String, event kind: String? = nil, actor: String,
    history: CoordinatorEventDetail? = nil
  ) throws {
    let now = Date()
    try database.run(
      "UPDATE missions SET state = ?, changed = ? WHERE id = ?",
      [state.rawValue, String(now.timeIntervalSinceReferenceDate), id])
    try requireChange()
    let kind = kind ?? (state == .running ? "started" : state.rawValue)
    try event("mission." + kind, id: id, actor: actor, at: now, history: history)
  }

  /// The person saw the end of a completed Mission. It stays seen after a quit.
  func markMissionSeen(_ id: String) throws {
    guard let mission = try mission(id: id), mission.state == .completed, !mission.isSeen else { return }
    try database.transaction { try setSeen(true, of: id) }
  }

  func setSeen(_ isSeen: Bool, of id: String) throws {
    try database.run(
      "UPDATE missions SET body = json_set(body, '$.isSeen', json(?)) WHERE id = ?", [isSeen ? "true" : "false", id])
    try requireChange()
  }

  /// No pane survives a quit. A Mission whose lead never got a pane was not started: nobody got an answer.
  func interruptMissions() throws {
    guard try !database.run("SELECT 1 FROM missions LIMIT 1").isEmpty else { return }
    let actor = AgentRecord.GoneReason.restart.actor
    try database.transaction {
      try interruptCoordinatorStarts(actor: actor)
      for row in try database.run("SELECT id FROM missions WHERE state = 'starting' ORDER BY rowid") {
        try removeStartingMission(row[0], actor: actor, reason: "restart")
      }
      for row in try database.run(
        "SELECT member_id FROM mission_panes WHERE member_id != '' AND state = 'live' ORDER BY rowid")
      {
        try event("member.gone", id: row[0], actor: actor)
      }
      try retirePermissionNotice()
      try saveMembersAtQuit()
      interruptedWorkflowPanes = try openMissions().flatMap { mission in
        try missionWorkflowPanes(of: mission.id).map { (mission.id, $0.pane) }
      }
      try database.run("DELETE FROM mission_panes")
      // The place of a coordinator with no agent is for its next start.
      try database.run(
        """
        DELETE FROM mission_members WHERE agent_id = ''
          AND mission_id NOT IN (SELECT id FROM missions WHERE kind = 'coordinator')
        """)
      for row in try database.run(
        "SELECT id FROM missions WHERE kind = 'team' AND state = 'running' ORDER BY rowid")
      {
        guard let state = try MissionMachine(state: .running).apply(.restart) else { continue }
        try setState(state, of: row[0], actor: actor)
      }
    }
  }

  // MARK: - Places

  /// Reserves all places or none.
  func reserve(_ places: [MissionPlace], in missionID: String) throws -> [MissionLaunch] {
    try reserve([(missionID, places)])
  }

  /// Reserves all places of all Missions or none.
  func reserve(_ teams: [(missionID: String, places: [MissionPlace])]) throws -> [MissionLaunch] {
    var launches: [MissionLaunch] = []
    try database.transaction {
      for team in teams {
        guard let mission = try mission(id: team.missionID) else { throw MissionRefusal.notFound }
        try MissionMachine(state: mission.state).admitLaunch()
        for place in team.places {
          if case .relaunch = place { continue }
          try pauses.checkLaunch(in: mission.id)
        }
        launches += try insertPlaces(team.places, in: mission)
      }
    }
    return launches
  }

  /// The person can close the Mission while a launch prepares. Check this directly before the pane opens, because
  /// its agent starts at that moment.
  func requirePlace(_ launch: MissionLaunch) throws {
    guard try database.run("SELECT state FROM mission_panes WHERE id = ?", [launch.id]) == [["starting"]] else {
      throw MissionRefusal.launchEnded
    }
  }

  /// A part of a transaction.
  func insertPlaces(_ places: [MissionPlace], in mission: MissionRecord) throws -> [MissionLaunch] {
    try places.map { place in
      try requireLivePlace()
      let memberID: String?
      var memberName: String?
      var detail = ""
      switch place {
      case .member(let seat): (memberID, memberName) = try addMember(seat: seat, to: mission)
      case .relaunch(let id):
        guard let member = try missionMembers(of: mission.id).first(where: { $0.id == id }) else {
          throw MissionRefusal.notFound
        }
        guard member.isAway else { throw MissionRefusal.memberNotGone }
        try requireMemberPlace(in: mission.id)
        (memberID, memberName) = (id, member.name)
      case .pane(let text): (memberID, detail) = (nil, text)
      }
      let launch = MissionLaunch(
        id: UUID().uuidString, missionID: mission.id, memberID: memberID, memberName: memberName)
      try insertLaunch(launch, detail: detail)
      return launch
    }
  }

  /// The launch has its pane. For the lead of a new Mission this completes the start.
  func bind(_ launch: MissionLaunch, to surfaceID: UUID, agentID: String?) throws {
    try requirePlace(launch)
    guard let mission = try mission(id: launch.missionID) else { throw MissionRefusal.launchEnded }
    try database.transaction {
      try database.run(
        "UPDATE mission_panes SET surface_id = ?, state = 'live' WHERE id = ?", [surfaceID.uuidString, launch.id])
      try recordMissionActivity(in: mission.id)
      guard let memberID = launch.memberID else { return }
      guard let agentID else { throw MissionRefusal.memberNotDurable }
      try database.run(
        "UPDATE mission_members SET agent_id = ?1 WHERE id = ?2 AND agent_id IN ('', ?1)", [agentID, memberID])
      try requireChange()
      try retireAbsenceNotices(of: agentID)
      try setDismissed(false, memberID: memberID, of: mission.id)
      try event("member.started", id: memberID, actor: Self.actor)
      // The lead brings a new Mission to life, and one that a quit interrupted.
      if launch.memberName == MissionSeat.lead, [.starting, .interrupted].contains(mission.state),
        let state = try MissionMachine(state: mission.state).apply(.leadStarted)
      {
        try setState(
          state, of: mission.id, actor: Self.actor,
          history: mission.state == .interrupted ? .init(reason: "resume") : nil)
      }
    }
    if mission.state == .starting { missionListChanged() }
    if launch.memberID != nil { gatesChanged() }
  }

  /// Gives a place back after a failed launch. A new member goes with it, and for the lead of a new Mission
  /// also the Mission. Safe to repeat. With `onlyUnstarted`, a launch that has its pane keeps its place.
  func release(
    _ launch: MissionLaunch, onlyUnstarted: Bool = false, reason: String = "launch_failed",
    pendingWrites: CoordinationPendingWrites
  ) {
    pendingWrites.save(id: "mission-release:" + launch.id, onFailure: "Could not release a place of a Mission.") {
      let state = try self.database.run("SELECT state FROM mission_panes WHERE id = ?", [launch.id]).first?.first
      guard let state else { return }
      guard state == "starting" else {
        guard !onlyUnstarted else { return }
        try self.end(launchID: launch.id, memberID: launch.memberID, reason: .paneClosed)
        return
      }
      try self.database.transaction {
        if try self.mission(id: launch.missionID)?.state == .starting {
          try self.removeStartingMission(launch.missionID, actor: Self.actor, reason: reason)
          return
        }
        try self.database.run("DELETE FROM mission_panes WHERE id = ?", [launch.id])
        guard let memberID = launch.memberID else { return }
        let removed = try self.database.run(
          "DELETE FROM mission_members WHERE id = ? AND agent_id = '' RETURNING id", [memberID])
        // The log finds the events of a member by its row. Without one, the event belongs to the Mission.
        try self.event(
          "member.start_failed", id: removed.isEmpty ? memberID : launch.missionID, actor: Self.actor)
      }
    }
  }

  /// The pane closed or its agent ended. Other panes have no row. `notifies` is false when the giver of the
  /// tasks replaces the session itself.
  func endMissionLaunch(
    at surfaceID: UUID, reason: AgentRecord.GoneReason, notifies: Bool = true, pendingWrites: CoordinationPendingWrites
  ) {
    pendingWrites.save(
      id: "mission-end:" + surfaceID.uuidString, onFailure: "Could not end a launch of a Mission."
    ) {
      guard
        let row = try self.database.run(
          "SELECT id, member_id FROM mission_panes WHERE surface_id = ? AND state = 'live'", [surfaceID.uuidString]
        ).first
      else { return }
      try self.end(
        launchID: row[0], memberID: row[1].isEmpty ? nil : row[1], reason: reason, notifies: notifies)
    }
  }

  private func end(
    launchID: String, memberID: String?, reason: AgentRecord.GoneReason, notifies: Bool = true
  ) throws {
    guard try database.run("SELECT state FROM mission_panes WHERE id = ?", [launchID]) == [["live"]] else { return }
    let notices = notifies ? try memberID.map { try memberGoneNotices(memberID: $0, reason: reason) } ?? [] : []
    try send(notices, actor: reason.actor) {
      try database.run("UPDATE mission_panes SET state = 'ended' WHERE id = ? AND state = 'live'", [launchID])
      try requireChange()
      if let memberID { try event("member.gone", id: memberID, actor: reason.actor) }
    }
  }

  /// Each text is a file. All notices commit together with `change`.
  func send(_ notices: [TaskNotice], actor: String, with change: () throws -> Void = {}) throws {
    let files = notices.map { (notice: $0, name: UUID().uuidString) }
    func commit(_ remaining: ArraySlice<(notice: TaskNotice, name: String)>) throws {
      if let next = remaining.first {
        try stageBody(next.notice.body, name: next.name) { try commit(remaining.dropFirst()) }
        return
      }
      try database.transaction {
        try change()
        for (notice, name) in files {
          try insertInbox(notice.item, for: notice.recipient, name: name, actor: actor)
        }
      }
    }
    try commit(files[...])
    notices.forEach(offerQuestion)
  }

  /// The member gives its place away. The caller settled its tasks and its questions, and closes the pane after this.
  func dismiss(_ member: MissionMember) throws {
    try database.transaction {
      try setDismissed(true, memberID: member.id, of: member.missionID)
      try database.run(
        "UPDATE mission_panes SET state = 'ended' WHERE member_id = ? AND state = 'live'", [member.id])
      try event("member.dismissed", id: member.id, actor: Self.actor)
    }
  }

  /// The member has a pane or is dismissed, so a resume of the Mission does not start it.
  private func setDismissed(_ isDismissed: Bool, memberID: String, of missionID: String) throws {
    try updateBody(of: missionID) { body in
      let others = (body.dismissed ?? []).filter { $0 != memberID }
      let next = isDismissed ? others + [memberID] : others
      body.dismissed = next.isEmpty ? nil : next
      let waiting = (body.membersAtQuit ?? []).filter { $0 != memberID }
      body.membersAtQuit = waiting.isEmpty ? nil : waiting
    }
  }

  /// A response can arrive after a return, a decision or another refresh.
  func bind(_ request: MissionPullRequest, to report: MissionReportEvidence) throws {
    try database.transaction {
      guard request.head == report.head, request.branch == report.branch,
        try unlinkedReport(in: report.mission) == report
      else { return }
      try updateBody(of: report.mission) { $0.reportLink = .init(report: report, request: request) }
    }
  }

  /// Registration and reopen both require exclusive use of the worktree.
  func rememberBlockedMerge(_ merge: BlockedMerge) throws {
    let users = try missions(using: merge.tree.id)
    guard users.count == 1, let first = users.first,
      first.worktree.isSame(as: merge.tree) == true
    else { return }
    try updateBody(of: first.id) { $0.blockedMerge = merge }
  }

  /// Consume the evidence inside the close transaction, even when another team holds the tree.
  /// A reopen or a process restart must never replay the close.
  func releaseBlockedMerge(of id: String) throws -> BlockedMerge? {
    var saved: BlockedMerge?
    try updateBody(of: id) { body in
      saved = body.blockedMerge
      body.blockedMerge = nil
    }
    guard let saved, try missions(using: saved.tree.id).isEmpty else { return nil }
    return saved
  }

  /// The worktree can be free again after a reopen and a second close, even by a different team.
  func isLatestClose(_ release: ReleasedMerge) throws -> Bool {
    let sequence = String(release.sequence)
    let latest = try database.run(
      """
      SELECT e.sequence FROM events e JOIN missions m ON m.id = e.record_id
      WHERE e.sequence >= ? AND e.kind = 'mission.closed' AND m.worktree_id = ? AND m.kind = 'team'
      ORDER BY e.sequence DESC LIMIT 1
      """, [sequence, release.evidence.tree.id])
    return latest.first?.first == sequence
  }

  private func updateBody(of missionID: String, _ change: (inout MissionBody) -> Void) throws {
    guard let row = try database.run("SELECT body FROM missions WHERE id = ?", [missionID]).first else {
      throw MissionRefusal.notFound
    }
    let body = try JSONDecoder().decode(MissionBody.self, from: Data(row[0].utf8))
    var next = body
    change(&next)
    guard next != body else { return }
    guard let text = String(data: try JSONEncoder().encode(next), encoding: .utf8) else { throw Failure.invalidRecord }
    try database.run("UPDATE missions SET body = ? WHERE id = ?", [text, missionID])
  }

  /// Keep the observation in this one read. An external version snapshot would end every typing batch
  /// on each list refresh. An action must still take its own snapshot before it can proceed.
  func updateCloseTimer(of id: String, _ change: (inout MissionCloseTimer?, UUID) -> Void) throws {
    try updateBody(of: id) { body in
      let activity = body.activity ?? MissionActivity()
      body.activity = activity
      change(&body.closeTimer, activity.version)
    }
  }

  func resultReminder(in id: String) throws -> ResultReminder? {
    guard let row = try database.run("SELECT body FROM missions WHERE id = ?", [id]).first else { return nil }
    return try JSONDecoder().decode(MissionBody.self, from: Data(row[0].utf8)).resultReminder
  }

  /// In a transaction, because each list must read the item again when it gets quiet.
  func saveResultReminder(_ reminder: ResultReminder, in id: String) throws {
    try database.transaction { try updateBody(of: id) { $0.resultReminder = reminder } }
  }

  /// Old rows have no activity history. Start with a stable baseline, not the date of the last state change.
  func storedActivity(of id: String) throws -> MissionActivity? {
    guard
      let row = try database.run(
        "SELECT body FROM missions WHERE id = ? AND kind = 'team' AND state != 'closed'", [id]
      ).first
    else { return nil }
    let body = try JSONDecoder().decode(MissionBody.self, from: Data(row[0].utf8))
    if let activity = body.activity { return activity }
    let activity = MissionActivity()
    try updateBody(of: id) { $0.activity = activity }
    return activity
  }

  func recordMissionActivity(in id: String, person: Bool = false) throws {
    try updateBody(of: id) { $0.activity = $0.nextActivity(person: person) }
  }

  /// Keep the window in the Mission row. A wake and the pause it causes commit together.
  func recordWake(in id: String, obligations: [String], agent: String? = nil, at time: Date) throws {
    guard !pauses.automatic.contains(id), !obligations.isEmpty else { return }
    var pausesNow = false
    var notice: TaskNotice?
    try database.transaction {
      // A session can run outside its closed Mission. Its agent ID still identifies the old member.
      guard let mission = try mission(id: id), mission.state != .closed else { return }
      try updateBody(of: id) { body in
        var wakes = body.wakes ?? MissionWakes()
        pausesNow = wakes.append(obligations, agent: agent, at: time)
        body.wakes = wakes
      }
      guard pausesNow else { return }
      try event("mission.paused", id: id, actor: "app", at: time)
      if case .agent(let parent) = mission.parent {
        var item = InboxItem(id: UUID().uuidString, kind: .missionPaused, sender: "Prowl", wake: true)
        item.missionID = id
        try insertInbox(item, for: parent, name: "", actor: "app")
        notice = TaskNotice(recipient: parent, item: item, body: "")
      }
    }
    if pausesNow {
      pauses.apply("mission.paused", id: id, automatic: true)
      pausesChanged()
      if let notice { offerQuestion(notice) }
    }
  }

  func wakes(in id: String) throws -> [MissionWakes.Wake] {
    guard let row = try database.run("SELECT body FROM missions WHERE id = ?", [id]).first else { return [] }
    return try JSONDecoder().decode(MissionBody.self, from: Data(row[0].utf8)).wakes?.recent ?? []
  }

  /// Part of the transaction that changed the task or resolved the question. A restart is not progress.
  func recordProgress(in id: String) throws {
    try updateBody(of: id) {
      var wakes = $0.wakes ?? MissionWakes()
      $0.activity = $0.nextActivity()
      wakes.madeProgress()
      $0.wakes = wakes
    }
  }

  func resetWakes(in id: String) throws {
    try updateBody(of: id) { $0.wakes = MissionWakes(startingAt: .now) }
  }

  /// Also a member that was starting again. One that did not come back since the quit before stays in the list.
  private func saveMembersAtQuit() throws {
    let rows = try database.run(
      """
      SELECT p.mission_id, p.member_id FROM mission_panes p JOIN mission_members m ON m.id = p.member_id
      WHERE m.agent_id != '' AND p.state != 'ended' ORDER BY m.rowid
      """)
    for (missionID, members) in Dictionary(grouping: rows, by: { $0[0] }) {
      try keepForResume(members.map { $0[1] }, of: missionID)
    }
  }

  /// The next resume of the Mission starts these members.
  func keepForResume(_ members: [String], of missionID: String) throws {
    try updateBody(of: missionID) { body in
      let saved = body.membersAtQuit ?? []
      body.membersAtQuit = saved + members.filter { !saved.contains($0) }
    }
  }

  func requireLivePlace() throws {
    let count = try database.run("SELECT count(*) FROM mission_panes WHERE state != 'ended'").first?.first
    guard let live = count.flatMap(Int.init) else { throw Failure.invalidRecord }
    guard live < MissionLimits.live else { throw MissionRefusal.liveLimit }
  }

  /// A member that is gone gives its place to a different one, and needs a free place to come back.
  private func requireMemberPlace(in missionID: String) throws {
    let count = try database.run(
      "SELECT count(*) FROM mission_panes WHERE mission_id = ? AND member_id != '' AND state != 'ended'", [missionID]
    ).first?.first
    guard let members = count.flatMap(Int.init) else { throw Failure.invalidRecord }
    guard members < MissionLimits.members else { throw MissionRefusal.memberLimit }
  }

  private func addMember(seat: String, to mission: MissionRecord) throws -> (id: String, name: String) {
    guard seat != MissionSeat.lead, mission.seats.contains(where: { $0.name == seat }) else {
      throw MissionRefusal.unknownSeat(seat)
    }
    try requireMemberPlace(in: mission.id)
    let names = try database.run("SELECT name FROM mission_members WHERE mission_id = ?", [mission.id]).map { $0[0] }
    var number = 1
    while names.contains("\(seat)-\(number)") { number += 1 }
    let (id, name) = (UUID().uuidString, "\(seat)-\(number)")
    try insertMember(id: id, of: mission.id, name: name, seat: seat)
    return (id, name)
  }

  func insertMember(id: String, of missionID: String, name: String, seat: String, agentID: String = "") throws {
    try database.run("INSERT INTO mission_members VALUES (?, ?, ?, ?, ?)", [id, missionID, name, seat, agentID])
  }

  private func insertLaunch(_ launch: MissionLaunch, detail: String = "") throws {
    try database.run(
      "INSERT INTO mission_panes VALUES (?, ?, ?, '', 'starting', ?)",
      [launch.id, launch.missionID, launch.memberID ?? "", detail])
  }

  private func removeStartingMission(_ id: String, actor: String, reason: String) throws {
    let parent = try database.run("SELECT parent_mission FROM missions WHERE id = ?", [id]).first?.first ?? ""
    try event("mission.start_failed", id: id, actor: actor, history: .init(reason: reason))
    for table in ["mission_panes", "mission_members"] {
      try database.run("DELETE FROM \(table) WHERE mission_id = ?", [id])
    }
    try database.run("DELETE FROM missions WHERE id = ?", [id])
    // A coordinator exists only because it started a Mission, or because the person made it in New Mission.
    let unused = try database.run(
      """
      DELETE FROM missions WHERE id = ?1 AND kind = 'coordinator' AND body = ''
        AND NOT EXISTS (SELECT 1 FROM missions child WHERE child.parent_mission = ?1) RETURNING id
      """, [parent])
    guard !unused.isEmpty else { return }
    try database.run("DELETE FROM mission_members WHERE mission_id = ?", [parent])
  }

  // MARK: - Parent

  /// The Mission of the parent agent. A coordinator needs a native session at each start, also when it has a row.
  /// A part of a transaction. An agent in no Mission becomes a coordinator.
  func missionID(ofParent agentID: String, at now: Date) throws -> String {
    let row = try database.run(
      """
      SELECT m.id, m.state, m.kind FROM mission_members a JOIN missions m ON m.id = a.mission_id WHERE a.agent_id = ?
      """, [agentID]
    ).first
    guard let row else {
      try requireDurable(agentID)
      let id = UUID().uuidString
      try database.run(
        "INSERT INTO missions VALUES (?1, ?2, ?2, 'coordinator', 'running', '', '', '', '')",
        [id, String(now.timeIntervalSinceReferenceDate)])
      try insertMember(
        id: UUID().uuidString, of: id, name: Self.coordinatorName, seat: Self.coordinatorName, agentID: agentID)
      try event("coordinator.created", id: id, actor: Self.actor, at: now, history: .init(noRequest: true))
      return id
    }
    guard row[1] != MissionState.closed.rawValue else { throw MissionRefusal.wrongState(.closed) }
    if row[2] == "coordinator" { try requireDurable(agentID) }
    return row[0]
  }

  /// Without a native session, a restart loses the parent.
  private func requireDurable(_ agentID: String) throws {
    guard let agent = try agent(id: agentID), agent.state == .live, agent.sessionID != nil else {
      throw MissionRefusal.parentNotDurable
    }
  }

  static let coordinatorName = "coordinator"

  /// The number of levels from the root to this Mission. Zero when the parent is the person.
  func missionDepth(_ id: String) throws -> Int {
    let rows = try database.run(
      """
      WITH RECURSIVE up(id) AS (
        SELECT id FROM missions WHERE id = ?
        UNION SELECT m.parent_mission FROM missions m JOIN up ON m.id = up.id WHERE m.parent_mission != '')
      SELECT count(*) FROM up
      """, [id])
    guard let depth = rows.first?.first.flatMap(Int.init) else { throw Failure.invalidRecord }
    return depth
  }

  func missionParent(of missionID: String) throws -> MissionParent {
    guard let mission = try mission(id: missionID) else { throw MissionRefusal.notFound }
    return mission.parent
  }

  // MARK: - Queries

  /// A coordinator is not in the results: it has no worktree, no lead and no result.
  func mission(id: String) throws -> MissionRecord? {
    try missions(where: "id = ?", [id]).first
  }

  // MARK: - Recently closed

  /// Apply the page boundary after selecting the last close. Otherwise old closes reappear on later pages.
  func closedMissions(root: String? = nil, before: Int = .max, limit: Int = 20) throws -> [ClosedMission] {
    try database.run(
      """
      WITH latest AS (
        SELECT record_id, max(sequence) AS seq FROM events WHERE kind = 'mission.closed' GROUP BY record_id
      )
      SELECT m.id, m.body, e.sequence, e.time, e.actor FROM latest
      JOIN missions m ON m.id = latest.record_id
      JOIN events e ON e.sequence = latest.seq
      WHERE m.kind = 'team' AND m.state = 'closed'
        AND (?1 = '' OR rtrim(json_extract(m.body, '$.worktree.root'), '/') = rtrim(?1, '/'))
        AND e.sequence < CAST(? AS INTEGER)
      ORDER BY e.sequence DESC LIMIT CAST(? AS INTEGER)
      """, [root ?? "", String(before), String(limit)]
    ).map { row in
      guard let sequence = Int(row[2]), let time = Double(row[3]) else { throw Failure.invalidRecord }
      let body = try JSONDecoder().decode(MissionBody.self, from: Data(row[1].utf8))
      let reason = body.closeReasons?[row[2]] ?? MissionCloseReason(legacyActor: row[4])
      return ClosedMission(
        id: row[0], name: body.name, worktree: body.worktree, sequence: sequence,
        time: Date(timeIntervalSinceReferenceDate: time), reason: reason)
    }
  }

  /// Keep the log of an older row stable even if the team has already reopened.
  func closedMissionEvents(_ row: ClosedMission, after sequence: Int = 0, limit: Int = 50) throws -> [MissionLogEvent] {
    guard sequence < row.sequence else { return [] }
    return try missionEvents(of: row.id, after: sequence, limit: limit).filter { $0.sequence <= row.sequence }
  }

  func isCurrentClose(_ row: ClosedMission) throws -> Bool {
    try database.run(
      """
      SELECT e.sequence FROM events e JOIN missions m ON m.id = e.record_id
      WHERE m.id = ? AND m.state = 'closed' AND e.kind = 'mission.closed'
      ORDER BY e.sequence DESC LIMIT 1
      """, [row.id]) == [[String(row.sequence)]]
  }

  func openMissions() throws -> [MissionRecord] {
    try missions(where: "state != 'closed'", [])
  }

  /// Each Mission that uses the worktree: all that are not closed, also while they start.
  func missions(using worktreeID: Worktree.ID) throws -> [MissionRecord] {
    try missions(where: "state != 'closed' AND worktree_id = ?", [Self.missionWorktreeID(worktreeID)])
  }

  /// The Missions that members of this Mission (or this coordinator) started and that are not closed.
  func childMissions(of missionID: String) throws -> [MissionRecord] {
    try missions(where: "state != 'closed' AND parent_mission = ?", [missionID])
  }

  private func missions(where condition: String, _ values: [String]) throws -> [MissionRecord] {
    try database.run(
      """
      SELECT id, created, state, parent_mission, parent_agent, body FROM missions
      WHERE kind = 'team' AND \(condition) ORDER BY rowid
      """, values
    ).map { row in
      guard let created = Double(row[1]), let state = MissionState(rawValue: row[2]) else {
        throw Failure.invalidRecord
      }
      let body = try JSONDecoder().decode(MissionBody.self, from: Data(row[5].utf8))
      return MissionRecord(
        id: row[0], name: body.name, created: Date(timeIntervalSinceReferenceDate: created), state: state,
        parent: row[4].isEmpty ? .person : .agent(agentID: row[4]), parentMissionID: row[3].isEmpty ? nil : row[3],
        worktree: body.worktree, seats: body.seats, protocolBody: body.protocolBody,
        submitGates: body.submitGates, startCommit: body.startCommit, isSeen: body.isSeen == true,
        membersAtClose: body.membersAtClose ?? [], reportLink: body.reportLink, membersAtQuit: body.membersAtQuit ?? [])
    }
  }

  func missionMembers(of missionID: String) throws -> [MissionMember] {
    try missionMembers(where: "m.mission_id = ?", [missionID])
  }

  func missionMember(agentID: String) throws -> MissionMember? {
    try missionMembers(where: "m.agent_id = ?", [agentID]).first
  }

  /// A member has this pane, but Prowl did not confirm its agent there yet, as after a resume. `agentID` is the
  /// confirmed one.
  func awaitsMember(at pane: UUID, agentID: String?) throws -> Bool {
    guard case .member(let member) = try missionPane(at: pane) else { return false }
    return member.state == .live && member.pane == pane && member.agentID != agentID
  }

  /// The members with their last launch.
  private func missionMembers(where condition: String, _ values: [String]) throws -> [MissionMember] {
    try database.run(
      """
      SELECT m.mission_id, m.id, m.name, m.seat, m.agent_id,
        coalesce(p.id, ''), coalesce(p.surface_id, ''), coalesce(p.state, 'ended'),
        EXISTS (SELECT 1 FROM json_each(team.body, '$.dismissed') WHERE value = m.id)
      FROM mission_members m JOIN missions team ON team.id = m.mission_id AND team.kind = 'team'
      LEFT JOIN mission_panes p ON p.rowid = (SELECT max(rowid) FROM mission_panes WHERE member_id = m.id)
      WHERE \(condition) ORDER BY m.rowid
      """, values
    ).map { row in
      MissionMember(
        missionID: row[0], id: row[1], name: row[2], seat: row[3], agentID: row[4].isEmpty ? nil : row[4],
        launchID: row[5].isEmpty ? nil : row[5], pane: UUID(uuidString: row[6]),
        state: MissionMemberState(rawValue: row[7]) ?? (row[8] == "1" ? .dismissed : .gone))
    }
  }

  /// All panes that this app process opened for the Mission. Some can be closed already.
  func missionPanes(of missionID: String) throws -> [UUID] {
    try database.run(
      "SELECT surface_id FROM mission_panes WHERE mission_id = ? AND surface_id != '' ORDER BY rowid", [missionID]
    ).compactMap { UUID(uuidString: $0[0]) }
  }

  /// The panes of workflow roles that count as live, the oldest first. One that starts has no pane ID.
  func missionWorkflowPanes(of missionID: String) throws -> [(pane: MissionWorkflowPane, surfaceID: UUID?)] {
    try database.run(
      """
      SELECT detail, surface_id FROM mission_panes
      WHERE mission_id = ? AND member_id = '' AND state != 'ended' ORDER BY rowid
      """, [missionID]
    ).compactMap { row in MissionWorkflowPane(detail: row[0]).map { ($0, UUID(uuidString: row[1])) } }
  }

  func missionPane(at surfaceID: UUID) throws -> MissionPane {
    let row = try database.run(
      "SELECT mission_id, member_id, detail FROM mission_panes WHERE surface_id = ?", [surfaceID.uuidString]
    ).first
    if let row {
      guard !row[1].isEmpty else { return .other(missionID: row[0], detail: row[2]) }
      guard let member = try missionMembers(where: "m.id = ?", [row[1]]).first else { throw Failure.invalidRecord }
      return .member(member)
    }
    guard let agentID = inboxOwner(at: surfaceID) else { return .none }
    let coordinator = try database.run(
      """
      SELECT m.id FROM mission_members a JOIN missions m ON m.id = a.mission_id AND m.kind = 'coordinator'
      WHERE a.agent_id = ?
      """, [agentID]
    ).first
    return coordinator.map { .coordinator(missionID: $0[0]) } ?? .none
  }

  /// The events of the Mission and of its members.
  func missionEvents(of missionID: String, after sequence: Int, limit: Int) throws -> [MissionLogEvent] {
    var records: [UUID: [AgentRecord]] = [:]
    func agent(_ actor: String, at time: Date) -> AgentIdentity? {
      guard case .pane(let pane) = TaskParty(stored: actor) else { return nil }
      let known = records[pane] ?? agents(lastIn: pane.uuidString)
      records[pane] = known
      return identity(ofActorIn: pane.uuidString, at: time, among: known)
    }
    return try database.run(
      """
      SELECT e.sequence, e.time, e.actor, e.kind, coalesce(m.name, holder.name, ''), coalesce(d.id, '') FROM events e
      LEFT JOIN mission_members m ON m.id = e.record_id AND m.mission_id = ?1
      LEFT JOIN dispatches d ON d.id = e.record_id AND json_extract(d.binding, '$.task.mission') = ?1
      LEFT JOIN mission_members holder
        ON holder.mission_id = ?1 AND holder.agent_id != '' AND holder.agent_id = json_extract(d.binding, '$.agent_id')
      WHERE e.sequence > CAST(?2 AS INTEGER) AND (e.record_id = ?1 OR m.id IS NOT NULL OR d.id IS NOT NULL)
      ORDER BY e.sequence LIMIT CAST(?3 AS INTEGER)
      """, [missionID, String(sequence), String(limit)]
    ).map { row in
      guard let sequence = Int(row[0]), let seconds = Double(row[1]) else { throw Failure.invalidRecord }
      let time = Date(timeIntervalSinceReferenceDate: seconds)
      return MissionLogEvent(
        sequence: sequence, time: Self.eventTime(time), actor: row[2], actorAgent: agent(row[2], at: time),
        kind: row[3], member: row[4].isEmpty ? nil : row[4], task: row[5].isEmpty ? nil : row[5])
    }
  }

  // MARK: - Worktree

  /// The refusals of a new pane for a Mission that has its worktree already. An unknown creation date does not stop
  /// an explicit command.
  func checkWorktree(_ worktree: Worktree, is saved: MissionWorktree) throws {
    let current = try Self.currentWorktree(worktree)
    guard saved.isSame(as: current) != false else { throw MissionRefusal.worktreeChanged }
    if let refusal = worktreeRefusal(current) { throw refusal }
  }

  /// Reads the folder now. `Worktree.createdAt` can be the change date, so it does not identify a worktree.
  static func currentWorktree(_ worktree: Worktree) throws -> MissionWorktree {
    let path = worktree.location.path
    var created: Date?
    if let url = worktree.location.localURL {
      guard FileManager.default.fileExists(atPath: path) else { throw MissionRefusal.worktreeMissing }
      // A URL keeps the values that it read before.
      var url = url
      url.removeAllCachedResourceValues()
      created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
    }
    return MissionWorktree(
      id: Self.missionWorktreeID(worktree.id), path: path, root: worktree.repositoryLocation.path,
      branch: worktree.name, created: created)
  }

  /// The ID of a folder that does not exist now lacks the last slash.
  private static func missionWorktreeID(_ id: Worktree.ID) -> String {
    PathPolicy.trimmingTrailingSlashes(id)
  }
}
