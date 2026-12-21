import Foundation
import ProwlCLIShared

@MainActor
final class TaskCommandHandler: CommandHandler {
  private let store: AgentDispatchStore
  private let resolveCaller: AgentDispatchCompleteCommandHandler.ResolveCaller
  private let formatter = AgentDispatchCompleteCommandHandler.makeFormatter()

  private let queue: HeldMessageQueue
  private let available: @MainActor (AgentDispatchBinding) -> Bool
  private let facts: @MainActor (TabTarget) async -> TaskFacts

  init(
    store: AgentDispatchStore, resolveCaller: @escaping AgentDispatchCompleteCommandHandler.ResolveCaller,
    queue: HeldMessageQueue = HeldMessageQueue(store: nil),
    available: @escaping @MainActor (AgentDispatchBinding) -> Bool = { _ in false },
    facts: @escaping @MainActor (TabTarget) async -> TaskFacts = { _ in .init() }
  ) {
    self.queue = queue
    queue.tasks = store
    self.available = available
    self.facts = facts
    self.store = store
    self.resolveCaller = resolveCaller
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
    let isDecision = [.accept, .return, .cancel].contains(input.action)
    let callerHint =
      isDecision ? "Run this command in the pane that dispatched this task." : "Run this command in the task pane."
    guard context.callerProcessID != nil, let caller = resolveCaller(context)?.surfaceID else {
      return failure(CLIErrorCode.dispatchContextRequired, callerHint)
    }
    do {
      let data = try await execute(input, caller: caller)
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch TaskReviewFailure.stale {
      guard let current = store.snapshot(dispatchID: input.id), let task = current.binding?.task else {
        return failure(CLIErrorCode.dispatchFailed, "Cannot read the current assignment.")
      }
      struct Current: Encodable {
        let assignment: Int
        let submission: Int?
        let decision: TaskDecision?
        let record: DispatchRecordPayload
      }
      let details = Current(
        assignment: task.assignment, submission: task.number, decision: task.decision,
        record: current.payload(using: formatter))
      return failure(
        input.assignment == task.assignment ? CLIErrorCode.taskStaleSubmission : CLIErrorCode.taskStaleAssignment,
        "Current assignment: \(task.assignment), submission: \(task.number.map(String.init) ?? "none").",
        details: try? RawJSON(encoding: details))
    } catch TaskReviewFailure.invalid {
      return failure(
        CLIErrorCode.taskInvalidDecision, "The task does not allow this decision. A failed answer cannot be accepted.")
    } catch TaskReviewFailure.limit {
      return failure(CLIErrorCode.taskReturnLimit, "The task has already been returned twice.")
    } catch TaskReviewFailure.holderGone {
      return failure(CLIErrorCode.taskHolderGone, "The holder is gone. Use task move or task cancel.")
    } catch TaskReviewFailure.full {
      return failure(CLIErrorCode.messageQueueFull, "The pane's delivery queue is full.")
    } catch AgentDispatchStoreError.notFound {
      return failure(CLIErrorCode.dispatchNotFound, "No task with that ID.")
    } catch AgentDispatchStoreError.sourceMismatch {
      return failure(CLIErrorCode.dispatchSourceMismatch, callerHint)
    } catch AgentDispatchStoreError.alreadyCompleted {
      return failure(CLIErrorCode.dispatchAlreadyCompleted, "The task was already answered differently.")
    } catch AgentDispatchStoreError.alreadyTerminal {
      return failure(CLIErrorCode.dispatchAlreadyTerminal, "The task is no longer open.")
    } catch {
      return failure(CLIErrorCode.dispatchFailed, "The task could not be read or saved.")
    }
  }

  private func execute(_ input: TaskInput, caller: UUID) async throws -> RawJSON {
    switch input.action {
    case .read:
      let item = try store.ownedTask(id: input.id, caller: caller, allowGiver: true)
      return try read(item, prompt: store.taskBody(id: input.id, caller: caller), reason: store.returnReason(item))
    case .done, .fail:
      return try await answer(input, caller: caller)
    case .accept, .return, .cancel:
      let result = try await queue.afterSubmission(input.id) { [self] in
        try decide(input, caller: caller)
      }
      return try read(result.snapshot, prompt: result.prompt, reason: result.reason, replayed: result.replayed)
    }
  }

  private func read(_ item: AgentDispatchSnapshot, prompt: String, reason: String?, replayed: Bool? = nil) throws
    -> RawJSON
  {
    guard let binding = item.binding, let task = binding.task else { throw AgentDispatchStoreError.notFound }
    var payload = TaskReadPayload(
      id: item.record.id, assignment: task.assignment, giver: task.giver,
      target: binding.target, prompt: prompt, state: item.record.state)
    payload.decision = task.decision
    payload.reason = reason
    payload.replayed = replayed
    if case .completed(_, let outcome, let summary, _, _) = item.record {
      payload.submission = task.number
      payload.facts = task.current?.facts
      payload.outcome = outcome
      payload.summary = summary
    }
    return try RawJSON(encoding: payload)
  }

  private func answer(_ input: TaskInput, caller: UUID) async throws -> RawJSON {
    let item = try store.ownedTask(id: input.id, caller: caller)
    guard let binding = item.binding, let version = input.assignment, let summary = input.summary,
      version == binding.task?.assignment
    else { throw TaskReviewFailure.stale }
    let measured =
      item.record.state == .pending && store.canMeasureFacts(for: input.id) ? await facts(binding.target) : TaskFacts()
    let latest = try store.ownedTask(id: input.id, caller: caller)
    guard latest.binding?.task?.assignment == version else { throw TaskReviewFailure.stale }
    let result = try store.answerTask(
      id: input.id, caller: caller, assignment: version,
      outcome: input.action == .done ? .succeeded : .failed, summary: summary, facts: measured)
    guard case .completed(let receipt) = result.snapshot.payload(using: formatter) else {
      throw AgentDispatchStoreError.storageFailed
    }
    var payload = DispatchCompleteCommandPayload(target: binding.target, receipt: receipt, replayed: result.replayed)
    payload.submission = result.snapshot.binding?.task?.number
    return try RawJSON(encoding: payload)
  }

  private func decide(_ input: TaskInput, caller: UUID) throws -> AgentDispatchStore.TaskReviewResult {
    let result = try store.reviewTask(input, caller: caller) { binding in
      guard available(binding) else { throw TaskReviewFailure.holderGone }
      guard queue.messages(for: binding.surfaceID.uuidString).count < HeldMessageQueue.capacityPerTarget else {
        throw TaskReviewFailure.full
      }
    }
    // No suspension between the capacity check, durable return and enqueue. Task pointers
    // carry no second database row, so enqueue cannot fail on a storage write.
    if input.action == .return, !result.replayed, let binding = result.snapshot.binding, let task = binding.task {
      let pane = binding.surfaceID.uuidString
      try queue.enqueue(
        .init(
          id: input.id, sender: task.giver, target: pane,
          text: AgentDispatchPrompt.pointer(id: input.id, assignment: task.assignment),
          isTask: true, assignment: task.assignment))
      queue.targetChanged(pane)
    }
    return result
  }

  static func legacyRefusal(store: AgentDispatchStore, caller: UUID) -> CommandError? {
    let pending = store.pendingDispatches(surfaceID: caller)
    if pending.count == 1, pending.first?.binding?.task == nil { return nil }
    struct Open: Encodable {
      let id: String
      let assignment: Int?
    }
    let tasks = pending.map { Open(id: $0.record.id, assignment: $0.binding?.task?.assignment) }
    return CommandError(
      code: tasks.isEmpty ? CLIErrorCode.dispatchNotFound : CLIErrorCode.taskIDRequired,
      message: tasks.isEmpty
        ? "This pane has no open tasks."
        : "Use prowl task read <id>, then task done or fail with --assignment. Open tasks: "
          + tasks.map(\.id).joined(separator: ", "),
      details: try? RawJSON(encoding: ["tasks": tasks]))
  }
}
