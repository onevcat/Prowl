#if DEBUG
  import Foundation

  /// ⌘W and ⌘⇧T need the foreground. The private copy of the acceptance closes a pane and undoes the last close from a
  /// cue file instead. A CLI command does not exist: an undo is an act of the person.
  @MainActor
  enum UndoClosePlayback {
    static func start(_ manager: WorktreeTerminalManager) {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_UNDO_CLOSE"] == "1",
        let root = PrivateAcceptanceCopy.root
      else { return }
      // It has the ID of the pane to close, or nothing for an undo.
      let cue = root.appending(path: "undo-close.txt")
      let result = root.appending(path: "undo-close-result.txt")
      Task {
        do {
          while true {
            try await Task.sleep(for: .milliseconds(100))
            guard let text = try? String(contentsOf: cue, encoding: .utf8) else { continue }
            try FileManager.default.removeItem(at: cue)
            let isDone =
              if let pane = UUID(uuidString: text) {
                manager.allWorktreeStates.contains { $0.closeSurface(id: pane, confirmation: .skip) }
              } else {
                manager.undoClose()
              }
            try Data("\(isDone)".utf8).write(to: result, options: .atomic)
          }
        } catch {
          appLogger.warning("Cannot play the undo of a close.", error: error)
        }
      }
    }
  }
#endif
