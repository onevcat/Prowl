import Darwin
import Foundation

/// Ends the shells that are still starting when the app quits.
///
/// At its start, zsh opens its terminal again. When the terminal closes before that, the open
/// never returns, and zsh and its `login` stay in the system. A shell that is ready has its own
/// process group and ends by itself when the terminal closes.
nonisolated enum StartingShell {
  /// `foregroundGroups` reads the foreground process group of each terminal with a live process,
  /// or nil when the process did not take the terminal yet. The terminals must stay open during
  /// this call.
  static func hangUp(
    _ foregroundGroups: [() -> pid_t?],
    timeout: Duration = .milliseconds(500),
    maximumAge: TimeInterval = 5
  ) {
    var panes = foregroundGroups.map { (login: pid_t?.none, group: $0) }
    let deadline = ContinuousClock.now + timeout
    while true {
      panes = panes.compactMap { login, group in
        let current = group()
        guard let leader = login ?? current else { return (nil, group) }
        if let current, current != leader { return nil }
        guard login != nil || isStarting(leader, maximumAge: maximumAge) else { return nil }
        let members = processes(KERN_PROC_PGRP, leader)
        return members.isEmpty || members.contains { isProgram($0, leader: leader) } ? nil : (leader, group)
      }
      guard !panes.isEmpty else { return }
      guard ContinuousClock.now < deadline else {
        ghosttyLogger.warning("[Quit] \(panes.count) pane(s) still start after \(timeout)")
        return
      }
      // `login` ignores the signal until it starts the shell, so send it again.
      for login in panes.compactMap(\.login) { killpg(login, SIGHUP) }
      usleep(10_000)
    }
  }

  /// Whether the shell did not take the terminal from the session leader yet. A shell script that
  /// a custom command runs never does, so only a new session counts.
  private static func isStarting(_ leader: pid_t, maximumAge: TimeInterval) -> Bool {
    guard getsid(leader) == leader, let info = processes(KERN_PROC_PID, leader).first else { return false }
    let start = info.kp_proc.p_un.__p_starttime
    let seconds = TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000
    return Date.now.timeIntervalSince1970 - seconds < maximumAge
  }

  /// Whether `login` runs the program of a custom command, and not a shell. Such a program ends as
  /// before, when its terminal closes. A new process has the name of its parent until `exec`.
  private static func isProgram(_ info: kinfo_proc, leader: pid_t) -> Bool {
    guard info.kp_proc.p_pid != leader else { return false }
    let name = withUnsafeBytes(of: info.kp_proc.p_comm) { bytes in
      String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) ?? ""
    }
    return name != "login" && !MirrorShellPrompt.shells.contains(name)
  }

  /// The processes that did not exit. `proc_pidinfo` cannot read `login`, which runs as root.
  private static func processes(_ selector: Int32, _ id: pid_t) -> [kinfo_proc] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, selector, id]
    // A pane that starts has only a few processes. Do not ask for the size first, as it can change.
    var infos = [kinfo_proc](repeating: kinfo_proc(), count: 64)
    var size = infos.count * MemoryLayout<kinfo_proc>.stride
    let result = sysctl(&mib, u_int(mib.count), &infos, &size, nil, 0)
    guard result == 0 || errno == ENOMEM else { return [] }
    return infos.prefix(size / MemoryLayout<kinfo_proc>.stride).filter { Int32($0.kp_proc.p_stat) != SZOMB }
  }
}
