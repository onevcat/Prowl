import AppKit

/// The close-confirmation alert, and the two ways to run it.
@MainActor
enum TerminalCloseConfirmationAlert {
  struct Content: Equatable, Sendable {
    var messageText: String
    var informativeText: String
    var confirmButtonTitle: String
  }

  /// Runs the alert in place. Only for callers that AppKit invoked straight
  /// from the run loop (a click, a key event): see `confirmOutsideMainQueue`.
  static func confirm(_ content: Content) -> Bool {
    let alert = NSAlert()
    alert.messageText = content.messageText
    alert.informativeText = content.informativeText
    alert.alertStyle = .warning
    alert.addButton(withTitle: content.confirmButtonTitle)
    alert.addButton(withTitle: String(localized: "Cancel"))
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// Runs the alert for a caller that is itself a main-actor job (a `Task`, a
  /// TCA effect, the CLI socket) and suspends that caller until the user answers.
  ///
  /// The main dispatch queue does not drain re-entrantly. An alert run in place
  /// from such a job spins its modal run loop inside the queue's current drain,
  /// so until the user answers no other main-queue block or main-actor job
  /// runs: Remote Mirror connections and every other CLI request wait (#1247).
  /// Entered from a run loop block instead, the modal loop drains the queue as
  /// it does for a click.
  static func confirmOutsideMainQueue(_ content: Content) async -> Bool {
    await MainRunLoopBlock.run { confirm(content) }
  }
}

/// Runs synchronous main-thread work from a run loop block and suspends the
/// caller until it returns, so that a nested run loop inside `body` is not
/// nested in the caller's main-queue drain.
@MainActor
enum MainRunLoopBlock {
  static func run<T: Sendable>(_ body: @escaping @MainActor @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      RunLoop.main.perform(inModes: [.common]) {
        MainActor.assumeIsolated {
          continuation.resume(returning: body())
        }
      }
      CFRunLoopWakeUp(CFRunLoopGetMain())
    }
  }
}
