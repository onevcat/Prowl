import AppKit
import Testing

@testable import Prowl

/// The mechanism behind #1247: a modal run loop that a main-actor job enters
/// in place starves the main queue; entered from a run loop block it does not.
@MainActor
struct MainRunLoopBlockTests {
  @MainActor
  private final class Flags {
    var mainActorJobRan = false
    var mainQueueBlockRan = false
    var bothRan: Bool { mainActorJobRan && mainQueueBlockRan }
  }

  /// Schedules a main-actor job and a main-queue block, then spins the run
  /// loop in the mode `NSAlert.runModal()` uses until both ran or `limit` passed.
  private static func spinModalRunLoop(for limit: TimeInterval) -> Flags {
    let flags = Flags()
    Task { @MainActor in flags.mainActorJobRan = true }
    DispatchQueue.main.async { MainActor.assumeIsolated { flags.mainQueueBlockRan = true } }
    let deadline = Date(timeIntervalSinceNow: limit)
    while !flags.bothRan, Date() < deadline {
      RunLoop.current.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.01))
    }
    return flags
  }

  @Test func mainQueueKeepsDrainingWhileTheBodySpinsAModalRunLoop() async {
    let bothRan = await MainRunLoopBlock.run { Self.spinModalRunLoop(for: 5).bothRan }
    #expect(bothRan)
  }

  /// Guards the test above: if this starts failing, the main queue drains
  /// re-entrantly and `MainRunLoopBlock` is no longer needed.
  @Test func mainQueueIsStarvedWhenAMainActorJobSpinsTheModalRunLoopInPlace() {
    let flags = Self.spinModalRunLoop(for: 0.2)
    #expect(!flags.mainActorJobRan)
    #expect(!flags.mainQueueBlockRan)
  }

  @Test func returnsTheBodyResult() async {
    #expect(await MainRunLoopBlock.run { 42 } == 42)
  }
}
