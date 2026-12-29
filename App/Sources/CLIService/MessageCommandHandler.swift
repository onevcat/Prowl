import Foundation
import ProwlCLIShared

/// The line `prowl message` types into the target pane: `[Prowl] <sender>: <body>`. The body and
/// the sender come from other processes, so the line has no control character and no line
/// break: a line break would submit early where the agent does not take bracketed paste, and a
/// control character could start an escape sequence. Each run of line breaks becomes ` ⏎ `.
nonisolated enum AgentMessageLine {
  static let outsideProwl = "outside Prowl"
  static let maximumSenderCharacterCount = 80
  static let lineBreak = " ⏎ "

  static func render(sender: String, body: String) -> String {
    "[Prowl] \(self.sender(sender)): \(flatten(body, lineBreak: lineBreak))"
  }

  static func sender(_ label: String) -> String {
    let flat = flatten(label, lineBreak: " ").trimmingCharacters(in: .whitespaces)
    guard !flat.isEmpty else { return outsideProwl }
    return flat.count > maximumSenderCharacterCount
      ? String(flat.prefix(maximumSenderCharacterCount - 1)) + "…" : flat
  }

  private static func flatten(_ text: String, lineBreak: String) -> String {
    text.split(whereSeparator: \.isNewline)
      .map { line in
        String(
          String.UnicodeScalarView(
            line.unicodeScalars.compactMap { scalar in
              if scalar == "\t" { return " " }
              return scalar.properties.generalCategory == .control ? nil : scalar
            }))
      }
      .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
      .joined(separator: lineBreak)
  }
}

/// `prowl message <pane> --text -` (docs-ai 103 A2): types one line of information into an
/// agent that already runs. The readiness rule of `agents.input` decides: an idle or working
/// agent takes the line at once, by its own rules for a running turn. An agent on a question or
/// a permission, or a pane where someone is typing, gets it later from `HeldMessageQueue`. Prowl
/// never types into a draft and never replaces one.
@MainActor
final class MessageCommandHandler: CommandHandler {
  typealias ResolveTarget = AgentDispatchCommandHandler.ResolveTarget
  /// The caller's pane, if it runs inside one.
  typealias ResolveCaller = @MainActor (CLICommandContext) -> CallerPane?
  /// How a line names a pane: its agent or Profile name and its handle.
  typealias SenderLabel = @MainActor (CallerPane) -> String
  /// The readiness of the pane for the line about to go in.
  typealias Readiness = @MainActor (TabResolvedTarget, String) -> AgentInputReadiness
  /// Check liveness again before Enter, since the task can settle while the paste echoes.
  typealias Deliver =
    @MainActor (TabResolvedTarget, String, AgentPromptDelivery.Paste, @escaping @MainActor () -> Bool) async ->
    AgentLineOutcome

  private let queue: HeldMessageQueue
  private let resolveTarget: ResolveTarget
  private let resolveCaller: ResolveCaller
  private let senderLabel: SenderLabel
  private let senderAgentID: @MainActor (UUID) -> String?
  private let readiness: Readiness
  private let deliver: Deliver
  private let makeID: @MainActor () -> String

  init(
    queue: HeldMessageQueue,
    resolveTarget: @escaping ResolveTarget,
    resolveCaller: @escaping ResolveCaller = { _ in nil },
    senderLabel: @escaping SenderLabel = { _ in AgentMessageLine.outsideProwl },
    senderAgentID: @escaping @MainActor (UUID) -> String? = { _ in nil },
    readiness: @escaping Readiness,
    deliver: @escaping Deliver,
    makeID: @escaping @MainActor () -> String = { UUID().uuidString }
  ) {
    self.queue = queue
    self.resolveTarget = resolveTarget
    self.resolveCaller = resolveCaller
    self.senderLabel = senderLabel
    self.senderAgentID = senderAgentID
    self.readiness = readiness
    self.deliver = deliver
    self.makeID = makeID
    queue.attempt = { [weak self] message in
      await self?.attempt(message) ?? .hold
    }
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    guard case .message(let input) = envelope.command else {
      return failure(code: CLIErrorCode.invalidArgument, message: "Expected a message command.")
    }
    if let message = input.validationErrorMessage {
      let empty = input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      return failure(code: empty ? CLIErrorCode.emptyInput : CLIErrorCode.invalidArgument, message: message)
    }
    if let question = input.question {
      return handleQuestion(question, text: input.text, context: context)
    }
    let target: TabResolvedTarget
    do {
      target = try resolveTarget(input.pane).get()
    } catch {
      return targetFailure(error)
    }
    let caller = context.callerProcessID == nil ? nil : resolveCaller(context)
    if let caller, caller.surfaceID.uuidString == target.paneID {
      return failure(code: CLIErrorCode.invalidArgument, message: "An agent cannot send a message to its own pane.")
    }
    let sender = AgentMessageLine.sender(caller.map(senderLabel) ?? AgentMessageLine.outsideProwl)
    let id = makeID()
    let owner = queue.inboxOwner(target.paneID)
    let line = owner == nil ? AgentMessageLine.render(sender: sender, body: input.text) : InboxPointer.line([id])
    let readiness = readiness(target, line)
    if let error = unavailable(readiness) { return error }
    if let owner {
      let item = InboxItem(
        id: id, kind: .message, sender: sender,
        senderAgentID: caller.flatMap { senderAgentID($0.surfaceID) }, wake: true)
      return await sendInbox(item, owner: owner, body: input.text, target: target, ready: readiness == .ready)
    }
    let message = CoordinationStore.HeldMessage(id: id, sender: sender, target: target.paneID, text: input.text)
    // A newer message never passes an older one for the same pane.
    guard readiness == .ready, !queue.holds(target: target.paneID), !queue.delivering.contains(target.paneID),
      queue.reason(for: TabTarget(from: target)) == nil
    else {
      return hold(message, target: target)
    }
    queue.delivering.insert(target.paneID)
    let outcome = await deliver(target, line, .init(), { true })
    queue.delivering.remove(target.paneID)
    switch outcome {
    case .submitted:
      return success(.delivered, message: message, target: target)
    case .refused, .heldAfterClearing, .notInserted:
      // Nothing was typed: the box changed between the check and the delivery.
      return hold(message, target: target)
    case .notSubmitted:
      return failure(
        code: CLIErrorCode.messageFailed,
        message:
          "The message delivery is unconfirmed. Its text may remain in the target pane; check it before retrying."
      )
    }
  }

