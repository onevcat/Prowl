import Foundation
import ProwlCLIShared

/// Why the lead cannot pass on a decision of the person. The lead can repeat the words to the person.
nonisolated enum PersonDecisionRefusal {
  static let flag =
    "The person decides about this result. When the person told you the decision here, after you sent the result, "
    + "add --from-person to the command and run it again."
  static let notLead =
    "Only the lead of a Mission uses --from-person, in its own pane and for the result of its own brief."
  /// `giver` starts the sentence. See `CoordinationStore.title(ofAgent:)`.
  static func agentGiver(_ giver: String) -> String {
    "\(giver) gave this work, so that agent decides about the result, and not the person here. "
      + "Tell the person that, and that they can tell that agent their decision."
  }
  static let noText =
    "The person typed nothing in this turn, so there is no decision to pass on. " + ask
  static let earlyText =
    "The person typed the last message before you sent this result, so it cannot be about the result. " + ask
  private static let ask =
    "Tell the person that the result is ready. They can answer here, or decide in the bell menu of Prowl."
}

@MainActor
final class TaskCommandHandler: CommandHandler {
  private let store: AgentDispatchStore
  private let flags: FeatureFlags
  private let resolveCaller: AgentDispatchCompleteCommandHandler.ResolveCaller
  private let formatter = AgentDispatchCompleteCommandHandler.makeFormatter()

  private let senderLabel: MessageCommandHandler.SenderLabel
  private let queue: HeldMessageQueue
  private let moveTarget: @MainActor (String) throws -> AgentDispatchBinding
  private let available: @MainActor (AgentDispatchBinding) -> Bool
  typealias ReadFacts = @MainActor (TabTarget, TaskFactReader.CanExtend?) async -> TaskFactReader.Reading
  private let facts: ReadFacts
  typealias ReadWork =
    @MainActor (MissionWorkReader.Request, @escaping MissionWorkReader.IsOpen) async -> MissionWorkReader.Work
  private let work: ReadWork
  /// Nil when Prowl cannot read who runs the command.
  private let missionCaller: @MainActor (CLICommandContext) -> MissionCaller?
  /// The time of the text of the person that started the present turn of a pane, or that came in it.
  private let personText: @MainActor (UUID) -> Date?

  init(
    store: AgentDispatchStore, resolveCaller: @escaping AgentDispatchCompleteCommandHandler.ResolveCaller,
    senderLabel: @escaping MessageCommandHandler.SenderLabel = { "pane:" + $0.surfaceID.uuidString },
    queue: HeldMessageQueue = HeldMessageQueue(store: nil),
    moveTarget: @escaping @MainActor (String) throws -> AgentDispatchBinding = { _ in
      throw TaskReviewFailure.invalidTarget
    },
    available: @escaping @MainActor (AgentDispatchBinding) -> Bool = { _ in false },
    facts: @escaping ReadFacts = { _, _ in .init() },
    work: @escaping ReadWork = { _, _ in .init() },
    flags: FeatureFlags = .init(environment: [:]),
    missionCaller: @escaping @MainActor (CLICommandContext) -> MissionCaller? = { _ in nil },
    personText: @escaping @MainActor (UUID) -> Date? = { _ in nil }
  ) {
    self.flags = flags
    self.missionCaller = missionCaller
    self.personText = personText
    self.senderLabel = senderLabel
    self.queue = queue
    queue.tasks = store
    self.moveTarget = moveTarget
    self.available = available
    self.facts = facts
    self.work = work
    self.store = store
    self.resolveCaller = resolveCaller
  }

