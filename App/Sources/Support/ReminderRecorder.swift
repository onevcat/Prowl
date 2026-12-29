#if DEBUG
  import Foundation

  /// Records the notifications and the reminder counts of an acceptance run (docs-ai 103.039). No command shows them.
  @MainActor
  final class ReminderRecorder {
    private struct Entry: Encodable {
      var pane: UUID?
      /// The title, or the body of a notification with no title. An item in Needs You has no pane here.
      var text: String?
      var unread: Int?
      var dock: Int?
    }

    static let shared = privateInstance()
    private let file: URL

    private init(file: URL) { self.file = file }

    private static func privateInstance() -> ReminderRecorder? {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_REMINDERS"] == "1",
        let root = PrivateAcceptanceCopy.root
      else { return nil }
      return ReminderRecorder(file: root.appending(path: "reminders.jsonl"))
    }

    func record(_ event: TerminalClient.Event) {
      switch event {
      case .notificationReceived(_, let surfaceID, let title, let body, _):
        append(.init(pane: surfaceID, text: title.isEmpty ? body : title))
      case .needsYouChanged(_, let new):
        for item in new { append(.init(text: item.title)) }
      case .notificationIndicatorChanged(let count, let dockCount): append(.init(unread: count, dock: dockCount))
      default: break
      }
    }

    private func append(_ entry: Entry) {
      do {
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: JSONEncoder().encode(entry) + Data("\n".utf8))
      } catch {
        // A run with a gap must not pass.
        try? FileManager.default.removeItem(at: file)
        fatalError("Could not record a reminder: \(error)")
      }
    }
  }
#endif
