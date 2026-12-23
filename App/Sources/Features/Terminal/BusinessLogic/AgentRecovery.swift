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

  var tasks: [Message] { pointers.filter(\.isTask) }
  var inbox: [Message] { pointers.filter { $0.recipient != nil } }

  /// Count each task and each batch once, including when both share an Enter.
  var eventCount: Int {
    let count = tasks.count + (inbox.isEmpty ? 0 : 1)
    return count == 0 && !obligations.isEmpty ? 1 : count
  }

  func current(
    store: CoordinationStore, dispatches: AgentDispatchStore?, hasBackgroundWork: Bool
  ) throws -> Self {
    let unread = Set(try store.unreadInbox(for: owner, forDelivery: true).map(\.id))
    let valid = pointers.filter { pointer in
      if pointer.isTask {
        return dispatches?.isPendingTask(pointer.id, assignment: pointer.assignment) == true
      }
      return unread.contains(pointer.id)
    }
    let owed = try store.obligations(of: owner, hasBackgroundWork: hasBackgroundWork).filter { item in
      !item.isExcused
        && obligations.contains {
          $0.record == item.record && $0.version == item.version && $0.kind == item.kind
        }
    }
    return Self(owner: owner, pointers: valid, obligations: owed)
  }

  func line(silent: [Message]) -> String? {
    var parts = tasks.map(\.text)
    let reads = (inbox + silent).map(\.id)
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
    guard !parts.isEmpty || !inbox.isEmpty || !digest.isEmpty else { return nil }
    if !reads.isEmpty { parts.append(InboxPointer.line(reads)) }
    if !digest.isEmpty { parts.append("[Prowl] Still open: " + digest.joined(separator: " ")) }
    return parts.joined(separator: " ")
  }
}
