import Foundation
import ProwlCLIShared

private let dispatchLogger = ProwlLogger("AgentDispatchCommandHandler")

struct DispatchTaskRequest {
  let prompt: String
  let serves: String?
  var notify = false

  static let inboxRequired = "--notify requires a calling agent with a live inbox."

  static let giverTarget = "The giver cannot hold its own task. Choose another agent's pane."
  static let parentRequired = "This pane holds multiple tasks. Name one with --serves <id>."
  static let invalidParent = "The calling pane must hold the open task named by --serves."
}

/// A refusal that a caller of the handler can pass on.
struct CommandFailure: Error {
  let error: CommandError

  init(_ code: String, _ message: String) {
    error = CommandError(code: code, message: message)
  }

  init(_ error: CommandError) {
    self.error = error
  }
}

/// Dispatch binds an addressed task before typing or holding its pointer.
@MainActor
final class AgentDispatchCommandHandler: CommandHandler {
  typealias ResolveTarget = @MainActor (String) -> Result<TabResolvedTarget, TargetResolverError>
  typealias ConditionSnapshotProvider = @MainActor (TabResolvedTarget) -> AgentConditionSnapshot
  typealias IssueDispatch =
    @MainActor (TabResolvedTarget, DispatchTaskRequest) -> Result<AgentDispatchSnapshot, AgentDispatchStoreError>
  /// Delivers the text under the caller's draft policy (docs-ai 090).
  typealias DeliverPrompt =
    @MainActor (TabResolvedTarget, String, AgentDraftPolicy, TerminalInputOrigin) async -> AgentLineOutcome
  /// Why the text cannot go into the pane's input box now, or nil. The text is passed so the box
  /// may already hold it, left without Enter by an earlier delivery; under `replace`, a draft the
  /// agent can clear is not a refusal.
  typealias InputProtection = @MainActor (TabResolvedTarget, String, AgentDraftPolicy) -> AgentInputRefusal?
  typealias CancelDispatch = @MainActor (String) -> Void

  private let queue: HeldMessageQueue
  private let inputProtection: InputProtection
  private let resolveTarget: ResolveTarget
  private let conditionSnapshot: ConditionSnapshotProvider
  private let issueDispatch: IssueDispatch
  private let deliverPrompt: DeliverPrompt
  private let cancelDispatch: CancelDispatch
  private let now: @MainActor () -> Date
  private let formatter: ISO8601DateFormatter

  init(
    resolveTarget: @escaping ResolveTarget,
    inputProtection: @escaping InputProtection = { _, _, _ in nil },
    queue: HeldMessageQueue = HeldMessageQueue(store: nil),
    conditionSnapshot: @escaping ConditionSnapshotProvider = { _ in
      AgentConditionSnapshot(agent: nil, signal: nil, revision: 0, isLive: false, signals: .empty)
    },
    issueDispatch: @escaping IssueDispatch = { _, _ in .failure(.bindingMissing) },
    deliverPrompt: @escaping DeliverPrompt = { _, _, _, _ in .notInserted },
    cancelDispatch: @escaping CancelDispatch = { _ in },
    now: @escaping @MainActor () -> Date = Date.init
  ) {
    self.inputProtection = inputProtection
    self.resolveTarget = resolveTarget
    self.queue = queue
    self.conditionSnapshot = conditionSnapshot
    self.issueDispatch = issueDispatch
    self.deliverPrompt = deliverPrompt
    self.cancelDispatch = cancelDispatch
    self.now = now
    self.formatter = AgentDispatchCompleteCommandHandler.makeFormatter()
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    switch envelope.command {
    case .agentsDispatch(let input):
      return await handle(input: input, interactive: false)
    case .agentsInput(let input):
      let response = await handle(input: input, interactive: true)
      return CommandResponse(
        ok: response.ok, command: "agents.input", schemaVersion: "prowl.cli.agents.input.v1",
        data: response.data, error: response.error)
    default:
      return failure(code: CLIErrorCode.invalidArgument, message: "Expected an Agent input command.")
    }
  }