  private func hint(for action: TaskInput.Action) -> String {
    switch action {
    case .read: "Run this command in the pane that holds this task or the pane that dispatched it."
    case .done, .fail: "Run this command in the task pane."
    case .gate: "Run this command as the person or in the pane of the task giver."
    case .accept, .return, .cancel, .move: "Run this command in the pane that dispatched this task."
    }
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    let name = envelope.command.name
    let schema = "prowl.cli.\(name).v1"
    func failure(_ code: String, _ message: String, details: RawJSON? = nil) -> CommandResponse {
      CommandResponse(
        ok: false, command: name, schemaVersion: schema,
        error: CommandError(code: code, message: message, details: details))
    }
    guard case .task(let input) = envelope.command else {
      return failure(CLIErrorCode.invalidArgument, "Expected a task command.")
    }
    if let message = input.validationErrorMessage { return failure(CLIErrorCode.invalidArgument, message) }
    if input.action == .gate, !flags.missions {
      return failure(CLIErrorCode.missionsDisabled, flags.missionsDisabledMessage)
    }
    let callerHint = hint(for: input.action)
    guard context.callerProcessID != nil, let caller = resolveCaller(context) else {
      return failure(CLIErrorCode.dispatchContextRequired, callerHint)
    }
    do {
      let data = try await execute(input, caller: caller, context: context)
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch let error as CommandFailure {
      return CommandResponse(ok: false, command: name, schemaVersion: schema, error: error.error)
    } catch let error as TaskReviewFailure {
      return CommandResponse(ok: false, command: name, schemaVersion: schema, error: reviewError(error, input: input))
    } catch let error as MissionReportFailure {
      return CommandResponse(ok: false, command: name, schemaVersion: schema, error: error.commandError)
    } catch AgentDispatchStoreError.notFound {
      return failure(CLIErrorCode.dispatchNotFound, "No task with that ID.")
    } catch AgentDispatchStoreError.sourceMismatch {
      if let change = try? store.coordination?.parentChange(ofTask: input.id, at: caller.surfaceID) {
        let error = MissionCommandHandler.failure(change).error
        return failure(error.code, error.message)
      }
      if input.action == .done || input.action == .fail {
        return CommandResponse(
          ok: false, command: name, schemaVersion: schema, error: answerRefusal(at: caller.surfaceID))
      }
      if input.action == .accept || input.action == .return, input.fromPerson != true,
        let brief = briefOfLead(input.id, context: context)
      {
        return failure(CLIErrorCode.dispatchSourceMismatch, agentGiver(of: brief.task) ?? PersonDecisionRefusal.flag)
      }
      return failure(CLIErrorCode.dispatchSourceMismatch, callerHint)
    } catch AgentDispatchStoreError.alreadyCompleted {
      return failure(CLIErrorCode.dispatchAlreadyCompleted, "The task was already answered differently.")
    } catch AgentDispatchStoreError.alreadyTerminal {
      return failure(CLIErrorCode.dispatchAlreadyTerminal, "The task is no longer open.")
    } catch {
      return failure(CLIErrorCode.dispatchFailed, "The task could not be read or saved.")
    }
  }

  private func reviewError(_ error: TaskReviewFailure, input: TaskInput) -> CommandError {
    switch error {
    case .stale:
      guard let current = store.snapshot(dispatchID: input.id), let task = current.binding?.task else {
        return CommandError(code: CLIErrorCode.dispatchFailed, message: "Cannot read the current assignment.")
      }
      struct Current: Encodable {
        let assignment: Int
        let submission: Int?
        let attempt: Int?
        let decision: TaskDecision?
        let record: DispatchRecordPayload
      }
      let attempt = try? task.number.flatMap { try store.coordination?.latestGate(input.id, submission: $0)?.attempt }
      let details = Current(
        assignment: task.assignment, submission: task.number, attempt: attempt, decision: task.decision,
        record: current.payload(using: formatter))
      let isVoid = input.assignment.map(task.isVoidResult) == true
      let reason = isVoid ? "This result is void: the lead gave a new task after it. Review the next result. " : ""
      return CommandError(
        code: input.assignment == task.assignment ? CLIErrorCode.taskStaleSubmission : CLIErrorCode.taskStaleAssignment,
        message: reason
          + "Current assignment: \(task.assignment), submission: \(task.number.map(String.init) ?? "none")."
          + (attempt.map { " Current gate attempt: \($0)." } ?? ""),
        details: try? RawJSON(encoding: details))
    case .alreadyDecided(let decision):
      return CommandError(
        code: CLIErrorCode.taskInvalidDecision, message: "This task has already been \(decision.rawValue).")
    case .noGate:
      return CommandError(
        code: CLIErrorCode.taskInvalidDecision, message: "Task \(input.id) has no gate attempt to retry or cancel.")
    case .unverified(let review, let current):
      let why =
        review?.covers(current) == true
        ? "Gate verdict: \(review?.verdict.rawValue ?? "unknown")." : "Coverage not verified."
      return CommandError(
        code: CLIErrorCode.taskInvalidDecision,
        message:
          "\(why) At review: \(TaskGateReview.version(review?.review)). "
          + "At gate end: \(TaskGateReview.version(review?.end)). Now: \(TaskGateReview.version(current)). "
          + "Retry the gate or supply --reason to accept this version.")
    case .gateOpen(let gate):
      return CommandError(
        code: CLIErrorCode.taskInvalidDecision,
        message: "Wait for the gate to finish. The task giver or the person can cancel it with "
          + "prowl task gate \(gate.task) --assignment \(gate.assignment) --submission \(gate.submission) "
          + "--attempt \(gate.attempt) --cancel")
    case .failedAnswer:
      return CommandError(code: CLIErrorCode.taskInvalidDecision, message: "A failed answer cannot be accepted.")
    case .invalid:
      return CommandError(code: CLIErrorCode.taskInvalidDecision, message: "The task does not allow this decision.")
    case .limit:
      return CommandError(code: CLIErrorCode.taskReturnLimit, message: "The task has already been returned twice.")
    case .giverTarget:
      return CommandError(code: CLIErrorCode.invalidArgument, message: DispatchTaskRequest.giverTarget)
    case .invalidTarget:
      return CommandError(
        code: CLIErrorCode.invalidArgument, message: "Choose a different pane with a live local agent.")
    case .holderGone:
      return CommandError(code: CLIErrorCode.taskHolderGone, message: holderGoneMessage(input))
    case .brief:
      return CommandError(
        code: CLIErrorCode.taskIsBrief,
        message: input.action == .move
          ? "This task is the brief of a Mission. It belongs to the lead and cannot move."
          : "This task is the brief of a Mission. Submit it with prowl mission report --kind result.")
    case .onlyInApp:
      return CommandError(
        code: CLIErrorCode.missionNotPermitted,
        message: "This task reached the return limit. Only the person decides about it, in the app.")
    case .full:
      return CommandError(code: CLIErrorCode.messageQueueFull, message: "The pane's delivery queue is full.")
    }
  }

  private func holderGoneMessage(_ input: TaskInput) -> String {
    let id = input.id
    let binding = store.snapshot(dispatchID: id)?.binding
    if binding?.task?.isBrief == true { return "The lead of the Mission is gone. Use task cancel to end the brief." }
    guard let agentID = binding?.agentID, let member = try? store.coordination?.missionMember(agentID: agentID) else {
      return "The holder is gone. Use task move or task cancel."
    }
    let version = [
      binding?.task.map { "--assignment \($0.assignment)" }, binding?.task?.number.map { "--submission \($0)" },
      input.attempt.map { "--attempt \($0)" },
    ].compactMap(\.self).joined(separator: " ")
    let cause = member.isAway ? "has no session" : "has a pane, but no confirmed session there"
    return "The holder \(member.name) \(cause), so nothing changed. Bring it back with "
      + "\(member.assignCommand) --resume and return the task again, give the task to a different member with "
      + "prowl task move \(id) \(version) --to <member>, or cancel it with prowl task cancel \(id) \(version)"
  }

  /// A member can have a different pane since its submission: a resume or a new session gives it one. The submission
  /// keeps the old pane until the giver returns it. A task outside Missions stays with its pane (docs-ai 103.015).
  private func holderPane(_ binding: AgentDispatchBinding) -> AgentDispatchBinding {
    guard binding.task?.mission != nil, let agentID = binding.agentID,
      let pane = store.coordination?.inboxPane(for: agentID),
      pane != binding.surfaceID, var current = try? moveTarget(pane.uuidString), current.agentID == agentID
    else { return binding }
    current.task = binding.task
    return current
  }

  /// `--to` can name a seat or a member of the Mission of the task.
  private func destination(_ reference: String, of id: String) throws -> AgentDispatchBinding {
    guard TaskInput.isMember(reference) else { return try moveTarget(reference) }
    let holder = store.snapshot(dispatchID: id)?.binding
    guard let mission = holder?.task?.mission, let coordination = store.coordination else {
      throw CommandFailure(
        CLIErrorCode.invalidArgument, "This task belongs to no Mission. Use --to with a pane handle (pN) or pane UUID.")
    }
    let member = try coordination.moveDestination(reference, in: mission, except: holder?.agentID) { member in
      member.pane.map { (try? moveTarget($0.uuidString)) != nil } == true
    }
    guard member.state == .live, let pane = member.pane else { throw member.unavailable }
    do {
      return try moveTarget(pane.uuidString)
    } catch {
      throw member.unavailable
    }
  }

  /// A pane that has a part in the task acts for itself, also when a person types in it.
  private func party(_ pane: CallerPane, in id: String, context: CLICommandContext) throws -> TaskParty {
    let party = TaskParty.pane(pane.surfaceID)
    do {
      _ = try store.readableTask(id: id, party: party)
      return party
    } catch AgentDispatchStoreError.sourceMismatch where isPerson(context) {
      return .person
    }
  }

  private func isPerson(_ context: CLICommandContext) -> Bool { missionCaller(context) == .person }

  /// The caller is the lead that holds this brief. Its pane can be different from the one of the submission.
  private func briefOfLead(
    _ id: String, context: CLICommandContext
  ) -> (record: AgentDispatchRecord, task: AgentDispatchBinding.Assignment)? {
    guard case .agent(let party, isItself: true) = missionCaller(context), party.membership?.isLead == true,
      let agent = party.agentID, let item = store.snapshot(dispatchID: id), item.binding?.agentID == agent,
      let task = item.binding?.task, task.isBrief == true
    else { return nil }
    return (item.record, task)
  }

  /// Nil when the person gave the brief.
  private func agentGiver(of task: AgentDispatchBinding.Assignment) -> String? {
    guard task.giver != TaskParty.person.stored else { return nil }
    return PersonDecisionRefusal.agentGiver(
      task.giverAgentID.flatMap { store.coordination?.title(ofAgent: $0) } ?? "A different agent")
  }

  /// The person read the result in the pane of the lead and typed there. Prowl does not know what the text means, so
  /// the lead says it with the flag. But a turn of the person is not sufficient: the person can ask for the work, and
  /// the lead can finish, submit and accept it in that same turn.
  private func checkDecisionOfPerson(_ input: TaskInput, at pane: UUID, context: CLICommandContext) throws {
    func refuse(_ message: String) -> CommandFailure { CommandFailure(CLIErrorCode.missionNotPermitted, message) }
    guard let (record, task) = briefOfLead(input.id, context: context) else {
      throw refuse(PersonDecisionRefusal.notLead)
    }
    if let message = agentGiver(of: task) { throw refuse(message) }
    // The review itself reports an old version, and it answers a retry of the same decision.
    guard case .completed(_, _, _, _, let submitted) = record, task.decision == nil,
      input.assignment == task.assignment, input.submission == task.number
    else { return }
    guard let text = personText(pane) else { throw refuse(PersonDecisionRefusal.noText) }
    guard text > submitted else { throw refuse(PersonDecisionRefusal.earlyText) }
  }

  private func execute(
    _ input: TaskInput, caller pane: CallerPane, context: CLICommandContext
  ) async throws -> RawJSON {
    switch input.action {
    case .gate:
      guard let coordination = store.coordination else { throw AgentDispatchStoreError.storageFailed }
      let caller: TaskParty = isPerson(context) ? .person : .pane(pane.surfaceID)
      let current = try store.readableTask(id: input.id, party: caller)
      let prompt = try store.prompt(for: current)
      let reason = try store.returnReason(current)
      let item = try coordination.changeGate(input, by: caller)
      return try read(item, caller: caller, prompt: prompt, reason: reason)
    case .read:
      let caller = try party(pane, in: input.id, context: context)
      let item = try store.readableTask(id: input.id, party: caller)
      let payload = try read(
        item, caller: caller, prompt: store.taskBody(id: input.id, party: caller), reason: store.returnReason(item))
      if case .pane(let surface) = caller { queue.taskRead(item, by: surface) }
      return payload
    case .done, .fail:
      return try RawJSON(encoding: await answer(input, pane: pane))
    case .accept, .return, .cancel, .move:
      if input.fromPerson == true, !isPerson(context) {
        try checkDecisionOfPerson(input, at: pane.surfaceID, context: context)
        let result = try await settle(
          input, caller: .person, sender: TaskParty.person.stored, through: pane.surfaceID)
        return try read(
          result.snapshot, viewer: .holder, prompt: result.prompt, reason: result.reason, replayed: result.replayed)
      }
      let caller = try party(pane, in: input.id, context: context)
      let result = try await settle(input, caller: caller, sender: AgentMessageLine.sender(senderLabel(pane)))
      return try read(
        result.snapshot, caller: caller, prompt: result.prompt, reason: result.reason, replayed: result.replayed,
        question: result.question,
        stillHeld: input.action == .accept ? heldParent(of: result.snapshot, at: pane.surfaceID) : nil)
    }
  }

  /// The answer of the person in the app. No command can give each of these answers.
  func decideInApp(_ input: TaskInput, about subject: NeedsYouDecision.Subject) async -> NeedsYouFailure? {
    // The app makes all other values, so only the reason of the person can break a rule.
    guard input.validationErrorMessage == nil else { return .invalidText }
    do {
      _ = try await settle(input, caller: .person, sender: TaskParty.person.stored, inApp: subject)
      return nil
    } catch {
      return NeedsYouFailure(error)
    }
  }

  private func settle(
    _ input: TaskInput, caller: TaskParty, sender: String, through lead: UUID? = nil,
    inApp subject: NeedsYouDecision.Subject? = nil
  ) async throws -> AgentDispatchStore.TaskReviewResult {
    let measured: TaskFacts?
    if input.action == .accept, input.attempt != nil,
      let target = try store.readableTask(id: input.id, party: caller).binding?.target,
      store.canMeasureFacts(for: input.id)
    {
      measured = await facts(target, nil).facts
    } else {
      measured = nil
    }
    let result = try await queue.afterSubmission(input.id) { [self] in
      try queue.deferringNotices {
        try decide(
          input, caller: caller, author: (sender, lead.map(TaskParty.person(through:))), inApp: subject,
          measured: measured)
      }
    }
    if !result.replayed, result.snapshot.record.state == .pending, let binding = result.snapshot.binding {
      let pane = binding.surfaceID.uuidString
      if queue.messages(for: pane).first?.id == input.id {
        await queue.flush(pane)
      }
    }
    return result
  }

  private func read(
    _ item: AgentDispatchSnapshot, caller: TaskParty, prompt: String, reason: String?, replayed: Bool? = nil,
    question: QuestionReceipt? = nil, stillHeld: HeldTask? = nil
  ) throws -> RawJSON {
    try read(
      item, viewer: caller == item.binding.map { .pane($0.surfaceID) } ? .holder : .giver, prompt: prompt,
      reason: reason, replayed: replayed, question: question, stillHeld: stillHeld)
  }

  private func read(
    _ item: AgentDispatchSnapshot, viewer: TaskReadPayload.Viewer, prompt: String, reason: String?,
    replayed: Bool? = nil, question: QuestionReceipt? = nil, stillHeld: HeldTask? = nil
  ) throws -> RawJSON {
    guard let binding = item.binding, let task = binding.task else { throw AgentDispatchStoreError.notFound }
    var payload = TaskReadPayload(
      id: item.record.id, assignment: task.assignment, giver: task.giver,
      target: binding.target, prompt: prompt, state: item.record.state)
    payload.serves = task.serves
    payload.stillHeld = stillHeld
    payload.mission = task.mission
    payload.question = question
    payload.brief = task.isBrief
    payload.giverAgent = store.coordination?.identity(ofParty: task.giver, agentID: task.giverAgentID)
    payload.holderAgent = store.coordination?.identity(
      ofParty: TaskParty.pane(binding.surfaceID).stored, agentID: binding.agentID)
    if item.record.state == .pending {
      // A later decision or a drop may have won while the first delivery suspended.
      // In that case report the enqueue, never infer success from an absent pointer.
      let current = store.isPendingTask(item.record.id, assignment: task.assignment)
      let queued =
        store.awaitsResumedPointer(item.record.id, assignment: task.assignment)
        || queue.messages(for: binding.surfaceID.uuidString).contains {
          $0.isTask && $0.id == item.record.id && $0.assignment == task.assignment
        }
      payload.status = queued || !current ? .queued : .delivered
      if queued { payload.queueReason = queue.reason(for: binding.target) }
    }
    payload.decision = task.decision
    payload.reason = reason
    payload.replayed = replayed
    if case .completed(_, let outcome, let summary, _, _) = item.record {
      payload.submission = task.number
      payload.facts = task.current?.facts
      payload.outcome = outcome
      payload.summary = summary
    }
    payload.viewer = viewer
    if task.mission != nil, let number = payload.submission {
      if let store = store.coordination, let gate = try store.latestGate(item.record.id, submission: number) {
        payload.gate = try store.gatePayload(gate)
        payload.gate?.acceptance = store.identified(task.gateAcceptance)
      }
    }
    payload.awaitingDecision = payload.submission != nil && task.decision == nil && payload.gate?.isOpen != true
    return try RawJSON(encoding: payload)
  }

  /// The `result` report of a lead: the only way to submit a brief.
  func report(_ input: TaskInput, pane: CallerPane, isForced: Bool) async throws -> DispatchCompleteCommandPayload {
    try await answer(input, pane: pane, isReport: true, isForced: isForced)
  }

  private func answer(
    _ input: TaskInput, pane: CallerPane, isReport: Bool = false, isForced: Bool = false
  ) async throws -> DispatchCompleteCommandPayload {
    let caller = pane.surfaceID
    let item = try store.ownedTask(id: input.id, caller: caller)
    guard let binding = item.binding, let version = input.assignment, let summary = input.summary,
      version == binding.task?.assignment
    else { throw TaskReviewFailure.stale }
    guard (binding.task?.isBrief == true) == isReport else { throw TaskReviewFailure.brief }
    // A close during Git sampling can retire the caller before the answer commits.
    let label = binding.task?.notify == true ? AgentMessageLine.sender(senderLabel(pane)) : nil
    let submitter = store.submitter(in: caller, label: label)
    var measured = TaskFactReader.Reading()
    let humanInput =
      isReport ? binding.task?.mission.flatMap { try? store.coordination?.missionHumanInputVersion(of: $0) } : nil
    if item.record.state == .pending {
      if store.canMeasureFacts(for: input.id) {
        var canExtend: TaskFactReader.CanExtend?
        if isReport, input.action == .done, binding.task?.giver == TaskParty.person.stored {
          canExtend = { [store, id = input.id] in store.canMeasureFacts(for: id) }
        }
        measured = await facts(binding.target, canExtend)
        if isReport { await readWork(of: binding.task?.mission, task: input.id, into: &measured) }
      } else {
        TaskFactReader.log(.closing, elapsed: .zero)
      }
    }
    let latest = try store.ownedTask(id: input.id, caller: caller)
    guard latest.binding?.task?.assignment == version else { throw TaskReviewFailure.stale }
    let result = try store.answerTask(
      id: input.id, submitter: submitter, assignment: version,
      outcome: input.action == .done ? .succeeded : .failed, summary: summary, facts: measured.facts,
      isReport: isReport,
      isForced: isForced, checkout: measured, humanInput: humanInput)
    guard case .completed(let receipt) = result.snapshot.payload(using: formatter) else {
      throw AgentDispatchStoreError.storageFailed
    }
    var payload = DispatchCompleteCommandPayload(target: binding.target, receipt: receipt, replayed: result.replayed)
    payload.submission = result.snapshot.binding?.task?.number
    return payload
  }

  private func readWork(of mission: String?, task: String, into reading: inout TaskFactReader.Reading) async {
    guard let mission, let tree = reading.worktree, let head = reading.facts.head,
      let request = try? store.coordination?.workRequest(of: mission, in: tree, head: head)
    else { return }
    let work = await work(request) { [store] in store.canMeasureFacts(for: task) }
    reading.facts.sinceStart = work.sinceStart
    reading.facts.sinceLastResult = work.sinceLastResult
  }

  private func decide(
    _ input: TaskInput, caller: TaskParty, author: (sender: String, actor: String?),
    inApp subject: NeedsYouDecision.Subject?, measured: TaskFacts?
  ) throws -> AgentDispatchStore.TaskReviewResult {
    let result = try store.reviewTask(
      input, party: caller, sender: author.sender, actor: author.actor, inApp: subject, measured: measured,
      moveTarget: { try destination($0, of: input.id) },
      holderPane: holderPane,
      checkReturn: { binding in
        guard available(binding) else {
          throw input.action == .move ? TaskReviewFailure.invalidTarget : TaskReviewFailure.holderGone
        }
        guard queue.messages(for: binding.surfaceID.uuidString).count < HeldMessageQueue.capacityPerTarget else {
          throw TaskReviewFailure.full
        }
      })
    // No suspension between the capacity check, durable return and enqueue. Task pointers
    // carry no second database row, so enqueue cannot fail on a storage write.
    if result.snapshot.record.state == .pending, !result.replayed, let binding = result.snapshot.binding,
      let task = binding.task
    {
      let pane = binding.surfaceID.uuidString
      try queue.enqueue(
        .init(
          id: input.id, sender: task.giver, target: pane,
          text: AgentDispatchPrompt.pointer(id: input.id, task: task),
          isTask: true, assignment: task.assignment))
    }
    return result
  }

  private static func heldTasks(in store: AgentDispatchStore, at pane: UUID) -> [HeldTask] {
    store.pendingDispatches(surfaceID: pane).map {
      HeldTask(id: $0.record.id, assignment: $0.binding?.task?.assignment, brief: $0.binding?.task?.isBrief)
    }
  }

  /// The pane does not hold the task that it answers: the task moved, or the agent used the wrong ID.
  private func answerRefusal(at pane: UUID) -> CommandError {
    let message = "This pane does not hold the task. It may have moved to another agent. Stop working on it."
    let held = Self.heldTasks(in: store, at: pane).filter { $0.assignment != nil }
    guard !held.isEmpty else { return CommandError(code: CLIErrorCode.dispatchSourceMismatch, message: message) }
    let list = held.map { task in
      "\(task.id) (assignment \(task.assignment.map(String.init) ?? "unknown"))"
        + (task.brief == true ? ", a brief that you submit with prowl mission report --kind result" : "")
    }
    return CommandError(
      code: CLIErrorCode.dispatchSourceMismatch,
      message: message + " If you used the wrong ID, answer the correct task. This pane holds: "
        + list.joined(separator: "; ") + ".",
      details: try? RawJSON(encoding: ["tasks": held]))
  }

  /// The task that `item` serves, while this pane still has to answer it. An agent can mix up the two IDs.
  private func heldParent(of item: AgentDispatchSnapshot, at pane: UUID) -> HeldTask? {
    guard let parent = item.binding?.task?.serves else { return nil }
    return Self.heldTasks(in: store, at: pane).first { $0.id == parent && $0.assignment != nil }
  }

  static func legacyRefusal(store: AgentDispatchStore, caller: UUID) -> CommandError? {
    let tasks = heldTasks(in: store, at: caller)
    if tasks.count == 1, tasks.first?.assignment == nil { return nil }
    return CommandError(
      code: tasks.isEmpty ? CLIErrorCode.dispatchNotFound : CLIErrorCode.taskIDRequired,
      message: tasks.isEmpty
        ? "This pane has no open tasks."
        : tasks.contains { $0.brief == true }
          ? "Submit the brief of the Mission with prowl mission report --kind result. Open tasks: "
            + tasks.map(\.id).joined(separator: ", ")
          : "Use prowl task read <id>, then task done or fail with --assignment. Open tasks: "
            + tasks.map(\.id).joined(separator: ", "),
      details: try? RawJSON(encoding: ["tasks": tasks]))
  }
}

extension CoordinationStore {
  /// The member that `task move --to` names. A seat means its one live member that does not hold the task
  /// and that can take it: a member whose resumed session is not confirmed cannot.
  func moveDestination(
    _ name: String, in missionID: String, except holder: String?, canTake: (MissionMember) -> Bool
  ) throws -> MissionMember {
    let members = try missionMembers(of: missionID)
    if let member = members.first(where: { $0.name == name }) { return member }
    guard try mission(id: missionID)?.seats.contains(where: { $0.name == name }) == true else {
      throw CommandFailure(
        CLIErrorCode.missionSeatNotFound, "The team has no seat or member '\(name)'.")
    }
    let live = members.filter { $0.seat == name && $0.state == .live && $0.agentID != holder }
    guard let member = live.first else {
      throw CommandFailure(
        CLIErrorCode.missionMemberUnavailable, "The seat \(name) has no other live member. A move starts no member.")
    }
    let ready = live.filter(canTake)
    guard ready.count <= 1 else {
      throw CommandFailure(
        CLIErrorCode.targetNotUnique,
        "The seat \(name) has more than one live member. Name one: \(ready.map(\.name).joined(separator: ", ")).")
    }
    return ready.first ?? member
  }
}
