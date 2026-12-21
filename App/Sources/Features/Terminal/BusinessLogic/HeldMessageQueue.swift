import Foundation
import ProwlCLIShared

private let heldMessageLogger = ProwlLogger("HeldMessageQueue")

/// Messages that wait until their target agent can take them (`prowl message`, docs-ai 103 A2):
/// first in, first out for each target pane. The owner of the data folder also keeps them in the
/// coordination store, so each change has an event. A second instance keeps them in memory only.
///
/// A message leaves the queue when it is delivered or when its target cannot take it any more.
/// Nothing tells the sender: `queued` is not a promise of delivery.
@MainActor
final class HeldMessageQueue {
  typealias Message = CoordinationStore.HeldMessage

  enum Attempt: Equatable {
    case delivered
    /// The target cannot take the message now. Try again later.
    case hold
    /// The target can never take it, nor any message after it. `cause` is the event actor.
    case drop(cause: String)
    /// This message ends here and the next one may go; `cause` is the event actor.
    case discard(cause: String)
  }

  enum EnqueueFailure: Error, Equatable {
    case full
    case storage
  }

  nonisolated static let capacityPerTarget = 50
  /// Clearing a draft or finishing an input method changes no agent state, so a timer retries
  /// while any message waits.
  nonisolated static let retryInterval: Duration = .seconds(1)
  nonisolated static let paneClosedCause = "app.pane-closed"
  nonisolated static let agentGoneCause = "app.agent-gone"
  /// Prowl typed the line and could not confirm its Enter. Typing it again could repeat it or
  /// bring back text someone removed, so it is not retried.
  nonisolated static let unconfirmedCause = "app.unconfirmed"

  /// Delivers one message if its target can take it now; set by `MessageCommandHandler`.
  var attempt: @MainActor (Message) async -> Attempt = { _ in .hold }

  // Task pointers share FIFO and capacity with messages. The bound task is already
  // durable; restart interrupts it, so no second held-message row is needed.
  weak var tasks: AgentDispatchStore?
  var delivering: Set<String> = []
  var hasUnconfirmedInput: @MainActor (TabTarget) -> Bool = { _ in false }

  private let store: CoordinationStore?
  private let clock: any Clock<Duration>
  private var queues: [String: [Message]] = [:]
  private var flushing: Set<String> = []
  private var retry: Task<Void, Never>?

  // An entry exists only between a pointer paste and its submission or failure.
  private var afterPaste: [String: [@MainActor () -> Void]] = [:]

  func paste(for message: Message) -> AgentPromptDelivery.Paste {
    guard message.isTask else { return .init() }
    return .init(
      didInsert: { self.afterPaste[message.id] = [] },
      didSubmit: { self.finishPaste(message.id) })
  }

  func abandon(dispatchID: String, reason: String) async throws -> AgentDispatchMutationResult {
    guard let tasks else { throw AgentDispatchStoreError.notFound }
    let actor = CoordinationStore.actor
    return try await afterSubmission(dispatchID) {
      try CoordinationStore.$actor.withValue(actor) {
        try tasks.abandon(dispatchID: dispatchID, reason: reason)
      }
    }
  }

  func afterSubmission<T: Sendable>(_ id: String, _ operation: @escaping @MainActor () throws -> T) async throws -> T {
    guard afterPaste[id] != nil else { return try operation() }
    return try await withCheckedThrowingContinuation { continuation in
      afterPaste[id]?.append {
        continuation.resume(with: Result { try operation() })
      }
    }
  }

  private func finishPaste(_ id: String) {
    // Commit before yielding the main actor to a task read triggered by Enter.
    for settle in afterPaste.removeValue(forKey: id) ?? [] { settle() }
  }

  init(store: CoordinationStore?, clock: any Clock<Duration> = ContinuousClock()) {
    self.store = store
    self.clock = clock
  }

  /// True while a message waits, and only then.
  var isRetrying: Bool { retry != nil }

  func messages(for target: String) -> [Message] {
    // A draft can hold the first line indefinitely. Reclaim settled pointers behind
    // it before checking order or capacity, without touching durable messages.
    queues[target]?.removeAll { [tasks] in $0.isTask && tasks?.isPendingTask($0.id, assignment: $0.assignment) != true }
    if queues[target]?.isEmpty == true {
      queues[target] = nil
      stopRetryingIfEmpty()
    }
    return queues[target] ?? []
  }

