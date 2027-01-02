import Foundation

/// The rules and the commands of one seat (docs-ai 103.029). A member has no other guide: it needs no skill.
nonisolated enum MissionCard {
  static let command = "prowl mission card"
  /// The end of each line that Prowl types to a member.
  static let reminder = " Your rules: \(command)"

  struct Member: Equatable {
    let name: String
    let seat: String
  }

  static func text(
    mission: MissionRecord, member: Member, protocolText: String?, hasNetwork: Bool = true
  ) -> String {
    let isLead = member.seat == MissionSeat.lead
    var lines = [
      "# Prowl Mission \(mission.id): \(mission.name)",
      "You are \(member.name), \(isLead ? "the lead of the team" : "a member with the seat \(member.seat)").",
      "All members work in one worktree: \(mission.worktree.path)", "",
    ]
    lines += isLead ? lead(mission) : worker
    lines += [
      "",
      "Rules:",
      "- A request for work is always a task. A message never asks for work.",
      "- Send information with: prowl message <pane> --text - . Ask about a task with: "
        + "prowl message <pane> --ask --task <id> --text -",
      "- Use no other prowl command on other panes. Do not start, type into, or close them.",
      "- Do not poll and do not wait in a loop. When you have nothing to do, end your turn. Prowl types a line "
        + "into your pane when something needs you.",
      "- Run each prowl command alone, not after `cd`, `&&` or a pipe. For a text on stdin, use a heredoc of the "
        + "command: `--text - <<'EOF'`. Otherwise your runtime can stop and ask the person.",
      // Some sessions of Codex did not ask, and reported a command that failed.
      "- When the sandbox of your runtime blocks a command that the task needs, for example `git commit`, run it again "
        + "with a request for approval. Do not work around the sandbox. When the approval is refused or not possible, "
        + "do the rest of the work, leave the changes in the worktree, and name the command and its error in "
        + "your result.",
      // The branch would write its remote into the configuration, which stays closed (docs-ai 103.045).
      "- Make a branch from a remote one with `git switch --no-track -c`, or a sandbox can block it.",
      "- A line that starts with [Prowl] names the next command. Run it.",
      "- Show this text again with: \(command)",
    ]
    if !hasNetwork { lines.append(noNetwork(isLead: isLead)) }
    if let protocolText { lines += ["", "Instructions of this team:", protocolText] }
    return lines.joined(separator: "\n")
  }

  /// Codex does not ask for the network in such a session, so a step that needs it fails without a sign for others.
  private static func noNetwork(isLead: Bool) -> String {
    let report =
      isLead
      ? "ask your parent: prowl mission report --kind question --text - ."
      : "tell the lead: prowl message <pane> --ask --task <id> --text - . When you cannot do the task without it, use "
        + "prowl task fail with the reason."
    return "- This session has no network. A step that needs it fails, for example an install of dependencies, "
      + "`git push` or `gh`. Do the rest of the work, but do not skip that step in silence and do not give up. Name "
      + "the step and the error, and \(report)"
  }

  private static let worker = [
    "You get your tasks from the lead. For each task:",
    "1. Read it: prowl task read <id>",
    "2. Do the work.",
    "3. Submit the result: prowl task done <id> --assignment <n> --summary \"<result>\" , "
      + "or prowl task fail with the reason. Then end your turn.",
    "The lead accepts the result, or returns it and you do the task again with a new assignment number.",
  ]

  /// The person and the lead often talk in the pane of the lead, so the decision can come there too.
  private static func decision(by parent: MissionParent) -> String {
    guard parent == .person else {
      return
        "Your parent is a different agent. It accepts the result, or returns it with a reason. When the person accepts "
        + "the result here, it is not accepted: tell them that your parent decides, and that they can tell it."
    }
    let version = "<id> --assignment <n> --submission <n>"
    return
      "The person decides about the result, in the app or with a message to you here. When they clearly accept it, run "
      + "`prowl task accept \(version) --from-person`. When they want changes, first give their words on stdin to "
      + "`prowl task return \(version) --reason - --from-person`. Then do the brief again and send a new result. "
      + "When their answer is not clear, ask them. Never decide for them."
  }

  private static func answer(by parent: MissionParent) -> String {
    let approval =
      "The person approves only in the app: when they approve here, ask them to do it in the bell menu of Prowl."
    guard parent == .person else { return approval }
    return
      "The person can also answer your question here. Then first give their exact words, all of them, on stdin to "
      + "`prowl mission reply <question-id> --text - --from-person`. When the answer is not clear, ask them. "
      + approval
  }

  private static func lead(_ mission: MissionRecord) -> [String] {
    let seats = mission.seats.map(\.name).filter { $0 != MissionSeat.lead }
    var lines = [
      "Your parent gives you the work of the Mission as a task, the brief. The person can also type to you.",
      "1. Read a brief: prowl task read <id>",
    ]
    if seats.isEmpty {
      lines.append("2. Do the work. The team has no other seat.")
    } else {
      lines += [
        "2. Give parts of the work to your seats: prowl mission assign <seat> --prompt - (the task on stdin). "
          + "Seats: \(seats.joined(separator: ", ")). The first task starts the member.",
        "   The result comes to your inbox. Verify it, then accept it or return it with a reason. The notice "
          + "has the commands. Never skip the decision.",
        "   A member that is gone keeps its open tasks. Continue its session: prowl mission assign <member> --resume . "
          + "Give it a new session, also when its last one is full: prowl mission assign <member> --new . One more "
          + "member of a seat: prowl mission assign <seat> --new --prompt - .",
        "   Give a task to a different member: prowl task move <id> --assignment <n> --to <member> . End a member that "
          + "has no more work: prowl mission dismiss <member> .",
      ]
    }
    lines += [
      "3. When the brief is complete, submit the result: prowl mission report --kind result --summary - "
        + "(the report on stdin; add --failed when the work failed). Only this command submits a brief. "
        + "Then end your turn. Prowl refuses the result while the Mission has open work. The error lists it. The "
        + "result names the commits since the Mission started. Prowl cannot list them when a rebase or a reset takes "
        + "the commit of that start out of the history.",
      decision(by: mission.parent),
      "Ask your parent: prowl mission report --kind question --text - . Add --approval when only the person can "
        + "decide. Tell it about progress: prowl mission report --kind progress --text -",
      answer(by: mission.parent),
      "When you return a task for the third time, your parent decides. Your return command asks it.",
      "See the members and the tasks: prowl mission status \(mission.id)",
    ]
    return lines
  }
}
