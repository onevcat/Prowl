import Foundation
import ProwlCLIShared

struct AgentsRuntimeSnapshot {
  let repositoriesState: RepositoriesFeature.State
  let listSnapshot: ListRuntimeSnapshot
  /// Live detector results keyed by pane. Reducer entries intentionally skip
  /// raw-state-only changes to avoid invalidating the sidebar, so CLI snapshots
  /// must source state and reason from terminal state instead.
  let screenDetectionsBySurfaceID: [UUID: AgentScreenDetection]
  let decisionsBySurfaceID: [UUID: AgentStateDecision]
  let signalsBySurfaceID: [UUID: AgentSignalsPayload]
  /// The live agent records by pane (docs-ai 103 A6a).
  let agentIDsBySurfaceID: [UUID: String]
  let suspended: [AgentsSuspendedAgent]?

  init(
    repositoriesState: RepositoriesFeature.State,
    listSnapshot: ListRuntimeSnapshot,
    screenDetectionsBySurfaceID: [UUID: AgentScreenDetection],
    signalsBySurfaceID: [UUID: AgentSignalsPayload] = [:],
    decisionsBySurfaceID: [UUID: AgentStateDecision] = [:],
    agentIDsBySurfaceID: [UUID: String] = [:],
    suspended: [AgentsSuspendedAgent]? = nil
  ) {
    self.repositoriesState = repositoriesState
    self.listSnapshot = listSnapshot
    self.screenDetectionsBySurfaceID = screenDetectionsBySurfaceID
    self.signalsBySurfaceID = signalsBySurfaceID
    self.decisionsBySurfaceID = decisionsBySurfaceID
    self.agentIDsBySurfaceID = agentIDsBySurfaceID
    self.suspended = suspended
  }
}

/// The records that `prowl agents --gone` lists, and the names of the Profiles that still exist.
struct AgentsGoneSnapshot {
  let records: [AgentRecord]
  let profileNamesByID: [String: String]
  var counts: [String: AgentTaskCounts] = [:]
}

final class AgentsCommandHandler: CommandHandler {
  typealias SnapshotProvider = @MainActor () throws -> AgentsRuntimeSnapshot
  /// Nil when this instance has no coordination store.
  typealias GoneProvider = @MainActor (LocalProcessGeneration?) throws -> AgentsGoneSnapshot?

  private struct TerminalAgentContext {
    let worktree: ListRuntimeSnapshot.Worktree
    let tab: ListRuntimeSnapshot.Tab
    let pane: ListRuntimeSnapshot.Pane
    let focused: Bool
  }

  private let snapshotProvider: SnapshotProvider
  private let goneProvider: GoneProvider
  private let dateFormatter: ISO8601DateFormatter

  init(snapshotProvider: @escaping SnapshotProvider, goneProvider: @escaping GoneProvider = { _ in nil }) {
    self.snapshotProvider = snapshotProvider
    self.goneProvider = goneProvider
    self.dateFormatter = ISO8601DateFormatter()
    self.dateFormatter.formatOptions = [.withInternetDateTime]
    self.dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    if case .agents(let input) = envelope.command, input.gone {
      return goneResponse(caller: context.callerGeneration)
    }
    do {
      let snapshot = try snapshotProvider()
      let payload = makePayload(from: snapshot, includeHandles: envelope.output == .text)
      return try CommandResponse(
        ok: true,
        command: "agents",
        schemaVersion: "prowl.cli.agents.v1",
        data: RawJSON(encoding: payload)
      )
    } catch {
      return CommandResponse(
        ok: false,
        command: "agents",
        schemaVersion: "prowl.cli.agents.v1",
        error: CommandError(
          code: CLIErrorCode.agentsFailed,
          message: "Failed to list agents."
        )
      )
    }
  }

  static func suspendedAgents(
    in book: AgentRecordBook, profileNames: () -> [String: String]
  ) throws -> [AgentsSuspendedAgent] {
    let records = try book.suspendedRecords()
    guard !records.isEmpty else { return [] }
    let names = profileNames()
    let counts = try book.recoveryTaskCounts()
    return records.map { record, pid in
      AgentsSuspendedAgent(
        agentID: record.id, profile: .init(id: record.profileID, name: names[record.profileID]),
        runtime: record.runtime,
        worktree: .init(id: record.worktree.id, path: record.worktree.path, branch: record.worktree.branch),
        pid: pid, tasks: counts[record.id] ?? .init())
    }
  }

