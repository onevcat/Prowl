import Foundation
import ProwlCLIShared

/// One recovery is one input. Keep the original versions, never a saved copy of the
/// rendered digest. An item can be read and still require a decision or an answer.
@MainActor
struct AgentRecovery: Equatable {
  typealias Message = CoordinationStore.HeldMessage

  let owner: String
  let pointers: [Message]
  let obligations: [Obligation]
  let interrupted: [CoordinationStore.InterruptedTask]

  var tasks: [Message] { pointers.filter(\.isTask) }
  var inbox: [Message] { pointers.filter { $0.recipient != nil } }

  /// Count each task and each batch once, including when both share an Enter.
  var eventCount: Int {
    let count = tasks.count + (inbox.isEmpty ? 0 : 1)
    if count > 0 { return count }
    let needsGiver = interrupted.contains { $0.startingMember == nil }
    return needsGiver || obligations.contains(where: { $0.kind != .held }) ? 1 : 0
  }

  func pendingAssignments(in dispatches: AgentDispatchStore?) -> Self {
    let valid = pointers.filter {
      !$0.isTask || dispatches?.isPendingTask($0.id, assignment: $0.assignment) == true
    }
    return Self(owner: owner, pointers: valid, obligations: obligations, interrupted: interrupted)
  }

  func current(
    store: CoordinationStore, hasBackgroundWork: Bool, isResuming: (String) -> Bool = { _ in false }
  ) throws -> Self {
    let unread = Set(try store.unreadInbox(for: owner, forDelivery: true).map(\.id))
    let valid = pointers.filter { $0.isTask || unread.contains($0.id) }
    let owed = try store.obligations(of: owner, hasBackgroundWork: hasBackgroundWork).filter { item in
      !item.isExcused
        && obligations.contains {
          $0.record == item.record && $0.version == item.version && $0.kind == item.kind
        }
    }
    // The holder of a task can start or end between the two reads.
    let ids = Set(interrupted.map(\.id))
    let remaining =
      ids.isEmpty
      ? [] : try store.interruptedTasks(givenBy: owner, isResuming: isResuming).filter { ids.contains($0.id) }
    return Self(owner: owner, pointers: valid, obligations: owed, interrupted: remaining)
  }

  func recordDrop(in store: CoordinationStore, cause: String) throws {
    let count = eventCount
    guard count > 0 else { return }
    try store.database.transaction {
      for _ in 0..<count { try store.event("agent.redelivery_dropped", id: owner, actor: cause) }
    }
  }

  private static let continuation =
    "[Prowl] This work was interrupted. Look at the parts that exist, and then continue."

  /// A message can change the work of a member of a Mission, so it reads its messages before its tasks. An agent that
  /// gets them after a task does the task and forgets them. Other agents keep the order of the released version.
  func line(silent: [Message], isMember: Bool) -> String? {
    let reads = (inbox + silent).map(\.id)
    var parts = tasks.map(\.text)
    if isMember, !parts.isEmpty { parts.append(Self.continuation) }
    var digest: [String] = []
    for item in obligations {
      switch item.kind {
      case .question:
        // The question's ID is also its original inbox item's ID.
        let command = reads.contains(item.record) ? "" : ". Run prowl inbox read \(item.record)"
        digest.append("Answer question \(item.record)\(command).")
      case .submission:
        let version = item.version.split(separator: ".")
        guard let assignment = version.first, let submission = version.last else { continue }
        digest.append(
          "Decide task \(item.record) (assignment \(assignment), submission \(submission)). "
            + "Run prowl task read \(item.record).")
      case .held:
        // Every recovered assignment already has its own pointer. A newer return or
        // move has a separate delivery and must not wake the agent a second time.
        continue
      }
    }
    let waiting = interrupted.filter { $0.startingMember == nil }
    for task in waiting {
      let holder = task.member.map { ", member " + $0 } ?? task.agentID.map { ", agent " + $0 } ?? ""
      digest.append(
        "Interrupted task \(task.id) (assignment \(task.assignment)\(holder)). Run prowl task read \(task.id)."
          + (task.resumeCommand.map { " Its member is gone. To continue the task, run \($0)." } ?? ""))
    }
    // An agent cannot resume a member of a Mission with the command for other agents.
    let isMixed = waiting.contains { $0.resumeCommand != nil }
    if waiting.contains(where: { $0.resumeCommand == nil }) {
      digest.append(
        "For \(isMixed ? "other " : "")interrupted tasks you assigned, do not wait for a result. "
          + "Run prowl agents --gone. Check for work still running. If authorized, resume the agent or move the task. "
          + "Ask before resuming an agent whose pane the user closed.")
    }
    // The lead can start before its members. Without this text, it saw their tasks as interrupted and gave the work
    // again. The text is no reason for a line of its own.
    if !parts.isEmpty || !reads.isEmpty || !digest.isEmpty {
      digest += interrupted.compactMap { task in
        task.startingMember.map {
          "Task \(task.id) needs nothing from you: \($0) starts again and continues it. Do not give this work again."
        }
      }
    }
    guard !parts.isEmpty || !inbox.isEmpty || !digest.isEmpty else { return nil }
    if !reads.isEmpty {
      let index = isMember ? 0 : parts.count
      let isLast = index == parts.count && digest.isEmpty
      parts.insert(InboxPointer.line(reads) + (isLast ? "" : "."), at: index)
    }
    if !digest.isEmpty { parts.append("[Prowl] Still open: " + digest.joined(separator: " ")) }
    return parts.joined(separator: " ")
  }
}

extension AgentRecovery {
  /// A parent can have work from several children in the same digest. Keep the versions on hold,
  /// not a rendered line: the person may decide one of them before delivery resumes.
  func splitForDelivery(in store: CoordinationStore) throws -> (ready: Self, held: Self?) {
    guard !store.pauses.isEmpty else { return (self, nil) }
    func split<T>(_ entries: [T], held: (T) throws -> Bool) rethrows -> ([T], [T]) {
      var ready: [T] = []
      var waiting: [T] = []
      for entry in entries {
        if try held(entry) { waiting.append(entry) } else { ready.append(entry) }
      }
      return (ready, waiting)
    }
    let (lines, later) = try split(pointers) {
      try $0.isTask ? store.holdsTask($0.id) : store.holdsInbox($0.id, for: owner)
    }
    let (owed, deferred) = try split(obligations) { try store.holdsObligation($0, for: owner) }
    let (lost, waiting) = try split(interrupted) { try store.holdsTask($0.id) }
    let ready = Self(owner: owner, pointers: lines, obligations: owed, interrupted: lost)
    let held = Self(owner: owner, pointers: later, obligations: deferred, interrupted: waiting)
    return (ready, held.eventCount == 0 ? nil : held)
  }
}
