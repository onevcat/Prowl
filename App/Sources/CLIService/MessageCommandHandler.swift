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
    let target: TabResolvedTarget
    switch resolveTarget(input.pane) {
    case .failure(.notFound(let message)):
      return failure(code: CLIErrorCode.targetNotFound, message: message)
    case .failure(.notUnique(let message)):
      return failure(code: CLIErrorCode.targetNotUnique, message: message)
    case .success(let resolved):
      target = resolved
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
    switch readiness {
    case .gone:
      return failure(code: CLIErrorCode.agentGone, message: "The selected agent pane is gone.")
    case .noAgent:
      return failure(
        code: CLIErrorCode.agentNotFound, message: "The selected pane hosts no detected agent to send the message to.")
    case .blocked, .inputRefused, .ready:
      break
    }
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
    case .refused, .notInserted:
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
    let line =
      message.isTask || message.recipient != nil
      ? InboxPointer.attaching(silent, to: message.text)
      : AgentMessageLine.render(sender: message.sender, body: message.text)
    switch readiness(target, line) {
    case .gone: return .drop(cause: HeldMessageQueue.paneClosedCause)
    case .noAgent: return .drop(cause: HeldMessageQueue.agentGoneCause)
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
    case .refused, .notInserted: return .hold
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
