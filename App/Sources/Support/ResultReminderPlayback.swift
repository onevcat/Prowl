#if DEBUG
  import Foundation

  /// An acceptance run can move the clock of the result reminders one day ahead (docs-ai 103.050).
  @MainActor
  enum ResultReminderPlayback {
    static func start(_ list: NeedsYouList) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_REMINDERS"] == "1",
        let cue = PrivateAcceptanceCopy.root?.appending(path: "advance-day")
      else { return }
      let isAhead = { FileManager.default.fileExists(atPath: cue.path) }
      // A run after the cue starts with the later time, so only the first one moves.
      let offset = { isAhead() ? ResultReminder.limit : 0 }
      list.reminders.uptime = { ProcessInfo.processInfo.systemUptime + offset() }
      guard !isAhead() else { return }
      Task { [weak list] in
        while !isAhead() {
          guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
        }
        list?.refresh()
      }
    }
  }
#endif
