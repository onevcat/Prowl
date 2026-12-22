import Foundation
import ProwlCLIShared

/// `prowl agents resume <agent-id>` (docs-ai 103 A6a): starts the Profile of a gone record again,
/// in its native session, in a new background tab of the record's worktree.
@MainActor
final class AgentResumeCommandHandler: CommandHandler {
  /// Why a resume is refused before it opens a pane: `details.reason` of `AGENT_RESUME_REFUSED`.
  nonisolated enum Refusal: String, Sendable {
    case sessionUnknown = "session-unknown"
    case live
    case paneLive = "pane-live"
    case resuming
    case profileDeleted = "profile-deleted"
    case runtimeChanged = "runtime-changed"
    case worktreeMissing = "worktree-missing"
    case worktreeChanged = "worktree-changed"
  }

  /// The worktree at the path of the record, as Prowl knows it now.
  enum WorktreeCheck {
    case ready(Worktree)
    /// Gone, archiving, or deleting.
    case missing
    /// The path holds a worktree with another ID, root, or branch.
    case changed
  }

  /// Opens the background tab with the resume form of the Profile's runtime; the new pane on
  /// success. The launch reuses the record and starts none.
  typealias Launch =
    @MainActor (AgentProfile, Worktree, CLIProfileResume) async -> Result<UUID, CLIProfileLaunchFailure>

  private static let command = "agents.resume"
  private static let schemaVersion = "prowl.cli.agents.resume.v1"
  private static let pollMilliseconds = 200

  private let records: AgentRecordBook
  private let paneHostsAgent: @MainActor (UUID) -> Bool?
  private let profile: @MainActor (String) -> AgentProfile?
  private let worktree: @MainActor (AgentRecord.Worktree) -> WorktreeCheck
  private let launch: Launch
  private let paneHandle: @MainActor (UUID) -> Int?
  /// Moves the interrupted dispatches of the agent to its new pane (agent ID, pane, actor).
  private let resumeDispatches: @MainActor (String, UUID, String) -> Void
  /// True while a process of the gone agent (by ID) still runs: a closed pane does not end its agent at once.
  private let agentProcessRuns: @MainActor (String) -> Bool
  private let clock: any Clock<Duration>

  init(
    records: AgentRecordBook,
    paneHostsAgent: @escaping @MainActor (UUID) -> Bool?,
    profile: @escaping @MainActor (String) -> AgentProfile?,
    worktree: @escaping @MainActor (AgentRecord.Worktree) -> WorktreeCheck,
    launch: @escaping Launch,
    paneHandle: @escaping @MainActor (UUID) -> Int?,
    resumeDispatches: @escaping @MainActor (String, UUID, String) -> Void = { _, _, _ in },
    agentProcessRuns: @escaping @MainActor (String) -> Bool = { _ in false },
    clock: any Clock<Duration> = ContinuousClock()
  ) {
    self.records = records
    self.paneHostsAgent = paneHostsAgent
    self.profile = profile
    self.worktree = worktree
    self.launch = launch
    self.paneHandle = paneHandle
    self.resumeDispatches = resumeDispatches
    self.agentProcessRuns = agentProcessRuns
    self.clock = clock
  }

  // swiftlint:disable:next cyclomatic_complexity
  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    guard case .agentsResume(let input) = envelope.command else {
      return failure(code: CLIErrorCode.invalidArgument, message: "Invalid command.")
    }
    guard (1...AgentsResumeInput.maximumTimeoutSeconds).contains(input.timeoutSeconds) else {
      return failure(
        code: CLIErrorCode.invalidArgument,
        message: "--timeout must be between 1 and \(AgentsResumeInput.maximumTimeoutSeconds) seconds.")
    }
    guard records.isDurable else {
      return failure(
        code: CLIErrorCode.agentsFailed,
        message: "Another Prowl instance owns the coordination store, so this instance has no agent records.")
    }
    let record: AgentRecord
    do {
      guard let found = try records.record(id: input.agentID) else {
        return failure(code: CLIErrorCode.agentNotFound, message: "No agent record has the ID '\(input.agentID)'.")
      }
      record = found
    } catch {
      return failure(code: CLIErrorCode.agentsFailed, message: "Failed to read the agent record.")
    }
    guard let runtime = AgentProfileRuntime(rawValue: record.runtime), AgentRuntimeAdapterRegistry.canResume(runtime)
    else {
      return failure(
        code: CLIErrorCode.agentResumeUnsupported,
        message: "The runtime '\(record.runtime)' of the agent has no resume form.")
    }
    guard let sessionID = record.sessionID else {
      return refused(.sessionUnknown, "Prowl never knew the session of the agent with exact confidence.")
    }
    let lastPane = UUID(uuidString: record.lastPane)
    if record.state == .live {
      if let lastPane, paneHostsAgent(lastPane) == true {
        return refused(.live, "The agent of the record still runs.")
      }
      // The agent ended before the detector first saw it.
      do {
        try records.endLiveRecordWithoutAgent(id: record.id)
      } catch {
        return failure(code: CLIErrorCode.agentsFailed, message: "Failed to end the record of the ended agent.")
      }
    } else if let lastPane, paneHostsAgent(lastPane) == true {
      return refused(.paneLive, "The last pane of the agent is open again and hosts an agent.")
    }
    guard !records.isResuming(record.id) else {
      return refused(.resuming, "Another call resumes this agent now.")
    }
    guard let profile = profile(record.profileID) else {
      return refused(.profileDeleted, "The Profile of the agent no longer exists.")
    }
    guard profile.runtime == runtime else {
      return refused(.runtimeChanged, "The Profile now runs '\(profile.runtime.rawValue)', not '\(record.runtime)'.")
    }
    let target: Worktree
    switch worktree(record.worktree) {
    case .ready(let value): target = value
    case .missing:
      return refused(.worktreeMissing, "The worktree of the agent is gone, archiving, or deleting.")
    case .changed:
      return refused(.worktreeChanged, "The path of the worktree now holds another worktree.")
    }
    let current = AgentRecord.Worktree(
      id: target.id, path: target.location.path, root: target.repositoryLocation.path, branch: target.name)
    guard records.beginResume(record, agent: runtime.agent, worktree: current, actor: CoordinationStore.actor) else {
      return refused(.resuming, "Another call resumes this agent now.")
    }
    defer { records.endResume(agentID: record.id) }

