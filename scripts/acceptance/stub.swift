import AppKit

#if !DEBUG
  #error("Build the acceptance stub only for Debug.")
#endif

// Use the normal AppKit quit path. A PID identifies this run even if another Debug app is open.
func quit(_ pid: String) -> Never {
  guard let id = pid_t(pid), let app = NSRunningApplication(processIdentifier: id),
    app.executableURL?.lastPathComponent == "ProwlApp", app.terminate()
  else { exit(1) }
  exit(0)
}

enum StubError: Error {
  case missingEnvironment(String)
  case unexpectedInput(String)
  case invalidAction([String])
  case commandFailed([String])
  case noTerminal
}

func required(_ key: String) throws -> String {
  guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else {
    throw StubError.missingEnvironment(key)
  }
  return value
}

func write(_ text: String) {
  FileHandle.standardOutput.write(Data(text.utf8))
}

final class Stub {
  let cli: String?
  // A resumed stub keeps the session of its record (`prowl agents resume`, docs-ai 103 A6a).
  let session = CommandLine.arguments.firstIndex(of: "--resume").flatMap {
    CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil
  } ?? UUID().uuidString
  let log: URL
  let script: URL
  let control: URL
  let notifies: Bool
  var job: Process?
  var jobInput: Pipe?
  var composer = ""
  var turn = 0

  init() throws {
    cli = try CommandLine.arguments.contains("--inline") ? nil : required("PROWL_STUB_CLI")
    let root = URL(fileURLWithPath: try required("PROWL_STUB_ROOT"))
    let pane = try required("PROWL_PANE_ID")
    log = root.appendingPathComponent("logs/\(pane)")
    script = root.appendingPathComponent("\(pane).json")
    control = log.appendingPathComponent("control")
    notifies = FileManager.default.fileExists(atPath: root.appendingPathComponent("notify").path)
    try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
    try String(getpid()).write(to: log.appendingPathComponent("pid"), atomically: true, encoding: .utf8)
  }

