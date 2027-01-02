import Foundation
import ProwlCLIShared

/// Why the lead cannot pass on an answer of the person. The lead can repeat the words to the person.
nonisolated enum PersonAnswerRefusal {
  static let notAsker =
    "Only the agent that asked this question uses --from-person, in its own pane."
  /// `receiver` starts the sentence. See `CoordinationStore.title(ofAgent:)`.
  static func agentReceiver(_ receiver: String) -> String {
    "\(receiver) got this question and answers it. Tell the person that, and that they can tell that agent the answer."
  }
  static let onlyInApp =
    "The person answers this question only in the app. Ask them to answer it in the bell menu of Prowl."
  static let closed =
    "This question is already closed. When the person answered it in the app, the answer is in your inbox: "
    + "prowl inbox"
  static let noText =
    "The person typed nothing in this turn, so there is no answer to pass on. " + ask
  static let earlyText =
    "The person typed the last message before you asked, so it cannot be the answer. " + ask
  private static let ask =
    "Tell the person that you have a question. They can answer here, or in the bell menu of Prowl."
}

/// `prowl mission` (docs-ai 103.029). `MissionTeamCommands` has the commands that change a team.
@MainActor
final class MissionCommandHandler: CommandHandler {
  private let store: CoordinationStore?
  private let flags: FeatureFlags
  private let team: MissionTeamCommands?
  private let resolveCaller: MessageCommandHandler.ResolveCaller
  private let senderLabel: MessageCommandHandler.SenderLabel
  /// The time of the text of the person that started the present turn of a pane, or that came in it.
  private let personText: @MainActor (UUID) -> Date?
  private let canPassOnAnswer: @MainActor (String, UUID) -> Bool

