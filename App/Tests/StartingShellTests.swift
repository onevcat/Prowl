import Darwin
import Foundation
import Testing

@testable import Prowl

/// Each pane starts through the real `login`, as in Ghostty. A gate file holds the shell before
/// `exec`, so the tests do not depend on the time that a shell needs to start.
@Suite(.serialized)
nonisolated struct StartingShellTests {
  @Test func aStartingShellEndsBeforeTheTerminalCloses() throws {
    let pane = try LoginPane(waitingIn: "")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())

    StartingShell.hangUp([pane.foregroundGroup], timeout: .seconds(10))

    #expect(pane.hasEnded)
  }

  @Test func theHangupRepeatsUntilTheShellStopsIgnoringIt() throws {
    let pane = try LoginPane(waitingIn: "trap '' HUP; ", then: "trap - HUP; while :; do :; done")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())
    var reads = 0

    StartingShell.hangUp(
      [
        {
          reads += 1
          if reads == 5 { pane.openGate() }
          return pane.foregroundGroup()
        }
      ], timeout: .seconds(10))

    #expect(pane.hasEnded)
  }

  @Test func aPaneThatDidNotTakeItsTerminalYetIsNotSkipped() throws {
    let pane = try LoginPane(waitingIn: "")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())
    var reads = 0

    StartingShell.hangUp(
      [
        {
          reads += 1
          return reads < 5 ? nil : pane.foregroundGroup()
        }
      ], timeout: .seconds(10))

    #expect(pane.hasEnded)
  }

  @Test func aReadyShellGetsNoSignal() throws {
    let pane = try LoginPane(waitingIn: "")
    defer { pane.end() }
    pane.openGate()
    try #require(pane.waitUntil { pane.foregroundGroup().map { $0 != pane.login } ?? false })
    let shell = try #require(pane.foregroundGroup())

    StartingShell.hangUp([pane.foregroundGroup], timeout: .seconds(10))

    #expect(kill(shell, 0) == 0)
    #expect(!pane.hasEnded)
  }

  // Ghostty also runs the `command` of its config through `login`, in the same process group.
  @Test func aRunningCustomCommandGetsNoSignal() throws {
    let pane = try LoginPane(waitingIn: "", then: "exec /bin/sleep 60")
    defer { pane.end() }
    pane.openGate()
    try #require(
      pane.waitUntil {
        ProcessDetection.processGroupPIDs(pane.login).contains { pid in
          ProcessDetection.processBSDInfo(pid: pid).flatMap(ProcessDetection.comm) == "sleep"
        }
      })

    StartingShell.hangUp([pane.foregroundGroup], timeout: .seconds(10))

    #expect(!pane.hasEnded)
  }

  @Test func anOldSessionInTheLoginGroupGetsNoSignal() throws {
    let pane = try LoginPane(waitingIn: "")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())

    StartingShell.hangUp([pane.foregroundGroup], timeout: .seconds(10), maximumAge: 0)

    #expect(!pane.hasEnded)
  }

  @Test func theWaitEndsWhenAShellIgnoresTheHangup() throws {
    let pane = try LoginPane(waitingIn: "trap '' HUP; ")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())

    StartingShell.hangUp([pane.foregroundGroup], timeout: .milliseconds(50))

    #expect(!pane.hasEnded)
  }

  @Test func aLoginThatDidNotStartItsShellEndsAfterTheLimit() throws {
    let pane = try LoginPane.stoppedBeforeTheShell()
    defer { pane.end() }

    StartingShell.hangUp([pane.foregroundGroup], timeout: .milliseconds(50), killTimeout: .seconds(10))

    #expect(pane.hasEnded)
  }

  @Test func aLoginWithAShellInItsOwnGroupIsNotKilled() throws {
    // A shell makes its own group first and takes the terminal after that. Stay between the two.
    let pane = try LoginPane(
      waitingIn: "",
      then: "exec /usr/bin/perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash --norc -c ': > ready; read _ < gate'")
    defer { pane.end() }
    pane.openGate()
    try #require(pane.waitUntil { pane.hasFile("ready") })
    let shell = try #require(StartingShell.children(pane.login)?.first?.kp_proc.p_pid)
    defer { kill(shell, SIGKILL) }
    #expect(getpgid(shell) == shell)
    #expect(pane.foregroundGroup() == pane.login)
    #expect(StartingShell.processes(KERN_PROC_PGRP, pane.login).count == 1)
    // This `login` ends at the hangup, so stop it to reach the limit.
    try #require(pane.stopLogin())

    StartingShell.hangUp([pane.foregroundGroup], timeout: .milliseconds(50))

    #expect(!pane.hasEnded)
    #expect(kill(shell, 0) == 0)
  }

  // The hidden terminal of a mirrored pane runs its program without `login`.
  @Test func aProgramWithoutLoginIsNotKilled() throws {
    let pane = try LoginPane(waitingIn: "trap '' HUP; ", usesLogin: false)
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())
    #expect(StartingShell.processes(KERN_PROC_PGRP, pane.login).count == 1)

    StartingShell.hangUp([pane.foregroundGroup], timeout: .milliseconds(50))

    #expect(!pane.hasEnded)
  }

  @Test func onlyALoginThatThisProcessStartedCanBeKilled() throws {
    let pane = try LoginPane(waitingIn: "")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())
    let login = try #require(StartingShell.processes(KERN_PROC_PID, pane.login).first)
    let shell = try #require(StartingShell.children(pane.login)?.first)
    let this = try #require(StartingShell.processes(KERN_PROC_PID, getpid()).first)

    #expect(StartingShell.isOwnLogin(login))
    #expect(!StartingShell.isOwnLogin(shell))
    #expect(!StartingShell.isOwnLogin(this))
    // A `login` of another app: each terminal app starts it as its own child.
    #expect(!StartingShell.isOwnLogin(login, parent: getppid()))
    // An earlier `login` with the same process ID.
    var earlier = login
    earlier.kp_proc.p_un.__p_starttime.tv_sec -= 1
    #expect(!StartingShell.isOwnLogin(earlier))
  }

  @Test func aChildThatCannotBeDescribedIsNotReadAsNoChild() throws {
    let pane = try LoginPane(waitingIn: "")
    defer { pane.end() }
    try #require(pane.waitUntilTheShellWaits())

    #expect(StartingShell.children(pane.login)?.count == 1)
    #expect(StartingShell.children(pane.login, describe: { _ in nil }) == nil)
    #expect(StartingShell.children(getpid(), describe: { _ in nil }) == nil)
  }
}