    let timeoutMilliseconds = input.timeoutSeconds * 1_000
    var waitedMilliseconds: Int
    switch await waitForOldProcess(of: record.id, timeoutMilliseconds: timeoutMilliseconds) {
    case .exited(let waited): waitedMilliseconds = waited
    case .ended(let response): return response
    }

    let surfaceID: UUID
    switch await launch(profile, target, CLIProfileResume(agentID: record.id, sessionID: sessionID)) {
    case .success(let value): surfaceID = value
    case .failure(.invalidArgument(let message)), .failure(.createFailed(let message)):
      return failed(cause: "launch-failed", pane: nil, message: message)
    }
    while true {
      switch records.resumeProgress(agentID: record.id) {
      case .hosted(let pane):
        // Only now, when the pane hosts the agent: whatever changed since the start of the call stays.
        resumeDispatches(record.id, pane, CoordinationStore.actor)
        return success(record: record, profile: profile, sessionID: sessionID, pane: pane)
      case .failed(let pane, let cause):
        return failed(
          cause: cause.rawValue, pane: pane,
          message: "The resumed agent did not start in its session (\(cause.rawValue)). The record stays gone.")
      case .waiting, nil:
        break
      }
      guard waitedMilliseconds < timeoutMilliseconds else {
        return failed(
          cause: "timeout", pane: surfaceID,
          message: "The new pane did not host the agent of the record within \(input.timeoutSeconds) s.")
      }
      guard await sleep() else { return failure(code: CLIErrorCode.timeout, message: "The resume was cancelled.") }
      waitedMilliseconds += Self.pollMilliseconds
    }
  }

  private enum ProcessWait {
    case exited(waitedMilliseconds: Int)
    case ended(CommandResponse)
  }

  /// The old process can outlive its pane for a few seconds (Codex shuts down gracefully). Two processes on
  /// one session would conflict, so the new one starts only when the old one exits, within the same budget.
  private func waitForOldProcess(of agentID: String, timeoutMilliseconds: Int) async -> ProcessWait {
    var waitedMilliseconds = 0
    while agentProcessRuns(agentID) {
      guard waitedMilliseconds < timeoutMilliseconds else {
        return .ended(refused(.live, "The agent of the record still runs."))
      }
      guard await sleep() else {
        return .ended(failure(code: CLIErrorCode.timeout, message: "The resume was cancelled."))
      }
      waitedMilliseconds += Self.pollMilliseconds
    }
    return .exited(waitedMilliseconds: waitedMilliseconds)
  }

  /// One poll interval; false when the call was cancelled.
  private func sleep() async -> Bool {
    do {
      try await clock.sleep(for: .milliseconds(Self.pollMilliseconds))
      return true
    } catch {
      return false
    }
  }

  private func success(record: AgentRecord, profile: AgentProfile, sessionID: String, pane: UUID) -> CommandResponse {
    let payload = AgentsResumePayload(
      agentID: record.id,
      pane: AgentsResumePane(id: pane.uuidString, handle: paneHandle(pane)),
      runtime: record.runtime,
      sessionID: sessionID,
      profile: AgentsResumeProfile(id: profile.id.uuidString, name: profile.name)
    )
    do {
      return try CommandResponse(
        ok: true, command: Self.command, schemaVersion: Self.schemaVersion, data: RawJSON(encoding: payload))
    } catch {
      return failure(code: CLIErrorCode.agentsFailed, message: "Failed to encode the resumed agent.")
    }
  }

  private func refused(_ reason: Refusal, _ message: String) -> CommandResponse {
    failure(
      code: CLIErrorCode.agentResumeRefused, message: message,
      details: AgentsResumeErrorDetails(reason: reason.rawValue))
  }

  private func failed(cause: String, pane: UUID?, message: String) -> CommandResponse {
    failure(
      code: CLIErrorCode.agentResumeFailed, message: message,
      details: AgentsResumeErrorDetails(
        pane: pane.map { AgentsResumePane(id: $0.uuidString, handle: paneHandle($0)) }, cause: cause))
  }

  private func failure(code: String, message: String, details: AgentsResumeErrorDetails? = nil) -> CommandResponse {
    CommandResponse(
      ok: false,
      command: Self.command,
      schemaVersion: Self.schemaVersion,
      error: CommandError(code: code, message: message, details: details.flatMap { try? RawJSON(encoding: $0) })
    )
  }
}