  private func goneResponse(caller: LocalProcessGeneration?) -> CommandResponse {
    func failure(_ message: String) -> CommandResponse {
      CommandResponse(
        ok: false,
        command: "agents",
        schemaVersion: "prowl.cli.agents.v1",
        error: CommandError(code: CLIErrorCode.agentsFailed, message: message)
      )
    }
    let snapshot: AgentsGoneSnapshot
    do {
      guard let value = try goneProvider(caller) else {
        return failure("Coordination storage is unavailable in this instance.")
      }
      snapshot = value
    } catch {
      return failure("Failed to read the agent records.")
    }
    let gone = snapshot.records.map { record in
      AgentsGoneAgent(
        agentID: record.id,
        profile: AgentsGoneProfile(id: record.profileID, name: snapshot.profileNamesByID[record.profileID]),
        runtime: record.runtime,
        sessionID: record.sessionID,
        worktree: AgentsGoneWorktree(
          id: record.worktree.id, path: record.worktree.path, branch: record.worktree.branch),
        lastPane: record.lastPane,
        goneReason: record.goneReason?.rawValue ?? "",
        changed: dateFormatter.string(from: record.changed),
        tasks: snapshot.counts[record.id] ?? .init()
      )
    }
    do {
      return try CommandResponse(
        ok: true,
        command: "agents",
        schemaVersion: "prowl.cli.agents.v1",
        data: RawJSON(encoding: AgentsGonePayload(count: gone.count, gone: gone))
      )
    } catch {
      return failure("Failed to list the agent records.")
    }
  }