  private func handle(input: DispatchInput, interactive: Bool) async -> CommandResponse {
    if interactive && input.notify == true {
      return failure(code: CLIErrorCode.invalidArgument, message: "--notify requires a task dispatch.")
    }
    if let message = input.validationErrorMessage {
      return failure(code: CLIErrorCode.invalidArgument, message: message)
    }
    let target: TabResolvedTarget
    switch resolveTarget(input.pane) {
    case .failure(.notFound(let message)):
      return failure(code: CLIErrorCode.targetNotFound, message: message)
    case .failure(.notUnique(let message)):
      return failure(code: CLIErrorCode.targetNotUnique, message: message)
    case .success(let resolved):
      target = resolved
    }
    guard queue.delivering.insert(target.paneID).inserted else {
      return failure(code: CLIErrorCode.dispatchTargetBusy, message: "Another input is being delivered to this pane.")
    }
    defer { queue.delivering.remove(target.paneID) }
    let policy = input.draftPolicy
    let deliveryText = input.prompt
    if interactive, let refusal = humanInputRefusal(target: target, text: deliveryText, policy: policy) {
      return refusal
    }
    guard !Task.isCancelled else {
      return failure(code: CLIErrorCode.timeout, message: "Input was cancelled before delivery.")
    }
    if interactive {
      // Human input does not assert an outcome for an automation task or create a new one.
      let replaced: AgentReplacedDraftPayload?
      switch await deliverPrompt(target, deliveryText, policy, .interactive) {
      case .submitted(let replacedDraft): replaced = replacedDraft
      case .refused(let refusal): return refusalFailure(refusal, target: target)
      case .heldAfterClearing, .notInserted, .notSubmitted:
        return failure(
          code: CLIErrorCode.sendFailed, message: "Input delivery is unconfirmed. Check the pane before retrying.")
      }
      struct Payload: Encodable {
        let input: SendInputInfo
      }
      do {
        return try CommandResponse(
          ok: true, command: "agents.input", schemaVersion: "prowl.cli.agents.input.v1",
          data: RawJSON(
            encoding: Payload(
              input: .init(
                source: "argument", characters: input.prompt.count, bytes: input.prompt.utf8.count,
                trailingEnterSent: true, replacedDraft: replaced))))
      } catch {
        return failure(
          code: CLIErrorCode.sendFailed, message: "Input was delivered but its receipt could not be encoded.")
      }
    }

    return await dispatch(input: input, target: target, policy: policy)
  }

  /// Gives a task of a Mission to a live member. Its agent can be new and not detected yet: then the line waits.
  func assign(
    _ target: TabResolvedTarget,
    issue: () -> Result<AgentDispatchSnapshot, any Error>
  ) async -> Result<AgentDispatchCommandPayload, CommandFailure> {
    guard queue.delivering.insert(target.paneID).inserted else {
      return .failure(.init(CLIErrorCode.dispatchTargetBusy, "Another input is being delivered to this pane."))
    }
    defer { queue.delivering.remove(target.paneID) }
    let snapshot = conditionSnapshot(target)
    let readiness = AgentInputReadiness.evaluate(snapshot) { nil }
    guard readiness != .gone else {
      return .failure(.init(CLIErrorCode.missionMemberUnavailable, "The pane of the member is gone."))
    }
    guard queue.messages(for: target.paneID).count < HeldMessageQueue.capacityPerTarget else {
      return .failure(.init(CLIErrorCode.messageQueueFull, "The pane's delivery queue is full."))
    }
    switch issue() {
    case .failure(let error): return .failure(MissionCommandHandler.failure(error))
    case .success(let issued):
      return await sendPointer(
        issued, target: target, readiness: readiness, policy: .refuse, isMember: true)
    }
  }

