import Foundation

/// App-global guard against re-entrant close-confirmation alerts.
///
/// Close requests arrive from independent paths (TCA effects, Ghostty
/// callbacks, the tab bar, the CLI socket). While an alert is up, run loop
/// sources still fire, and main-actor jobs still run whenever the alert was
/// not entered from one (see `TerminalCloseConfirmationAlert`), so a late
/// request can try to present a second alert from inside the first one's run
/// loop. AppKit may answer that nested modal with an uncaught NSException
/// (SIGABRT, Sentry PROWL-MACOS-FP). While a confirmation is on screen, later
/// ones are dropped and treated as cancelled.
@MainActor
enum TerminalCloseConfirmationGate {
  private(set) static var isPresenting = false

  /// Runs `present` unless a confirmation is already showing.
  /// Returns `nil` when the gate is held; callers treat that as "cancelled".
  static func run<T>(_ present: () -> T) -> T? {
    guard !isPresenting else { return nil }
    isPresenting = true
    defer { isPresenting = false }
    return present()
  }

  /// The same guard for a confirmation that suspends its caller: the gate
  /// stays held until `present` returns.
  static func runSuspending<T>(_ present: () async -> T) async -> T? {
    guard !isPresenting else { return nil }
    isPresenting = true
    defer { isPresenting = false }
    return await present()
  }
}