  private func makePayload(
    from snapshot: AgentsRuntimeSnapshot,
    includeHandles: Bool
  ) -> AgentsCommandPayload {
    let repositoriesState = snapshot.repositoriesState
    let metadata = SidebarListView.activeAgentWorktreeMetadata(
      repositories: repositoriesState.repositories,
      customTitles: repositoriesState.repositoryCustomTitles
    )
    let terminalContexts = makeTerminalContexts(from: snapshot.listSnapshot)
    let worktreeContexts = Dictionary(
      ListRuntimeSnapshotBuilder
        .orderedWorktreeContexts(from: repositoriesState)
        .map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    let agents = repositoriesState.activeAgents.entries.compactMap { entry -> AgentsCommandAgent? in
      guard let terminalContext = terminalContexts[entry.surfaceID] else {
        return nil
      }
      let display = SidebarListView.activeAgentRowDisplay(
        for: entry,
        repositories: repositoriesState.repositories,
        metadata: metadata
      )
      let projectPath = projectPath(
        for: entry, repositoriesState: repositoriesState, worktreeContexts: worktreeContexts)

      let screenDetection = snapshot.screenDetectionsBySurfaceID[entry.surfaceID]
      let decision = snapshot.decisionsBySurfaceID[entry.surfaceID] ?? entry.stateDecision
      // While an OSC 7501 root record decides, the screen is not read and the cached
      // scan is stale: the decision's `screen.delegated` marker wins (docs-ai 079).
      let screenReason =
        decision?.reason.isProgramStatus == true
        ? decision?.screenReason?.identifier
        : screenDetection?.reason.identifier ?? decision?.screenReason?.identifier
      return AgentsCommandAgent(
        id: entry.surfaceID.uuidString,
        type: entry.agent.rawValue,
        name: entry.displayName,
        status: AgentsCommandStatus(rawValue: entry.displayState.rawValue) ?? .idle,
        rawState: (screenDetection?.state ?? entry.rawState).rawValue,
        detectionReason: decision?.reason.identifier ?? screenDetection?.reason.identifier,
        screenReason: screenReason,
        lastChangedAt: dateFormatter.string(from: entry.lastChangedAt),
        project: AgentsCommandProject(
          name: display.repositoryName,
          branch: display.branchName,
          path: projectPath
        ),
        worktree: AgentsCommandWorktree(
          id: terminalContext.worktree.id,
          name: terminalContext.worktree.name,
          path: terminalContext.worktree.path,
          rootPath: terminalContext.worktree.rootPath,
          kind: terminalContext.worktree.kind.rawValue
        ),
        tab: AgentsCommandTab(
          id: terminalContext.tab.id.uuidString,
          title: terminalContext.tab.title,
          selected: terminalContext.tab.selected
        ),
        pane: AgentsCommandPane(
          id: terminalContext.pane.id.uuidString,
          handle: includeHandles ? terminalContext.pane.handle : nil,
          index: entry.paneIndex,
          title: terminalContext.pane.title,
          cwd: terminalContext.pane.cwd,
          focused: terminalContext.focused
        ),
        session: entry.session.map {
          AgentsCommandSession(
            id: $0.id,
            path: $0.transcriptPath?.path,
            confidence: $0.confidence.rawValue,
            source: $0.source.rawValue
          )
        },
        signals: snapshot.signalsBySurfaceID[entry.surfaceID] ?? .empty,
        remote: entry.remote.map(remotePayload),
        agentID: snapshot.agentIDsBySurfaceID[entry.surfaceID]
      )
    }

    return AgentsCommandPayload(count: agents.count, agents: agents, suspended: snapshot.suspended)
  }

  private func remotePayload(_ remote: RemoteAgentContext) -> AgentsCommandRemote {
    let (correlation, reason) = Self.correlation(remote.correlation)
    return AgentsCommandRemote(
      host: remote.hostLabel,
      user: remote.connection?.user,
      hostname: remote.connection?.hostname,
      port: remote.connection?.port,
      correlation: correlation,
      correlationReason: reason,
      confidence: remote.isUnprobed ? "heuristic" : "probed",
      freshness: remote.isStale ? "stale" : "fresh",
      lastConfirmedAt: remote.lastConfirmedAt.map(dateFormatter.string(from:)),
      stateKnown: remote.isStateKnown
    )
  }

  static func correlation(_ correlation: RemotePaneCorrelation) -> (String, String?) {
    switch correlation {
    case .pending: ("pending", nil)
    case .correlated: ("correlated", nil)
    case .ambiguous: ("ambiguous", nil)
    case .unmapped: ("unmapped", nil)
    case .probeUnavailable(let failure): ("probe_unavailable", failure.map(failureReason) ?? "connection_failed")
    case .unsupported(let reason): ("unsupported", reason)
    case .tmuxUnreachable: ("tmux_unreachable", nil)
    }
  }

  private static func failureReason(_ failure: RemoteProbeFailure) -> String {
    switch failure {
    case .authentication: "authentication"
    case .hostKey: "host_key"
    case .unresolvableHost: "unresolvable_host"
    case .unreachable: "unreachable"
    case .launch: "launch"
    case .exit: "exit"
    case .unrecognizedOutput: "unrecognized_output"
    }
  }

  private func makeTerminalContexts(from snapshot: ListRuntimeSnapshot) -> [UUID:
    TerminalAgentContext]
  {
    var contexts: [UUID: TerminalAgentContext] = [:]
    for worktree in snapshot.worktrees {
      for tab in worktree.tabs {
        for pane in tab.panes {
          contexts[pane.id] = TerminalAgentContext(
            worktree: worktree,
            tab: tab,
            pane: pane,
            focused: worktree.id == snapshot.focusedWorktreeID && tab.selected
              && tab.focusedPaneID == pane.id
          )
        }
      }
    }
    return contexts
  }

  private func projectPath(
    for entry: ActiveAgentEntry,
    repositoriesState: RepositoriesFeature.State,
    worktreeContexts: [Worktree.ID: ListRuntimeSnapshotBuilder.WorktreeContext]
  ) -> String {
    // A remote agent's directory is on its host: only its own remote folder can hold it.
    if let key = entry.remoteWorktreeID
      ?? entry.localWorkingDirectory.flatMap({
        SidebarListView.resolveWorktreeID(forWorkingDirectory: $0, in: repositoriesState.repositories)
      }),
      let context = worktreeContexts[key]
    {
      return context.path
    }
    if let workingDirectory = entry.workingDirectory {
      return workingDirectory.path(percentEncoded: false)
    }
    return worktreeContexts[entry.worktreeID]?.path ?? entry.worktreeName
  }
}
