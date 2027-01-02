import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class MissionCommandTests: XCTestCase {
  func testMultilineSummariesExplainWhereToSendDetails() throws {
    let text = "First\nSecond"
    let task = TaskInput(action: .done, id: "t", assignment: 1, summary: text)
    let report = MissionReportInput(kind: .result, outcome: .succeeded, summary: text)
    let message = try XCTUnwrap(report.validationErrorMessage)
    XCTAssertEqual(task.validationErrorMessage, message)
    XCTAssertTrue(message.contains("--summary on one line"))
    XCTAssertTrue(message.contains("prowl message <pane> --text -"))
    XCTAssertTrue(message.contains("prowl mission report --kind progress --text -"))
  }

  func testAdHocSubmitGate() throws {
    let command = ["mission", "start", "--adhoc", "--seat", "lead=A", "--seat", "dev=B"]
    func start(_ gates: [String]) throws -> MissionStartInput {
      let parsed = try ProwlCommand.parseAsRoot(command + gates.flatMap { ["--gate", $0] })
      return try XCTUnwrap(parsed as? MissionCommand.Start).makeInput()
    }
    let dev = "dev=prowl.review-loop"
    XCTAssertEqual(try start([dev]).gates, ["dev": "prowl.review-loop"])
    XCTAssertNil(try start([]).gates)
    for invalid in [["dev"], ["lead=prowl.review-loop"], [dev, dev], ["other=prowl.review-loop"], ["dev=unknown"]] {
      XCTAssertThrowsError(try start(invalid))
    }
    for seats in [[], ["--seat", "lead=A"]] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission", "start"] + seats + ["--gate", dev])) {
        XCTAssertTrue(ProwlCommand.message(for: $0).contains("requires --adhoc"))
      }
    }
    XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission", "start", "--adhoc"]))
  }

  func testNoCommandCanLiftAnAutomaticPause() {
    for args in [["continue", "m1"], ["unpause", "m1"], ["resume", "m1", "--force"]] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission"] + args))
    }
  }

  func testRootHelpListsMissionsAsAnOptInExperiment() {
    let help = ProwlCommand.helpMessage().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    XCTAssertTrue(help.contains("mission Start and run Missions (experimental, off by default)"), help)
  }

  func testCommandsParse() throws {
    let all = try XCTUnwrap(ProwlCommand.parseAsRoot(["mission", "status", "--json"]) as? MissionCommand.Status)
    XCTAssertNil(all.id)
    let one = try XCTUnwrap(ProwlCommand.parseAsRoot(["mission", "status", "m1"]) as? MissionCommand.Status)
    XCTAssertEqual(one.id, "m1")
    let log = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["mission", "log", "m1", "--after", "7", "--limit", "5000"]) as? MissionCommand.Log)
    XCTAssertEqual([log.after, log.limit], [7, 5_000])
    let start = try XCTUnwrap(
      ProwlCommand.parseAsRoot([
        "mission", "start", "--adhoc", "--seat", "lead=A=B", "--seat", "dev=C", "--new-worktree", "/repo",
        "--branch", "x", "--brief", "-", "--protocol", "rules.md", "--name", "Work",
      ]) as? MissionCommand.Start)
    let input = try start.makeInput(currentDirectory: "/") { value, option in option + value }
    XCTAssertEqual(input.seats, [.init(name: "lead", profile: "A=B"), .init(name: "dev", profile: "C")])
    XCTAssertEqual([input.brief, input.protocolText, input.name], ["--brief-", "--protocolrules.md", "Work"])
    guard case .new(let place) = input.place else { return XCTFail("Expected a new worktree") }
    XCTAssertEqual([place.repository, place.branch], ["/repo", "x"])
    let assign = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["mission", "assign", "dev", "--prompt", "-"]) as? MissionCommand.Assign)
    XCTAssertEqual(try assign.makeInput { _, _ in "Write" }, .init(target: "dev", prompt: "Write"))
    XCTAssertThrowsError(try assign.makeInput { _, _ in " " })
    let report = try XCTUnwrap(
      ProwlCommand.parseAsRoot([
        "mission", "report", "--kind", "result", "--task", "b1", "--assignment", "2", "--failed", "--summary", "-",
      ]) as? MissionCommand.Report)
    XCTAssertEqual(
      try report.makeInput { _, _ in "No" },
      .report(.init(kind: .result, outcome: .failed, summary: "No", task: "b1", assignment: 2)))
    XCTAssertNotNil(try ProwlCommand.parseAsRoot(["mission", "card"]) as? MissionCommand.Card)
    XCTAssertEqual((try ProwlCommand.parseAsRoot(["mission", "close", "m1"]) as? MissionCommand.Close)?.id, "m1")
    for arguments in [
      ["start", "--seat", "lead=A"], ["start", "--adhoc", "--branch", "x"],
      ["start", "--adhoc", "--worktree", "a", "--new-worktree", "b"],
      ["start", "--adhoc", "--brief", "-", "--protocol", "-"], ["assign", "dev"], ["report", "--kind", "result"],
      ["close"], ["close", "m1", "--force"], ["log"], ["log", "m1", "--limit", "0"], ["log", "m1", "--after=-1"], ["status", "a", "b"],
    ] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(["mission"] + arguments))
    }
  }

  func testQuestionsProgressAndRepliesParse() throws {
    func report(_ arguments: [String]) throws -> MissionInput {
      let command = try ProwlCommand.parseAsRoot(["mission", "report", "--kind"] + arguments)
      return try XCTUnwrap(command as? MissionCommand.Report).makeInput { value, option in option + value }
    }
    XCTAssertEqual(
      try report(["question", "--task", "t", "--approval", "--text", "-"]),
      .message(.init(kind: .question, approval: true, task: "t", text: "--text-")))
    XCTAssertEqual(try report(["progress", "--text", "a.md"]), .message(.init(kind: .progress, text: "--texta.md")))
    XCTAssertEqual(
      try report(["result", "--summary", "-", "--force"]),
      .report(.init(kind: .result, outcome: .succeeded, summary: "--summary-", force: true)))
    let reply = try XCTUnwrap(
      ProwlCommand.parseAsRoot(["mission", "reply", "q", "--text", "-"]) as? MissionCommand.Reply)
    XCTAssertEqual(try reply.makeInput { _, _ in "Blue" }, .init(id: "q", text: "Blue"))
    XCTAssertThrowsError(try reply.makeInput { _, _ in " " })
    for arguments in [
      ["progress"], ["progress", "--summary", "-"], ["other", "--text", "-"], ["result", "--text", "-"],
      ["result", "--summary", "-", "--approval"], ["question", "--text", "-", "--failed"],
      ["question", "--text", "-", "--force"],
      ["question", "--text", "-", "--task", "t", "--assignment", "1"],
      ["progress", "--approval", "--text", "-"], ["progress", "--task", "t", "--text", "-"],
    ] {
      XCTAssertThrowsError(try report(arguments), "\(arguments)")
    }
  }

  func testAQuestionOfAMissionNamesItsReplyCommand() {
    var item = InboxItem(id: "q", kind: .question, sender: "Lead", wake: true)
    item.question = .init(id: "q", state: .open)
    item.missionID = "m1"
    item.questionKind = .judgment
    XCTAssertEqual(
      OutputRenderer.inboxReadText(.init(item: item, body: "Which one?")),
      """
      q  question from Lead
      Question q (open)
      Reply with prowl mission reply q --text -, or pass it up with prowl message --forward q
      Which one?
      """)
  }

  func testOpenWorkAndTheReturnLimitAreReadable() throws {
    XCTAssertTrue(
      OutputRenderer.missionReportText(forced).hasSuffix(
        """
        It lists this open work: task t1 has no result; submission 2 of task t2 has no decision; \
        lead did not answer the question q; dev-1 did not read the item i; dev-1 works; lead has a background job.
        """))
    var item = InboxItem(id: "q", kind: .question, sender: "Lead", wake: true)
    (item.question, item.questionKind) = (.init(id: "q", state: .open), .returnLimit)
    // The body has the commands. A plain reply is not one of them.
    XCTAssertFalse(OutputRenderer.inboxReadText(.init(item: item, body: "You decide.")).contains("Reply with"))
    let void = InboxItem(id: "v", kind: .resultVoid, sender: "Prowl", wake: false)
    XCTAssertTrue(OutputRenderer.inboxReadText(.init(item: void, body: "")).contains("It needs no decision."))
    var task = TaskReadPayload(
      id: "t1", assignment: 3, giver: "pane:a", target: assigned.target, prompt: "Do it", state: .completed)
    task.submission = 3
    task.facts = TaskFacts(head: "abc", changedFiles: 1)
    task.facts?.working = ["lead"]
    task.facts?.openWork = [.init(kind: .working, member: "lead")]
    task.question = .init(id: "q", state: .open)
    let text = OutputRenderer.taskReadText(task)
    for line in ["Members that worked at the submission: lead", "Forced with open work: lead works", "Question q (open)"] {
      XCTAssertTrue(text.contains(line), line)
    }
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    let read = CommandResponse(
      ok: true, command: "task.return", schemaVersion: "prowl.cli.task.return.v1", data: try RawJSON(encoding: task))
    for value in [read, CommandResponse(
      ok: true, command: "mission.report", schemaVersion: "prowl.cli.mission.report.v1",
      data: try RawJSON(encoding: forced)), CommandResponse(
      ok: true, command: "inbox", schemaVersion: "prowl.cli.inbox.v1",
      data: try RawJSON(encoding: InboxListPayload(items: [item, void])))] {
      let instance = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
      XCTAssertTrue(try schema.validate(instance: instance).isValid, instance)
    }
  }

  func testTheLeadLearnsHowThePersonDecides() throws {
    func report(_ outcome: DispatchCompletionOutcome) -> MissionReportPayload {
      .init(
        mission: "m1", kind: .result, task: "b1", assignment: 2, submission: 3, outcome: outcome, replayed: false,
        personDecides: true)
    }
    XCTAssertEqual(
      OutputRenderer.missionReportText(report(.succeeded)),
      """
      Sent the result as submission 3 of the brief b1 (assignment 2). The person decides. Tell them that the result is \
      ready and that they can answer here. Then end your turn.
      When they clearly accept it: prowl task accept b1 --assignment 2 --submission 3 --from-person
      When they want changes, first pipe their words to: prowl task return b1 --assignment 2 --submission 3 --reason - \
      --from-person
      Then do the work and send a new result.
      When their answer is not clear, ask them. Do not guess.
      """)
    XCTAssertFalse(OutputRenderer.missionReportText(report(.failed)).contains("task accept"))
    XCTAssertTrue(OutputRenderer.missionReportText(reported).hasSuffix(
      "Your parent decides. End your turn.\nWhen the person accepts the result here, tell them that it is not accepted "
        + "yet, and that they can tell your parent."))
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    let response = CommandResponse(
      ok: true, command: "mission.report", schemaVersion: "prowl.cli.mission.report.v1",
      data: try RawJSON(encoding: report(.succeeded)))
    let instance = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
    XCTAssertTrue(instance.contains(#""person_decides":true"#))
    XCTAssertTrue(try schema.validate(instance: instance).isValid, instance)
  }

  func testTheLeadLearnsWhereThePersonAnswers() throws {
    let question = QuestionReceipt(id: "q1", state: .open)
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func text(_ place: MissionMessagePayload.PersonPlace?) throws -> String {
      let payload = MissionMessagePayload(mission: "m1", question: question, personAnswersIn: place)
      let response = CommandResponse(
        ok: true, command: "mission.report", schemaVersion: "prowl.cli.mission.report.v1",
        data: try RawJSON(encoding: payload))
      let instance = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
      XCTAssertEqual(instance.contains("person_answers_in"), place != nil)
      XCTAssertTrue(try schema.validate(instance: instance).isValid, instance)
      return OutputRenderer.missionMessageText(payload)
    }
    XCTAssertEqual(try text(nil), OutputRenderer.questionText(question))
    XCTAssertTrue(try text(.pane).contains("prowl mission reply q1 --text - --from-person"))
    XCTAssertTrue(try text(.pane).contains("exact words, all of them"))
    XCTAssertTrue(try text(.app).contains("bell menu"))
    XCTAssertFalse(try text(.app).contains("--from-person"))
    XCTAssertEqual(OutputRenderer.missionMessageText(.init(mission: "m1")), "Reported progress of the Mission m1.")
  }

  func testAReplyForThePersonNamesThePerson() throws {
    let plain = try MissionCommand.Reply.parse(["q1", "--text", "-"]).makeInput { _, _ in "Blue" }
    XCTAssertEqual(plain, MissionReplyInput(id: "q1", text: "Blue"))
    let answer = try MissionCommand.Reply.parse(["q1", "--text", "-", "--from-person"]).makeInput { _, _ in "Blue" }
    XCTAssertEqual(answer.fromPerson, true)
  }

  func testTheOpenWorkOfACloseIsReadable() throws {
    let items: [MissionOpenWorkItem] = [
      .init(kind: .question, id: "q"), .init(kind: .child, id: "m2"), .init(kind: .workflow, id: "r1"),
      .init(kind: .pane, member: "dev-1", id: "p1", reasons: [.agentActive, .recentInput]),
      .init(kind: .pane, id: "p2", reasons: [.longRunningCommand]),
    ]
    XCTAssertEqual(
      items.map(\.text),
      [
        "the question q has no answer", "the child Mission m2 is not closed", "the workflow run r1 did not end",
        "the pane p1 of dev-1 is protected (agent_active, recent_input)",
        "the pane p2 is protected (long_running_command)",
      ])
    let json = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
    XCTAssertEqual(try JSONDecoder().decode([MissionOpenWorkItem].self, from: Data(json.utf8)), items)
    XCTAssertEqual(
      OutputRenderer.missionCloseText(.init(mission: "m1", panes: ["p1", "p2"], replayed: false)),
      "Closed the Mission m1 and 2 panes. Its worktree and branch are still there. No Mission uses them now.")
    XCTAssertEqual(
      OutputRenderer.missionCloseText(.init(mission: "m1", panes: [], replayed: true)),
      "The Mission m1 was closed before.")
    XCTAssertEqual(
      OutputRenderer.missionReopenText(reopened),
      """
      Reopened the Mission m1. It has no open task.
        lead: pane \(assigned.target.pane.id)
        dev-1: gone. No session\\u{1B}
      Give the lead a new brief: prowl mission assign lead --mission m1 --prompt -
      The person can also type the request into the pane of the lead.
      """)
    let waiting = MissionReopenPayload(
      mission: "m1", members: [.init(name: "lead", target: assigned.target, problem: "Look at its pane")])
    XCTAssertEqual(
      OutputRenderer.missionReopenText(waiting),
      """
      Reopened the Mission m1. It has no open task.
        lead: pane \(assigned.target.pane.id). Look at its pane
      The lead is not ready for work. When it is, give it a new brief: \
      prowl mission assign lead --mission m1 --prompt -
      The person can also type the request into the pane of the lead.
      """)
    var item = InboxItem(id: "i", kind: .missionClosed, sender: "Prowl", wake: true)
    item.missionID = "m1"
    XCTAssertTrue(
      OutputRenderer.inboxReadText(.init(item: item, body: ""))
        .contains("The person closed the Mission m1. Its open work is cancelled."))
    var moved = InboxItem(id: "i", kind: .missionReassigned, sender: "Prowl", wake: true)
    moved.missionID = "m1"
    let current = "a different agent the parent of the Mission m1"
    XCTAssertTrue(OutputRenderer.inboxReadText(.init(item: moved, body: "")).contains(current))
    moved.historical = true
    XCTAssertFalse(OutputRenderer.inboxReadText(.init(item: moved, body: "")).contains(current))
  }

  func testAResumedTreeIsReadable() {
    let gone =
      "The parent agent is gone, so results and questions wait for it. To bring it back: prowl mission resume m1. "
      + "The person can also decide on a result with prowl task accept or prowl task return, or choose a new parent "
      + "in the sidebar of Prowl."
    let notBack =
      "The parent agent did not come back, so results and questions wait for it. The person can decide on a result "
      + "with prowl task accept or prowl task return, or choose a new parent in the sidebar of Prowl."
    XCTAssertEqual(
      OutputRenderer.missionResumeText(resumedTree),
      """
      coordinator a9: did not start. No session
      m1  Work (running)
        lead: resumed, pane \(assigned.target.pane.id), open tasks: b1
        dev-1: new session, because the last one cannot continue, pane \(assigned.target.pane.id)
        dev-2: gone. No work
        \(notBack)
      m2  Other (interrupted)
        Nothing started here. The worktree is not available.
      """)
    XCTAssertTrue(
      OutputRenderer.missionStatusText(.init(missions: [mission(parent: "a9", isGone: true)])).contains(gone))
    // `mission resume` refuses a closed Mission.
    let closed = mission(parent: "a9", isGone: true, state: .closed)
    XCTAssertFalse(OutputRenderer.missionStatusText(.init(missions: [closed])).contains("mission resume"))
  }

  func testAFailedResumeShowsTheWholeResult() throws {
    let error = CommandError(code: "X", message: "No lead.", details: try RawJSON(encoding: resumedTree))
    XCTAssertEqual(
      OutputRenderer.errorText(error, command: "mission.resume"),
      "error [X]: No lead.\n" + OutputRenderer.missionResumeText(resumedTree))
  }

  func testMergeReasonInStatusTextAndJSON() throws {
    let reason = "Review this result manually."
    let value = mission(parent: nil, mergeReason: reason)
    let output = OutputRenderer.missionStatusText(.init(missions: [value]))
    XCTAssertTrue(output.contains(reason))
    let json = try JSONEncoder().encode(value)
    XCTAssertTrue(String(decoding: json, as: UTF8.self).contains("merge_close_reason"))
    XCTAssertEqual(try JSONDecoder().decode(MissionStatus.self, from: json).summary?.mergeCloseReason, reason)
  }

  func testAnInterruptedMissionNamesTheCommand() {
    func text(_ summary: MissionSummaryState, isGone: Bool = false) -> String {
      let mission = mission(parent: "a9", isGone: isGone, state: .interrupted, summary: summary)
      return OutputRenderer.missionStatusText(.init(missions: [mission]))
    }
    XCTAssertTrue(text(.problem).contains("To bring back its sessions: prowl mission resume m1"))
    // Its lead starts already.
    XCTAssertFalse(text(.running).contains("mission resume"))
    XCTAssertEqual(text(.problem, isGone: true).components(separatedBy: "mission resume").count, 2)
  }

  private var resumedTree: MissionResumePayload {
    .init(
      mission: "m1", coordinator: .init(agentID: "a9", result: .failed, problem: "No session"),
      missions: [
        .init(
          id: "m1", name: "Work", state: .running, parent: .init(agentID: "a9", isGone: true),
          members: [
            .init(name: "lead", result: .resumed, target: assigned.target, continued: ["b1"]),
            .init(name: "dev-1", result: .newSession, target: assigned.target),
            .init(name: "dev-2", result: .gone, problem: "No work"),
          ]),
        .init(
          id: "m2", name: "Other", state: .interrupted, parent: .init(agentID: "a1"), members: [],
          problem: "Nothing started here. The worktree is not available."),
      ])
  }

  private var reopened: MissionReopenPayload {
    .init(
      mission: "m1",
      members: [
        .init(name: "lead", target: assigned.target), .init(name: "dev-1", target: nil, problem: "No session\u{1b}"),
      ])
  }

  private let forced = MissionReportPayload(
    mission: "m1", kind: .result, task: "b1", assignment: 1, submission: 1, outcome: .succeeded, replayed: false,
    openWork: [
      .init(kind: .task, id: "t1", assignment: 1), .init(kind: .task, id: "t2", assignment: 1, submission: 2),
      .init(kind: .question, member: "lead", id: "q"), .init(kind: .unread, member: "dev-1", id: "i"),
      .init(kind: .working, member: "dev-1"), .init(kind: .background, member: "lead"),
    ])

  func testWireCommandsAndText() throws {
    for (input, name) in [
      (MissionInput.status(id: nil), "mission.status"), (.status(id: "m1"), "mission.status"),
      (.log(.init(id: "m1", after: 1, limit: 2)), "mission.log"), (.card, "mission.card"),
      (
        .start(
          .init(
            seats: [.init(name: "lead", profile: "A")], place: .new(.init(repository: "r")), brief: "b",
            protocolText: "p", name: "n")), "mission.start"
      ),
      (.assign(.init(target: "dev", mission: "m1", prompt: "p")), "mission.assign"),
      (.dismiss(.init(member: "dev-1", force: true)), "mission.dismiss"),
      (
        .report(.init(kind: .result, outcome: .failed, summary: "s", task: "t", assignment: 1)), "mission.report"
      ),
      (.message(.init(kind: .question, approval: true, task: "t", text: "Which one?")), "mission.report"),
      (.reply(.init(id: "q", text: "Blue")), "mission.reply"), (.close(id: "m1"), "mission.close"),
      (.reopen(id: "m1"), "mission.reopen"), (.resume(id: "m1"), "mission.resume"),
    ] {
      let data = try JSONEncoder().encode(CommandEnvelope(output: .json, command: .mission(input)))
      let command = try JSONDecoder().decode(CommandEnvelope.self, from: data).command
      XCTAssertEqual(command.name, name)
      guard case .mission(let result) = command else { return XCTFail("Expected a mission command") }
      XCTAssertEqual(result, input)
    }
    XCTAssertEqual(OutputRenderer.missionStatusText(.init(missions: [])), "No open Missions.")
    XCTAssertEqual(
      OutputRenderer.missionStatusText(.init(missions: [mission(parent: "a9")])),
      """
      m1  Work\\u{1B} (running)
        needs you: The lead asks for your approval.
        waits for the person: approval q1 from lead, since 2026-12-28T00:00:00.000Z
        worktree: /w (started on main)
        parent: agent a9
        seats: lead, dev
        lead: live, agent a1, pane p1
        dev-1: starting
        workflow role reviewer: live, pane p2, run r1, started by dev-1
        workflow role reviewer: starting, run r2
        brief b1: accepted, lead, assignment 2, submission 3
        task t1: pending, assignment 1
        task t2: interrupted, dev-1, assignment 1 (the member starts again and continues it, do not give it again)
        progress (2026-12-28T00:00:00.000Z): Half
      """)
    XCTAssertTrue(
      OutputRenderer.missionStartText(.init(mission: mission(parent: "a9"), brief: "b1"))
        .hasSuffix("The lead has the brief b1. Its result comes to your inbox."))
    XCTAssertTrue(
      OutputRenderer.missionStartText(.init(mission: mission(parent: nil), brief: "b1"))
        .hasSuffix("The lead has the brief b1. Read its result with: prowl task read b1"))
    XCTAssertTrue(
      OutputRenderer.missionStartText(
        .init(mission: mission(parent: nil), brief: nil, warnings: [.init(code: "W", message: "slow\u{1b}")])
      ).hasSuffix("The lead waits for you. Type into its pane.\nWarning: slow\\u{1B}"))
    XCTAssertEqual(
      OutputRenderer.missionAssignText(assigned),
      "Started dev-1 with task t1\n  status: delivered\n  pane: \(assigned.target.pane.id)")
    XCTAssertTrue(OutputRenderer.missionReportText(reported).hasPrefix("Sent the result as submission 1 of the brief b1"))
    XCTAssertEqual(
      OutputRenderer.missionLogText(log),
      """
      8  2026-12-28T00:00:00.000Z  mission.started  app
      9  2026-12-28T00:00:00.000Z  task.read  lead  b1  app
      More events: use --after 9
      """)
    XCTAssertEqual(OutputRenderer.missionLogText(.init(id: "m1", events: [], next: nil)), "No events.")
  }

  func testTheTextAddsWhatTheLineDoesNotHave() {
    var mission = mission(parent: "a9", identity: root)
    XCTAssertTrue(
      OutputRenderer.missionStatusText(.init(missions: [mission])).contains(
        "\n  parent: agent a9 (Coordinator, pane p9)\n"))
    mission = self.mission(parent: "a9", identity: .init(agentID: "a9", name: "Coordinator"), isGone: true)
    XCTAssertTrue(
      OutputRenderer.missionStatusText(.init(missions: [mission]))
        .contains("\n  parent: agent a9 (Coordinator)\n"))
    var task = TaskReadPayload(
      id: "t1", assignment: 1, giver: "pane:p9", target: target, prompt: "Do it", state: .interrupted)
    task.viewer = .holder
    task.giverAgent = root
    XCTAssertTrue(
      OutputRenderer.taskReadText(task).hasPrefix(
        "Task t1 (interrupted), assignment 1, from pane:p9 (Coordinator, agent a9) Do not start this task.\n"))
    // The giver of a settled task can be in a new pane.
    task.giverAgent = .init(agentID: "a9", paneID: "p10", name: "Coordinator")
    XCTAssertTrue(OutputRenderer.taskReadText(task).contains("from pane:p9 (Coordinator, agent a9, pane p10) Do not"))
    func event(_ agent: AgentIdentity?) -> String {
      let event = MissionLogEvent(
        sequence: 1, time: "T", actor: "pane:p9", actorAgent: agent, kind: "mission.registered", member: nil)
      return OutputRenderer.missionLogText(.init(id: "m1", events: [event], next: nil))
    }
    XCTAssertEqual(event(root), "1  T  mission.registered  pane:p9 (Coordinator, agent a9)")
    // The actor has the pane already.
    XCTAssertEqual(event(.init(paneID: "p9")), "1  T  mission.registered  pane:p9")
  }

  func testTheSchemaKnowsTheIdentityOfAnAgent() throws {
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func check(_ command: String, _ payload: some Encodable, _ keys: String...) throws {
      let response = CommandResponse(
        ok: true, command: command, schemaVersion: "prowl.cli.\(command).v1", data: try RawJSON(encoding: payload))
      let instance = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
      for key in keys { XCTAssertTrue(instance.contains("\"\(key)\":"), key) }
      XCTAssertTrue(try schema.validate(instance: instance).isValid, instance)
      let wrong = instance.replacingOccurrences(of: "\"name\":\"Coordinator\"", with: "\"name\":1")
      XCTAssertNotEqual(wrong, instance)
      XCTAssertFalse(try schema.validate(instance: wrong).isValid, command)
    }
    var decision = TaskGateReview.Decision(actor: "a9", reason: nil, facts: .init())
    decision.actorAgent = root
    try check(
      "mission.status", MissionStatusPayload(missions: [mission(parent: nil, decision: decision)]), "actor_agent")
    try check("mission.status", MissionStatusPayload(missions: [mission(parent: "a9", identity: root)]))
    for key in ["giver_agent", "holder_agent"] {
      var task = TaskReadPayload(
        id: "t1", assignment: 1, giver: "pane:p9", target: target, prompt: "Do it", state: .completed)
      if key == "giver_agent" { task.giverAgent = root } else { task.holderAgent = root }
      try check("task.read", task, key)
    }
    let event = MissionLogEvent(
      sequence: 1, time: "T", actor: "pane:p9", actorAgent: root, kind: "mission.registered", member: nil)
    try check("mission.log", MissionLogPayload(id: "m1", events: [event], next: nil), "actor_agent")
    var item = InboxItem(id: "i", kind: .progress, sender: "Coordinator (p9)", senderAgentID: "a9", wake: false)
    item.senderAgent = root
    try check("inbox", InboxListPayload(items: [item]), "sender_agent")
    try check(
      "mission.resume",
      MissionResumePayload(
        mission: "m1", coordinator: .init(agentID: "a9", name: "Coordinator", result: .resumed, paneID: "p9"),
        missions: []))
  }

  func testSchemaAcceptsBothAnswersAndRefusesOthers() throws {
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func encoded(_ command: String, _ payload: some Encodable) throws -> String {
      let response = CommandResponse(
        ok: true, command: command, schemaVersion: "prowl.cli.\(command).v1", data: try RawJSON(encoding: payload))
      // The changes below match text, so the keys need a fixed order.
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      return String(decoding: try encoder.encode(response), as: UTF8.self)
    }
    let decision = TaskGateReview.Decision(actor: "a1", reason: "Verified", facts: .init(head: "A", changedFiles: 1))
    let gated = try encoded("mission.status", MissionStatusPayload(missions: [mission(parent: nil, decision: decision)]))
    XCTAssertTrue(try schema.validate(instance: gated).isValid)
    XCTAssertTrue(gated.contains("Verified"))
    var task = TaskReadPayload(id: "t1", assignment: 1, giver: "a1", target: target, prompt: "Test", state: .completed)
    task.gate = TaskGatePayload(workflow: "prowl.review-loop", attempt: 1, state: .completed, run: nil)
    task.gate?.review = .init(
      verdict: .clean, summary: "Done", problem: nil, review: decision.facts, end: decision.facts)
    task.gate?.acceptance = decision
    let accepted = try encoded("task.accept", task)
    XCTAssertTrue(try schema.validate(instance: accepted).isValid)
    XCTAssertFalse(try schema.validate(instance: accepted.replacingOccurrences(of: "clean", with: "unknown")).isValid)
    for parent in ["a9", nil] {
      let status = try encoded("mission.status", MissionStatusPayload(missions: [mission(parent: parent)]))
      XCTAssertTrue(try schema.validate(instance: status).isValid)
      let wrong = status.replacingOccurrences(of: #""state":"running""#, with: #""state":"done""#)
      XCTAssertNotEqual(wrong, status)
      XCTAssertFalse(try schema.validate(instance: wrong).isValid)
    }
    let pause = MissionStatusPause(all: true, individual: .person, waitingReports: 2, reason: "Both pauses apply.")
    let tree = try encoded("mission.resume", resumedTree)
    let value = String(decoding: try JSONEncoder().encode(pause), as: UTF8.self)
    let heldTree = tree.replacingOccurrences(of: #""members":["#, with: "\"pause\":\(value),\"members\":[")
    XCTAssertNotEqual(tree, heldTree)
    XCTAssertTrue(try schema.validate(instance: heldTree).isValid)
    let answer = try JSONDecoder().decode(CommandResponse.self, from: Data(heldTree.utf8))
    let decoded = try XCTUnwrap(answer.data).decode(as: MissionResumePayload.self)
    XCTAssertTrue(OutputRenderer.missionResumeText(decoded).contains(pause.reason))
    let held = MissionReopenPayload(mission: reopened.mission, members: reopened.members, pause: pause)
    let heldText = OutputRenderer.missionReopenText(held)
    XCTAssertTrue(heldText.contains(pause.reason))
    XCTAssertFalse(heldText.contains("Give the lead a new brief"))
    let waiting = MissionReopenPayload(
      mission: reopened.mission, members: [.init(name: "lead", target: assigned.target, problem: "Look at its pane")],
      pause: pause)
    let waitingText = OutputRenderer.missionReopenText(waiting)
    XCTAssertTrue(waitingText.contains("Look at its pane"))
    XCTAssertTrue(waitingText.contains(pause.reason))
    XCTAssertFalse(waitingText.contains("prowl mission assign"))
    let heldResponse = try encoded("mission.reopen", held)
    XCTAssertTrue(try schema.validate(instance: heldResponse).isValid)
    let automatic = heldResponse.replacingOccurrences(of: #""individual":"person""#, with: #""individual":"automatic""#)
    XCTAssertNotEqual(automatic, heldResponse)
    XCTAssertTrue(try schema.validate(instance: automatic).isValid)
    let reply = try JSONDecoder().decode(CommandResponse.self, from: Data(automatic.utf8))
    let stillPaused = try XCTUnwrap(reply.data).decode(as: MissionReopenPayload.self)
    let reopenText = OutputRenderer.missionReopenText(stillPaused)
    XCTAssertTrue(reopenText.hasPrefix("Reopened the Mission m1. The automatic pause is still in effect."))
    XCTAssertTrue(reopenText.contains(pause.reason))
    XCTAssertFalse(reopenText.contains("prowl mission assign"))
    let queued = automatic.replacingOccurrences(of: #""waiting_reports":2"#, with: #""waiting_reports":2,"waiting_inbox":3"#)
    XCTAssertNotEqual(queued, automatic)
    XCTAssertTrue(try schema.validate(instance: queued).isValid)
    let empty = queued.replacingOccurrences(of: #""waiting_inbox":3"#, with: #""waiting_inbox":0"#)
    XCTAssertFalse(try schema.validate(instance: empty).isValid)
    let invalidHold = heldResponse.replacingOccurrences(of: #""waiting_reports":2"#, with: #""waiting_reports":-1"#)
    XCTAssertNotEqual(heldResponse, invalidHold)
    XCTAssertFalse(try schema.validate(instance: invalidHold).isValid)
    let paused = try encoded("mission.status", MissionStatusPayload(missions: [mission(parent: "a9", pause: pause)]))
    XCTAssertTrue(try schema.validate(instance: paused).isValid)
    let invalid = paused.replacingOccurrences(of: #""waiting_reports":2"#, with: #""waiting_reports":-1"#)
    XCTAssertNotEqual(invalid, paused)
    XCTAssertFalse(try schema.validate(instance: invalid).isValid)
    let response = try JSONDecoder().decode(CommandResponse.self, from: Data(paused.utf8))
    let payload = try XCTUnwrap(response.data).decode(as: MissionStatusPayload.self)
    XCTAssertTrue(OutputRenderer.missionStatusText(payload).contains("Both pauses apply."))
    let matching = paused.replacingOccurrences(
      of: "The lead asks for your approval.", with: pause.reason + " The lead is gone.")
    XCTAssertNotEqual(matching, paused)
    let same = try JSONDecoder().decode(CommandResponse.self, from: Data(matching.utf8))
    let samePayload = try XCTUnwrap(same.data).decode(as: MissionStatusPayload.self)
    XCTAssertEqual(OutputRenderer.missionStatusText(samePayload).components(separatedBy: pause.reason).count, 2)
    let events = try encoded("mission.log", log)
    XCTAssertTrue(try schema.validate(instance: events).isValid)
    let body = events.replacingOccurrences(of: #""kind":"#, with: #""body":"text","kind":"#)
    XCTAssertFalse(try schema.validate(instance: body).isValid)
    let question = QuestionReceipt(id: "q", state: .open)
    var item = InboxItem(id: "q", kind: .question, sender: "Lead", senderAgentID: "a", wake: true)
    (item.question, item.missionID, item.questionKind) = (question, "m1", .approval)
    var progress = InboxItem(id: "p", kind: .progress, sender: "Lead", senderAgentID: "a", wake: false)
    progress.missionID = "m1"
    let asked = try encoded("mission.report", MissionMessagePayload(mission: "m1", question: question))
    let mixed = asked.replacingOccurrences(of: #""kind":"question""#, with: #""kind":"progress""#)
    XCTAssertNotEqual(mixed, asked)
    XCTAssertFalse(try schema.validate(instance: mixed).isValid)
    let progressed = try encoded("mission.report", MissionMessagePayload(mission: "m1"))
    let homeless = progressed.replacingOccurrences(of: #""mission":"m1""#, with: "")
      .replacingOccurrences(of: ",}", with: "}").replacingOccurrences(of: "{,", with: "{")
    XCTAssertNotEqual(homeless, progressed)
    XCTAssertNoThrow(try JSONDecoder().decode(CommandResponse.self, from: Data(homeless.utf8)))
    XCTAssertFalse(try schema.validate(instance: homeless).isValid)
    let started = MissionStartPayload(
      mission: mission(parent: nil), brief: "b1", warnings: [.init(code: "W", message: "w")])
    for text in [
      try encoded("mission.start", started),
      try encoded("mission.start", MissionStartPayload(mission: mission(parent: nil), brief: nil)),
      try encoded("mission.assign", assigned), try encoded("mission.assign", resumed),
      try encoded("mission.dismiss", dismissed), try encoded("mission.report", reported),
      try encoded("mission.card", MissionCardPayload(mission: "m1", member: "lead", text: "You are lead")),
      try encoded("mission.close", MissionClosePayload(mission: "m1", panes: ["p1"], replayed: false)),
      try encoded("mission.reopen", reopened), try encoded("mission.resume", resumedTree),
      try encoded("mission.status", MissionStatusPayload(missions: [mission(parent: "a9", isGone: true)])),
      try encoded("mission.report", MissionMessagePayload(mission: "m1")),
      try encoded("mission.report", MissionMessagePayload(mission: "m1", question: question)),
      // The question of a coordinator is in no Mission.
      try encoded("mission.report", MissionMessagePayload(mission: nil, question: question)),
      try encoded("mission.reply", question), try encoded("inbox", InboxListPayload(items: [item, progress])),
    ] {
      XCTAssertTrue(try schema.validate(instance: text).isValid, text)
      let extra = text.replacingOccurrences(of: #""data":{"#, with: #""data":{"extra":1,"#)
      XCTAssertNotEqual(extra, text)
      XCTAssertFalse(try schema.validate(instance: extra).isValid)
    }
    let assignment = try encoded("mission.assign", assigned)
    let partial = assignment.replacingOccurrences(of: #""status":"delivered","#, with: "")
    XCTAssertNotEqual(partial, assignment)
    XCTAssertFalse(try schema.validate(instance: partial).isValid)
    let failure = CommandResponse(
      ok: false, command: "mission.status", schemaVersion: "prowl.cli.mission.status.v1",
      error: CommandError(code: CLIErrorCode.missionsDisabled, message: "off"))
    let text = String(decoding: try JSONEncoder().encode(failure), as: UTF8.self)
    XCTAssertTrue(try schema.validate(instance: text).isValid)
  }

  private func mission(
    parent: String?, identity: AgentIdentity? = nil, isGone: Bool = false, state: MissionState = .running, summary: MissionSummaryState = .needsYou,
    pause: MissionStatusPause? = nil, decision: TaskGateReview.Decision? = nil, mergeReason: String? = nil
  ) -> MissionStatus {
    MissionStatus(
      id: "m1", name: "Work\u{1b}", state: state, created: "2026-12-28T00:00:00.000Z",
      worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"),
      parent: .init(agentID: parent, paneID: identity?.paneID, name: identity?.name, isGone: isGone),
      seats: [.init(name: "lead", profileID: "x"), .init(name: "dev", profileID: "y", gate: decision == nil ? nil : "prowl.review-loop")],
      members: [
        .init(name: "lead", seat: "lead", lead: true, state: .live, agentID: "a1", paneID: "p1"),
        .init(name: "dev-1", seat: "dev", lead: false, state: .starting, agentID: nil, paneID: nil),
      ],
      tasks: [
        .init(id: "b1", brief: true, member: "lead", state: .completed, assignment: 2, submission: 3, decision: .accepted),
        .init(
          id: "t1", brief: false, member: nil, state: decision == nil ? .pending : .completed, assignment: 1,
          submission: decision == nil ? nil : 1, decision: decision == nil ? nil : .accepted, acceptance: decision),
        .init(
          id: "t2", brief: false, member: "dev-1", state: .interrupted, isResuming: true, assignment: 1,
          submission: nil, decision: nil),
      ],
      progress: .init(time: "2026-12-28T00:00:00.000Z", text: "Half"),
      workflowPanes: [
        .init(runID: "r1", role: "reviewer", member: "dev-1", state: .live, paneID: "p2"),
        .init(runID: "r2", role: "reviewer", member: nil, state: .starting, paneID: nil),
      ],
      summary: .init(state: summary, reason: "The lead asks for your approval.", mergeCloseReason: mergeReason),
      needsYou: [.init(kind: .approval, id: "q1", member: "lead", task: "b1", time: "2026-12-28T00:00:00.000Z")], pause: pause)
  }

  private let root = AgentIdentity(agentID: "a9", paneID: "p9", name: "Coordinator")

  private let target = TabTarget(
    worktree: .init(id: "/w", name: "w", path: "/w", rootPath: "/w", kind: "git"),
    tab: .init(id: "T", title: "Tab", selected: true), pane: .init(id: "P", title: "Pane", cwd: "/w", focused: false))

  private var assigned: MissionAssignPayload {
    MissionAssignPayload(
      mission: "m1", member: "dev-1", started: true, target: target, task: .init(id: "t1", status: .delivered))
  }

  private var resumed: MissionAssignPayload {
    MissionAssignPayload(
      mission: "m1", member: "dev-1", session: .resumed, target: target, task: nil, continued: ["t1", "t2"])
  }

  func testAssignTakesASessionInsteadOfATask() throws {
    func input(_ arguments: String...) throws -> MissionAssignInput {
      let command = try MissionCommand.Assign.parse(["dev-1"] + arguments)
      return try command.makeInput { value, _ in value }
    }
    XCTAssertEqual(try input("--resume"), .init(target: "dev-1", session: .resume))
    XCTAssertEqual(try input("--new", "--prompt", "Go"), .init(target: "dev-1", prompt: "Go", session: .new))
    XCTAssertThrowsError(try input())
    XCTAssertThrowsError(try input("--new", "--resume"))
  }

  func testAssignTextSaysWhatHappenedToTheMember() {
    XCTAssertEqual(
      OutputRenderer.missionAssignText(assigned), "Started dev-1 with task t1\n  status: delivered\n  pane: P")
    XCTAssertEqual(OutputRenderer.missionAssignText(resumed), "Resumed dev-1\n  pane: P\n  open tasks: t1, t2")
    let renewed = MissionAssignPayload(
      mission: "m1", member: "dev-1", session: .new, target: target, task: .init(id: "t1", status: .delivered))
    XCTAssertEqual(
      OutputRenderer.missionAssignText(renewed),
      "dev-1 has a new session with task t1\n  status: delivered\n  pane: P")
  }

  func testDismissNamesWhatItEnded() throws {
    XCTAssertFalse(try MissionCommand.Dismiss.parse(["dev-1"]).force)
    XCTAssertTrue(try MissionCommand.Dismiss.parse(["dev-1", "--force"]).force)
    XCTAssertEqual(
      OutputRenderer.missionDismissText(dismissed),
      "Dismissed dev-1.\n  cancelled tasks: t1, t2\n  questions with no answer: q1\nWarning: w")
    XCTAssertEqual(
      OutputRenderer.missionDismissText(.init(mission: "m1", member: "dev-1", replayed: true)),
      "dev-1 was dismissed before.")
  }

  func testMoveTakesAPaneOrAMember() {
    func problem(_ destination: String) -> String? {
      TaskInput(action: .move, id: "t1", assignment: 1, destination: destination).validationErrorMessage
    }
    for name in ["p3", UUID().uuidString, "dev", "dev-1"] { XCTAssertNil(problem(name), name) }
    for name in ["", "Dev", "p0 x", "-1"] { XCTAssertNotNil(problem(name), name) }
    XCTAssertFalse(TaskInput.isMember("p3"))
  }

  private let dismissed = MissionDismissPayload(
    mission: "m1", member: "dev-1", cancelled: ["t1", "t2"], unanswered: ["q1"],
    warnings: [.init(code: "W", message: "w")])

  private let reported = MissionReportPayload(
    mission: "m1", kind: .result, task: "b1", assignment: 1, submission: 1, outcome: .succeeded, replayed: false)

  private let log = MissionLogPayload(
    id: "m1",
    events: [
      .init(sequence: 8, time: "2026-12-28T00:00:00.000Z", actor: "app", kind: "mission.started", member: nil),
      .init(sequence: 9, time: "2026-12-28T00:00:00.000Z", actor: "app", kind: "task.read", member: "lead", task: "b1"),
    ], next: 9)
}
