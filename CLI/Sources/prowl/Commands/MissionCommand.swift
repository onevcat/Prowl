import ArgumentParser
import Foundation
import ProwlCLIShared

struct MissionCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mission", abstract: "Start and run Missions (experimental, off by default).", shouldDisplay: false,
    subcommands: [Start.self, Assign.self, Dismiss.self, Report.self, Status.self, Log.self, Card.self])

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
    ) var seats: [String]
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
      guard adhoc else { throw ValidationError("Use --adhoc with --seat <seat>=<profile>.") }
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
      let input = MissionStartInput(
        seats: try seats.map { argument in
          guard let seat = MissionStartInput.Seat(argument: argument) else {
            throw ExitError(code: CLIErrorCode.invalidArgument, message: "Use --seat <seat>=<profile>.")
          }
          return seat
        },
        place: place, brief: try brief.map { try read($0, "--brief") },
        protocolText: try protocolFile.map { try read($0, "--protocol") }, name: name)
      try MissionText.check(input.validationErrorMessage)
      return input
    }
  }

  struct Assign: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Give a task to a member. Its first task starts the member.",
      discussion: """
        The lead gives tasks to the other seats. The parent gives the next brief to 'lead', after the decision on the \
        last one. The result comes to your inbox; decide with prowl task accept or prowl task return.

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
      abstract: "Send a report from the lead to its parent.",
      discussion: "A 'result' submits the brief. The parent accepts it or returns it.")

    @Option(help: "The kind of the report. Only 'result' is available now.") var kind: String
    @Option(help: "A file with the report, or '-' for stdin.") var summary: String
    @Flag(help: "The work failed.") var failed = false
    @Option(help: "The brief that this result answers. The default is the open brief.") var task: String?
    @Option(help: "The assignment number of --task.") var assignment: Int?
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute("mission.report", options: options) { .report(try makeInput()) }
    }

    func makeInput(read: MissionText.Read = { try MissionText.read($0, option: $1) }) throws -> MissionReportInput {
      guard let kind = MissionReportInput.Kind(rawValue: kind) else {
        throw ExitError(
          code: CLIErrorCode.invalidArgument, message: "The report kind '\(kind)' is not available. Use result.")
      }
      let input = MissionReportInput(
        kind: kind, outcome: failed ? .failed : .succeeded, summary: try read(summary, "--summary"), task: task,
        assignment: assignment)
      try MissionText.check(input.validationErrorMessage)
      return input
    }
  }

  struct Card: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the rules and commands of your seat again.")
    @OptionGroup var options: GlobalOptions

    func run() throws {
      try MissionCommand.execute(.card, options: options)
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