  private func dispatch(
    input: DispatchInput, target: TabResolvedTarget, policy: AgentDraftPolicy
  ) async -> CommandResponse {
    if let pane = UUID(uuidString: target.paneID), CoordinationStore.actor == "pane:" + pane.uuidString {
      return failure(code: CLIErrorCode.invalidArgument, message: DispatchTaskRequest.giverTarget)
    }
    let snapshot = conditionSnapshot(target)
    if let refusal = remoteAgentRefusal(snapshot, target: target) { return refusal }
    let readiness = AgentInputReadiness.evaluate(snapshot) { nil }
    if readiness == .gone || readiness == .noAgent {
      return failure(
        code: readiness == .gone ? CLIErrorCode.agentGone : CLIErrorCode.agentNotFound,
        message: "The selected pane has no live agent.",
        details: AgentDispatchErrorDetails(target: TabTarget(from: target), signals: snapshot.signals))
    }
    guard queue.messages(for: target.paneID).count < HeldMessageQueue.capacityPerTarget else {
      return failure(code: CLIErrorCode.messageQueueFull, message: "The pane's delivery queue is full.")
    }
    let issued: AgentDispatchSnapshot
    switch issueDispatch(target, .init(prompt: input.prompt, serves: input.serves, notify: input.notify == true)) {
    case .success(let snapshot):
      issued = snapshot
    case .failure(.inboxRequired):
      return failure(code: CLIErrorCode.inboxContextRequired, message: DispatchTaskRequest.inboxRequired)
    case .failure(.parentRequired):
      return failure(code: CLIErrorCode.taskIDRequired, message: DispatchTaskRequest.parentRequired)
    case .failure(.invalidParent):
      return failure(code: CLIErrorCode.invalidArgument, message: DispatchTaskRequest.invalidParent)
    case .failure(.capacityExceeded):
      return failure(
        code: CLIErrorCode.dispatchCapacityExceeded,
        message: "All dispatch receipt slots are occupied by pending work; "
          + "complete or abandon a dispatch before dispatching another task."
      )
    case .failure(.surfacePending):
      return failure(code: CLIErrorCode.dispatchPending, message: "The pane already holds a pending dispatch.")
    case .failure:
      return failure(
        code: CLIErrorCode.dispatchFailed,
        message: "The dispatch could not be bound to the pane's current agent."
      )
    }
    switch await sendPointer(issued, target: target, readiness: readiness, policy: policy) {
    case .failure(let refusal): return failure(code: refusal.error.code, message: refusal.error.message)
    case .success(let payload):
      do {
        return try CommandResponse(
          ok: true, command: "agents.dispatch", schemaVersion: "prowl.cli.agents.dispatch.v1",
          data: RawJSON(encoding: payload))
      } catch {
        return failure(code: CLIErrorCode.dispatchFailed, message: "Failed to encode the dispatch record.")
      }
    }
  }

  private func sendPointer(
    _ issued: AgentDispatchSnapshot, target: TabResolvedTarget, readiness: AgentInputReadiness,
    policy: AgentDraftPolicy, isMember: Bool = false
  ) async -> Result<AgentDispatchCommandPayload, CommandFailure> {
    let id = issued.record.id
    let silent = queue.silentNotices(for: target.paneID)
    let pointer =
      issued.binding?.task.map { AgentDispatchPrompt.pointer(id: id, task: $0) } ?? AgentDispatchPrompt.pointer(id: id)
    let line = InboxPointer.attaching(silent, to: pointer) + queue.reminder(target.paneID)
    var replaced: AgentReplacedDraftPayload?
    var status = MessageDeliveryStatus.queued
    let destination = TabTarget(from: target)
    if readiness == .ready, !queue.holds(target: target.paneID, task: issued.binding?.task),
      queue.reason(for: destination) == nil,
      inputProtection(target, line, policy) == nil
    {
      switch await deliverPrompt(target, line, policy, .automated) {
      case .submitted(let draft):
        queue.taskDelivered(id, to: target.paneID)
        queue.finishSilent(silent, submitted: true)
        replaced = draft
        status = .delivered
      case .heldAfterClearing(let draft):
        replaced = draft
      case .refused, .notInserted:
        break
      case .notSubmitted:
        queue.finishSilent(silent, submitted: false)
        cancelDispatch(id)
        return .failure(
          .init(
            CLIErrorCode.dispatchFailed, "The task pointer may remain in the pane. Check it before retrying."))
      }
    }
    if status == .queued {
      let current = conditionSnapshot(target)
      guard !Task.isCancelled, current.isLive, current.agent != nil || isMember, current.agent?.remote == nil
      else {
        cancelDispatch(id)
        return .failure(.init(CLIErrorCode.dispatchFailed, "Task delivery was cancelled or the agent left."))
      }
      do {
        try queue.enqueue(
          .init(
            id: id, sender: CoordinationStore.actor, target: target.paneID, text: pointer, isTask: true,
            waitsForAgent: isMember))
      } catch {
        cancelDispatch(id)
        return .failure(.init(CLIErrorCode.messageQueueFull, "The pane's delivery queue is full."))
      }
    }
    guard case .pending(let record) = issued.payload(using: formatter) else {
      return .failure(.init(CLIErrorCode.dispatchFailed, "The dispatch record is not pending."))
    }
    return .success(
      AgentDispatchCommandPayload(
        target: destination, dispatch: record, status: status, assignment: 1, replacedDraft: replaced,
        queueReason: status == .queued ? queue.reason(for: destination) : nil))
  }