  private func targetFailure(_ error: TargetResolverError) -> CommandResponse {
    switch error {
    case .notFound(let message):
      return failure(code: CLIErrorCode.targetNotFound, message: message)
    case .notUnique(let message):
      return failure(code: CLIErrorCode.targetNotUnique, message: message)
    }
  }

  private func unavailable(_ readiness: AgentInputReadiness) -> CommandResponse? {
    switch readiness {
    case .gone:
      return failure(code: CLIErrorCode.agentGone, message: "The selected agent pane is gone.")
    case .noAgent:
      return failure(
        code: CLIErrorCode.agentNotFound, message: "The selected pane hosts no detected agent to send the message to.")
    case .blocked, .inputRefused, .ready:
      return nil
    }
  }

  private func handleQuestion(
    _ action: MessageInput.Question, text: String, context: CLICommandContext
  ) -> CommandResponse {
    guard let store = queue.store else {
      return failure(code: CLIErrorCode.messageFailed, message: "Coordination storage is unavailable in this instance.")
    }
    guard context.callerProcessID != nil, let caller = resolveCaller(context),
      let agent = store.inboxOwner(at: caller.surfaceID)
    else {
      return failure(code: CLIErrorCode.inboxContextRequired, message: action.paneAdvice)
    }
    if let change = parentChange(action, by: agent) {
      let error = MissionCommandHandler.failure(change).error
      return failure(code: error.code, message: error.message)
    }
    let sender = AgentMessageLine.sender(senderLabel(caller))
    do {
      let receipt: QuestionReceipt
      switch action {
      case .ask(let pane, let task):
        let target = try resolveTarget(pane).get()
        guard let receiver = queue.inboxOwner(target.paneID) else {
          return failure(code: CLIErrorCode.inboxContextRequired, message: action.paneAdvice)
        }
        guard agent != receiver else {
          return failure(code: CLIErrorCode.invalidArgument, message: "An agent cannot ask itself.")
        }
        let id = makeID()
        if let error = unavailable(readiness(target, InboxPointer.line([id]))) { return error }
        guard queue.messages(for: target.paneID).count < HeldMessageQueue.capacityPerTarget else {
          return enqueueFailure(HeldMessageQueue.EnqueueFailure.full)
        }
        receipt = try store.ask(
          id: id, from: (caller.surfaceID, sender), to: receiver, taskID: task, text: text)
      case .reply(let id):
        receipt = try store.replyToQuestion(id: id, by: agent, sender: sender, text: text)
      case .forward(let id):
        receipt = try store.forwardQuestion(id: id, by: agent, sender: sender)
      case .withdraw(let id):
        receipt = try store.withdrawQuestion(id: id, by: agent)
      }
      return try CommandResponse(
        ok: true, command: "message", schemaVersion: "prowl.cli.message.v1", data: RawJSON(encoding: receipt))
    } catch let error as TargetResolverError {
      return targetFailure(error)
    } catch let error as QuestionFailure {
      return failure(code: error.commandError.code, message: error.commandError.message)
    } catch {
      return failure(code: CLIErrorCode.messageFailed, message: "Could not store the question or its result.")
    }
  }