  func command(_ args: [String], input: Data? = nil, expectFailure: Bool = false, output name: String = "commands.jsonl") throws {
    guard let cli else { throw StubError.missingEnvironment("PROWL_STUB_CLI") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: cli)
    process.arguments = args
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: "PROWL_PANE_ID")
    environment.removeValue(forKey: "CODEX_THREAD_ID")
    process.environment = environment
    let pipe = Pipe()
    process.standardInput = pipe
    let output = log.appendingPathComponent(name)
    if !FileManager.default.fileExists(atPath: output.path) {
      FileManager.default.createFile(atPath: output.path, contents: nil)
    }
    let handle = try FileHandle(forWritingTo: output)
    defer { try? handle.close() }
    try handle.seekToEnd()
    process.standardOutput = handle
    process.standardError = handle
    try process.run()
    if let input { try pipe.fileHandleForWriting.write(contentsOf: input) }
    try pipe.fileHandleForWriting.close()
    process.waitUntilExit()
    guard (process.terminationStatus != 0) == expectFailure else {
      // The input log can grow after the runner chose the token. Keep the arguments the CLI actually saw.
      if args.starts(with: ["workflow", "deliver"]) {
        try? JSONEncoder().encode(args).write(to: log.appendingPathComponent("failed-delivery.json"), options: .atomic)
      }
      throw StubError.commandFailed(args)
    }
  }

  func signal(_ event: String) throws {
    guard cli != nil else { return }
    let data = try JSONSerialization.data(withJSONObject: [
      "hook_event_name": event, "session_id": session, "prompt_id": String(turn),
      "cwd": FileManager.default.currentDirectoryPath,
      "background_tasks": job == nil ? [] : [["id": "job", "type": "shell", "status": "running"]],
    ] as [String: Any])
    // Keep the bridge output out of the command responses that the runner reads.
    try command(["agents", "_hook", "prowl-stub", event], input: data, output: "hooks.log")
  }

  func render(_ state: String) {
    let label = state == "permission" ? "Allow access?" : state
    let status = state == "permission" ? "blocked:kind=permission" : state
    write("\u{1b}[2J\u{1b}[H\(label)\r\nStub> \(composer)")
    write("\u{1b}]7501;state=\(status):app=prowl-stub\u{7}")
    // Some agents also send a desktop notification for their prompt and for the end of a turn.
    // The terminal drops a second notification with the same text within 5 seconds, so each has its turn.
    if notifies, ["permission", "done"].contains(state) { write("\u{1b}]9;Stub \(state) \(turn)\u{7}") }
  }

  /// The next text for this pane. A file from the runner is work of the agent itself: nobody types it in the terminal.
  func nextInput() throws -> Data? {
    while true {
      var source = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
      if poll(&source, 1, 50) > 0 { return FileHandle.standardInput.availableData }
      guard let text = try? String(contentsOf: control, encoding: .utf8) else { continue }
      try FileManager.default.removeItem(at: control)
      guard try play(text) else { return nil }
    }
  }

  func stopJob() {
    jobInput?.fileHandleForWriting.closeFile()
    job?.waitUntilExit()
    job = nil
    jobInput = nil
  }

  /// `shell` is a background shell of Claude Code: the root stays `working` after the turn.
  func startJob(root: String) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/cat")
    let pipe = Pipe()
    task.standardInput = pipe
    try task.run()
    job = task
    jobInput = pipe
    try String(task.processIdentifier).write(
      to: log.appendingPathComponent("job"), atomically: true, encoding: .utf8)
    write("\u{1b}]7501;state=working:id=job:app=prowl-stub\u{7}")
    try signal("end")
    render(root)
  }

  func play(_ text: String) throws -> Bool {
    turn += 1
    if CommandLine.arguments.contains("--reviewer"), let start = text.range(of: "PROWL_WORKFLOW_TOKEN="),
      let token = text[start.upperBound...].split(separator: " ").first {
      let report = try required("PROWL_STUB_ROOT") + "/review.md"
      try command(["workflow", "deliver", "--token", String(token), "--file", report, "--verdict", "clean", "--json"])
      composer = ""
      try signal("end")
      render("done")
      return true
    }
    // A recovered pointer, or the first text of a member, can arrive before the runner learns the new pane ID.
    let commands: [String: [[String]]]
    if CommandLine.arguments.count > 1 && !FileManager.default.fileExists(atPath: script.path) {
      commands = ["[Prowl] Task": [["state", "working"]]]
    } else {
      commands = try JSONDecoder().decode([String: [[String]]].self, from: Data(contentsOf: script))
    }
    var trigger = String(text.prefix { !$0.isNewline })
    // A recovered agent gets its unread items before its tasks, in one line.
    if trigger.hasPrefix("[Prowl] Run prowl inbox read "), let task = trigger.range(of: ". [Prowl] Task ") {
      trigger = String(trigger[task.lowerBound...].dropFirst(2))
    }
    // The runner controls when to read. An explicit script can try a forged ID.
    if (trigger.hasPrefix("[Prowl] Run prowl inbox read ") || trigger.hasPrefix("[Prowl] Still open: ")),
      commands[trigger] == nil
    {
      composer = ""
      render("working")
      return true
    }
    if trigger.hasPrefix("[Prowl] Task "), let id = trigger.split(separator: " ").dropFirst(2).first?.dropLast() {
      guard !text.contains("\n"), trigger.contains("prowl task read \(id)."),
        let number = trigger.components(separatedBy: "--assignment ").dropFirst().first?.split(separator: " ").first,
        let assignment = Int(number), assignment > 0 else { throw StubError.unexpectedInput(text) }
      let answers =
        trigger.contains("prowl mission report ")
        ? ["prowl mission report --kind result --task \(id) --assignment \(assignment) "]
        : ["done", "fail"].map { "prowl task \($0) \(id) --assignment \(assignment) " }
      guard answers.allSatisfy(trigger.contains) else { throw StubError.unexpectedInput(text) }
      try command(["task", "read", String(id), "--json"], output: "tasks.jsonl")
      trigger = "[Prowl] Task"
    }
    if trigger.hasPrefix("[Prowl] Prepare the brief."), trigger.contains("PROWL_WORKFLOW_TOKEN=") {
      trigger = "[Prowl] Prepare the brief."
    }
    if commands["[Prowl] Review Loop"] != nil, text.contains("PROWL_WORKFLOW_TOKEN=") {
      trigger = "[Prowl] Review Loop"
    }
    // An agent that has nothing to pass on does nothing in this turn.
    let isReminder = ["[Prowl] Question ", "[Prowl] Questions "].contains(where: trigger.hasPrefix)
    if isReminder { trigger = "[Prowl] Question" }
    guard let actions = commands[trigger] ?? (isReminder ? [["state", "working"], ["state", "done"]] : nil)
    else { throw StubError.unexpectedInput(text) }
    composer = ""
    for action in actions {
      if action == ["exit"] { return false }
      if (action.first == "dispatch" || action.first == "notify"), action.count >= 3 {
        let flags = (action.first == "notify" ? ["--notify"] : []) + Array(action.dropFirst(3))
        try command(["agents", "dispatch", action[1], "--prompt", "-", "--json"] + flags, input: Data(action[2].utf8))
      } else if ["return", "refuse-return"].contains(action.first ?? ""), action.count == 7 {
        try command(["task", "return"] + Array(action.dropFirst(2)) + ["--reason", "-", "--json"],
          input: Data(action[1].utf8), expectFailure: action.first == "refuse-return")
      } else if ["input", "refuse-input"].contains(action.first ?? ""), action.count >= 3 {
        try command(Array(action.dropFirst(2)) + ["--json"], input: Data(action[1].utf8),
          expectFailure: action.first == "refuse-input")
      } else if action.first == "message", action.count >= 3 {
        try command(["message"] + Array(action.dropFirst(2)) + ["--text", "-", "--json"], input: Data(action[1].utf8))
      } else if action.first == "refusal" {
        try command(Array(action.dropFirst()) + ["--json"], expectFailure: true)
      } else if action.first == "prowl", action.count > 1 {
        try command(Array(action.dropFirst()) + ["--json"])
      } else if action.count == 2, action.first == "draft" {
        composer = action[1]
        render("idle")
      } else if action.count == 2, action.first == "state" {
        if job != nil {
          stopJob()
          write("\u{1b}]7501;state=clear:id=job\u{7}")
        }
        switch action[1] {
        case "background": try startJob(root: "done")
        case "shell": try startJob(root: "working")
        case "permission":
          render("permission")
          try signal("permission")
        case "error", "done":
          // Claude Code shows the end only after its hook.
          try signal(action[1] == "error" ? "StopFailure" : "end")
          render(action[1])
        case "working", "idle": render(action[1])
        default: throw StubError.invalidAction(action)
        }
      } else {
        throw StubError.invalidAction(action)
      }
    }
    return true
  }

  func run() throws {
    var saved = termios()
    guard tcgetattr(STDIN_FILENO, &saved) == 0 else { throw StubError.noTerminal }
    var raw = saved
    cfmakeraw(&raw)
    guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { throw StubError.noTerminal }
    defer {
      stopJob()
      write("\u{1b}[?2004l")
      tcsetattr(STDIN_FILENO, TCSANOW, &saved)
    }
    let path = log.appendingPathComponent("input")
    FileManager.default.createFile(atPath: path.path, contents: nil)
    let input = try FileHandle(forWritingTo: path)
    // A resumed runtime can stop at its own prompt before it opens the session (docs-ai 103.025).
    let root = log.deletingLastPathComponent().deletingLastPathComponent()
    if CommandLine.arguments.contains("--resume"),
      FileManager.default.fileExists(atPath: root.appendingPathComponent("startup-prompt").path)
    {
      write("\u{1b}[2J\u{1b}[HUpdate available. Press enter to skip.")
      if FileHandle.standardInput.availableData.isEmpty { return }
    }
    // An agent whose command ends at once has no session.
    if FileManager.default.fileExists(atPath: root.appendingPathComponent("fail-start").path) { return }
    write("\u{1b}[?2004h")
    render("idle")
    try signal("start")
    // Record the mode, not the session ID or the contents of an arbitrary prompt.
    let arguments = CommandLine.arguments.dropFirst()
    if arguments.first == "--resume" || arguments.last == "This Mission is paused. Do not work. End your turn and wait for Prowl." {
      let mode = arguments.first == "--resume" ? "resume" : "wait"
      try mode.write(to: log.appendingPathComponent("launch-mode"), atomically: true, encoding: .utf8)
    }
    if CommandLine.arguments.contains("--review-error") {
      render("working")
      render("error")
    }
    // The first text of a member of a Mission: its card, and the line of its first task or a line to wait.
    if let text = CommandLine.arguments.dropFirst().last,
      text.hasPrefix("# Prowl Mission ") || text.hasPrefix("You are the coordinator ")
    {
      try text.write(to: log.appendingPathComponent("first-text"), atomically: true, encoding: .utf8)
      if let line = text.split(separator: "\n").last(where: { $0.hasPrefix("[Prowl] Task ") }) {
        guard try play(String(line)) else { return }
      } else {
        render("working")
        try signal("end")
        render("done")
      }
    }

    // Keep the paste and Enter separate even when they arrive in one read.
    let begin = Array("\u{1b}[200~".utf8)
    let end = Array("\u{1b}[201~".utf8)
    var buffer: [UInt8] = []
    var pasting = false
    while true {
      guard let data = try nextInput(), !data.isEmpty else { return }
      try input.write(contentsOf: data)
      for byte in data {
        if !pasting && (byte == 13 || byte == 10) {
          let line = composer + String(decoding: buffer, as: UTF8.self)
          buffer.removeAll()
          guard try play(line) else { return }
        } else {
          buffer.append(byte)
          if !pasting && buffer == begin {
            pasting = true
            buffer.removeAll()
          } else if pasting && buffer.suffix(end.count).elementsEqual(end) {
            let text = String(decoding: buffer.dropLast(end.count), as: UTF8.self)
            composer += text
            write(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            pasting = false
            buffer.removeAll()
          }
        }
      }
    }
  }
}

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--quit" { quit(CommandLine.arguments[2]) }
do {
  try Stub().run()
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(1)
}
