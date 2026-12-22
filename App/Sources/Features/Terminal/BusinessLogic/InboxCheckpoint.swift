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
      let environment = ProcessInfo.processInfo.environment
      guard let value = environment["PROWL_ACCEPTANCE_INBOX"],
        Bundle.main.bundleIdentifier?.hasPrefix("com.onevcat.prowl.acceptance.") == true,
        let path = environment["PROWL_STUB_ROOT"], path.hasPrefix("/")
      else { return nil }
      let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
      let parts = value.split(separator: ":")
      guard Bundle.main.bundleURL.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
        ProwlPaths.debugDataDirectory?.resolvingSymlinksInPath().path == root.appending(path: "data").path,
        parts.count == 2, let stage = Stage(rawValue: String(parts[0])), let count = Int(parts[1]), count > 0
      else { return nil }
      return InboxCheckpoint(stage, count: count)
    }
  }
#endif