  /// The receipt is reported with `prowl task done|fail` from inside the pane,
  /// which an agent on a remote host cannot run (docs-ai 082, L0 item 11). Human input
  /// (`agents input`) needs no receipt and is delivered as to any agent.
  private func remoteAgentRefusal(
    _ snapshot: AgentConditionSnapshot, target: TabResolvedTarget
  ) -> CommandResponse? {
    guard snapshot.agent?.remote != nil else { return nil }
    return failure(
      code: CLIErrorCode.remoteAgentUnsupported,
      message: "The selected pane's agent runs on a remote host; dispatch needs a local agent to report its receipt.",
      details: AgentDispatchErrorDetails(target: TabTarget(from: target), signals: snapshot.signals)
    )
  }

  /// `DISPATCH_TARGET_BUSY` for an input box that refused, with what it holds in `details.input`.
  private func refusalFailure(_ refusal: AgentInputRefusal, target: TabResolvedTarget) -> CommandResponse {
    failure(
      code: CLIErrorCode.dispatchTargetBusy, message: refusal.message,
      details: AgentDispatchErrorDetails(target: TabTarget(from: target), input: refusal.details))
  }

  private func humanInputRefusal(
    target: TabResolvedTarget, text: String, policy: AgentDraftPolicy
  ) -> CommandResponse? {
    let snapshot = conditionSnapshot(target)
    switch AgentInputReadiness.evaluate(snapshot, protection: { inputProtection(target, text, policy) }) {
    case .ready:
      return nil
    case .gone:
      return failure(
        code: CLIErrorCode.agentGone,
        message: "The selected agent pane is gone.",
        details: AgentDispatchErrorDetails(target: TabTarget(from: target), signals: snapshot.signals)
      )
    case .noAgent:
      return failure(
        code: CLIErrorCode.agentNotFound,
        message: "The selected pane hosts no detected agent to send the message to.",
        details: AgentDispatchErrorDetails(target: TabTarget(from: target), signals: snapshot.signals)
      )
    case .blocked(let state):
      return failure(
        code: CLIErrorCode.dispatchTargetBusy,
        message: "The pane's agent waits for an answer. Answer it before you send a message.",
        details: AgentDispatchErrorDetails(
          target: TabTarget(from: target),
          observation: heuristicObservation(snapshot, state: state),
          signals: snapshot.signals
        )
      )
    case .inputRefused(let refusal):
      return refusalFailure(refusal, target: target)
    }
  }

