import Darwin
import Foundation

nonisolated struct ForegroundProcess: Equatable, Sendable {
  let ref: ProcessRef
  /// The parent's pid in the namespace of `ref`. It relates members of one job only.
  let parentPID: Int32?
  let name: String
  let argv0: String?
  let cmdline: String?
  let arguments: [String]?

  nonisolated init(
    ref: ProcessRef,
    parentPID: Int32? = nil,
    name: String,
    argv0: String?,
    cmdline: String?,
    arguments: [String]? = nil
  ) {
    self.ref = ref
    self.parentPID = parentPID
    self.name = name
    self.argv0 = argv0
    self.cmdline = cmdline
    self.arguments = arguments
  }

  nonisolated init(
    pid: pid_t,
    parentProcessID: pid_t? = nil,
    name: String,
    argv0: String?,
    cmdline: String?,
    arguments: [String]? = nil
  ) {
    self.init(
      ref: .local(pid), parentPID: parentProcessID, name: name, argv0: argv0, cmdline: cmdline,
      arguments: arguments)
  }
}

nonisolated struct ForegroundJob: Equatable, Sendable {
  let processGroupID: pid_t
  let processes: [ForegroundProcess]
  /// Descendants of a job member that runs agents outside the job (see
  /// `AgentLauncher`), in breadth-first order so the shallowest is first. They are
  /// deliberately kept out of `processes`: the job is still what the kernel says it
  /// is, so everything that reasons about the job itself — the pane's foreground
  /// `ssh`, remote binding, the Codex daemon guard — is unaffected. Only agent
  /// identification looks here, and only after the job itself named no agent.
  let hosted: [ForegroundProcess]

  nonisolated init(processGroupID: pid_t, processes: [ForegroundProcess], hosted: [ForegroundProcess] = []) {
    self.processGroupID = processGroupID
    self.processes = processes
    self.hosted = hosted
  }

  func containsOnly(_ caller: LocalProcessGeneration) -> Bool {
    processGroupID == caller.pid && processes.count == 1 && processes.first?.ref == .local(caller.pid)
      && hosted.isEmpty && caller.isRunning
  }

  /// Every process this job can speak for, the job's own members first.
  nonisolated var allProcesses: [ForegroundProcess] { processes + hosted }

  /// The job member the shell launched on behalf of `process`: its topmost ancestor
  /// that is still part of this job. A runtime that forks an engine child
  /// (Droid's `droid exec`) moves the identified process while this stays put, and a
  /// launcher-hosted engine resolves through its out-of-job ancestors to the
  /// launcher the shell actually started.
  nonisolated func launchProcess(of process: ProcessRef) -> ProcessRef {
    let candidates = allProcesses
    var current = process
    var hops = 0
    while hops < candidates.count,
      let parent = candidates.first(where: { $0.ref == current })?.parentPID,
      let parentProcess = candidates.first(where: { $0.ref.namespacePID == parent })
    {
      current = parentProcess.ref
      hops += 1
    }
    return current
  }
}

