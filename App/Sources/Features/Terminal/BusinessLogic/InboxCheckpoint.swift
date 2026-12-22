#if DEBUG
  import Foundation

  /// Pause pointer delivery at a specific boundary until the private app quits.
  /// A separate launch can then exercise recovery with the same stub session.
  @MainActor
  final class InboxCheckpoint {
    enum Stage: String {
      case queued, pasted, submitted, delivered, restore
    }

    let stage: Stage
    private var remaining: Int
    private(set) var paused = false

    init(_ stage: Stage, count: Int = 1) {
      self.stage = stage
      self.remaining = count
    }

    func reached(_ stage: Stage) {
      guard self.stage == stage, !paused else { return }
      remaining -= 1
      paused = remaining == 0
    }

    static func privateInstance() -> InboxCheckpoint? {
      guard let value = ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_INBOX"], PrivateAcceptanceCopy.root != nil
      else { return nil }
      let parts = value.split(separator: ":")
      guard parts.count == 2, let stage = Stage(rawValue: String(parts[0])), let count = Int(parts[1]), count > 0
      else { return nil }
      return InboxCheckpoint(stage, count: count)
    }
  }
#endif
