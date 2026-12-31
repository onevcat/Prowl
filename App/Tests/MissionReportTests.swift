import ComposableArchitecture
import Foundation
import GhosttyKit
import ProwlCLIShared
import Testing

@testable import Prowl

/// `root` is a coordinator. It started `m1` with `lead` and `dev`, and `lead` started `m2` with `child`.
/// A person started `solo` with `alone`.
@MainActor
struct MissionReportTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private let store: CoordinationStore
  private let panes: [String: UUID]

  init() throws {
    panes = ["root", "lead", "dev", "child", "alone"].reduce(into: [:]) { $0[$1] = UUID() }
    store = try Self.start(at: root, panes)
  }

  private static func start(at root: URL, _ panes: [String: UUID]) throws -> CoordinationStore {
    let store = try CoordinationStore(baseDirectory: root)
    try store.startAgent(
      AgentRecord(
        id: "root", created: Date(), changed: Date(), state: .live, profileID: "p", runtime: "claude",
        sessionID: "s", worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"), lastPane: ""))
    for (agent, pane) in panes { store.locateInbox(agentID: agent, at: pane) }
    for (id, lead, parent) in [("m1", "lead", "root"), ("m2", "child", "lead"), ("solo", "alone", "")] {
      let folder = root.appending(path: "worktrees/\(id)", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let start = MissionRegistration(
        id: id, name: id,
        worktree: .init(name: id, detail: "", location: .local(folder), repositoryLocation: .local(root)),
        parent: parent.isEmpty ? .person : .agent(agentID: parent),
        seats: [.init(name: "lead", profileID: "p"), .init(name: "dev", profileID: "p")])
      let launch = try #require(try store.registerMission(start).lead)
      try store.bind(launch, to: try #require(panes[lead]), agentID: lead)
    }
    let member = try store.reserve([.member(seat: "dev")], in: "m1")
    try store.bind(member[0], to: try #require(panes["dev"]), agentID: "dev")
    return store
  }

  private func cleanUp() { try? FileManager.default.removeItem(at: root) }

  private func report(
    _ kind: MissionQuestionKind, from agent: String, id: String = "q", taskID: String? = nil
  ) throws -> QuestionReceipt {
    return try store.reportQuestion(
      id: id, kind: kind, from: (try #require(panes[agent]), agent), taskID: taskID, text: "Which one?"
    ).receipt
  }

  // MARK: - Where a question goes

  @Test func aQuestionOfALeadGoesToItsParentAgent() throws {
    defer { cleanUp() }
    #expect(try report(.judgment, from: "lead").state == .open)
    let item = try #require(try store.unreadInbox(for: "root").first)
    #expect(item.kind == .question && item.wake && item.missionID == "m1" && item.senderAgentID == "lead")
    #expect(try store.readInbox(id: "q", for: "root")?.body == "Which one?")
    #expect(try store.needsYou().isEmpty)
    _ = try store.replyToQuestion(id: "q", by: "root", sender: "Root", text: "Blue")
    #expect(try store.unreadInbox(for: "lead").map(\.kind) == [.reply])
  }

  @Test func aQuestionAtTheRootGoesToThePerson() throws {
    defer { cleanUp() }
    _ = try report(.judgment, from: "alone")
    let item = try #require(try store.needsYou().first)
    #expect(item.id == "q" && item.kind == .question(.judgment) && item.missionID == "solo" && item.agentID == "alone")
    #expect(item.text == "Which one?")
    _ = try store.replyToQuestion(id: "q", by: CoordinationStore.personID, sender: "The person", text: "Blue")
    #expect(try store.needsYou().isEmpty)
    let reply = try #require(try store.unreadInbox(for: "alone").first)
    #expect(try store.readInbox(id: reply.id, for: "alone")?.body == "Blue")
  }

  @Test func anApprovalGoesToThePersonFromEachDepth() throws {
    defer { cleanUp() }
    _ = try report(.approval, from: "child")
    #expect(try store.needsYou().map(\.missionID) == ["m2"])
    #expect(try store.unreadInbox(for: "lead").isEmpty)
    #expect(throws: QuestionFailure.notFound) {
      try store.replyToQuestion(id: "q", by: "lead", sender: "Lead", text: "Yes")
    }
    #expect(throws: QuestionFailure.notFound) { try store.forwardQuestion(id: "q", by: "lead", sender: "Lead") }
  }

  @Test func onlyALeadReports() throws {
    defer { cleanUp() }
    #expect(throws: MissionReportFailure.noAsker) { try report(.judgment, from: "dev") }
    for agent in ["dev", "root"] {
      #expect(throws: MissionReportFailure.notLead) {
        _ = try store.reportProgress(from: (try #require(panes[agent]), agent), text: "Half")
      }
    }
    #expect(try store.needsYou().isEmpty)
  }

  /// The question waits in the inbox: a resume of the parent brings its line.
  @Test func aQuestionIsKeptWhileTheParentIsNotRunning() throws {
    defer { cleanUp() }
    store.locateInbox(agentID: "root", at: nil)
    #expect(try report(.judgment, from: "lead").state == .open)
    #expect(try store.unreadInbox(for: "root").map(\.id) == ["q"])
  }

  // MARK: - Up the tree

  @Test func aQuestionGoesUpOneLevelAtATimeAndTheReplyComesDown() throws {
    defer { cleanUp() }
    _ = try report(.judgment, from: "child")
    let second = try store.forwardQuestion(id: "q", by: "lead", sender: "Lead")
    #expect(try store.unreadInbox(for: "root").map(\.id) == [second.id])
    #expect(try store.needsYou().isEmpty)
    let third = try store.forwardQuestion(id: second.id, by: "root", sender: "Root")
    let item = try #require(try store.needsYou().first)
    #expect(item.id == third.id && item.text == "Which one?" && item.agentID == "root")

    // Nobody owes an answer now except the person, who has no turn.
    for agent in ["lead", "root"] {
      for _ in 0..<2 { try store.turnEnded(for: agent) }
    }
    #expect(try store.question(id: "q").state == .open)
    #expect(try store.unreadInbox(for: "child").isEmpty)

    _ = try store.replyToQuestion(id: third.id, by: CoordinationStore.personID, sender: "The person", text: "Blue")
    #expect(try store.unreadInbox(for: "root").map(\.kind) == [.question, .reply])
    _ = try store.replyToQuestion(id: second.id, by: "root", sender: "Root", text: "Blue")
    _ = try store.replyToQuestion(id: "q", by: "lead", sender: "Lead", text: "Blue")
    #expect(try store.question(id: "q").state == .answered)
  }

  @Test func aQuestionOfAMemberGoesFromItsLeadToTheParent() throws {
    defer { cleanUp() }
    _ = try store.ask(id: "q", from: (try #require(panes["dev"]), "Dev"), to: "lead", taskID: nil, text: "Which one?")
    let passed = try store.forwardQuestion(id: "q", by: "lead", sender: "Lead")
    let item = try #require(try store.unreadInbox(for: "root").first)
    #expect(item.id == passed.id && item.missionID == "m1")
  }

  @Test func aQuestionDoesNotComeBackToAnAgentThatAskedIt() throws {
    defer { cleanUp() }
    _ = try store.ask(id: "q", from: (try #require(panes["lead"]), "Lead"), to: "dev", taskID: nil, text: "Which one?")
    #expect(throws: QuestionFailure.noGiver) { try store.forwardQuestion(id: "q", by: "dev", sender: "Dev") }
  }

  @Test func aReplyFromBelowWithdrawsTheItemOfThePerson() throws {
    defer { cleanUp() }
    _ = try report(.judgment, from: "lead")
    _ = try store.forwardQuestion(id: "q", by: "root", sender: "Root")
    #expect(try store.needsYou().count == 1)
    _ = try store.replyToQuestion(id: "q", by: "root", sender: "Root", text: "Blue")
    #expect(try store.needsYou().isEmpty)
  }

  @Test func aClosedMissionAsksNothing() throws {
    defer { cleanUp() }
    _ = try report(.approval, from: "alone")
    try store.closeMissions(["solo"], actor: "app")
    #expect(try store.needsYou().isEmpty)
    #expect(try store.question(id: "q").state == .withdrawn)
    #expect(throws: MissionReportFailure.noAsker) { try report(.judgment, from: "alone", id: "q2") }
  }

  // MARK: - The task of a question

  @Test func aQuestionNamesTheOnlyTaskThatTheLeadHolds() throws {
    defer { cleanUp() }
    let brief = try give("root", to: "lead")
    _ = try report(.approval, from: "lead")
    #expect(try store.needsYou().first?.task?.id == brief)
    try store.turnEnded(for: "lead")
    #expect(try store.unreadInbox(for: "lead").isEmpty)
    // With two tasks the lead must name one, and Prowl does not guess.
    _ = try give("root", to: "lead")
    _ = try report(.approval, from: "lead", id: "q2")
    #expect(try store.needsYou().map(\.task?.id) == [brief, nil])
    #expect(throws: QuestionFailure.invalidTask) { try report(.approval, from: "lead", id: "q3", taskID: "x") }
  }

  private func give(_ giver: String, to holder: String) throws -> String {
    let tasks = AgentDispatchStore(coordination: store)
    tasks.liveAgentID = { [store] in store.inboxOwner(at: $0) }
    var binding = TaskAdjudicationTests.binding(holder, surfaceID: try #require(panes[holder]))
    binding.agentID = holder
    return try CoordinationStore.$actor.withValue("pane:" + (try #require(panes[giver])).uuidString) {
      let id = try tasks.issue(taskBody: "Work", notify: true).record.id
      try tasks.bind(dispatchID: id, binding: binding)
      return id
    }
  }

  // MARK: - Progress

  @Test func progressReachesAParentAgentWithoutAWake() throws {
    defer { cleanUp() }
    _ = try store.reportProgress(from: (try #require(panes["lead"]), "Lead"), text: "Half")
    let item = try #require(try store.unreadInbox(for: "root").first)
    #expect(item.kind == .progress && !item.wake && item.missionID == "m1")
    #expect(try store.latestProgress(of: "m1")?.text == "Half")
  }

  @Test func progressToThePersonIsOnlyInTheStatusAndTheLog() throws {
    defer { cleanUp() }
    #expect(try store.latestProgress(of: "solo") == nil)
    for text in ["Half", "Almost"] {
      _ = try store.reportProgress(from: (try #require(panes["alone"]), "Alone"), text: text)
    }
    #expect(try store.latestProgress(of: "solo")?.text == "Almost")
    #expect(try store.needsYou().isEmpty)
    let log = try store.missionEvents(of: "solo", after: 0, limit: 100).map(\.kind)
    #expect(log.filter { $0 == "mission.progress" }.count == 2)
  }

  // MARK: - Restart

  @Test func anItemOfThePersonOutlivesAQuit() throws {
    let root = root.appending(path: "restart", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { cleanUp() }
    do {
      let store = try Self.start(at: root, panes)
      let sender = (try #require(panes["alone"]), "Alone")
      _ = try store.reportQuestion(id: "q", kind: .approval, from: sender, taskID: nil, text: "Which one?")
    }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.needsYou().map(\.id) == ["q"])
    _ = try store.replyToQuestion(id: "q", by: CoordinationStore.personID, sender: "The person", text: "Yes")
    #expect(try store.unreadInbox(for: "alone").map(\.kind) == [.reply])
  }

  // MARK: - Commands

  private func run(_ command: Command, from agent: String?) async throws -> CommandResponse {
    let caller = agent.flatMap { panes[$0] } ?? UUID()
    let resolve: MessageCommandHandler.ResolveCaller = { _ in CallerPane(worktreeID: "wt", surfaceID: caller) }
    let handler = MissionCommandHandler(
      store: store, flags: FeatureFlags(environment: [:], missionsEnabled: true), resolveCaller: resolve,
      senderLabel: { _ in agent ?? "shell" })
    let missionGuard = MissionCommandGuard(
      resolveCaller: resolve, place: { [store] in try store.missionPlace(at: $0) },
      memberWithID: { [store] in try store.missionParty(agentID: $0) },
      missionTask: { [store] in try store.missionTask(id: $0) },
      questionAsker: { [store] in try store.missionQuestionAsker(id: $0) },
      agentID: { [store] in store.inboxOwner(at: $0) }, hasAgent: { [store] in store.inboxOwner(at: $0) != nil },
      resolve: { _ in nil }, resolveClose: { _ in [] })
    let router = CLICommandRouter(missionGuard: missionGuard, missionHandler: handler)
    return await router.route(
      CommandEnvelope(output: .json, command: command), context: CLICommandContext(callerProcessID: 42))
  }

  @Test func aLeadAsksAndItsParentReplies() async throws {
    defer { cleanUp() }
    let asked = try await run(.mission(.message(.init(kind: .question, text: "Which one?"))), from: "lead")
    #expect(asked.command == "mission.report" && asked.schemaVersion == "prowl.cli.mission.report.v1")
    let report = try #require(try asked.data?.decode(as: MissionMessagePayload.self))
    let question = try #require(report.question)
    #expect(report.mission == "m1" && report.kind == .question && question.state == .open)

    let reply = Command.mission(.reply(.init(id: question.id, text: "Blue")))
    for other in ["lead", "dev", "child", "alone"] {
      #expect(try await run(reply, from: other).error?.code == CLIErrorCode.missionBoundary, "\(other)")
    }
    // The person answers in the app, and only its own questions.
    #expect(try await run(reply, from: nil).error?.code == CLIErrorCode.missionContextRequired)
    let answered = try await run(reply, from: "root")
    #expect(try answered.data?.decode(as: QuestionReceipt.self).state == .answered)
    #expect(try store.unreadInbox(for: "lead").map(\.kind) == [.reply])
    let unknown = try await run(.mission(.reply(.init(id: "x", text: "Blue"))), from: "root")
    #expect(unknown.error?.code == CLIErrorCode.inboxNotFound)
  }

  @Test func onlyTheLeadItselfUsesTheCommand() async throws {
    defer { cleanUp() }
    for kind in MissionMessageInput.Kind.allCases {
      let report = Command.mission(.message(.init(kind: kind, text: "Half")))
      // A coordinator asks the person with the same command.
      for other in kind == .question ? ["dev"] : ["root", "dev"] {
        #expect(try await run(report, from: other).error?.code == CLIErrorCode.missionBoundary)
      }
      #expect(try await run(report, from: nil).error?.code == CLIErrorCode.missionContextRequired)
    }
    #expect(try store.unreadInbox(for: "root").isEmpty)
    for text in [" ", "\u{1B}[2J", String(repeating: "a", count: MessageInput.maximumCharacterCount + 1)] {
      let response = try await run(.mission(.message(.init(kind: .progress, text: text))), from: "lead")
      #expect(response.error?.code == CLIErrorCode.invalidArgument)
    }
    let mixed = try await run(.mission(.message(.init(kind: .progress, approval: true, text: "Half"))), from: "lead")
    #expect(mixed.error?.code == CLIErrorCode.invalidArgument)
    let task = try await run(.mission(.message(.init(kind: .question, task: "x", text: "Half"))), from: "lead")
    #expect(task.error?.code == CLIErrorCode.invalidArgument)
  }

  @Test func theStatusShowsTheLastProgress() async throws {
    defer { cleanUp() }
    let progress = try await run(.mission(.message(.init(kind: .progress, text: "Half"))), from: "alone")
    #expect(try progress.data?.decode(as: MissionMessagePayload.self) == .init(mission: "solo"))
    let status = try await run(.mission(.status(id: nil)), from: nil)
    let missions = try #require(try status.data?.decode(as: MissionStatusPayload.self).missions)
    #expect(missions.map(\.progress?.text) == [nil, nil, "Half"])
  }

  @Test func onlyTheGiverOrThePersonCancelsATaskOfAMission() async throws {
    defer { cleanUp() }
    let brief = try give("root", to: "lead")
    let task = try give("lead", to: "dev")
    func isRefused(_ id: String, from agent: String?) async throws -> Bool {
      let abandon = Command.agentsDispatchAbandon(DispatchAbandonInput(dispatchID: id, reason: "Stop"))
      return try await run(abandon, from: agent).error?.code == CLIErrorCode.missionBoundary
    }
    for (id, giver) in [(brief, "root"), (task, "lead")] {
      for agent in ["root", "lead", "dev", "alone"] {
        #expect(try await isRefused(id, from: agent) == (agent != giver), "\(agent)")
      }
      #expect(try await !isRefused(id, from: nil))
    }
    #expect(try await !isRefused("x", from: "alone"))
  }

  /// The router of the app. Tests have the switch off, and the store has the records of an earlier launch with it on.
  @Test(arguments: ["root", "lead", "dev", "alone"])
  func withTheSwitchOffEachAgentCancelsATask(agent: String) async throws {
    defer { cleanUp() }
    try #require(!FeatureFlags.liveValue.missions)
    let task = try give("lead", to: "dev")
    let caller = CallerPane(worktreeID: "wt", surfaceID: try #require(panes[agent]))
    let router = ProwlApp.makeCLICommandRouter(
      appStore: Store(initialState: AppFeature.State()) { AppFeature() },
      terminalManager: WorktreeTerminalManager(
        runtime: GhosttyRuntime(), agentDispatchStore: AgentDispatchStore(coordination: store),
        skipsSurfaceCreationForTesting: true),
      agentSignalCallerResolver: { _ in caller })
    let abandon = Command.agentsDispatchAbandon(DispatchAbandonInput(dispatchID: task, reason: "Stop"))
    let response = await router.route(
      CommandEnvelope(output: .json, command: abandon), context: CLICommandContext(callerProcessID: 42))
    #expect(response.ok, "\(response.error?.message ?? "")")
    #expect(try store.dispatch(id: task)?.record.state == .abandoned)
  }
}