/// A `login` session on its own terminal, with its output read as Ghostty does.
private nonisolated final class LoginPane: @unchecked Sendable {
  let login: pid_t
  private let folder: URL
  private let primary: Int32
  private let reader: DispatchSourceRead
  private let readerEnded = DispatchSemaphore(value: 0)
  private var isTerminalOpen = true

  /// A `login` that a stop signal holds before it starts the shell, as on a slow computer.
  static func stoppedBeforeTheShell() throws -> LoginPane {
    // `login` can start the shell before the signal arrives, so try again with a new one.
    for _ in 0..<20 {
      let pane = try LoginPane(waitingIn: "")
      let deadline = ContinuousClock.now + .seconds(5)
      while !pane.loginIgnoresTheHangup, ContinuousClock.now < deadline {}
      if pane.stopLogin(), StartingShell.processes(KERN_PROC_PGRP, pane.login).count == 1,
        pane.foregroundGroup() == pane.login
      {
        return pane
      }
      pane.end()
    }
    throw CocoaError(.executableLoad)
  }

  init(
    waitingIn prefix: String, then command: String = "exec -l /bin/zsh -f", usesLogin: Bool = true
  ) throws {
    folder = FileManager.default.temporaryDirectory.appending(path: "prowl-login-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(mkfifo(folder.appending(path: "gate").path, 0o600) == 0)
    // Only shell builtins, so that no other program is in the process group.
    let script = "\(prefix)cd '\(folder.path)'; : > waits; read _ < gate; \(command)"
    let shell = ["/bin/bash", "--noprofile", "--norc", "-c", script]
    let arguments = usesLogin ? ["/usr/bin/login", "-flp", NSUserName()] + shell : shell
    var argv = arguments.map { strdup($0) } + [nil]
    defer { for argument in argv { free(argument) } }
    // The tests run on a dispatch thread, which blocks most signals. A child inherits the mask.
    var noSignals = sigset_t()
    sigemptyset(&noSignals)
    var descriptor: Int32 = -1
    let child = argv.withUnsafeMutableBufferPointer { buffer in
      let child = forkpty(&descriptor, nil, nil, nil)
      if child == 0 {
        sigprocmask(SIG_SETMASK, &noSignals, nil)
        execv(buffer[0], buffer.baseAddress)
        _exit(127)
      }
      return child
    }
    try #require(child > 0)
    login = child
    primary = descriptor
    reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
    reader.setEventHandler { [reader] in
      var bytes = [UInt8](repeating: 0, count: 4096)
      if read(descriptor, &bytes, bytes.count) <= 0 { reader.cancel() }
    }
    reader.setCancelHandler { [readerEnded] in readerEnded.signal() }
    reader.resume()
  }

  /// Whether `login` and the shell ended. The test reaps `login` later, so a zombie does not count.
  var hasEnded: Bool {
    ProcessDetection.processGroupPIDs(login).allSatisfy { pid in
      var info = kinfo_proc()
      var size = MemoryLayout<kinfo_proc>.stride
      var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
      return sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) != 0 || size == 0
        || Int32(info.kp_proc.p_stat) == SZOMB
    }
  }

  func stopLogin() -> Bool {
    kill(login, SIGSTOP)
    return waitUntil {
      StartingShell.processes(KERN_PROC_PID, login).first.map { Int32($0.kp_proc.p_stat) == SSTOP } ?? false
    }
  }

  private var loginIgnoresTheHangup: Bool {
    let ignored = StartingShell.processes(KERN_PROC_PID, login).first?.kp_proc.p_sigignore ?? 0
    return ignored & (1 << (SIGHUP - 1)) != 0
  }

  func foregroundGroup() -> pid_t? {
    let group = tcgetpgrp(primary)
    return group > 0 ? group : nil
  }

  func waitUntil(_ condition: () -> Bool) -> Bool {
    let deadline = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < deadline {
      if condition() { return true }
      usleep(10_000)
    }
    return condition()
  }

  func waitUntilTheShellWaits() -> Bool {
    waitUntil { hasFile("waits") }
      && foregroundGroup() == login
  }

  func hasFile(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: folder.appending(path: name).path)
  }

  func openGate() {
    // The open fails until the shell reads the gate.
    var gate: Int32 = -1
    _ = waitUntil {
      gate = open(folder.appending(path: "gate").path, O_WRONLY | O_NONBLOCK)
      return gate >= 0
    }
    close(gate)
  }

  func closeTerminal() {
    guard isTerminalOpen else { return }
    isTerminalOpen = false
    reader.cancel()
    readerEnded.wait()
    close(primary)
  }

  func end() {
    // The interactive shell has its own group.
    if let group = isTerminalOpen ? foregroundGroup() : nil { killpg(group, SIGKILL) }
    killpg(login, SIGKILL)
    closeTerminal()
    waitpid(login, nil, 0)
    try? FileManager.default.removeItem(at: folder)
  }
}
