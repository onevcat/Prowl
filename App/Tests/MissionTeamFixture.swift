import Clocks
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// The commands of a team in one process. The launcher makes a pane ID and the record of its agent.
@MainActor
final class MissionTeamFixture {
  enum Fault: String, Sendable {
    case prepare, launch, bindTask, noRecord, deliver
  }

  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  private(set) var store: CoordinationStore
  private(set) var dispatches: AgentDispatchStore
  private(set) var queue: HeldMessageQueue
  /// As in the app, so a command passes the boundaries of Missions first.
  private var router: CLICommandRouter?
  private var missionGuard: MissionCommandGuard?
  private(set) var worktrees: [Worktree] = []
  let profile: AgentProfile
  var otherProfiles: [AgentProfile] = []
  var beforeCreationCheck: (() throws -> Void)?
  var afterCreationCheck: (() throws -> Void)?

  let person = UUID()
  let clock = TestClock()
  private let turnClock: any Clock<Duration>
  var currentFacts = TaskFacts()
  var samplesGit = true
  /// HEAD of each worktree before a lead starts.
  var startCommit: String?
  /// The commits of each result, and what Prowl asked for.
  var work: @Sendable (MissionWorkReader.Request) -> MissionWorkReader.Work = { _ in .init() }
  private(set) var workRequests: [MissionWorkReader.Request] = []
  var duringSample: (TaskFactReader.CanExtend?) async -> Void = { _ in }
  var fault: Fault?
  var trustQuestion: FolderTrustQuestion?
  var undetected: Set<UUID> = []
  private(set) var resumedCoordinators: [String] = []
  /// Holds each preparation until `finishPreparation`.
  var holdsPreparations = false
  /// Remaining panes after the launcher closes the failed coordinator.
  private(set) var coordinatorCloses: [[UUID]] = []
  /// Each preparation answers as for a Codex whose sandbox lets only the socket of Prowl through.
  var reachesOnlyProwl = false
  private var preparations: [CheckedContinuation<Bool, Never>] = []
  private(set) var launches: [CLIProfileLaunchRequest] = []
  /// A resume opens the pane and then waits there, until `isWaitingForAgent` is false.
  var isWaitingForAgent = false
  /// Runs while the resume of an agent waits in its new pane.
  var duringResume: (_ agentID: String, _ pane: UUID) -> Void = { _, _ in }
  /// The agents whose resume stops in its new pane until the test continues it.
  var holdsResumes: Set<String> = []
  private(set) var heldResumes: [CheckedContinuation<Void, Never>] = []
  /// The agents whose sessions cannot continue.
  var failingResumes: Set<String> = []
  /// What the resume of such an agent says. Nil for a text without a meaning.
  var resumeError: CommandError?
  /// The agents whose sessions Prowl never knew.
  var sessionless: Set<String> = []
  /// The records of agents cannot be read.
  var failsRecordReads = false
  /// Runs while a new session waits for the end of the last one.
  var duringSettle: () -> Void = {}
  var working: Set<UUID> = []
  /// The time of the text of the person in the present turn of a pane.
  var personText: [UUID: Date] = [:]
  /// The time of each launch.
  var now = Date.now
  var background: Set<UUID> = []
  private(set) var typed: [(pane: UUID, line: String)] = []
  private(set) var createdWorktrees: [String] = []
  /// The open panes of agents, with the ID of the agent. A pane whose agent ended has nil.
  private var agents: [(pane: UUID, agentID: String?)] = []

  private var makers: [UUID: PaneMaker] = [:]
  private var shells: [UUID] = []
  private var titles: [UUID: String] = [:]

  var openPanes: [UUID] { agents.map(\.pane) }