  private func heuristicObservation(_ snapshot: AgentConditionSnapshot, state: String) -> AgentWaitObservation {
    AgentWaitObservation(
      status: AgentConditionEvidence.status(for: snapshot.agent, fallback: .idle),
      rawState: snapshot.agent?.rawState.rawValue ?? state,
      source: "detection",
      confidence: "heuristic",
      timestamp: formatter.string(from: snapshot.agent?.lastChangedAt ?? now()),
      revision: Int(clamping: snapshot.revision)
    )
  }

  private func failure(
    code: String,
    message: String,
    details: AgentDispatchErrorDetails? = nil
  ) -> CommandResponse {
    CommandResponse(
      ok: false,
      command: "agents.dispatch",
      schemaVersion: "prowl.cli.agents.dispatch.v1",
      error: CommandError(code: code, message: message, details: details.flatMap { try? RawJSON(encoding: $0) })
    )
  }
}

@MainActor
final class AgentDispatchCompleteCommandHandler: CommandHandler {
  typealias ResolveCaller = @MainActor (CLICommandContext) -> CallerPane?
  /// Completes the caller pane's current pending dispatch; the pane, not a public id, is the
  /// record's address.
  typealias Complete =
    @MainActor (
      UUID, DispatchCompletionOutcome, String
    ) -> Result<AgentDispatchMutationResult, AgentDispatchStoreError>
  /// A refusal for a caller pane whose pending record belongs to someone else — a workflow
  /// activation answers `WORKFLOW_DELIVERY_REQUIRED` here (docs-ai 063 B3, decision W3) so the
  /// store never completes it through this path.
  typealias Intercept = @MainActor (UUID) -> CommandError?

  private let resolveCaller: ResolveCaller
  private let complete: Complete
  private let intercept: Intercept
  private let formatter: ISO8601DateFormatter

  init(
    resolveCaller: @escaping ResolveCaller,
    complete: @escaping Complete,
    intercept: @escaping Intercept = { _ in nil },
    now: @escaping @MainActor () -> Date = Date.init
  ) {
    self.resolveCaller = resolveCaller
    self.complete = complete
    self.intercept = intercept
    self.formatter = Self.makeFormatter()
    _ = now
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    guard case .agentsDispatchComplete(let input) = envelope.command else {
      return failure(code: CLIErrorCode.invalidArgument, message: "Expected an agents.dispatch-complete command.")
    }
    if let message = input.validationErrorMessage {
      return failure(code: CLIErrorCode.invalidArgument, message: message)
    }
    guard context.callerProcessID != nil, let caller = resolveCaller(context) else {
      return failure(
        code: CLIErrorCode.dispatchContextRequired,
        message: "Run dispatch completion from the Prowl pane that owns this dispatch."
      )
    }
    if let refusal = intercept(caller.surfaceID) {
      return CommandResponse(
        ok: false,
        command: "agents.dispatch-complete",
        schemaVersion: "prowl.cli.agents.dispatch-complete.v1",
        error: refusal
      )
    }
    switch complete(caller.surfaceID, input.outcome, input.summary) {
    case .failure(let error):
      return map(error)
    case .success(let result):
      if let launchDispatchID = input.dispatchID, launchDispatchID != result.snapshot.record.id {
        dispatchLogger.info(
          "Completed dispatch \(result.snapshot.record.id) for pane \(caller.surfaceID) "
            + "from a process launched with PROWL_DISPATCH_ID=\(launchDispatchID)"
        )
      }
      guard let binding = result.snapshot.binding,
        case .completed(let receipt) = result.snapshot.payload(using: formatter)
      else {
        return failure(code: CLIErrorCode.dispatchFailed, message: "The dispatch receipt is incomplete.")
      }
      do {
        return try CommandResponse(
          ok: true,
          command: "agents.dispatch-complete",
          schemaVersion: "prowl.cli.agents.dispatch-complete.v1",
          data: RawJSON(
            encoding: DispatchCompleteCommandPayload(
              target: binding.target,
              receipt: receipt,
              replayed: result.replayed
            ))
        )
      } catch {
        return failure(code: CLIErrorCode.dispatchFailed, message: "Failed to encode the dispatch receipt.")
      }
    }
  }