  init(
    store: CoordinationStore?, flags: FeatureFlags, team: MissionTeamCommands? = nil,
    resolveCaller: @escaping MessageCommandHandler.ResolveCaller = { _ in nil },
    senderLabel: @escaping MessageCommandHandler.SenderLabel = { "pane:" + $0.surfaceID.uuidString },
    personText: @escaping @MainActor (UUID) -> Date? = { _ in nil },
    canPassOnAnswer: @escaping @MainActor (String, UUID) -> Bool = { _, _ in false }
  ) {
    self.personText = personText
    self.canPassOnAnswer = canPassOnAnswer
    self.store = store
    self.flags = flags
    self.team = team
    self.resolveCaller = resolveCaller
    self.senderLabel = senderLabel
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    let name = envelope.command.name
    let schema = "prowl.cli.\(name).v1"
    do {
      guard flags.missions else {
        throw CommandFailure(CLIErrorCode.missionsDisabled, flags.missionsDisabledMessage)
      }
      guard case .mission(let input) = envelope.command else {
        throw CommandFailure(CLIErrorCode.invalidArgument, "Expected a mission command.")
      }
      guard let store else {
        throw CommandFailure(CLIErrorCode.missionFailed, "Coordination storage is unavailable in this instance.")
      }
      let data = try await execute(input, store: store, context: context)
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch {
      return CommandResponse(ok: false, command: name, schemaVersion: schema, error: Self.failure(error).error)
    }
  }

  private func execute(
    _ input: MissionInput, store: CoordinationStore, context: CLICommandContext
  ) async throws -> RawJSON {
    switch input {
    case .status(let id):
      return try RawJSON(encoding: MissionStatusPayload(missions: status(of: id, in: store)))
    case .log(let input):
      guard input.isValid else {
        throw CommandFailure(CLIErrorCode.invalidArgument, "Expected a sequence number and a limit from 1 to 5000.")
      }
      return try RawJSON(encoding: log(input, from: store))
    case .message(let input): return try RawJSON(encoding: send(input, from: sender(context), in: store))
    case .reply(let input): return try RawJSON(encoding: reply(input, from: sender(context), in: store))
    case .start, .assign, .dismiss, .report, .close, .reopen, .resume, .card, .coordinatorCard:
      break
    }
    guard let team else {
      throw CommandFailure(CLIErrorCode.missionFailed, "This instance cannot run a team.")
    }
    return try await execute(input, team: team, context: context)
  }

  private func execute(
    _ input: MissionInput, team: MissionTeamCommands, context: CLICommandContext
  ) async throws -> RawJSON {
    switch input {
    case .coordinatorCard: return try RawJSON(encoding: team.coordinatorCard())
    case .start(let input): return try RawJSON(encoding: await team.start(input, context: context))
    case .assign(let input): return try RawJSON(encoding: await team.assign(input, context: context))
    case .dismiss(let input): return try RawJSON(encoding: await team.dismiss(input, context: context))
    case .report(let input): return try RawJSON(encoding: await team.report(input, context: context))
    case .close(let id): return try RawJSON(encoding: await team.close(id, context: context))
    case .reopen(let id): return try RawJSON(encoding: await team.reopen(id, context: context))
    case .resume(let id): return try RawJSON(encoding: await team.resumeTree(id, context: context))
    case .card, .status, .log, .message, .reply: return try RawJSON(encoding: team.card(context: context))
    }
  }

  // MARK: - Questions and progress

  private func sender(_ context: CLICommandContext) -> (pane: UUID, label: String)? {
    guard context.callerProcessID != nil, let caller = resolveCaller(context) else { return nil }
    return (caller.surfaceID, AgentMessageLine.sender(senderLabel(caller)))
  }

  private func send(
    _ input: MissionMessageInput, from sender: (pane: UUID, label: String)?, in store: CoordinationStore
  ) throws -> MissionMessagePayload {
    if let problem = input.validationErrorMessage { throw CommandFailure(CLIErrorCode.invalidArgument, problem) }
    guard let sender else { throw input.kind == .question ? MissionReportFailure.noAsker : .notLead }
    switch input.kind {
    case .progress:
      return .init(mission: try store.reportProgress(from: sender, text: input.text))
    case .question:
      let report = try store.reportQuestion(
        id: UUID().uuidString, kind: input.approval ? .approval : .judgment, from: sender, taskID: input.task,
        text: input.text)
      return .init(
        mission: report.missionID, question: report.receipt,
        personAnswersIn: report.isForPerson ? (input.approval ? .app : .pane) : nil)
    }
  }

  private func reply(
    _ input: MissionReplyInput, from sender: (pane: UUID, label: String)?, in store: CoordinationStore
  ) throws -> QuestionReceipt {
    if let problem = input.validationErrorMessage { throw CommandFailure(CLIErrorCode.invalidArgument, problem) }
    guard let sender, let agent = store.inboxOwner(at: sender.pane) else {
      throw CommandFailure(
        CLIErrorCode.missionContextRequired,
        "Run this command in the pane of the agent that got the question. The person answers in the app.")
    }
    guard input.fromPerson == true else {
      return try store.replyToQuestion(id: input.id, by: agent, sender: sender.label, text: input.text)
    }
    try checkAnswerOfPerson(input.id, by: agent, at: sender.pane, in: store)
    do {
      return try CoordinationStore.$actor.withValue(TaskParty.person(through: sender.pane)) {
        try store.replyToQuestion(
          id: input.id, by: CoordinationStore.personID, sender: TaskParty.person.stored, text: input.text,
          isKnown: true)
      }
    } catch QuestionFailure.conflict {
      throw CommandFailure(CLIErrorCode.missionNotPermitted, PersonAnswerRefusal.closed)
    }
  }

  /// The person answered in the pane of the agent that asked. The rules are those of
  /// `TaskCommandHandler.checkDecisionOfPerson`.
  private func checkAnswerOfPerson(_ id: String, by agent: String, at pane: UUID, in store: CoordinationStore) throws {
    func refuse(_ message: String) -> CommandFailure { CommandFailure(CLIErrorCode.missionNotPermitted, message) }
    let question = try store.question(id: id)
    guard question.asker == agent, try store.canAskPerson(at: pane) else {
      throw refuse(PersonAnswerRefusal.notAsker)
    }
    guard question.receiver == CoordinationStore.personID else {
      throw refuse(PersonAnswerRefusal.agentReceiver(store.title(ofAgent: question.receiver)))
    }
    guard let asked = try store.questionToPerson(id: id), asked.kind == .judgment else {
      throw refuse(PersonAnswerRefusal.onlyInApp)
    }
    guard question.state == .open else {
      // The same answer again gives the first receipt.
      guard question.state == .answered else { throw refuse(PersonAnswerRefusal.closed) }
      return
    }
    guard let text = personText(pane) else {
      // The line about the question came after the turn of the text. Prowl compared the two times then.
      guard canPassOnAnswer(id, pane) else { throw refuse(PersonAnswerRefusal.noText) }
      return
    }
    guard text > asked.time else { throw refuse(PersonAnswerRefusal.earlyText) }
  }

  // MARK: - Failures

  static func failure(_ error: any Error) -> CommandFailure {
    switch error {
    case let error as CommandFailure: error
    case let error as MissionRefusal: failure(error)
    case let error as any CommandErrorConvertible: CommandFailure(error.commandError)
    case NewMissionRefusal.folderMissing:
      CommandFailure(CLIErrorCode.targetNotFound, "Prowl cannot show the folder of the coordinators.")
    case CLIProfileLaunchFailure.invalidArgument(let message):
      CommandFailure(CLIErrorCode.invalidArgument, message)
    case CLIProfileLaunchFailure.createFailed(let message):
      CommandFailure(CLIErrorCode.createFailed, message)
    case TargetResolverError.notFound(let message): CommandFailure(CLIErrorCode.targetNotFound, message)
    case TargetResolverError.notUnique(let message): CommandFailure(CLIErrorCode.targetNotUnique, message)
    case AgentDispatchStoreError.alreadyCompleted:
      CommandFailure(
        CLIErrorCode.dispatchAlreadyCompleted, "A different result of this brief waits for the decision of your parent."
      )
    case AgentDispatchStoreError.alreadyTerminal:
      CommandFailure(CLIErrorCode.dispatchAlreadyTerminal, "The task is no longer open.")
    case AgentDispatchStoreError.sourceMismatch:
      CommandFailure(CLIErrorCode.dispatchSourceMismatch, "This pane does not hold the task.")
    case AgentDispatchStoreError.notFound:
      CommandFailure(CLIErrorCode.dispatchNotFound, "No task with that ID.")
    case TaskReviewFailure.stale:
      CommandFailure(
        CLIErrorCode.taskStaleAssignment, "The assignment number is old. Read the task again with prowl task read.")
    default: CommandFailure(CLIErrorCode.missionFailed, "The Mission could not be read or changed.")
    }
  }

  static func worktreeInUse(_ missions: [MissionRecord], canUseNew: Bool = true) -> String {
    let users = missions.map { mission in
      mission.state == .completed
        ? "The Mission \(mission.id) is completed but not closed yet, so it keeps this worktree."
        : "The Mission \(mission.id) uses this worktree. It is \(mission.state.rawValue)."
    }
    return users.joined(separator: " ")
      + (canUseNew ? " Use --new-worktree, or close" : " Close")
      + " the Mission: its parent uses prowl mission close <id>, and the person can "
      + "choose Close Missions… in the context menu of the worktree in Prowl. A close does not remove the worktree."
  }

  // swiftlint:disable:next cyclomatic_complexity
  private static func failure(_ refusal: MissionRefusal) -> CommandFailure {
    switch refusal {
    case .notFound:
      CommandFailure(
        CLIErrorCode.missionNotFound,
        "No Mission has this ID. prowl mission status lists only those that are not closed.")
    case .worktreeInUse(let missions):
      CommandFailure(CLIErrorCode.missionWorktreeInUse, worktreeInUse(missions))
    case .worktreeMissing: CommandFailure(CLIErrorCode.targetNotFound, "The worktree is not available.")
    case .coordinatorFolder:
      CommandFailure(
        CLIErrorCode.invalidArgument,
        "This is the folder of the coordinators, so no Mission can work there. "
          + "Choose a worktree with --worktree or --new-worktree. prowl worktree list shows them.")
    case .repositoryNotPermitted(let root, let permitted):
      CommandFailure(
        CLIErrorCode.missionNotPermitted,
        "The person does not permit Missions in \(root) for this request. Permitted: "
          + permitted.joined(separator: ", ")
          + ". Use one of them, or tell the person which repository you need and for what.")
    case .profileNotPermitted(let profile, let seat, let permitted):
      CommandFailure(
        CLIErrorCode.missionNotPermitted,
        "The person does not permit the Profile “\(profile)” of the seat \(seat) for this request. Permitted: "
          + (permitted.isEmpty ? "none that is enabled now" : permitted.joined(separator: ", "))
          + ". Use one of them, or tell the person which Profile you need and for what.")
    case .worktreeChanged:
      CommandFailure(
        CLIErrorCode.missionStateConflict, "The path of the Mission now has a different worktree than at its start.")
    case .allPaused:
      CommandFailure(
        CLIErrorCode.missionStateConflict,
        "All Missions are paused. Only the person can choose Resume All Missions "
          + "in Active Agents or the Command Palette."
      )
    case .paused(let id):
      CommandFailure(
        CLIErrorCode.missionStateConflict,
        "Mission \(id) is paused. Only the person can resume it in Active Agents or the Command Palette.")
    case .worktreeBusy(let reason): CommandFailure(CLIErrorCode.missionWorktreeInUse, reason)
    case .depthLimit:
      CommandFailure(CLIErrorCode.missionLimit, "Missions can have \(MissionLimits.depth) levels. This is one more.")
    case .reopenDepthLimit(let parent):
      CommandFailure(
        CLIErrorCode.missionLimit,
        "Missions can have \(MissionLimits.depth) levels. This is one more, because its parent Mission \(parent) got a "
          + "new parent. When that parent is gone, the person can move \(parent) higher with Choose a New Parent… in "
          + "Prowl. Then try again. While that parent is there, keep this Mission closed.")
    case .memberLimit:
      CommandFailure(CLIErrorCode.missionLimit, "The Mission has \(MissionLimits.members) live members, the maximum.")
    case .liveLimit:
      CommandFailure(
        CLIErrorCode.missionLimit,
        "All Missions together have \(MissionLimits.live) live panes, the maximum. This includes open workflow "
          + "role panes. Gates close their own role panes when they end. "
          + "Use prowl mission status to find a pane you can close.")
    case .parentNotDurable:
      CommandFailure(
        CLIErrorCode.missionParentNotDurable,
        "Prowl does not know the session of this agent, so a restart would lose the parent of the Mission. "
          + "Start the agent from an Agent Profile, and try again after its first turn.")
    case .unknownSeat(let seat): CommandFailure(CLIErrorCode.missionSeatNotFound, "The team has no seat '\(seat)'.")
    case .duplicateID:
      CommandFailure(CLIErrorCode.missionStateConflict, "A different request already used this Mission ID.")
    case .wrongState(let state):
      CommandFailure(CLIErrorCode.missionStateConflict, "The Mission is \(state.rawValue), so this is not possible.")
    case .openChildren(let missions):
      CommandFailure(
        CLIErrorCode.missionStateConflict, "Child Missions are open: \(missions.joined(separator: ", ")).")
    case .parentClosed(let id):
      CommandFailure(
        CLIErrorCode.missionStateConflict, "The parent Mission \(id) is closed. Reopen that Mission first.")
    case .parentNotGone(let id):
      CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The parent of the Mission \(id) is not gone, or it starts now. A Mission gets a new parent only without one.")
    case .parentInTree(let id):
      CommandFailure(
        CLIErrorCode.missionStateConflict,
        "This agent is a member of the Mission \(id) or of one below it, so it cannot be its parent.")
    case .parentChanged(let id, let parent, let pane):
      CommandFailure(
        CLIErrorCode.missionNotPermitted,
        "You are no longer the parent of the Mission \(id). "
          + "While you were gone, the person gave it to the agent \(parent)"
          + (pane.map { " in the pane \($0.uuidString)" } ?? "")
          + ". That agent decides about its results and answers its lead. Stop your work on it.")
    case .neverStarted:
      CommandFailure(
        CLIErrorCode.missionStateConflict,
        "The Mission closed before its lead started, so no session can continue. Start a new Mission.")
    case .launchEnded: CommandFailure(CLIErrorCode.missionStateConflict, "The start ended before the member was ready.")
    case .memberNotGone: CommandFailure(CLIErrorCode.missionStateConflict, "The member is not gone.")
    case .memberNotDurable:
      CommandFailure(CLIErrorCode.missionFailed, "Prowl could not save the record of the new agent.")
    }
  }

  // MARK: - Status and log

  private func status(of id: String?, in store: CoordinationStore) throws -> [MissionStatus] {
    let state = { [team] (member: MissionMember) in team?.shownState(of: member) ?? member.state }
    let isResuming = { [team] (member: MissionMember) in team?.isResuming(member) ?? (member.state == .starting) }
    guard let id else {
      return try store.openMissions().map { try Self.status(of: $0, in: store, state: state, isResuming: isResuming) }
    }
    guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
    return [try Self.status(of: mission, in: store, state: state, isResuming: isResuming)]
  }

  static func status(
    of mission: MissionRecord, in store: CoordinationStore, state: (MissionMember) -> MissionMemberState = \.state,
    isResuming: (MissionMember) -> Bool = { $0.state == .starting }
  ) throws -> MissionStatus {
    let needsYou = try store.needsYouWithoutText(in: mission.id)
    let facts = try store.missionFacts(of: mission, needsYou: needsYou)
    let members = try store.missionMembers(of: mission.id)
    return MissionStatus(
      id: mission.id, name: mission.name, state: mission.state,
      created: CoordinationStore.eventTime(mission.created),
      worktree: .init(
        id: mission.worktree.id, path: mission.worktree.path, root: mission.worktree.root,
        branch: mission.worktree.branch, startCommit: mission.startCommit),
      parent: try .init(mission.parent, in: store),
      seats: mission.seats.map { .init(name: $0.name, profileID: $0.profileID, gate: mission.submitGates?[$0.name]) },
      members: members.map {
        .init(
          name: $0.name, seat: $0.seat, lead: $0.isLead, state: state($0), agentID: $0.agentID,
          paneID: $0.state == .live ? $0.pane?.uuidString : nil)
      },
      tasks: try store.missionTasks(of: mission.id).compactMap { item in
        guard let binding = item.binding, let task = binding.task else { return nil }
        let holder = members.first { $0.agentID != nil && $0.agentID == binding.agentID }
        return .init(
          id: item.record.id, brief: task.isBrief == true, member: holder?.name, state: item.record.state,
          isResuming: item.record.state == .interrupted && holder.map(isResuming) == true,
          assignment: task.assignment, submission: task.number, decision: task.decision,
          gate: try task.number.flatMap { number in
            try store.latestGate(item.record.id, submission: number).map { try store.gateStatus($0) }
          }, acceptance: task.gateAcceptance)
      },
      progress: try store.latestProgress(of: mission.id).map {
        .init(time: CoordinationStore.eventTime($0.time), text: $0.text)
      },
      workflowPanes: try store.missionWorkflowPanes(of: mission.id).map { pane, surfaceID in
        .init(
          runID: pane.runID.uuidString, role: pane.role,
          member: members.first { $0.agentID != nil && $0.agentID == pane.startedBy }?.name,
          state: surfaceID == nil ? .starting : .live, paneID: surfaceID?.uuidString)
      },
      summary: MissionSummary(facts).map {
        .init(state: $0.state, reason: $0.text, seen: $0.isSeen, mergeCloseReason: $0.mergeCloseReason)
      },
      needsYou: needsYou.compactMap { item in
        guard let kind = need(item.kind) else { return nil }
        return .init(
          kind: kind, id: item.id,
          member: members.first { $0.agentID != nil && $0.agentID == item.agentID }?.name, task: item.task?.id,
          time: CoordinationStore.eventTime(item.time))
      }, pause: facts.pause)
  }

  private static func need(_ kind: NeedsYouItem.Kind) -> MissionStatusNeed.Kind? {
    switch kind {
    case .question(.judgment): .judgment
    case .question(.approval): .approval
    case .question(.returnLimit): .returnLimit
    case .result: .result
    // The state of the lead and the summary say it.
    case .leadGone: nil
    // The status has its own fields for the gate and the pause.
    case .gate, .paused: nil
    }
  }

  private func log(_ input: MissionLogInput, from store: CoordinationStore) throws -> MissionLogPayload {
    guard try store.mission(id: input.id) != nil else { throw MissionRefusal.notFound }
    var events = try store.missionEvents(of: input.id, after: input.after, limit: input.limit + 1)
    var next: Int?
    if events.count > input.limit {
      events.removeLast()
      next = events.last?.sequence
    }
    return MissionLogPayload(id: input.id, events: events, next: next)
  }
}

extension MissionStatusParent {
  init(_ parent: MissionParent, in store: CoordinationStore) throws {
    switch parent {
    case .person: self.init(agentID: nil)
    case .agent(let id): self.init(agentID: id, isGone: try store.isAway(agentID: id))
    }
  }
}

extension FeatureFlags {
  var missionsDisabledMessage: String {
    let override = missionsDisabledByEnvironment ? "Unset \(MissionSwitch.name) in the app environment. " : ""
    return "Missions are off. \(override)Turn on Enable Missions in Settings > Advanced, then restart Prowl. "
      + "Turning Missions off does not close them. If Prowl blocks an archive or deletion, "
      + "the person can choose Close Missions in the app without removing the worktree."
  }
}