  /// The question went to the new parent of the Mission. A late reply to a closed question would still reach the lead,
  /// so this comes before the state of the question.
  private func parentChange(_ action: MessageInput.Question, by agent: String) -> MissionRefusal? {
    switch action {
    case .ask: nil
    case .reply(let id), .forward(let id), .withdraw(let id):
      (try? queue.store?.parentChange(ofQuestion: id, for: agent)) ?? nil
    }
  }

  private func sendInbox(
    _ item: InboxItem, owner: String, body: String, target: TabResolvedTarget, ready: Bool
  ) async -> CommandResponse {
    let pointer: CoordinationStore.HeldMessage
    let canSend =
      ready && !queue.holds(target: target.paneID)
      && !queue.delivering.contains(target.paneID) && queue.reason(for: TabTarget(from: target)) == nil
    do {
      pointer = try queue.enqueueInbox(item, body: body, target: target.paneID, recipient: owner)
    } catch {
      return enqueueFailure(error)
    }
    let submitted = canSend ? await queue.collectAndFlush(pointer) : false
    return success(submitted ? .delivered : .queued, message: pointer, target: target)
  }

  private func hold(_ message: CoordinationStore.HeldMessage, target: TabResolvedTarget) -> CommandResponse {
    do {
      try queue.enqueue(message)
    } catch {
      return enqueueFailure(error)
    }
    return success(.queued, message: message, target: target)
  }

  private func enqueueFailure(_ error: Error) -> CommandResponse {
    if case HeldMessageQueue.EnqueueFailure.full = error {
      return failure(
        code: CLIErrorCode.messageQueueFull,
        message: "\(HeldMessageQueue.capacityPerTarget) messages already wait for this pane. "
          + "Wait for its agent to take them before sending more.")
    }
    return failure(code: CLIErrorCode.messageFailed, message: "The message could not be stored for the pane.")
  }

  /// One retry of a held message, for `HeldMessageQueue`.
  private func attempt(_ message: CoordinationStore.HeldMessage) async -> HeldMessageQueue.Attempt {
    guard case .success(let target) = resolveTarget(message.target) else {
      return .drop(cause: HeldMessageQueue.paneClosedCause)
    }
    let silent = message.isTask ? queue.silentNotices(for: message.target) : []
    let text =
      message.isTask || message.recipient != nil
      ? InboxPointer.attaching(silent, to: message.text)
      : AgentMessageLine.render(sender: message.sender, body: message.text)
    let line = text + queue.reminder(message.target)
    switch readiness(target, line) {
    case .gone: return .drop(cause: HeldMessageQueue.paneClosedCause)
    case .noAgent:
      // Resume observes the terminal before the reducer publishes the same agent.
      // Removal and exit callbacks still drop the queue synchronously.
      return message.isRedelivery || message.waitsForAgent ? .hold : .drop(cause: HeldMessageQueue.agentGoneCause)
    case .blocked, .inputRefused: return .hold
    case .ready: break
    }
    guard queue.reason(for: TabTarget(from: target)) == nil,
      queue.delivering.insert(target.paneID).inserted
    else { return .hold }
    defer { queue.delivering.remove(target.paneID) }
    switch await deliver(target, line, queue.paste(for: message), { [queue] in queue.isCurrent(message) }) {
    case .submitted:
      queue.finishSilent(silent, submitted: true)
      return .delivered
    case .refused, .heldAfterClearing, .notInserted: return .hold
    case .notSubmitted:
      queue.finishSilent(silent, submitted: false)
      return .discard(cause: HeldMessageQueue.unconfirmedCause)
    }
  }

  private func success(
    _ status: MessageDeliveryStatus, message: CoordinationStore.HeldMessage, target: TabResolvedTarget
  ) -> CommandResponse {
    do {
      return try CommandResponse(
        ok: true, command: "message", schemaVersion: "prowl.cli.message.v1",
        data: RawJSON(
          encoding: MessageCommandPayload(
            status: status, messageID: message.id, target: TabTarget(from: target), sender: message.sender,
            deliveryMode: message.recipient == nil ? .inline : .inbox,
            queueReason: status == .queued ? queue.reason(for: TabTarget(from: target)) : nil)))
    } catch {
      return failure(code: CLIErrorCode.messageFailed, message: "Failed to encode the message receipt.")
    }
  }

  private func failure(code: String, message: String) -> CommandResponse {
    CommandResponse(
      ok: false, command: "message", schemaVersion: "prowl.cli.message.v1",
      error: CommandError(code: code, message: message))
  }
}

extension MessageInput.Question {
  /// Tells a caller with no inbox where the command works.
  fileprivate var paneAdvice: String {
    switch self {
    case .ask: "Tracking a reply requires two inboxes. Use ordinary prowl message without --ask for information."
    case .reply: "Run this command in the pane of the agent that got the question. The person answers in the app."
    case .forward: "Run this command in the pane of the agent that got the question."
    case .withdraw: "Run this command in the pane of the agent that asked the question."
    }
  }
}