  func reason(for target: TabTarget) -> DeliveryQueueReason? {
    hasUnconfirmedInput(target) ? .unconfirmedInput : nil
  }

  func reason(forDispatch id: String, target: TabTarget) -> DeliveryQueueReason? {
    guard messages(for: target.pane.id).contains(where: { $0.isTask && $0.id == id }) else { return nil }
    return reason(for: target)
  }

  func holds(target: String) -> Bool {
    !messages(for: target).isEmpty
  }

  func isCurrent(_ message: Message) -> Bool {
    queues[message.target]?.first == message
      && (!message.isTask || tasks?.isPendingTask(message.id, assignment: message.assignment) == true)
  }

  func enqueue(_ message: Message) throws {
    guard messages(for: message.target).count < Self.capacityPerTarget else { throw EnqueueFailure.full }
    do {
      if !message.isTask { try store?.hold(message) }
    } catch {
      heldMessageLogger.warning("Could not store a held message.", error: error)
      throw EnqueueFailure.storage
    }
    queues[message.target, default: []].append(message)
    startRetrying()
  }

  /// The target's agent changed: try its messages now rather than at the next tick.
  func targetChanged(_ target: String) {
    guard holds(target: target) else { return }
    Task { await flush(target) }
  }

  func targetClosed(_ target: String) {
    drop(target, cause: Self.paneClosedCause)
  }

  /// At once, not at the next attempt: a new agent in the same pane must not get these lines.
  func targetAgentGone(_ target: String) {
    drop(target, cause: Self.agentGoneCause)
  }

  func flush(_ target: String) async {
    guard flushing.insert(target).inserted else { return }
    defer {
      flushing.remove(target)
      stopRetryingIfEmpty()
    }
    while let message = queues[target]?.first {
      if !isCurrent(message) {
        removeFirst(of: target)
        continue
      }
      // On failure settle the queue exit (including app.unconfirmed) before waking callers.
      defer { if message.isTask { finishPaste(message.id) } }
      let result = await attempt(message)
      // The pane closed during the attempt and took the queue with it.
      guard queues[target]?.first == message else { continue }
      switch result {
      case .hold:
        return
      case .delivered:
        removeFirst(of: target)
        remove(message, exit: .delivered)
      case .discard(let cause):
        heldMessageLogger.info("Dropped held message \(message.id) for pane \(target): \(cause)")
        removeFirst(of: target)
        remove(message, exit: .dropped(cause: cause))
      case .drop(let cause):
        drop(target, cause: cause)
        return
      }
    }
  }

  func flushAll() async {
    for target in queues.keys.sorted() {
      await flush(target)
    }
  }

  private func removeFirst(of target: String) {
    queues[target]?.removeFirst()
    if queues[target]?.isEmpty == true { queues[target] = nil }
  }

  private func drop(_ target: String, cause: String) {
    guard let dropped = queues.removeValue(forKey: target) else { return }
    heldMessageLogger.info("Dropped \(dropped.count) held message(s) for pane \(target): \(cause)")
    for message in dropped {
      remove(message, exit: .dropped(cause: cause))
    }
    stopRetryingIfEmpty()
  }

  private func remove(_ message: Message, exit: CoordinationStore.HeldMessageExit) {
    do {
      if message.isTask {
        if case .dropped(let cause) = exit, tasks?.isPendingTask(message.id, assignment: message.assignment) == true {
          tasks?.dropPointer(id: message.id, cause: cause)
        }
        return
      }
      try store?.removeHeldMessage(id: message.id, exit: exit)
    } catch {
      // The row cannot be delivered again: the next owner drops every held row when it opens.
      heldMessageLogger.warning("Could not remove a held message from the store.", error: error)
    }
  }

  private func startRetrying() {
    guard retry == nil else { return }
    retry = Task { [weak self, clock] in
      while !Task.isCancelled {
        do { try await clock.sleep(for: Self.retryInterval) } catch { return }
        guard let self else { return }
        await self.flushAll()
      }
    }
  }

  private func stopRetryingIfEmpty() {
    guard queues.isEmpty else { return }
    retry?.cancel()
    retry = nil
  }
}
