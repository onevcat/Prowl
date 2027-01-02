import ArgumentParser
import Foundation
import ProwlCLIShared

struct MissionCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mission", abstract: "Start and run Missions (experimental, off by default).",
    subcommands: [
      Start.self, Assign.self, Dismiss.self, Report.self, Reply.self, Close.self, Reopen.self, Resume.self, Status.self,
      Log.self, Timeline.self,
      Card.self,
    ])

  struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Show the Missions that are not closed, with their members.")
    @Argument(help: "Show only this Mission, in any state.") var id: String?
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute(.status(id: id), options: options)
    }
  }

  struct Log: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Show the events of a Mission and its members.",
      discussion: "An event never contains the text of a message or a task.")
    @Argument(help: "Mission ID.") var id: String
    @Option(help: "Show the events after this sequence number.") var after = 0
    @Option(help: "Show at most this number of events (1-5000).") var limit = EventsExportInput.defaultLimit
    @OptionGroup var options: GlobalOptions

    private var input: MissionLogInput { MissionLogInput(id: id, after: after, limit: limit) }

    func validate() throws {
      guard input.isValid else {
        throw ValidationError("--after must not be negative and --limit must be from 1 to 5000.")
      }
    }

    func run() throws {
      try MissionCommand.execute(.log(input), options: options)
    }
  }

  struct Timeline: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List coordinators or read a coordinator's history.",
      discussion: """
        Without a selector, list coordinators, including failed starts and removed coordinators.
        Use one selector at a time. If an agent has several coordinator IDs, choose one from the list.
        Only the person and the coordinator itself can read its history. Reading leaves inbox items unread.
        """)
    @Option(help: "Show the history of this coordinator ID.") var coordinator: String?
    @Option(help: "Find the coordinator by agent ID.") var agent: String?
    @Option(parsing: .unconditional, help: "Start after this sequence number.") var after = 0
    @Option(help: "Show at most this many entries (1-5000).") var limit = 100
    @OptionGroup var options: GlobalOptions

    var input: MissionTimelineInput {
      .init(coordinatorID: coordinator, agentID: agent, after: after, limit: limit)
    }

    func validate() throws {
      guard after >= 0 else { throw ValidationError("--after must be a nonnegative integer.") }
      if let message = input.validationErrorMessage { throw ValidationError(message) }
    }

    func run() throws {
      try MissionCommand.execute(.timeline(input), options: options)
    }
  }

  struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Start a team with its lead.",
      discussion: """
        The lead starts at once. The other members start when the lead gives them a task. The Mission uses one \
        worktree: the worktree of this pane, --worktree or --new-worktree. The caller becomes the parent: it gets \
        the result and accepts or returns it. An agent must give a brief.
        """)

    @Flag(help: "Make the team from Agent Profiles. This is the only form now.") var adhoc = false
    @Option(
      name: .customLong("seat"), parsing: .singleValue,
      help: ArgumentHelp("A seat and its Agent Profile (name or ID). Repeat it. 'lead' is required.", valueName: "seat=profile")
    ) var seats: [String] = []
    @Option(
      name: .customLong("gate"), parsing: .singleValue,
      help: ArgumentHelp("Run Review Loop before the giver decides. Use once per worker seat.", valueName: "seat=prowl.review-loop")
    ) var gates: [String] = []
    @Option(help: "The ID, path or name of a worktree.") var worktree: String?
    @Option(help: ArgumentHelp("Create a worktree in this repository.", valueName: "repository")) var newWorktree: String?
    @Option(help: "The branch of the new worktree.") var branch: String?
    @Option(help: "The ref that the new branch starts at.") var base: String?
    @Flag(help: "Fetch the remote of the base ref first.") var fetch = false
    @Option(help: "A file with the first task of the lead, or '-' for stdin.") var brief: String?
    @Option(name: .customLong("protocol"), help: "A file with instructions for each member, or '-' for stdin.")
    var protocolFile: String?
    @Option(help: "A name for the Mission.") var name: String?
    @OptionGroup var options: GlobalOptions

    func validate() throws {
      if !adhoc, let gate = gates.first {
        throw ValidationError("--gate \(gate) requires --adhoc and a matching --seat <seat>=<profile>.")
      }
      guard adhoc else { throw ValidationError("Use --adhoc with --seat <seat>=<profile>.") }
      guard !seats.isEmpty else { throw ValidationError("Supply --seat lead=<profile> and any worker seats.") }
      guard worktree == nil || newWorktree == nil else {
        throw ValidationError("Use --worktree or --new-worktree, not both.")
      }
      guard newWorktree != nil || (branch == nil && base == nil && !fetch) else {
        throw ValidationError("--branch, --base and --fetch need --new-worktree.")
      }
      guard brief != "-" || protocolFile != "-" else {
        throw ValidationError("Only one of --brief and --protocol can read stdin.")
      }
    }

    func run() throws {
      try MissionCommand.execute("mission.start", options: options) { .start(try makeInput()) }
    }

    func makeInput(
      currentDirectory: String = FileManager.default.currentDirectoryPath, read: MissionText.Read = { try MissionText.read($0, option: $1) }
    ) throws -> MissionStartInput {
      let place: MissionStartInput.Place
      if let newWorktree {
        place = .new(
          WorktreeCreateInput(
            repository: WorktreeCommand.reference(newWorktree, currentDirectory: currentDirectory), branch: branch,
            base: base, fetch: fetch))
      } else {
        place =
          worktree.map { .existing(WorktreeCommand.reference($0, currentDirectory: currentDirectory)) } ?? .current
      }
      var mapping: [String: String] = [:]
      for gate in gates {
        let parts = gate.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else {
          throw ExitError(code: CLIErrorCode.invalidArgument, message: "Invalid gate '\(gate)'. Use --gate dev=prowl.review-loop.")
        }
        guard mapping.updateValue(String(parts[1]), forKey: String(parts[0])) == nil else {
          throw ExitError(code: CLIErrorCode.invalidArgument, message: "Seat '\(parts[0])' can have only one --gate. Remove the duplicate.")
        }
      }
      let input = MissionStartInput(
        seats: try seats.map { argument in
          guard let seat = MissionStartInput.Seat(argument: argument) else {
            throw ExitError(code: CLIErrorCode.invalidArgument, message: "Use --seat <seat>=<profile>.")
          }
          return seat
        },
        place: place, brief: try brief.map { try read($0, "--brief") },
        protocolText: try protocolFile.map { try read($0, "--protocol") }, name: name, gates: mapping.isEmpty ? nil : mapping)
      try MissionText.check(input.validationErrorMessage)
      return input
    }
  }

  struct Assign: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Give a task to a member. Its first task starts the member.",
      discussion: """
        The lead gives tasks to the other seats. The parent gives the next brief to 'lead', after the decision on the \
        last one. The result comes to the inbox of an agent. The person reads it with prowl task read. Decide with \
        prowl task accept or prowl task return.

        A member that is gone keeps its open tasks. --resume continues its session, and --new gives it a new one. \
        The parent does the same for 'lead'. --new with a seat adds one more member.
        """)

    @Argument(help: "A seat, or a member such as dev-1.") var target: String
    @Option(help: "The Mission. Only its parent needs it.") var mission: String?
    @Option(help: "A file with the task, or '-' for stdin. With --resume or --new it is optional.") var prompt: String?
    @Flag(help: "Continue the session of a member that is gone.") var resume = false
    @Flag(help: "Give the member a new session. The pane of its last session closes.") var new = false
    @OptionGroup var options: GlobalOptions

    func validate() throws {
      guard !resume || !new else { throw ValidationError("Use --resume or --new, not both.") }
      guard prompt != nil || resume || new else { throw ValidationError("Give the task with --prompt.") }
    }

    func run() throws {
      try MissionCommand.execute("mission.assign", options: options) { .assign(try makeInput()) }
    }

    func makeInput(read: MissionText.Read = { try MissionText.read($0, option: $1) }) throws -> MissionAssignInput {
      let input = MissionAssignInput(
        target: target, mission: mission, prompt: try prompt.map { try read($0, "--prompt") },
        session: resume ? .resume : new ? .new : nil)
      try MissionText.check(input.validationErrorMessage)
      return input
    }
  }

  struct Dismiss: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "End the work of a member and close its pane.",
      discussion: """
        Only the lead does this. Prowl refuses it while the member works, holds a task or must answer a question, and \
        lists this work. A submission that waits for your decision does not stop it. The member can come back with \
        prowl mission assign <member> --resume or --new.
        """)

    @Argument(help: "A member such as dev-1.") var member: String
    @Flag(help: "Cancel the tasks of the member, end the questions to it, and close its pane also while it works.")
    var force = false
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute(.dismiss(.init(member: member, force: force)), options: options)
    }
  }

  struct Report: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Send a report to the parent of your Mission, or ask the person as a coordinator.",
      discussion: """
        A 'result' submits the brief with --summary. The parent accepts it or returns it. It is refused while the \
        Mission has open work. When only the turn of a member is open, the command waits up to 10 seconds.
        A 'question' and a 'progress' use --text. A question goes to the parent, an agent or the person. End your \
        turn if you have nothing else to do: the reply wakes you. Progress is information and wakes nobody.
        A coordinator uses only 'question'. The person gets it, and it holds no Mission.
        """)

    @Option(help: "result, question or progress.") var kind: String
    @Option(help: "The result: a file, or '-' for stdin.") var summary: String?
    @Option(help: "The question or the progress: a file, or '-' for stdin.") var text: String?
    @Flag(help: "The work failed.") var failed = false
    @Flag(help: "Send the result with a list of the open work. The parent cannot accept it before that work is settled.")
    var force = false
    @Flag(help: "The person must approve. The question goes to the person and not to an agent.") var approval = false
    @Option(help: "The brief that this result answers, or the task that this question concerns.") var task: String?
    @Option(help: "The assignment number of --task, for a result.") var assignment: Int?
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute("mission.report", options: options) { try makeInput() }
    }

    func validate() throws {
      if kind == MissionReportInput.Kind.result.rawValue {
        guard summary != nil, text == nil, !approval else {
          throw ValidationError("A result needs --summary, and has no --text or --approval.")
        }
      } else if MissionMessageInput.Kind(rawValue: kind) != nil {
        guard text != nil, summary == nil, !failed, !force, assignment == nil else {
          throw ValidationError(
            "A question or a progress needs --text, and has no --summary, --failed, --force or --assignment.")
        }
      } else {
        throw ValidationError("The report kind '\(kind)' is not available. Use result, question or progress.")
      }
    }

    func makeInput(read: MissionText.Read = { try MissionText.read($0, option: $1) }) throws -> MissionInput {
      if let kind = MissionMessageInput.Kind(rawValue: kind) {
        let input = MissionMessageInput(
          kind: kind, approval: approval, task: task, text: try read(text ?? "-", "--text"))
        try MissionText.check(input.validationErrorMessage)
        return .message(input)
      }
      let input = MissionReportInput(
        kind: .result, outcome: failed ? .failed : .succeeded, summary: try read(summary ?? "-", "--summary"),
        task: task, assignment: assignment, force: force)
      try MissionText.check(input.validationErrorMessage)
      return .report(input)
    }
  }

  struct Close: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Close a Mission that you started, and its panes.",
      discussion: """
        It changes nothing and lists the open work while a task has no decision, a question has no answer, a child \
        Mission or a workflow run is open, or a pane is protected. A closed Mission releases its worktree. Only the \
        person can force a close, in the app.
        """)

    @Argument(help: "Mission ID.") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute(.close(id: id), options: options)
    }
  }

  struct Reopen: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Open a closed Mission again, with the last sessions of its members.",
      discussion: """
        The lead starts first, then the members that ran at the close. All of them need a free place, or none \
        starts. The Mission needs its worktree. It has no task then: give the lead a new brief with prowl mission \
        assign lead.
        """)

    @Argument(help: "Mission ID.") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute(.reopen(id: id), options: options)
    }
  }

  struct Resume: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Bring back the sessions of a Mission and of those below it after a quit of Prowl.",
      discussion: """
        When the parent agent of the Mission is gone too, the resume starts there. Each lead starts before its team. All \
        members need a free place, or none starts. You can repeat the command: a live member stays as it is.
        """)

    @Argument(help: "Mission ID.") var id: String
    @OptionGroup var options: GlobalOptions

    func run() throws {
      // An agent can stop at a prompt in its pane, and then the command waits for minutes.
      let notice = DispatchWorkItem {
        FileHandle.standardError.write(
          Data("Prowl waits for the sessions to continue. If a pane shows a prompt, answer it there.\n".utf8))
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: notice)
      defer { notice.cancel() }
      try MissionCommand.execute(.resume(id: id), options: options)
    }
  }

  struct Reply: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Answer a question of the lead of a Mission that you started.",
      discussion: """
        To pass the question up, use prowl message --forward <question-id>.
        The person answers a question to them in the app, or in the pane of the agent that asked. That agent \
        then pipes the words of the person to this command with --from-person.
        """)

    @Argument(help: "Question ID.") var id: String
    @Option(help: "A file with the answer, or '-' for stdin.") var text: String
    @Flag(help: "The person answered your question in this pane. Only for the agent that asked.") var fromPerson = false
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute("mission.reply", options: options) { .reply(try makeInput()) }
    }

    func makeInput(read: MissionText.Read = { try MissionText.read($0, option: $1) }) throws -> MissionReplyInput {
      let input = MissionReplyInput(
        id: id, text: try read(text, "--text"), fromPerson: fromPerson ? true : nil)
      try MissionText.check(input.validationErrorMessage)
      return input
    }
  }

  struct Card: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the rules and commands of your seat again.")
    @OptionGroup var options: GlobalOptions
    @Flag(help: "Show the rules of a coordinator, also outside of a Mission.") var coordinator = false

    func run() throws {
      try MissionCommand.execute(coordinator ? .coordinatorCard : .card, options: options)
    }
  }

  private static func execute(_ input: MissionInput, options: GlobalOptions) throws {
    try execute(Command.mission(input).name, options: options) { input }
  }

  private static func execute(_ name: String, options: GlobalOptions, _ input: () throws -> MissionInput) throws {
    try CLIExecution.run(command: name, output: options.outputMode, colorEnabled: options.colorEnabled) {
      try CLIRunner.execute(CommandEnvelope(output: options.outputMode, command: .mission(try input())))
    }
  }
}

enum MissionText {
  /// Gets the value of an option and the name of the option.
  typealias Read = (String, String) throws -> String

  static func read(_ value: String, option: String) throws -> String {
    let data: Data?
    if value == "-" {
      guard isatty(fileno(stdin)) == 0 else {
        throw ExitError(code: CLIErrorCode.invalidArgument, message: "\(option) - requires piped stdin.")
      }
      data = try? FileHandle.standardInput.readToEnd()
    } else {
      data = FileManager.default.contents(atPath: (value as NSString).expandingTildeInPath)
    }
    guard let data, let text = String(data: data, encoding: .utf8) else {
      throw ExitError(
        code: CLIErrorCode.invalidArgument, message: "\(option) needs a UTF-8 file, or '-' with piped stdin.")
    }
    // The last line break of a file or a heredoc is not content.
    var body = text.replacing("\r\n", with: "\n")
    while body.hasSuffix("\n") { body.removeLast() }
    return body
  }

  static func check(_ problem: String?) throws {
    if let problem { throw ExitError(code: CLIErrorCode.invalidArgument, message: problem) }
  }
}