  init(runtime: AgentProfileRuntime = .stub, turnClock: (any Clock<Duration>)? = nil) throws {
    self.turnClock = turnClock ?? clock
    profile = AgentProfile(name: "P", runtime: runtime)
    store = try CoordinationStore(baseDirectory: root)
    dispatches = AgentDispatchStore(coordination: store)
    queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    worktrees = [try makeWorktree("one")]
    connect()
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  /// Quits and starts the app: no pane survives.
  func restart() throws {
    (router, missionGuard, messages, taskHandler, closer, teamCommands) = (nil, nil, nil, nil, nil, nil)
    coordinators = nil
    (agents, shells, waiting) = ([], [], [:])
    // The store is the owner of the folder, so the old one must go first.
    let empty = root.appending(path: "none")
    store = try CoordinationStore(baseDirectory: empty)
    dispatches = AgentDispatchStore(coordination: store)
    queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    store = try CoordinationStore(baseDirectory: root)
    dispatches = AgentDispatchStore(coordination: store)
    queue = HeldMessageQueue(store: store, clock: TestClock(), collect: {})
    connect()
  }

  /// The files of the texts, as after a fault of the disk.
  func removeBodies() throws {
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    for case let file as URL in try #require(files)
    where file.deletingLastPathComponent().lastPathComponent == "coordination-bodies" {
      try FileManager.default.removeItem(at: file)
    }
  }

  /// The root of the repository of each worktree.
  var repository: String { root.appending(path: "repo").path(percentEncoded: false) }

  // MARK: - Panes

  /// Prowl learns the native session of an agent from its first turn.
  func startSession(in pane: UUID) throws {
    try store.updateAgentSession(id: #require(agentID(pane)), sessionID: "session")
  }

  /// An agent that Prowl started and that is in no Mission.
  func openAgent(_ id: String, sessionID: String? = "session") throws -> UUID {
    let pane = UUID()
    try record(id, in: pane, sessionID: sessionID)
    return pane
  }

  /// A shell that an agent made with `prowl create tab`.
  func openShell(by pane: UUID, title: String = "") -> UUID {
    let shell = UUID()
    titles[shell] = title
    makers[shell] = PaneMaker(surfaceID: pane, agentID: agentID(pane))
    shells.append(shell)
    return shell
  }

  func close(_ pane: UUID) { end(pane, reason: .paneClosed) }
  func endAgent(in pane: UUID) { end(pane, reason: .agentExit) }

  func pane(of member: String, in mission: String) throws -> UUID {
    let members = try store.missionMembers(of: mission)
    return try #require(members.first { $0.name == member && $0.state == .live }?.pane)
  }

  private func record(_ id: String, in pane: UUID, sessionID: String?) throws {
    try store.startAgent(
      AgentRecord(
        id: id, created: Date(), changed: Date(), state: .live, profileID: profile.id.uuidString,
        runtime: profile.runtime.rawValue, sessionID: sessionID,
        worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"), lastPane: pane.uuidString))
    store.locateInbox(agentID: id, at: pane)
    agents.append((pane, id))
  }

  private func end(_ pane: UUID, reason: AgentRecord.GoneReason) {
    // As in the app, the record of the agent ends first.
    defer {
      if reason == .paneClosed { store.closeCoordinatorPane(pane, pendingWrites: dispatches.pendingWrites) }
    }
    store.endMissionLaunch(at: pane, reason: reason, pendingWrites: dispatches.pendingWrites)
    if reason == .paneClosed {
      dispatches.surfaceClosed(surfaceID: pane)
      queue.targetClosed(pane.uuidString)
    } else {
      queue.targetAgentGone(pane.uuidString)
    }
    // A resume does not wait in a pane that closed.
    waiting = waiting.filter { $0.value != pane }
    guard let index = agents.firstIndex(where: { $0.pane == pane }) else { return }
    if let id = agents[index].agentID {
      if reason == .agentExit { dispatches.agentEnded(agentID: id) }
      try? store.retireAgent(id: id, reason: reason)
      store.locateInbox(agentID: id, at: nil)
    }
    if reason == .paneClosed { agents.remove(at: index) } else { agents[index].agentID = nil }
  }

  func agentID(_ pane: UUID) -> String? { agents.first { $0.pane == pane }?.agentID }

  // MARK: - Commands

  func request(
    place: MissionStartInput.Place = .current, seats: [String: String] = ["lead": "P", "dev": "P"],
    brief: String? = "Ship it", protocolText: String? = nil
  ) -> MissionStartInput {
    MissionStartInput(
      seats: seats.sorted { $0.key > $1.key }.map { .init(name: $0.key, profile: $0.value) }, place: place,
      brief: brief, protocolText: protocolText)
  }

  /// The person gives no brief by default.
  func start(
    from pane: UUID, place: MissionStartInput.Place = .current, brief: String? = nil, protocolText: String? = nil
  ) async throws -> MissionStartPayload {
    let brief = brief ?? (pane == person ? nil : "Ship it")
    return try await run(.start(request(place: place, brief: brief, protocolText: protocolText)), from: pane)
      .get(MissionStartPayload.self)
  }

  func assign(_ target: String, _ prompt: String, from pane: UUID) async throws -> MissionAssignPayload {
    try await run(.assign(.init(target: target, prompt: prompt)), from: pane).get(MissionAssignPayload.self)
  }

  func assignTask(_ target: String, _ prompt: String, from pane: UUID) async throws -> String {
    try #require(try await assign(target, prompt, from: pane).task)
  }

  /// Gives a member a session. The parent and the person name the Mission.
  func reopen(
    _ target: String, _ session: MissionAssignInput.Session, _ prompt: String? = nil, mission: String? = nil,
    from pane: UUID
  ) async throws -> MissionAssignPayload {
    let input = MissionAssignInput(target: target, mission: mission, prompt: prompt, session: session)
    let payload = try await run(.assign(input), from: pane).get(MissionAssignPayload.self)
    await queue.flushAll()
    return payload
  }

  /// An open task of the agent in the pane, without a line about it.
  func holdTask(in pane: UUID, from giver: UUID) throws -> String {
    try CoordinationStore.$actor.withValue("pane:" + giver.uuidString) {
      let id = try dispatches.issue(taskBody: "review", notify: false).record.id
      try dispatches.bind(dispatchID: id, binding: binding(target(worktrees[0], pane: pane.uuidString)))
      return id
    }
  }

  func report(_ summary: String, from pane: UUID) async throws -> MissionReportPayload {
    try await run(.report(.init(kind: .result, outcome: .succeeded, summary: summary)), from: pane)
      .get(MissionReportPayload.self)
  }

  func read(_ task: String, from pane: UUID) async throws -> TaskReadPayload {
    try await run(TaskInput(action: .read, id: task), from: pane).get(TaskReadPayload.self)
  }

  func decide(
    _ action: TaskInput.Action, _ task: String, assignment: Int, submission: Int, attempt: Int? = nil,
    fromPerson: Bool? = nil, from pane: UUID
  ) async throws {
    let input = TaskInput(
      action: action, id: task, assignment: assignment, submission: submission,
      reason: action == .return ? "Add a test" : nil, attempt: attempt, fromPerson: fromPerson)
    _ = try await run(input, from: pane).get(TaskReadPayload.self)
    await queue.flushAll()
  }

  func run(_ input: MissionInput, from pane: UUID?) async -> CommandResponse {
    await run(.mission(input), from: pane)
  }

  func run(_ input: TaskInput, from pane: UUID?) async -> CommandResponse {
    await run(.task(input), from: pane)
  }

  private var caller: UUID?

  func run(_ command: Command, from pane: UUID?) async -> CommandResponse {
    caller = pane
    return await router?.route(
      .init(output: .json, command: command), context: .init(callerProcessID: pane == nil ? nil : 1))
      ?? .init(ok: false, command: command.name, schemaVersion: "")
  }

  /// The answer of the boundaries to a command. A command that they allow does not run.
  func refusal(_ command: Command, from pane: UUID?) throws -> MissionBoundaryRefusal? {
    caller = pane
    return try #require(missionGuard).refusal(for: command, context: .init(callerProcessID: pane == nil ? nil : 1))
  }

  /// The answer of the boundaries to the use of a pane in `workflow run`.
  func refusal(_ use: MissionWorkflowUse, from pane: UUID) throws -> MissionBoundaryRefusal? {
    caller = pane
    return try #require(missionGuard).refusal(use, context: .init(callerProcessID: 1))
  }

  /// Runs a command until its launch waits in the preparation.
  func runToPreparation(_ input: MissionInput, from pane: UUID) async -> Task<CommandResponse, Never> {
    let count = preparations.count
    let task = Task { await run(input, from: pane) }
    for _ in 0..<1_000 where preparations.count == count { await Task.yield() }
    #expect(preparations.count == count + 1)
    return task
  }

  /// Ends the oldest preparation.
  var isPreparing: Bool { !preparations.isEmpty }
  func finishPreparation(succeeds: Bool) { preparations.removeFirst().resume(returning: succeeds) }

  // MARK: - State

  func tasks(_ mission: String) throws -> [MissionStatusTask] {
    let record = try #require(try store.mission(id: mission))
    return try MissionCommandHandler.status(of: record, in: store).tasks
  }

  func log(_ mission: String) throws -> [String] {
    try store.missionEvents(of: mission, after: 0, limit: 1_000).map(\.kind)
  }

  // MARK: - Parts

  private func makeWorktree(_ name: String) throws -> Worktree {
    let url = root.appending(path: "worktrees/\(name)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return Worktree(
      name: name, detail: "", location: .local(url),
      repositoryLocation: .local(root.appending(path: "repo", directoryHint: .isDirectory)))
  }

  private func target(_ worktree: Worktree, pane: String = "") -> TabResolvedTarget {
    TabResolvedTarget(
      worktreeID: worktree.id, worktreeName: worktree.name, worktreePath: worktree.location.path,
      worktreeRootPath: worktree.repositoryLocation.path, worktreeKind: "git", tabID: pane, tabTitle: "",
      tabSelected: true, paneID: pane, paneTitle: "", paneCWD: nil, paneFocused: false)
  }

  private func binding(_ target: TabResolvedTarget) throws -> AgentDispatchBinding {
    let pane = try #require(UUID(uuidString: target.paneID))
    return AgentDispatchBinding(
      surfaceID: pane, target: TabTarget(from: target), evidenceEpoch: UUID(), agentID: agentID(pane))
  }

  private func snapshot(_ target: TabResolvedTarget) -> AgentConditionSnapshot {
    guard let pane = UUID(uuidString: target.paneID), agentID(pane) != nil, !undetected.contains(pane) else {
      return AgentConditionSnapshot(agent: nil, signal: nil, revision: 1, isLive: true, signals: .empty)
    }
    let agent = ActiveAgentEntry(
      id: pane, worktreeID: worktrees[0].id, worktreeName: "one", workingDirectory: root,
      tabID: TerminalTabID(rawValue: UUID()), paneTitle: "Agent", surfaceID: pane, paneIndex: 0,
      iconLookupToken: "claude", agent: .claude, rawState: .idle, displayState: .idle,
      lastChangedAt: Date(timeIntervalSince1970: 1_000))
    return AgentConditionSnapshot(agent: agent, signal: nil, revision: 1, isLive: true, signals: .empty)
  }

  private func makeGuard(
    _ resolveCaller: @escaping @MainActor (CLICommandContext) -> CallerPane?
  ) -> MissionCommandGuard {
    MissionCommandGuard(
      resolveCaller: resolveCaller,
      place: { [unowned self] in try store.missionPlace(at: $0) },
      memberWithID: { [unowned self] in try store.missionParty(agentID: $0) },
      missionTask: { [unowned self] in try store.missionTask(id: $0) },
      questionAsker: { [unowned self] in try store.missionQuestionAsker(id: $0) },
      parentChange: { [unowned self] in try store.parentChange(of: $0, for: $1) },
      agentID: { [unowned self] in agentID($0) },
      hasAgent: { [unowned self] in agentID($0) != nil },
      maker: { [unowned self] in makers[$0] },
      resolve: { selector in
        guard case .pane(let id) = selector, let pane = UUID(uuidString: id) else { return nil }
        return (pane, [pane])
      },
      resolveClose: { _ in [] })
  }

  private func sample(_ canExtend: TaskFactReader.CanExtend?) async -> TaskFactReader.Reading {
    await duringSample(canExtend)
    guard samplesGit else { return .init() }
    return .init(
      facts: currentFacts, branch: worktrees[0].name, worktree: try? CoordinationStore.currentWorktree(worktrees[0])
    )
  }

  private func makeCoordinators() -> CoordinatorLauncher {
    CoordinatorLauncher(
      store: store, pendingWrites: dispatches.pendingWrites,
      environment: .init(
        profiles: { [unowned self] in [profile] + otherProfiles }, folder: { [unowned self] in target(worktrees[0]) },
        launch: launchEnvironment(),
        closePane: { [unowned self] pane in
          close(pane)
          coordinatorCloses.append(openPanes)
        },
        isResuming: { [unowned self] in isResuming($0) }))
  }

  private func connectStore() {
    queue.isResuming = { [unowned self] in waiting[$0] != nil }
    store.memberActivity = { [unowned self] in
      .init(isWorking: working.contains($0), hasBackgroundWork: background.contains($0))
    }
    dispatches.canResumeAgent = { [unowned self] in (try? store.openMissionMember(agentID: $0)) != nil }
    dispatches.liveAgentID = { [unowned self] in agentID($0) }
    dispatches.offerNotice = { [weak queue] in queue?.offerNotice($0) }
    store.offerQuestion = { [weak queue] in queue?.offerNotice($0) }
    queue.reminder = { [unowned self] target in
      guard let pane = UUID(uuidString: target), case .member = try? store.missionPane(at: pane) else { return "" }
      return MissionCard.reminder
    }
  }

  private func connect() {
    connectStore()
    let resolveCaller: @MainActor (CLICommandContext) -> CallerPane? = { [unowned self] context in
      // A click in the app has no process.
      context.origin == .app ? nil : caller.map { CallerPane(worktreeID: worktrees[0].id, surfaceID: $0) }
    }
    let missionGuard = makeGuard(resolveCaller)
    self.missionGuard = missionGuard
    let flags = FeatureFlags(environment: [:], missionsEnabled: true)
    let taskHandler = TaskCommandHandler(
      store: dispatches, resolveCaller: resolveCaller, queue: queue,
      moveTarget: { [unowned self] in
        let binding = try binding(target(worktrees[0], pane: $0))
        guard try !store.awaitsMember(at: binding.surfaceID, agentID: binding.agentID) else {
          throw TaskReviewFailure.invalidTarget
        }
        return binding
      },
      available: { [unowned self] in agentID($0.surfaceID) != nil },
      facts: { [unowned self] _, canExtend in await sample(canExtend) },
      work: { [unowned self] request, _ in
        workRequests.append(request)
        return work(request)
      },
      flags: flags, missionCaller: { try? missionGuard.caller($0) },
      personText: { [unowned self] in personText[$0] })
    self.taskHandler = taskHandler
    let resolvePane: @MainActor (String) -> Result<TabResolvedTarget, TargetResolverError> = { [unowned self] pane in
      openPanes.contains { $0.uuidString == pane }
        ? .success(target(worktrees[0], pane: pane)) : .failure(.notFound(pane))
    }
    let deliver: @MainActor (TabResolvedTarget, String) -> AgentLineOutcome = { [unowned self] target, line in
      if let pane = UUID(uuidString: target.paneID) { typed.append((pane, line)) }
      return fault == .deliver ? .notSubmitted : .submitted(replacedDraft: nil)
    }
    let messages = MessageCommandHandler(
      queue: queue, resolveTarget: resolvePane, resolveCaller: resolveCaller,
      readiness: { [unowned self] target, _ in
        undetected.contains { $0.uuidString == target.paneID } ? .noAgent : .ready
      },
      deliver: { target, line, _, _ in deliver(target, line) })
    // The queue keeps only a weak reference to it.
    self.messages = messages
    let dispatch = AgentDispatchCommandHandler(
      resolveTarget: resolvePane, queue: queue,
      conditionSnapshot: { [unowned self] in snapshot($0) },
      deliverPrompt: { target, line, _, _ in deliver(target, line) },
      cancelDispatch: { [unowned self] in dispatches.cancelIssuance(dispatchID: $0) })
    let closer = makeCloser()
    self.closer = closer
    let team = MissionTeamCommands(
      store: store, tasks: dispatches,
      launcher: MissionLauncher(store: store, tasks: dispatches, queue: queue, environment: launchEnvironment()),
      environment: .init(
        caller: { (try missionGuard.caller($0), resolveCaller($0)) },
        profiles: { [unowned self] in [profile] + otherProfiles },
        resolveWorktree: { [unowned self] reference in
          worktrees.first { [$0.id, $0.name, $0.location.path].contains(reference) || $0.id.hasPrefix(reference) }
            .map { .success(target($0)) } ?? .failure(.notFound(reference))
        },
        worktree: { [unowned self] id in worktrees.first { $0.id == id } },
        createWorktree: { [unowned self] _, _, check in makeNewWorktree(check) },
        resolvePane: { try? resolvePane($0.uuidString).get() },
        currentBinding: { [unowned self] in try binding($0) },
        trustQuestion: { [unowned self] _, _ in trustQuestion },
        assign: { await dispatch.assign($0, issue: $1) },
        report: { try await taskHandler.report($0, pane: $1, isForced: $2) },
        reachesOnlyProwl: { [unowned self] _ in reachesOnlyProwl },
        headCommit: { [unowned self] _ in startCommit }, closer: closer, clock: turnClock),
      sessions: .init(
        resume: { [unowned self] in
          _ = $2
          return await resume($0.agentID, member: $1)
        },
        agentID: { [unowned self] in agentID($0) },
        resumeAgent: { [unowned self] input, _ in await resumeCoordinator(input.agentID) },
        canResume: { [unowned self] in
          if failsRecordReads { throw CoordinationStore.Failure.database }
          return !sessionless.contains($0)
        },
        isResuming: { [unowned self] in waiting[$0] != nil },
        isSettling: { [unowned self] in
          duringSettle()
          return dispatches.isSettlingLoss(agentID: $0)
        },
        closePane: { [unowned self] in close($0) }))
    teamCommands = team
    coordinators = makeCoordinators()
    router = CLICommandRouter(
      resolveDispatchCaller: resolveCaller, missionGuard: missionGuard, taskHandler: taskHandler,
      missionHandler: MissionCommandHandler(
        store: store, flags: flags, team: team, resolveCaller: resolveCaller,
        personText: { [unowned self] in personText[$0] }),
      messageHandler: messages)
  }

  private var messages: MessageCommandHandler?
  private(set) var taskHandler: TaskCommandHandler?
  /// The buttons of the app use it without the router.
  private(set) var teamCommands: MissionTeamCommands?
  private(set) var coordinators: CoordinatorLauncher?
  private(set) var closer: MissionCloser?
  /// The reasons of the close confirmation for a pane.
  var protected: [UUID: [WorktreeProtectedPane.Reason]] = [:]
  var workflowRuns: [WorkflowRunSession] = []
  /// The runs that a close cancelled, then the panes that it closed.
  private(set) var ended: [UUID] = []

  private func makeCloser() -> MissionCloser {
    MissionCloser(
      tasks: dispatches,
      panes: { [unowned self] in
        (openPanes + shells).map {
          .init(id: $0, title: titles[$0] ?? "", maker: makers[$0], reasons: protected[$0] ?? [])
        }
      },
      runs: { [unowned self] in workflowRuns },
      cancelRun: { [unowned self] in ended.append($0) },
      closePane: { [unowned self] pane in
        ended.append(pane)
        shells.removeAll { $0 == pane }
        close(pane)
      })
  }

  private static var onlyProwlLaunch: PreparedAgentProfileLaunch {
    let plan = AgentProfileLaunchPlan(
      profileID: UUID(), profileName: "Codex", runtime: .codex,
      invocation: AgentInvocation(executable: "codex", arguments: ["-c", CodexSocketAllowance.socketsPlaceholder]),
      argumentCarriers: [1: "CARRIER"], commandEnvironment: [], placement: .tab, splitDirection: .right,
      surfaceEnvironment: [:], dedicatedHome: nil)
    return PreparedAgentProfileLaunch(
      context: FrozenAgentProfileLaunchContext(
        request: AgentProfileLaunchRequest(plan: plan, placement: .tab(background: true)),
        inheritedCWD: URL(filePath: "/tmp"), anchorSurfaceID: nil),
      warnings: [])
  }

  private func launchEnvironment() -> MissionLauncher.Environment {
    .init(
      prepare: { [unowned self] request in
        var succeeds = fault != .prepare
        if holdsPreparations { succeeds = await withCheckedContinuation { preparations.append($0) } }
        guard succeeds else { return .failure(.createFailed("No home")) }
        var prepared = request
        if reachesOnlyProwl { prepared.preparedLaunch = Self.onlyProwlLaunch }
        return .success(prepared)
      },
      launch: { [unowned self] request in
        guard fault != .launch else { return .failure(.createFailed("No tab")) }
        launches.append(request)
        let pane = UUID()
        queue.agentLaunched(in: pane.uuidString, at: now)
        if let resume = request.resume {
          waiting[resume.agentID] = pane
          agents.append((pane, nil))
          return .success(target(worktrees[0], pane: pane.uuidString))
        }
        if let id = request.restartedAgentID {
          guard (try? restart(id, in: pane, newRuntime: profile.runtime.rawValue)) != nil else {
            return .failure(.createFailed("No record"))
          }
          return .success(target(worktrees[0], pane: pane.uuidString))
        }
        let isCoordinator = request.allowedCommands == CoordinatorLauncher.allowedCommands
        let name =
          isCoordinator ? "coordinator" : request.firstText?.contains("You are dev") == true ? "dev" : "lead"
        if fault == .noRecord {
          agents.append((pane, nil))
        } else {
          let id = ((try? store.agent(id: name)) ?? nil) == nil ? name : name + "-" + pane.uuidString
          guard (try? record(id, in: pane, sessionID: isCoordinator ? nil : "session")) != nil else {
            return .failure(.createFailed("No record"))
          }
        }
        return .success(target(worktrees[0], pane: pane.uuidString))
      },
      cancelPreparation: { _ in },
      rollback: { [unowned self] target in
        if let pane = UUID(uuidString: target.paneID) { close(pane) }
      },
      bindTask: { [unowned self] id, target in
        guard fault != .bindTask else { throw AgentDispatchStoreError.storageFailed }
        try dispatches.bind(dispatchID: id, binding: binding(target))
      },
      agentID: { [unowned self] in agentID($0) },
      continueTasks: { [unowned self] id, target in
        (try? continueTasks(of: id, at: target)) ?? .init(isListComplete: false)
      })
  }

  // MARK: - Sessions

  /// The panes of resumes that wait for their agent, by agent ID.
  private var waiting: [String: UUID] = [:]

  /// The record of a gone agent is live again in the pane.
  func restart(_ id: String, in pane: UUID, newRuntime: String? = nil) throws {
    try store.resumeAgent(
      id: id, lastPane: pane.uuidString, worktree: .init(id: "/w", path: "/w", root: "/w", branch: "main"),
      newRuntime: newRuntime, actor: "app")
    store.locateInbox(agentID: id, at: pane)
    agents.removeAll { $0.pane == pane }
    agents.append((pane, id))
  }

  /// `agents resume` for an agent that is in no Mission.
  private func resumeCoordinator(_ id: String) async -> CommandResponse {
    await resume(
      id,
      member: .init(
        worktree: { [unowned self] in .ready(worktrees[0]) },
        launch: { [unowned self] _, worktree, resume in
          let pane = UUID()
          resumedCoordinators.append(id)
          waiting[resume.agentID] = pane
          agents.append((pane, nil))
          _ = worktree
          return .success(pane)
        }))
  }

  /// The person resumes the agent of a closed Mission with `prowl agents resume`. With `waits`, its pane is open and
  /// Prowl did not see the agent there yet.
  func resumeOutside(_ id: String, waits: Bool = false) throws -> UUID {
    let pane = UUID()
    if waits {
      waiting[id] = pane
      agents.append((pane, nil))
    } else {
      try restart(id, in: pane)
    }
    return pane
  }

  func isResuming(_ id: String) -> Bool { waiting[id] != nil }

  /// The agent of `resumeOutside(waits: true)` reported its session.
  func confirmResume(_ id: String) throws {
    let pane = try #require(waiting[id])
    waiting[id] = nil
    try restart(id, in: pane)
  }

  /// As in the app: the interrupted tasks move, and one line has them with the unread items.
  private func continueTasks(of id: String, at target: TabResolvedTarget) throws -> AgentDispatchResumption {
    let pane = try #require(UUID(uuidString: target.paneID))
    let result = dispatches.resumeDispatches(to: try binding(target), actor: "app")
    try queue.restoreInbox(id, at: pane, moved: result.assignments)
    return result
  }

  /// Stands in for `AgentResumeCommandHandler`, which has its own tests.
  private func resume(_ id: String, member: AgentResumeCommandHandler.MemberLaunch) async -> CommandResponse {
    func refused(_ code: String) -> CommandResponse {
      CommandResponse(ok: false, command: "agents.resume", schemaVersion: "", error: .init(code: code, message: code))
    }
    while dispatches.isSettlingLoss(agentID: id) { try? await Task.sleep(for: .milliseconds(20)) }
    if waiting[id] == nil {
      guard !failingResumes.contains(id) else {
        guard let resumeError else { return refused(CLIErrorCode.agentResumeUnsupported) }
        return CommandResponse(ok: false, command: "agents.resume", schemaVersion: "", error: resumeError)
      }
      guard case .ready(let worktree) = member.worktree() else { return refused("WORKTREE") }
      guard AgentRuntimeAdapterRegistry.canResume(profile.runtime) else {
        return refused(CLIErrorCode.agentResumeUnsupported)
      }
      guard case .success = await member.launch(profile, worktree, .init(agentID: id, sessionID: "session")) else {
        return refused("LAUNCH")
      }
    }
    let opened = waiting[id]
    if let opened { duringResume(id, opened) }
    if holdsResumes.contains(id) { await withCheckedContinuation { heldResumes.append($0) } }
    guard let pane = waiting[id], pane == opened, !isWaitingForAgent else {
      return refused(CLIErrorCode.agentResumeFailed)
    }
    waiting[id] = nil
    do {
      try restart(id, in: pane)
      let result = try continueTasks(of: id, at: target(worktrees[0], pane: pane.uuidString))
      return CommandResponse(
        ok: true, command: "agents.resume", schemaVersion: "",
        data: try RawJSON(
          encoding: AgentsResumePayload(
            agentID: id, pane: .init(id: pane.uuidString, handle: nil), runtime: profile.runtime.rawValue,
            sessionID: "session", profile: .init(id: profile.id.uuidString, name: profile.name),
            dispatchIDs: result.moved)))
    } catch {
      return refused("RECORD")
    }
  }

  private func makeNewWorktree(_ check: (_ root: String) throws -> Void) -> CommandResponse {
    do {
      try beforeCreationCheck?()
      try check(repository)
      try afterCreationCheck?()
      let worktree = try makeWorktree("new-\(createdWorktrees.count)")
      worktrees.append(worktree)
      createdWorktrees.append(worktree.location.path)
      return CommandResponse(
        ok: true, command: "worktree.create", schemaVersion: "",
        data: try RawJSON(
          encoding: WorktreeCreateCommandPayload(
            worktree: .init(
              id: worktree.id, name: worktree.name, path: worktree.location.path,
              rootPath: worktree.repositoryLocation.path, kind: .git),
            baseRef: nil, warnings: [])))
    } catch let failure as CommandFailure {
      return CommandResponse(ok: false, command: "worktree.create", schemaVersion: "", error: failure.error)
    } catch {
      return CommandResponse(
        ok: false, command: "worktree.create", schemaVersion: "", error: .init(code: "X", message: "x"))
    }
  }
}

extension CommandResponse {
  /// The data of a success. A failure shows its code and message in the test.
  func get<Payload: Decodable>(_ type: Payload.Type) throws -> Payload {
    try #require(error == nil, "\(error?.code ?? "") \(error?.message ?? "")")
    return try #require(data).decode(as: type)
  }
}

extension CoordinationStore {
  func missionPanesInUse() throws -> Int {
    Int(try database.run("SELECT count(*) FROM mission_panes WHERE state != 'ended'")[0][0]) ?? 0
  }
}
