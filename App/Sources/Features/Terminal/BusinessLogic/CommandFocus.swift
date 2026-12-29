import AppKit

/// A command can bring a pane to the front when nobody is there. Until the person acts in Prowl, a pane in view is not
/// one that the person looks at.
@MainActor
final class CommandFocus {
  private(set) var isUnattended = false
  private let center: NotificationCenter
  private var monitor: Any?
  private var resignation: (any NSObjectProtocol)?

  init(center: NotificationCenter = .default) { self.center = center }

  isolated deinit { stopWatching() }

  /// For `prowl focus` and `prowl open`.
  func commandShowedWindow() {
    guard !isUnattended else { return }
    isUnattended = true
    monitor = NSEvent.addLocalMonitorForEvents(
      matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
    ) { [weak self] event in
      self?.personActed()
      return event
    }
    // When the app comes to the front the next time, the person brought it there, or a new command says otherwise.
    resignation = center.addObserver(
      forName: NSApplication.didResignActiveNotification, object: nil, queue: nil
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.personActed() }
    }
  }

  func personActed() {
    isUnattended = false
    stopWatching()
  }

  private func stopWatching() {
    monitor.map(NSEvent.removeMonitor)
    resignation.map(center.removeObserver)
    monitor = nil
    resignation = nil
  }
}
