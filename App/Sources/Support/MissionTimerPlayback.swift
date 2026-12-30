#if DEBUG
  import Foundation

  /// The private timers fixture can advance only this clock, and only by the steps below.
  @MainActor
  enum MissionTimerPlayback {
    static func start(_ list: MissionList) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_TIMERS"] == "1",
        let root = PrivateAcceptanceCopy.root
      else { return }
      let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
      var seconds: TimeInterval = 0
      list.timers.now = { .init(date: start.addingTimeInterval(seconds), uptime: seconds) }
      list.start(offersCloseNotices: true)
      Task {
        let running = root.appending(path: "running-team")
        while !FileManager.default.fileExists(atPath: running.path) {
          guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
        }
        seconds = 4 * MissionCloseTimer.day
        list.refresh()
        guard let row = list.rows?.first, row.closeNotice == nil, list.timers.due.isEmpty,
          list.timers.wakeIn == nil
        else { return }
        let acceptedAt = start.addingTimeInterval(seconds)
        FileManager.default.createFile(atPath: root.appending(path: "logs/no-timer").path, contents: nil)
        let cue = root.appending(path: "advance-timers")
        while !FileManager.default.fileExists(atPath: cue.path) {
          guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
        }
        guard let id = list.rows?.first?.id, list.rows?.count == 1 else { return }
        var trace: [String] = []
        @MainActor func read(at offset: TimeInterval) {
          seconds = 4 * MissionCloseTimer.day + offset
          list.refresh()
          if let notice = list.rows?.first?.closeNotice {
            trace.append(
              list.timers.due.contains(id) ? "due" : "notice \(Int(notice.closeAt.timeIntervalSince(acceptedAt)))")
          } else {
            trace.append("quiet")
          }
        }
        read(at: 172_799)
        read(at: 172_800)
        guard let notice = list.rows?.first?.closeNotice else { return }
        seconds += 60
        guard list.keepOpen(id, notice: notice) == .postponed else { return }
        read(at: 259_200)
        read(at: 345_660)
        read(at: 432_059)
        read(at: 432_060)
        guard let kept = await retryNotice(in: list, id: id) else { return }
        do {
          try trace.joined(separator: "\n").write(
            to: root.appending(path: "logs/timers"), atomically: true, encoding: .utf8)
        } catch {
          appLogger.warning("Could not save the close timer trace.", error: error)
          return
        }
        let retry = root.appending(path: "retry-timers")
        while !FileManager.default.fileExists(atPath: retry.path) {
          guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
        }
        read(at: 518_459)
        guard list.timers.due.isEmpty, list.rows?.first?.closeNotice == kept else { return }
        read(at: 518_460)
      }
    }

    // Observe the production commit callback. A manual refresh here would hide a missing wake.
    private static func retryNotice(in list: MissionList, id: String) async -> MissionCloseNotice? {
      await list.idleClose?.checks[id]?.value
      for _ in 0..<50 {
        if let notice = list.rows?.first?.closeNotice, notice.blockedReason == MissionIdleHold.noRemote.text,
          list.timers.wakeIn == MissionCloseTimer.day, !list.timers.due.contains(id)
        {
          return notice
        }
        guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return nil }
      }
      return nil
    }
  }
#endif
