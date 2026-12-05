import ConcurrencyExtras
import Foundation

/// Tells who asked for a background add when the add has saved, also when that caller
/// stopped waiting (docs-ai 099 C1b). The Mirror Host shows each project that a paired device
/// added from here: a caller that waits can time out before a slow save ends, and the
/// change of the saved list must still show on the Mac, once.
nonisolated enum BackgroundRepositoryAddEvents {
  typealias Listener = @Sendable ([RepositoryAddOutcome]) -> Void

  private static let listeners = LockIsolated<[UUID: Listener]>([:])

  /// Calls `listener` once, with the outcomes of the add with `requestID`.
  static func listen(to requestID: UUID, _ listener: @escaping Listener) {
    listeners.withValue { $0[requestID] = listener }
  }

  /// The add with `requestID` saved; called by the add itself.
  static func saved(_ requestID: UUID, outcomes: [RepositoryAddOutcome]) {
    let listener = listeners.withValue { $0.removeValue(forKey: requestID) }
    listener?(outcomes)
  }
}

/// The receiver of the remote changes of the command that runs now: set by the Mirror Host for
/// the command of a paired device, absent for the local CLI.
nonisolated enum RemoteChangeReceiver {
  @TaskLocal static var current: (@Sendable (MirrorRemoteChange) -> Void)?
}
