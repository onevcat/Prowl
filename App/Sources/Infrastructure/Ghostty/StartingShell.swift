import Darwin
import Foundation

/// Ends the shells that are still starting when the app quits.
///
/// At its start, zsh opens its terminal again. When the terminal closes before that, the open
/// never returns, and zsh and its `login` stay in the system. A shell that is ready has its own
/// process group and ends by itself when the terminal closes.
///
/// `login` ignores the hangup until it starts the shell. On a slow computer this can take longer
/// than the limit, and the shell then starts on a closed terminal. So after the limit, a `login`
/// without a child process is killed. A shell or another program is never killed.
nonisolated enum StartingShell {
  private struct Pane {
    let foregroundGroup: () -> pid_t?
    /// Nil until a process takes the terminal.
    var login: pid_t?
    /// The processes in the group of `login`.
    var members: [kinfo_proc] = []
  }

  /// `foregroundGroups` reads the foreground process group of each terminal with a live process,
  /// or nil when the process did not take the terminal yet. The terminals must stay open during
  /// this call.
  static func hangUp(
    _ foregroundGroups: [() -> pid_t?],
    timeout: Duration = .milliseconds(500),
    killTimeout: Duration = .milliseconds(100),
    maximumAge: TimeInterval = 5
  ) {
    var panes = foregroundGroups.map { Pane(foregroundGroup: $0) }
    let limit = ContinuousClock.now + timeout
    var killLimit: ContinuousClock.Instant?
    while true {
      panes = panes.compactMap { pane in
        var pane = pane
        let current = pane.foregroundGroup()
        guard let leader = pane.login ?? current else { return pane }
        if let current, current != leader { return nil }
        guard pane.login != nil || isStarting(leader, maximumAge: maximumAge) else { return nil }
        pane.login = leader
        pane.members = processes(KERN_PROC_PGRP, leader)
        return pane.members.isEmpty || pane.members.contains { isProgram($0, leader: leader) } ? nil : pane
      }
      guard !panes.isEmpty else { return }
      let now = ContinuousClock.now
      if killLimit == nil, now >= limit {
        ghosttyLogger.warning("[Quit] Still starting after \(timeout): \(summary(panes))")
        // Count from here: on a slow computer this pass can be late, and one kill must follow.
        killLimit = now + killTimeout
      }
      if let killLimit, now >= killLimit {
        ghosttyLogger.warning("[Quit] Not ended: \(summary(panes))")
        return
      }
      for pane in panes {
        guard let login = pane.login else { continue }
        // A shell moves to its own process group before it takes the terminal, so look for children
        // and not only at the group. `login` can still start the shell just before the kill. The
        // next passes hang up that shell.
        if killLimit != nil, pane.members.map(\.kp_proc.p_pid) == [login], isOwnLogin(login),
          children(login)?.isEmpty == true
        {
          kill(login, SIGKILL)
        }
        // `login` ignores the signal until it starts the shell, so send it again.
        killpg(login, SIGHUP)
      }
      usleep(10_000)
    }
  }

  /// Whether `pid` is a `login` that `parent` started. A process ID that the system used again is not.
  static func isOwnLogin(_ pid: pid_t, parent: pid_t = getpid()) -> Bool {
    guard processes(KERN_PROC_PID, pid).first?.kp_eproc.e_ppid == parent else { return false }
    var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
    let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
    return length > 0 && String(bytes: path.prefix(length), encoding: .utf8) == "/usr/bin/login"
  }

  /// The child processes that did not exit, in any process group, or nil when the system cannot list them.
  static func children(_ pid: pid_t) -> [kinfo_proc]? {
    var pids = [pid_t](repeating: 0, count: 64)
    // The call returns 0 for no children and also for an error.
    errno = 0
    let count = Int(proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
    guard errno == 0, count >= 0 else { return nil }
    return pids.prefix(count).flatMap { processes(KERN_PROC_PID, $0) }
  }

  /// The name and the process ID of each process, without arguments, by pane.
  private static func summary(_ panes: [Pane]) -> String {
    panes.map { pane in
      guard let login = pane.login else { return "no terminal" }
      let others = (children(login) ?? []).filter { child in
        !pane.members.contains { $0.kp_proc.p_pid == child.kp_proc.p_pid }
      }
      return (pane.members + others).map { "\(name($0))(\($0.kp_proc.p_pid))" }.joined(separator: " ")
    }.joined(separator: ", ")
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
    let name = name(info)
    return name != "login" && !MirrorShellPrompt.shells.contains(name)
  }

  private static func name(_ info: kinfo_proc) -> String {
    withUnsafeBytes(of: info.kp_proc.p_comm) { bytes in
      String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) ?? ""
    }
  }

  /// The processes that did not exit. `proc_pidinfo` cannot read `login`, which runs as root.
  static func processes(_ selector: Int32, _ id: pid_t) -> [kinfo_proc] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, selector, id]
    // A pane that starts has only a few processes. Do not ask for the size first, as it can change.
    var infos = [kinfo_proc](repeating: kinfo_proc(), count: 64)
    var size = infos.count * MemoryLayout<kinfo_proc>.stride
    let result = sysctl(&mib, u_int(mib.count), &infos, &size, nil, 0)
    guard result == 0 || errno == ENOMEM else { return [] }
    return infos.prefix(size / MemoryLayout<kinfo_proc>.stride).filter { Int32($0.kp_proc.p_stat) != SZOMB }
  }
}