  private func map(_ error: AgentDispatchStoreError) -> CommandResponse {
    switch error {
    case .notFound:
      failure(code: CLIErrorCode.dispatchNotFound, message: "This pane has no dispatch to complete.")
    case .sourceMismatch:
      failure(code: CLIErrorCode.dispatchSourceMismatch, message: "This pane does not own the dispatch receipt.")
    case .alreadyCompleted:
      failure(code: CLIErrorCode.dispatchAlreadyCompleted, message: "The dispatch was already completed differently.")
    case .alreadyTerminal:
      failure(code: CLIErrorCode.dispatchAlreadyTerminal, message: "The dispatch is already terminal.")
    case .bindingMissing:
      failure(code: CLIErrorCode.dispatchFailed, message: "The dispatch has no bound pane.")
    case .storageFailed, .inboxRequired, .parentRequired, .invalidParent, .capacityExceeded, .alreadyBound,
      .surfacePending:
      failure(code: CLIErrorCode.dispatchFailed, message: "The dispatch receipt could not be updated.")
    }
  }

  private func failure(code: String, message: String) -> CommandResponse {
    CommandResponse(
      ok: false,
      command: "agents.dispatch-complete",
      schemaVersion: "prowl.cli.agents.dispatch-complete.v1",
      error: CommandError(code: code, message: message)
    )
  }

  static func makeFormatter() -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter
  }
}

@MainActor
final class AgentDispatchAbandonCommandHandler: CommandHandler {
  typealias Abandon =
    @MainActor (
      String, String
    ) async -> Result<AgentDispatchMutationResult, AgentDispatchStoreError>

  private let abandon: Abandon
  private let formatter: ISO8601DateFormatter

  init(
    abandon: @escaping Abandon,
    now: @escaping @MainActor () -> Date = Date.init
  ) {
    self.abandon = abandon
    self.formatter = AgentDispatchCompleteCommandHandler.makeFormatter()
    _ = now
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    guard case .agentsDispatchAbandon(let input) = envelope.command else {
      return failure(code: CLIErrorCode.invalidArgument, message: "Expected an agents.dispatch-abandon command.")
    }
    if let message = input.validationErrorMessage {
      return failure(code: CLIErrorCode.invalidArgument, message: message)
    }
    switch await abandon(input.dispatchID, input.reason) {
    case .failure(.notFound):
      return failure(code: CLIErrorCode.dispatchNotFound, message: "The dispatch receipt was not found.")
    case .failure(.sourceMismatch):
      return failure(
        code: CLIErrorCode.dispatchSourceMismatch,
        message: "This step belongs to a workflow. Use 'prowl workflow cancel <run-id>' to stop the run.")
    case .failure(.alreadyTerminal), .failure(.alreadyCompleted):
      return failure(code: CLIErrorCode.dispatchAlreadyTerminal, message: "The dispatch is already terminal.")
    case .failure:
      return failure(code: CLIErrorCode.dispatchFailed, message: "The dispatch receipt could not be abandoned.")
    case .success(let result):
      guard let binding = result.snapshot.binding,
        case .abandoned(let record) = result.snapshot.payload(using: formatter)
      else {
        return failure(code: CLIErrorCode.dispatchFailed, message: "The dispatch has no bound pane.")
      }
      do {
        return try CommandResponse(
          ok: true,
          command: "agents.dispatch-abandon",
          schemaVersion: "prowl.cli.agents.dispatch-abandon.v1",
          data: RawJSON(
            encoding: DispatchAbandonCommandPayload(
              target: binding.target,
              record: record,
              replayed: result.replayed
            ))
        )
      } catch {
        return failure(code: CLIErrorCode.dispatchFailed, message: "Failed to encode the abandoned dispatch.")
      }
    }
  }

  private func failure(code: String, message: String) -> CommandResponse {
    CommandResponse(
      ok: false,
      command: "agents.dispatch-abandon",
      schemaVersion: "prowl.cli.agents.dispatch-abandon.v1",
      error: CommandError(code: code, message: message)
    )
  }
}