actor AgentProcessProbe {
  static let shared = AgentProcessProbe()

  private struct CachedJob {
    let capturedAt: Date
    let job: ForegroundJob?
  }

  private let cacheLifetime: TimeInterval
  private var jobsByProcessGroupID: [pid_t: CachedJob] = [:]

  init(cacheLifetime: TimeInterval = 0.75) {
    self.cacheLifetime = cacheLifetime
  }

  /// `bypassingCache` samples the process group again even inside the cache lifetime:
  /// after a `COMMAND_FINISHED` a cached hit or miss could neither confirm nor deny
  /// the exit (docs-ai 079). The fresh result replaces the cache entry.
  func foregroundJob(processGroupID: pid_t?, childPID: pid_t?, bypassingCache: Bool = false) -> ForegroundJob? {
    let resolvedProcessGroupID: pid_t?
    if let processGroupID, processGroupID > 0 {
      resolvedProcessGroupID = processGroupID
    } else if let childPID, childPID > 0 {
      resolvedProcessGroupID = ProcessDetection.foregroundProcessGroupID(pid: childPID)
    } else {
      resolvedProcessGroupID = nil
    }

    guard let resolvedProcessGroupID else { return nil }
    return cachedForegroundJob(processGroupID: resolvedProcessGroupID, now: Date(), bypassingCache: bypassingCache)
  }

  private func cachedForegroundJob(processGroupID: pid_t, now: Date, bypassingCache: Bool) -> ForegroundJob? {
    if !bypassingCache, let cached = jobsByProcessGroupID[processGroupID],
      now.timeIntervalSince(cached.capturedAt) < cacheLifetime
    {
      return cached.job
    }

    let job = ProcessDetection.foregroundJob(processGroupID: processGroupID)
    jobsByProcessGroupID[processGroupID] = CachedJob(capturedAt: now, job: job)
    removeExpiredJobs(now: now)
    return job
  }

  private func removeExpiredJobs(now: Date) {
    guard jobsByProcessGroupID.count > 64 else { return }
    jobsByProcessGroupID = jobsByProcessGroupID.filter { _, cached in
      now.timeIntervalSince(cached.capturedAt) < cacheLifetime
    }
  }
}

/// A process's writable open files. `failures` holds the `errno` of each vnode descriptor
/// whose path could not be read (`EILSEQ` for a path that does not decode); callers decide
/// what an unreadable descriptor means for them.
nonisolated struct OpenFileInventory: Sendable, Equatable {
  var paths: [String]
  var failures: [Int32]
  /// The process has more descriptors than one listing returns.
  var isTruncated = false

  var isComplete: Bool { failures.isEmpty && !isTruncated }
}

