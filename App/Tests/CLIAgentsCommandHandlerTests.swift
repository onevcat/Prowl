import Foundation
import IdentifiedCollections
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct CLIAgentsCommandHandlerTests {

  @Test func decisionReasonIsNotGatedByAgentType() async throws {
    let fixture = makePayloadFixture()
    var state = fixture.snapshot.repositoriesState
    for index in state.activeAgents.entries.indices {
      state.activeAgents.entries[index].stateDecision = AgentStateDecision(state: .working, reason: .logOpenWork)
    }
    let snapshot = AgentsRuntimeSnapshot(
      repositoriesState: state, listSnapshot: fixture.snapshot.listSnapshot,
      screenDetectionsBySurfaceID: fixture.snapshot.screenDetectionsBySurfaceID)
    let handler = AgentsCommandHandler { snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(payload.agents.map(\.detectionReason) == ["log.openWork", "log.openWork"])
  }

  @Test func liveDecisionOverridesDeduplicatedReducerReason() async throws {
    let fixture = makePayloadFixture()
    var state = fixture.snapshot.repositoriesState
    state.activeAgents.entries[0].stateDecision = AgentStateDecision(state: .working, reason: .logOpenWork)
    let snapshot = AgentsRuntimeSnapshot(
      repositoriesState: state, listSnapshot: fixture.snapshot.listSnapshot,
      screenDetectionsBySurfaceID: fixture.snapshot.screenDetectionsBySurfaceID,
      decisionsBySurfaceID: [fixture.tabPaneID: AgentStateDecision(state: .working, reason: .fallback(.afterTurn))])
    let handler = AgentsCommandHandler { snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(payload.agents.first?.detectionReason == "screen.afterTurn")
  }

  @Test func oscDrivenDecisionReportsTheDelegatedMarkerOverTheCachedScan() async throws {
    // While a verified root record holds authority the screen is not read, so the
    // cached scan is stale; the decision's own marker wins and raw_state keeps the
    // last scan (docs-ai 079).
    let fixture = makePayloadFixture()
    var decision = AgentStateDecision(state: .working, reason: .programStatus(.working), hasOutstandingWork: true)
    decision.screenReason = .delegated
    let snapshot = AgentsRuntimeSnapshot(
      repositoriesState: fixture.snapshot.repositoriesState, listSnapshot: fixture.snapshot.listSnapshot,
      screenDetectionsBySurfaceID: fixture.snapshot.screenDetectionsBySurfaceID,
      decisionsBySurfaceID: [fixture.tabPaneID: decision])
    let handler = AgentsCommandHandler { snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(payload.agents.first?.detectionReason == "osc.working")
    #expect(payload.agents.first?.screenReason == "screen.delegated")
    #expect(payload.agents.first?.rawState == "working")
  }

  @Test func remoteAgentsCarryHostCorrelationAndFreshness() async throws {
    let fixture = makePayloadFixture()
    var state = fixture.snapshot.repositoriesState
    let key = ConnectionKey(user: "alice", hostname: "box.example", port: 2222)
    let confirmedAt = Date(timeIntervalSince1970: 1_790_000_000)
    state.activeAgents.entries[0].remote = RemoteAgentContext(
      connection: key, correlation: .correlated, confirmedAt: confirmedAt, now: confirmedAt.addingTimeInterval(30))
    state.activeAgents.entries[1].remote = RemoteAgentContext(
      connection: nil, correlation: .probeUnavailable(.hostKey), confirmedAt: confirmedAt, now: confirmedAt,
      stateKnown: false, isUnprobed: true)
    let snapshot = AgentsRuntimeSnapshot(
      repositoriesState: state, listSnapshot: fixture.snapshot.listSnapshot,
      screenDetectionsBySurfaceID: fixture.snapshot.screenDetectionsBySurfaceID)
    let handler = AgentsCommandHandler { snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(
      payload.agents[0].remote
        == AgentsCommandRemote(
          host: "alice@box.example", user: "alice", hostname: "box.example", port: 2222, correlation: "correlated",
          confidence: "probed", freshness: "stale", lastConfirmedAt: "2026-09-21T14:13:20Z", stateKnown: true))
    #expect(
      payload.agents[1].remote
        == AgentsCommandRemote(
          host: nil, user: nil, hostname: nil, port: nil, correlation: "probe_unavailable",
          correlationReason: "host_key", confidence: "heuristic", freshness: "fresh", stateKnown: false))
  }

  @Test func localAgentsHaveNoRemoteObject() async throws {
    let fixture = makePayloadFixture()
    let handler = AgentsCommandHandler { fixture.snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let data = try #require(response.data?.bytes)
    let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let agents = try #require(raw["agents"] as? [[String: Any]])
    #expect(agents.allSatisfy { $0["remote"] == nil })
  }

  @Test func buildsAgentsPayloadFromActiveEntriesAndTerminalSnapshot() async throws {
    let fixture = makePayloadFixture()
    let handler = AgentsCommandHandler {
      fixture.snapshot
    }

    let response = await handler.handle(
      envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput()))
    )

    #expect(response.ok)
    #expect(response.command == "agents")
    #expect(response.schemaVersion == "prowl.cli.agents.v1")

    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(payload.count == 2)
    #expect(payload.agents.map(\.id) == [fixture.tabPaneID.uuidString, fixture.otherPaneID.uuidString])

    let agent = payload.agents[0]
    #expect(agent.type == "omp")
    #expect(agent.name == "omp")
    #expect(agent.status == .blocked)
    // The reducer entry may intentionally lag raw-state-only terminal polls so
    // the sidebar does not re-render. CLI snapshots must use the live terminal
    // raw state instead of that UI-deduplicated value.
    #expect(agent.rawState == "working")
    #expect(agent.detectionReason == "omp.askPrompt")
    #expect(agent.screenReason == "omp.askPrompt")
    #expect(agent.lastChangedAt == "2026-09-21T14:00:00Z")
    #expect(agent.project.name == "Prowl")
    #expect(agent.project.branch == "feature/agents")
    #expect(agent.project.path == "/tmp/project-repo")
    #expect(agent.worktree.id == fixture.tabWorktree.id)
    #expect(agent.worktree.name == "main")
    #expect(agent.worktree.path == "/tmp/tab-repo")
    #expect(agent.tab.id == fixture.tabID.uuidString)
    #expect(agent.tab.title == "issue 330")
    #expect(agent.tab.selected)
    #expect(agent.pane.id == fixture.tabPaneID.uuidString)
    #expect(agent.pane.handle == nil)
    #expect(agent.pane.index == 2)
    #expect(agent.pane.title == "omp")
    #expect(agent.pane.cwd == "/tmp/project-repo/Sources")
    #expect(agent.pane.focused)
    #expect(agent.session?.id == "019f4f1b-3650-7661-a56d-351f02f01139")
    #expect(agent.session?.path == "/tmp/omp-session.jsonl")
    #expect(agent.session?.confidence == "high")
    #expect(agent.session?.source == "transcript_match")
    #expect(agent.signals?.channels == [])

    let idleAgent = payload.agents[1]
    #expect(idleAgent.status == .idle)
    #expect(idleAgent.detectionReason == nil)
    #expect(idleAgent.project.name == "Tab Repo")
    #expect(idleAgent.project.branch == "main")
    #expect(idleAgent.pane.focused == false)
    let rawPayload = try #require(response.data?.bytes)
    let rawPayloadString = try #require(String(bytes: rawPayload, encoding: .utf8))
    #expect(!rawPayloadString.contains("\"handle\""))
    #expect(rawPayloadString.contains("\"detection_reason\":\"omp.askPrompt\""))
  }

  @Test func includesPaneHandlesOnlyInTextPayload() async throws {
    let fixture = makePayloadFixture()
    let handler = AgentsCommandHandler {
      fixture.snapshot
    }

    let response = await handler.handle(
      envelope: CommandEnvelope(output: .text, command: .agents(AgentsInput()))
    )
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))

    #expect(payload.agents[0].id == fixture.tabPaneID.uuidString)
    #expect(payload.agents[0].pane.id == fixture.tabPaneID.uuidString)
    #expect(payload.agents[0].pane.handle == 12)
    #expect(payload.agents[1].pane.handle == 11)
  }

  @Test func eachRowNamesItsAgentRecordOrNull() async throws {
    let fixture = makePayloadFixture()
    let snapshot = AgentsRuntimeSnapshot(
      repositoriesState: fixture.snapshot.repositoriesState, listSnapshot: fixture.snapshot.listSnapshot,
      screenDetectionsBySurfaceID: fixture.snapshot.screenDetectionsBySurfaceID,
      agentIDsBySurfaceID: [fixture.otherPaneID: "record-1"])
    let handler = AgentsCommandHandler { snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(payload.agents.map(\.agentID) == [nil, "record-1"])
    let data = try #require(response.data?.bytes)
    let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let agents = try #require(raw["agents"] as? [[String: Any]])
    #expect(agents[0]["agent_id"] is NSNull)
  }

  @Test func suspendedAgentsAreNeverLiveTargets() async throws {
    let fixture = makePayloadFixture()
    let stopped = AgentsSuspendedAgent(
      agentID: "old", profile: .init(id: "p", name: nil), runtime: "codex",
      worktree: .init(id: "wt", path: "/tmp/wt", branch: "main"), pid: 321, tasks: .init(held: 1))
    let snapshot = AgentsRuntimeSnapshot(
      repositoriesState: fixture.snapshot.repositoriesState, listSnapshot: fixture.snapshot.listSnapshot,
      screenDetectionsBySurfaceID: [:], agentIDsBySurfaceID: [fixture.tabPaneID: "new"], suspended: [stopped])
    let handler = AgentsCommandHandler { snapshot }
    let response = await handler.handle(envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput())))
    let payload = try #require(try response.data?.decode(as: AgentsCommandPayload.self))
    #expect(payload.suspended == [stopped])
    #expect(payload.count == 2 && payload.agents.count == 2)
    #expect(payload.agents.compactMap { $0.agentID } == ["new"])
  }

  @Test func goneListsTheRecordsWithTheProfileNameWhileItExists() async throws {
    let changed = Date(timeIntervalSince1970: 1_790_000_000)
    func record(_ id: String, profile: String, session: String?, reason: AgentRecord.GoneReason)
      -> AgentRecord
    {
      AgentRecord(
        id: id, created: changed, changed: changed, state: .gone, goneReason: reason, profileID: profile,
        runtime: "claude", sessionID: session,
        worktree: .init(id: "/tmp/repo/wt", path: "/tmp/repo/wt", root: "/tmp/repo", branch: "feature/a6a"),
        lastPane: "pane-" + id)
    }
    let handler = AgentsCommandHandler(
      snapshotProvider: { throw CoordinationStore.Failure.database },
      goneProvider: { _ in
        AgentsGoneSnapshot(
          records: [
            record("a2", profile: "p-live", session: "s2", reason: .agentExit),
            record("a1", profile: "p-deleted", session: nil, reason: .restart),
          ],
          profileNamesByID: ["p-live": "Reviewer"], counts: ["a2": .init(given: 2)])
      })
    let response = await handler.handle(
      envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput(gone: true))))
    #expect(response.ok && response.command == "agents" && response.schemaVersion == "prowl.cli.agents.v1")
    let payload = try #require(try response.data?.decode(as: AgentsGonePayload.self))
    #expect(
      payload
        == AgentsGonePayload(
          count: 2,
          gone: [
            AgentsGoneAgent(
              agentID: "a2", profile: .init(id: "p-live", name: "Reviewer"), runtime: "claude", sessionID: "s2",
              worktree: .init(id: "/tmp/repo/wt", path: "/tmp/repo/wt", branch: "feature/a6a"), lastPane: "pane-a2",
              goneReason: "agent-exit", changed: "2026-09-21T14:13:20Z", tasks: .init(given: 2)),
            AgentsGoneAgent(
              agentID: "a1", profile: .init(id: "p-deleted", name: nil), runtime: "claude", sessionID: nil,
              worktree: .init(id: "/tmp/repo/wt", path: "/tmp/repo/wt", branch: "feature/a6a"), lastPane: "pane-a1",
              goneReason: "restart", changed: "2026-09-21T14:13:20Z", tasks: .init()),
          ]))
    let failing = AgentsCommandHandler(
      snapshotProvider: { throw CoordinationStore.Failure.database },
      goneProvider: { _ in throw CoordinationStore.Failure.database })
    let failure = await failing.handle(
      envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput(gone: true))))
    #expect(failure.error?.code == CLIErrorCode.agentsFailed)
  }

  @Test func returnsAgentsFailedWhenSnapshotProviderThrows() async {
    struct DummyError: Error {}

    let handler = AgentsCommandHandler {
      throw DummyError()
    }

    let response = await handler.handle(
      envelope: CommandEnvelope(output: .json, command: .agents(AgentsInput()))
    )

    #expect(response.ok == false)
    #expect(response.command == "agents")
    #expect(response.schemaVersion == "prowl.cli.agents.v1")
    #expect(response.error?.code == CLIErrorCode.agentsFailed)
  }

  private func makeWorktree(repoRoot: String, path: String, branch: String) -> Worktree {
    Worktree(
      id: path,
      name: branch,
      detail: branch,
      workingDirectory: URL(fileURLWithPath: path),
      repositoryRootURL: URL(fileURLWithPath: repoRoot)
    )
  }

  private func makeRepository(
    id: String,
    name: String,
    kind: Repository.Kind = .git,
    worktrees: IdentifiedArrayOf<Worktree>
  ) -> Repository {
    Repository(
      id: id,
      rootURL: URL(fileURLWithPath: id),
      name: name,
      kind: kind,
      worktrees: worktrees
    )
  }

  private func makePayloadFixture() -> PayloadFixture {
    let tabPaneID = UUID(uuidString: "6E1A2A10-D99F-4E3F-920C-D93AA3C05764")!
    let otherPaneID = UUID(uuidString: "EF65FF31-1B72-40B2-80DA-3AA87B7B6858")!
    let tabID = UUID(uuidString: "2FC00CF0-3974-4E1B-BEF8-7A08A8E3B7C0")!
    let tabWorktree = makeWorktree(repoRoot: "/tmp/tab-repo", path: "/tmp/tab-repo", branch: "main")
    let projectWorktree = makeWorktree(
      repoRoot: "/tmp/project-repo", path: "/tmp/project-repo", branch: "feature/agents")
    let tabRepo = makeRepository(id: "/tmp/tab-repo", name: "Tab Repo", worktrees: [tabWorktree])
    let projectRepo = makeRepository(id: "/tmp/project-repo", name: "Project Repo", worktrees: [projectWorktree])
    var repositoriesState = RepositoriesFeature.State()
    repositoriesState.repositories = [tabRepo, projectRepo]
    repositoriesState.repositoryCustomTitles = [projectRepo.id: "Prowl"]
    repositoriesState.activeAgents.entries = [
      makeAgentEntry(
        AgentEntryInput(
          paneID: tabPaneID,
          tabID: tabID,
          worktree: tabWorktree,
          workingDirectory: URL(fileURLWithPath: "/tmp/project-repo/Sources"),
          paneIndex: 2,
          iconLookupToken: "omp",
          agent: .omp,
          session: AgentSession(
            id: "019f4f1b-3650-7661-a56d-351f02f01139",
            transcriptPath: URL(fileURLWithPath: "/tmp/omp-session.jsonl"),
            source: .transcriptMatch,
            confidence: .high
          ),
          rawState: .blocked,
          displayState: .blocked,
          lastChangedAt: Date(timeIntervalSince1970: 1_789_999_200)
        )),
      makeAgentEntry(
        AgentEntryInput(
          paneID: otherPaneID,
          tabID: tabID,
          worktree: tabWorktree,
          workingDirectory: nil,
          paneIndex: 1,
          iconLookupToken: DetectedAgent.codex.iconLookupToken,
          agent: .codex,
          rawState: .idle,
          displayState: .idle,
          lastChangedAt: Date(timeIntervalSince1970: 1_789_999_260)
        )),
    ]

    return PayloadFixture(
      tabPaneID: tabPaneID,
      otherPaneID: otherPaneID,
      tabID: tabID,
      tabWorktree: tabWorktree,
      snapshot: AgentsRuntimeSnapshot(
        repositoriesState: repositoriesState,
        listSnapshot: makeListSnapshot(
          tabPaneID: tabPaneID,
          otherPaneID: otherPaneID,
          tabID: tabID,
          tabWorktree: tabWorktree
        ),
        screenDetectionsBySurfaceID: [
          tabPaneID: AgentScreenDetection(
            state: .working,
            reason: .matched(AgentScreenRuleID("omp.askPrompt"))
          )
        ]
      )
    )
  }

  private func makeAgentEntry(_ input: AgentEntryInput) -> ActiveAgentEntry {
    ActiveAgentEntry(
      id: input.paneID,
      worktreeID: input.worktree.id,
      worktreeName: input.worktree.name,
      workingDirectory: input.workingDirectory,
      tabID: TerminalTabID(rawValue: input.tabID),
      paneTitle: "issue 330",
      surfaceID: input.paneID,
      paneIndex: input.paneIndex,
      iconLookupToken: input.iconLookupToken,
      agent: input.agent,
      session: input.session,
      rawState: input.rawState,
      displayState: input.displayState,
      lastChangedAt: input.lastChangedAt
    )
  }

  private func makeListSnapshot(
    tabPaneID: UUID,
    otherPaneID: UUID,
    tabID: UUID,
    tabWorktree: Worktree
  ) -> ListRuntimeSnapshot {
    ListRuntimeSnapshot(
      worktrees: [
        .init(
          id: tabWorktree.id,
          name: tabWorktree.name,
          path: tabWorktree.localURL!.path(percentEncoded: false),
          rootPath: tabWorktree.repositoryLocalURL!.path(percentEncoded: false),
          kind: .git,
          taskStatus: .running,
          tabs: [
            .init(
              id: tabID,
              handle: 10,
              title: "issue 330",
              selected: true,
              focusedPaneID: tabPaneID,
              panes: [
                .init(id: otherPaneID, handle: 11, title: "zsh", cwd: "/tmp/tab-repo"),
                .init(id: tabPaneID, handle: 12, title: "omp", cwd: "/tmp/project-repo/Sources"),
              ]
            )
          ]
        )
      ],
      focusedWorktreeID: tabWorktree.id
    )
  }

  private struct PayloadFixture {
    let tabPaneID: UUID
    let otherPaneID: UUID
    let tabID: UUID
    let tabWorktree: Worktree
    let snapshot: AgentsRuntimeSnapshot
  }

  private struct AgentEntryInput {
    let paneID: UUID
    let tabID: UUID
    let worktree: Worktree
    let workingDirectory: URL?
    let paneIndex: Int
    let iconLookupToken: String
    let agent: DetectedAgent
    var session: AgentSession?
    let rawState: AgentRawState
    let displayState: AgentDisplayState
    let lastChangedAt: Date
  }
}