nonisolated enum ProcessDetection {
  static func foregroundJob(childPID: pid_t) -> ForegroundJob? {
    guard childPID > 0, let processGroupID = foregroundProcessGroupID(pid: childPID) else {
      return nil
    }
    return foregroundJob(processGroupID: processGroupID)
  }

  static func foregroundJob(processGroupID: pid_t) -> ForegroundJob? {
    guard processGroupID > 0 else { return nil }
    let processes = processGroupPIDs(processGroupID).compactMap(describeProcess)

    guard !processes.isEmpty else { return nil }
    return ForegroundJob(
      processGroupID: processGroupID,
      processes: processes,
      hosted: hostedProcesses(of: processes)
    )
  }

  /// How the walk reads the process tree. The live implementations are the defaults;
  /// tests inject a tree so the traversal rules can be checked without one.
  struct HostedWalkSource: Sendable {
    var children: @Sendable (pid_t) -> [pid_t]
    var describe: @Sendable (pid_t) -> ForegroundProcess?

    static let live = HostedWalkSource(children: childPIDs, describe: describeProcess)
  }

  private static func describeProcess(pid: pid_t) -> ForegroundProcess? {
    guard pid > 0,
      let info = processBSDInfo(pid: pid),
      let name = comm(from: info)
    else {
      return nil
    }
    let argv = processArguments(pid: pid)
    return ForegroundProcess(
      pid: pid,
      parentProcessID: pid_t(info.pbi_ppid),
      name: name,
      argv0: argv?.first.flatMap(basename),
      cmdline: argv?.joined(separator: " "),
      arguments: argv
    )
  }

  /// Breadth-first descendants of the job members that run agents outside the job
  /// (`AgentLauncher`), shallowest first, excluding anything already in the job.
  ///
  /// Only such a launcher is expanded, so an ordinary pane pays one path check per job
  /// member and walks nothing. `PROC_PPID_ONLY` lists one process's children directly,
  /// which keeps one probe of a live Happy tree at about 0.13 ms — comfortably inside
  /// the detection cadence, and cached like the rest of the job.
  ///
  /// The walk knows nothing about agents: it cannot stop at the first one it finds,
  /// because a wrapped runtime's real engine is the *child* of the script that names
  /// it (`codex` is a node script that spawns a native binary). Identification sorts
  /// that out; the depth and count limits are what bound the cost.
  static func hostedProcesses(
    of processes: [ForegroundProcess],
    source: HostedWalkSource = .live
  ) -> [ForegroundProcess] {
    var frontier = processes.filter(AgentLauncher.hostsAgentsOutsideJob).compactMap(\.ref.localPID)
    guard !frontier.isEmpty else { return [] }
    var seen = Set(processes.compactMap(\.ref.localPID))
    var hosted: [ForegroundProcess] = []
    var depth = 0
    while !frontier.isEmpty, depth < hostedWalkDepthLimit, hosted.count < hostedWalkCountLimit {
      depth += 1
      var next: [pid_t] = []
      for parent in frontier {
        guard hosted.count < hostedWalkCountLimit else { break }
        for child in source.children(parent) where seen.insert(child).inserted {
          guard hosted.count < hostedWalkCountLimit else { break }
          guard let process = source.describe(child) else { continue }
          hosted.append(process)
          next.append(child)
        }
      }
      frontier = next
    }
    return hosted
  }

  /// Happy reaches its engine in two levels; the depth leaves room for a launcher
  /// that nests more shims. The count bounds a wide tree. Together they stop a
  /// pathological or adversarial tree from turning one poll into an unbounded walk,
  /// which the stop-at-the-engine rule alone cannot: a branch that never reaches an
  /// agent would otherwise be walked to its leaves.
  static let hostedWalkDepthLimit = 4
  static let hostedWalkCountLimit = 64

  /// The direct children of `pid`.
  static func childPIDs(_ pid: pid_t) -> [pid_t] {
    guard pid > 0 else { return [] }
    var capacity = 16

    while capacity <= 4096 {
      var pids = [pid_t](repeating: 0, count: capacity)
      let bytes = pids.withUnsafeMutableBufferPointer { buffer in
        proc_listpids(
          UInt32(PROC_PPID_ONLY),
          UInt32(pid),
          buffer.baseAddress,
          Int32(buffer.count * MemoryLayout<pid_t>.size)
        )
      }
      guard bytes > 0 else { return [] }

      let count = Int(bytes) / MemoryLayout<pid_t>.size
      let result = pids.prefix(count).filter { $0 > 0 }
      if count < capacity {
        return Array(result)
      }
      capacity *= 2
    }

    return []
  }

  static func processGroupPIDs(_ processGroupID: pid_t) -> [pid_t] {
    guard processGroupID > 0 else { return [] }
    var capacity = 16

    while capacity <= 4096 {
      var pids = [pid_t](repeating: 0, count: capacity)
      let bytes = pids.withUnsafeMutableBufferPointer { buffer in
        proc_listpids(
          UInt32(PROC_PGRP_ONLY),
          UInt32(processGroupID),
          buffer.baseAddress,
          Int32(buffer.count * MemoryLayout<pid_t>.size)
        )
      }
      guard bytes > 0 else { return [] }

      let count = Int(bytes) / MemoryLayout<pid_t>.size
      let result = pids.prefix(count).filter { $0 > 0 }
      if count < capacity {
        return Array(result)
      }
      capacity *= 2
    }

    return []
  }

  static func foregroundProcessGroupID(pid: pid_t) -> pid_t? {
    guard let info = processBSDInfo(pid: pid), info.e_tpgid > 0 else {
      return nil
    }
    return pid_t(info.e_tpgid)
  }

  static func processCommandLine(pid: pid_t) -> String? {
    processArguments(pid: pid)?.joined(separator: " ")
  }

  static func processArgv0Name(pid: pid_t) -> String? {
    guard let argv0 = processArguments(pid: pid)?.first else {
      return nil
    }
    return basename(argv0)
  }

  static func processArguments(pid: pid_t) -> [String]? {
    guard let buffer = kernProcargs2(pid: pid) else {
      return nil
    }
    return procargs2Argv(buffer)
  }

  /// One variable from another same-user process's environment, as the kernel recorded it
  /// at exec. The caller reads it; nothing the process claims over a socket is trusted.
  static func processEnvironmentValue(pid: pid_t, name: String) -> String? {
    guard let buffer = kernProcargs2(pid: pid) else { return nil }
    let prefix = name + "="
    guard let entry = procargs2Environment(buffer)?.first(where: { $0.hasPrefix(prefix) }) else { return nil }
    return String(entry.dropFirst(prefix.count))
  }

  /// Codex 0.157+ runs every thread's shell commands in this shared process. Its
  /// environment and ancestry belong to whichever process last started it, never to
  /// the pane that drives a given thread.
  static func isCodexManagedDaemon(pid: pid_t) -> Bool {
    guard let info = processBSDInfo(pid: pid), comm(from: info) == "codex",
      let arguments = processArguments(pid: pid)
    else { return false }
    return isCodexManagedDaemon(arguments: arguments)
  }

  static func isCodexManagedDaemon(arguments: [String]) -> Bool {
    arguments.contains("app-server") && arguments.contains("--managed-daemon")
  }

  static func processBSDInfo(pid: pid_t) -> proc_bsdinfo? {
    var info = proc_bsdinfo()
    let size = MemoryLayout<proc_bsdinfo>.size
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, Int32(size))
    }
    return result == Int32(size) ? info : nil
  }

  /// The process ID of the leader of the session. The leader can be gone; its ID is not used again
  /// while the session has a process.
  static func sessionLeader(of pid: pid_t) -> pid_t? {
    let leader = getsid(pid)
    return leader > 1 ? leader : nil
  }

  /// The start of a process of any user, or nil when it ended. `processStartDate` cannot read the
  /// `login` of a pane, which runs as root.
  static func liveProcessStartDate(pid: pid_t) -> Date? {
    guard let start = StartingShell.processes(KERN_PROC_PID, pid).first?.kp_proc.p_un.__p_starttime else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
  }

  /// The current working directory of a same-user process.
  static func currentDirectory(pid: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = MemoryLayout<proc_vnodepathinfo>.size
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, pointer, Int32(size))
    }
    guard result == Int32(size) else { return nil }
    return withUnsafeBytes(of: info.pvi_cdir.vip_path) { rawBuffer -> String? in
      let bytes = rawBuffer.bindMemory(to: UInt8.self)
      let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
      guard end > bytes.startIndex else { return nil }
      return String(bytes: bytes[..<end], encoding: .utf8)
    }
  }

  static func processStartDate(pid: pid_t) -> Date? {
    processBSDInfo(pid: pid).flatMap { processStartDate(info: $0) }
  }

  static func processStartDate(info: proc_bsdinfo) -> Date? {
    guard info.pbi_start_tvsec > 0 else { return nil }
    return Date(
      timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
        + TimeInterval(info.pbi_start_tvusec) / 1_000_000
    )
  }

  static func openFilePaths(pid: pid_t) -> [String] {
    var complete = false
    return openFilePaths(pid: pid, complete: &complete)
  }

  /// State attribution must reject an incomplete inventory. Existing session
  /// lookup callers can still use the best-effort wrapper above.
  static func openFilePaths(pid: pid_t, complete: inout Bool) -> [String] {
    let inventory = openFileInventory(pid: pid)
    complete = inventory?.isComplete == true
    return inventory?.paths ?? []
  }

  /// The writable vnode paths of `pid`, plus the descriptors that could not be read. Nil when
  /// the descriptor list is unavailable.
  static func openFileInventory(pid: pid_t) -> OpenFileInventory? {
    guard pid > 0 else { return nil }
    var capacity = 256
    var descriptors: [proc_fdinfo] = []
    var count = 0
    while capacity <= 4_096 {
      descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
      let filled = descriptors.withUnsafeMutableBytes { buffer in
        proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
      }
      guard filled > 0 else { return nil }
      count = Int(filled) / MemoryLayout<proc_fdinfo>.stride
      if count < capacity { break }
      capacity *= 2
    }

    var inventory = OpenFileInventory(paths: [], failures: [], isTruncated: count >= descriptors.count)
    for descriptor in descriptors.prefix(count) where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
      var info = vnode_fdinfowithpath()
      let size = MemoryLayout<vnode_fdinfowithpath>.size
      var failure: Int32 = 0
      let result = withUnsafeMutablePointer(to: &info) { pointer in
        let result = proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, pointer, Int32(size))
        failure = errno
        return result
      }
      guard result == Int32(size) else {
        inventory.failures.append(failure)
        continue
      }
      // Only writable descriptors identify a session an agent OWNS. Agents
      // transiently open other sessions read-only (resume pickers, history
      // browsing); every legitimate signal (Codex rollout, Amp thread log,
      // Cursor store.db) is open for writing.
      guard info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
      let path = withUnsafeBytes(of: info.pvip.vip_path) { rawBuffer -> String? in
        let bytes = rawBuffer.bindMemory(to: UInt8.self)
        let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
        guard end > bytes.startIndex, end < bytes.endIndex else { return nil }
        return String(bytes: bytes[..<end], encoding: .utf8)
      }
      if let path {
        inventory.paths.append(path)
      } else {
        inventory.failures.append(EILSEQ)
      }
    }
    return inventory
  }

  static func comm(from info: proc_bsdinfo) -> String? {
    let bytes = withUnsafeBytes(of: info.pbi_comm) { rawBuffer -> [UInt8] in
      Array(rawBuffer)
    }
    let end = bytes.firstIndex(of: 0) ?? bytes.count
    guard end > 0 else { return nil }
    return String(bytes: bytes[..<end], encoding: .utf8)
  }

  static func kernProcargs2(pid: pid_t) -> [UInt8]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else {
      return nil
    }

    var buffer = [UInt8](repeating: 0, count: size)
    let result = buffer.withUnsafeMutableBufferPointer { pointer in
      sysctl(&mib, u_int(mib.count), pointer.baseAddress, &size, nil, 0)
    }
    guard result == 0 else { return nil }
    return Array(buffer.prefix(size))
  }

  static func procargs2Argv(_ buffer: [UInt8]) -> [String]? {
    guard let parsed = procargs2Strings(buffer) else { return nil }
    let argv = Array(parsed.strings.prefix(parsed.argc))
    return argv.isEmpty ? nil : argv
  }

  /// The `NAME=value` strings that follow argv in a `KERN_PROCARGS2` buffer.
  static func procargs2Environment(_ buffer: [UInt8]) -> [String]? {
    guard let parsed = procargs2Strings(buffer), parsed.strings.count >= parsed.argc else { return nil }
    return parsed.strings.dropFirst(parsed.argc).filter { $0.contains("=") }
  }

  private static func procargs2Strings(_ buffer: [UInt8]) -> (argc: Int, strings: [String])? {
    guard buffer.count >= MemoryLayout<Int32>.size else { return nil }
    let argc = buffer.withUnsafeBytes { rawBuffer in
      rawBuffer.loadUnaligned(as: Int32.self)
    }
    guard argc > 0 else { return nil }

    var position = MemoryLayout<Int32>.size
    guard let execEnd = buffer[position...].firstIndex(of: 0) else { return nil }
    position = execEnd
    while position < buffer.count, buffer[position] == 0 {
      position += 1
    }

    var strings: [String] = []
    // Only the executable-path padding may contain extra NUL bytes. Within argv,
    // each NUL ends one argument, including an empty one.
    for _ in 0..<Int(argc) {
      guard position < buffer.count, let end = buffer[position...].firstIndex(of: 0),
        let value = String(bytes: buffer[position..<end], encoding: .utf8)
      else { return nil }
      strings.append(value)
      position = end + 1
    }
    while position < buffer.count {
      let start = position
      while position < buffer.count, buffer[position] != 0 {
        position += 1
      }
      if position > start, let value = String(bytes: buffer[start..<position], encoding: .utf8) {
        strings.append(value)
      }
      while position < buffer.count, buffer[position] == 0 {
        position += 1
      }
    }

    return (Int(argc), strings)
  }

  static func basename(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    guard !trimmed.isEmpty else { return nil }
    let name = (trimmed as NSString).lastPathComponent
    let stripped = name.hasPrefix("-") ? String(name.dropFirst()) : name
    return stripped.isEmpty ? nil : stripped
  }
}
