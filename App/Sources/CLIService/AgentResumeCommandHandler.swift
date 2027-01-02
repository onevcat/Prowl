import Foundation
import ProwlCLIShared

/// `prowl agents resume <agent-id>` (docs-ai 103 A6a): starts the Profile of a gone record again,
/// in its native session, in a new background tab of the record's worktree. A launch outlives its command:
/// the pane can stop at a prompt that only a person answers, so it keeps the record until it hosts the
/// agent or cannot host it any more (docs-ai 103.025).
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
    case missionMember = "mission-member"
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

  /// The parts of a resume that come from the Mission of a member: `prowl mission assign <member> --resume`.
  struct MemberLaunch {
    /// A member can change the branch, so the record does not identify the worktree.
    let worktree: @MainActor () -> WorktreeCheck
    let launch: Launch
  }

  /// One launch that waits for its agent, and every call that waits for it.
  private final class Attempt {
    let record: AgentRecord
    let profile: AgentProfile
    let sessionID: String
    let surfaceID: UUID
    /// The caller that opened the pane. The agent can come back after that call ended.
    let actor: String
    var waiters = 0
    var dispatchRetries = AgentResumeCommandHandler.dispatchRetries
    /// Every waiting call advances the attempt, but only one of them may start the next retry.
    var isRetryScheduled = false
    var moved: [String] = []
    var assignments: [InboxItem.TaskVersion] = []
    var response: CommandResponse?

    init(record: AgentRecord, profile: AgentProfile, sessionID: String, surfaceID: UUID, actor: String) {
      self.record = record
      self.profile = profile
      self.sessionID = sessionID
      self.surfaceID = surfaceID
      self.actor = actor
    }
  }

  private static let command = "agents.resume"
  private static let schemaVersion = "prowl.cli.agents.resume.v1"
  private static let rosterRefusalMessage =
    "Prowl still detects an agent in the last pane. If the process just exited, retry in a moment."
  private static let undoneCloseMessage = "The agent still runs: an undo brought its closed pane back."
  private static let pollMilliseconds = 200
  /// More attempts to move the dispatches that a store failure kept `interrupted`.
  private static let dispatchRetries = 2

  private let records: AgentRecordBook
  private let paneHostsAgent: @MainActor (UUID) -> Bool?
  private let profile: @MainActor (String) -> AgentProfile?
  private let worktree: @MainActor (AgentRecord.Worktree) -> WorktreeCheck
  private let launch: Launch
  private let paneHandle: @MainActor (UUID) -> Int?
  /// Moves the interrupted dispatches of the agent to its new pane (agent ID, pane, actor). A second call
  /// moves only those that are still interrupted.
  private let resumeDispatches: @MainActor (String, UUID, String) -> AgentDispatchResumption
  /// The agent of a record that was live without an agent ended: its dispatches settle as at any exit.
  private let settleDispatches: @MainActor (String) -> Void
  /// True while the loss of a dispatch of the agent is not settled yet (the completion window, a store retry).
  private let dispatchesSettle: @MainActor (String) -> Bool
  /// True while a process of the gone agent (by ID) still runs: a closed pane does not end its agent at once.
  private let agentProcessRuns: @MainActor (String) -> Bool
  /// The place of the agent in a Mission that is not closed. Its pane, its card and its limits come from there, so
  /// only the Mission resumes it.
  private let missionMember: @MainActor (String) throws -> MissionMember?
  private let layoutReady: @MainActor () -> Bool
  private let clock: any Clock<Duration>
  /// In memory only, by agent ID: after a restart the record is gone and resumes as usual.
  private var attempts: [String: Attempt] = [:]

  init(
    records: AgentRecordBook,
    paneHostsAgent: @escaping @MainActor (UUID) -> Bool?,
    profile: @escaping @MainActor (String) -> AgentProfile?,
    worktree: @escaping @MainActor (AgentRecord.Worktree) -> WorktreeCheck,
    launch: @escaping Launch,
    paneHandle: @escaping @MainActor (UUID) -> Int?,
    resumeDispatches: @escaping @MainActor (String, UUID, String) -> AgentDispatchResumption = { _, _, _ in .init() },
    settleDispatches: @escaping @MainActor (String) -> Void = { _ in },
    dispatchesSettle: @escaping @MainActor (String) -> Bool = { _ in false },
    agentProcessRuns: @escaping @MainActor (String) -> Bool = { _ in false },
    missionMember: @escaping @MainActor (String) throws -> MissionMember? = { _ in nil },
    layoutReady: @escaping @MainActor () -> Bool = { true },
    clock: any Clock<Duration> = ContinuousClock()
  ) {
    self.records = records
    self.paneHostsAgent = paneHostsAgent
    self.profile = profile
    self.worktree = worktree
    self.launch = launch
    self.paneHandle = paneHandle
    self.resumeDispatches = resumeDispatches
    self.settleDispatches = settleDispatches
    self.dispatchesSettle = dispatchesSettle
    self.agentProcessRuns = agentProcessRuns
    self.missionMember = missionMember
    self.layoutReady = layoutReady
    self.clock = clock
    records.resumeSettled = { [weak self] in self?.settleWithoutCaller($0) }
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  /// The resume that a person starts in the app.
  func resume(_ agentID: String) async -> AgentResumeFailure? {
    AgentResumeFailure(
      await handle(
        envelope: CommandEnvelope(output: .json, command: .agentsResume(AgentsResumeInput(agentID: agentID)))))
  }

  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    guard case .agentsResume(let input) = envelope.command else {
      return failure(code: CLIErrorCode.invalidArgument, message: "Invalid command.")
    }
    return await resume(input, member: nil, context: context)
  }

  // Two calls for a member share a resume that waits, as with `agents resume`.
  // swiftlint:disable:next cyclomatic_complexity
  func resume(
    _ input: AgentsResumeInput, member: MemberLaunch?, context: CLICommandContext
  ) async -> CommandResponse {
    guard (1...AgentsResumeInput.maximumTimeoutSeconds).contains(input.timeoutSeconds) else {
      return failure(
        code: CLIErrorCode.invalidArgument,
        message: "--timeout must be between 1 and \(AgentsResumeInput.maximumTimeoutSeconds) seconds.")
    }
    guard records.isDurable else {
      return failure(
        code: CLIErrorCode.agentsFailed,
        message: "Coordination storage is unavailable in this instance.")
    }
    // A restored layout replaces any tabs opened in the meantime. Wait before inspecting
    // the old pane or resolving its worktree, using the same budget as the new launch.
    var timeoutMilliseconds = input.timeoutSeconds * 1_000
    while !layoutReady() {
      guard timeoutMilliseconds > Self.pollMilliseconds else {
        return failure(
          code: CLIErrorCode.timeout, message: "Prowl is still restoring the workspace. Please retry in a moment.")
      }
      guard await sleep() else { return failure(code: CLIErrorCode.timeout, message: "The resume was cancelled.") }
      timeoutMilliseconds -= Self.pollMilliseconds
    }
    let record: AgentRecord
    switch find(input.agentID, isMemberResume: member != nil) {
    case .found(let value): record = value
    case .refused(let response): return response
    }
    guard let runtime = AgentProfileRuntime(rawValue: record.runtime), AgentRuntimeAdapterRegistry.canResume(runtime)
    else {
      return failure(
        code: CLIErrorCode.agentResumeUnsupported,
        message: "The runtime '\(record.runtime)' of the agent has no resume form. "
          + (member == nil ? "The giver can use prowl task move." : "Use --new for a new session with its open tasks."))
    }
    guard let sessionID = record.sessionID else {
      return refused(
        .sessionUnknown,
        "Prowl never knew the session of the agent with exact confidence."
          + (member == nil ? "" : " Use --new for a new session with its open tasks."))
    }
    if let attempt = attempts[record.id] {
      if let refusal = suspensionRefusal(for: attempt) { return refusal }
      return await wait(for: attempt, timeoutMilliseconds: timeoutMilliseconds)
    }
    let lastPane = UUID(uuidString: record.lastPane)
    let caller = context.callerGeneration
    if let refusal = processRefusal(record, caller: caller) { return refusal }
    if record.state == .live {
      // An undo makes the record live before the roster sees its agent again.
      if lastPane.flatMap(paneHostsAgent) == true || records.processOfRecord(record) != nil {
        return refused(.live, Self.rosterRefusalMessage)
      }
      // The agent ended before the detector first saw it. As with an observed exit,
      // settle its dispatches even if the retirement has to wait for the store.
      settleDispatches(record.id)
      do {
        try records.endLiveRecordWithoutAgent(id: record.id)
      } catch {
        return failure(code: CLIErrorCode.agentsFailed, message: "Failed to end the record of the ended agent.")
      }
    } else if let response = lastPaneRefusal(of: record) {
      return response
    }
    guard !records.isResuming(record.id) else {
      return refused(.resuming, "Another call resumes this agent now.")
    }
    let found: Worktree
    switch launchTarget(of: record, runtime: runtime, member: member) {
    case .ready(_, let worktree): found = worktree
    case .refused(let response): return response
    }
    let current = AgentRecord.Worktree(
      id: found.id, path: found.location.path, root: found.repositoryLocation.path, branch: found.name)
    guard records.beginResume(record, agent: runtime.agent, worktree: current, actor: CoordinationStore.actor) else {
      return refused(.resuming, "Another call resumes this agent now.")
    }
    // After the launch, the attempt releases the record.
    var isLaunched = false
    defer { if !isLaunched { records.endResume(agentID: record.id) } }

    let waitedMilliseconds: Int
    switch await waitForOldAgent(record, timeoutMilliseconds: timeoutMilliseconds) {
    case .ended(let waited): waitedMilliseconds = waited
    case .stopped(let response): return response
    }
    // The wait can take seconds, so check again what the user can change meanwhile.
    if let response = processRefusal(record, caller: caller) ?? lastPaneRefusal(of: record) { return response }
    let profile: AgentProfile
    let target: Worktree
    switch launchTarget(of: record, runtime: runtime, member: member) {
    case .ready(let currentProfile, let worktree): (profile, target) = (currentProfile, worktree)
    case .refused(let response): return response
    }

    let surfaceID: UUID
    let resume = CLIProfileResume(agentID: record.id, sessionID: sessionID)
    switch await (member?.launch ?? launch)(profile, target, resume) {
    case .success(let value): surfaceID = value
    case .failure(.invalidArgument(let message)), .failure(.createFailed(let message)):
      return failed(cause: "launch-failed", pane: nil, message: message)
    }
    let attempt = Attempt(
      record: record, profile: profile, sessionID: sessionID, surfaceID: surfaceID, actor: CoordinationStore.actor)
    attempts[record.id] = attempt
    isLaunched = true
    return await wait(for: attempt, timeoutMilliseconds: timeoutMilliseconds - waitedMilliseconds)
  }

  private enum Lookup {
    case found(AgentRecord)
    case refused(CommandResponse)
  }

  /// The record that `reference` names: its ID, or the first characters of it when they are unique.
  private func find(_ reference: String, isMemberResume: Bool) -> Lookup {
    let reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      let matches = try records.recordIDs(matching: reference)
      guard matches.count < 2 else {
        return .refused(
          failure(
            code: CLIErrorCode.targetNotUnique,
            message: "More than one agent record starts with '\(reference)': \(matches.joined(separator: ", ")). "
              + "Give more characters of the ID."))
      }
      guard let record = try records.record(id: matches.first ?? reference) else {
        return .refused(
          failure(
            code: CLIErrorCode.agentNotFound,
            message: "No agent record has the ID '\(reference)'. Give the full ID or at least its first "
              + "\(AgentsResumeInput.minimumPrefixLength) characters."))
      }
      if !isMemberResume, let member = try missionMember(record.id) {
        return .refused(
          failure(
            code: CLIErrorCode.agentResumeUnsupported,
            message: "The agent is the member \(member.name) of the Mission \(member.missionID). "
              + (member.isLead ? "Its parent or the person" : "The lead of the Mission")
              + " can run \(member.assignCommand) --resume.",
            details: AgentsResumeErrorDetails(reason: Refusal.missionMember.rawValue)))
      }
      return .found(record)
    } catch {
      return .refused(failure(code: CLIErrorCode.agentsFailed, message: "Failed to read the agent record."))
    }
  }

  /// A new caller can see a suspension before the detector or the call that opened the pane.
  private func suspensionRefusal(for attempt: Attempt) -> CommandResponse? {
    let id = attempt.record.id
    guard let process = records.suspendedProcessOfResume(agentID: id) else { return nil }
    if case .waiting = records.resumeProgress(agentID: id) {
      _ = finishSuspended(attempt, pid: process.pid)
    }
    return processStillPresent(id, process)
  }

  /// Waits for the rest of the budget until the attempt ends. After the timeout the attempt goes on.
  private func wait(for attempt: Attempt, timeoutMilliseconds: Int) async -> CommandResponse {
    let agentID = attempt.record.id
    attempt.waiters += 1
    defer {
      attempt.waiters -= 1
      settleWithoutCaller(agentID)
    }
    var waitedMilliseconds = 0
    while true {
      if let response = advance(attempt) { return response }
      if case .waiting = records.resumeProgress(agentID: agentID), waitedMilliseconds >= timeoutMilliseconds {
        // The detector may not have reported the loss of foreground yet.
        if let process = records.suspendedProcessOfResume(agentID: agentID) {
          return finishSuspended(attempt, pid: process.pid)
        }
        return failed(
          cause: "timeout", pane: attempt.surfaceID,
          message: "The new pane did not host the agent of the record in time. Prowl still waits for the agent in "
            + "that pane, so look there for a prompt. To continue to wait, run \(resumeCommand(agentID)) again. "
            + "To give up, close the pane.")
      }
      guard await sleep() else { return failure(code: CLIErrorCode.timeout, message: "The resume was cancelled.") }
      waitedMilliseconds += Self.pollMilliseconds
    }
  }

  /// One step of an attempt: its response when it ended. When the pane hosts the agent, this moves its
  /// dispatches there.
  private func advance(_ attempt: Attempt) -> CommandResponse? {
    if let response = attempt.response { return response }
    let record = attempt.record
    let response: CommandResponse
    switch records.resumeProgress(agentID: record.id) {
    case .hosted(let pane):
      guard !attempt.isRetryScheduled else { return nil }
      // Only now, when the pane hosts the agent: whatever changed since the start of the call stays.
      let resumption = resumeDispatches(record.id, pane, attempt.actor)
      attempt.moved += resumption.moved
      attempt.assignments += resumption.assignments
      if resumption.isComplete {
        response = success(
          record: record, profile: attempt.profile, sessionID: attempt.sessionID, pane: pane, moved: attempt.moved)
      } else if attempt.dispatchRetries > 0 {
        attempt.dispatchRetries -= 1
        attempt.isRetryScheduled = true
        Task {
          _ = await sleep()
          attempt.isRetryScheduled = false
          // The agent can end before this step, which reads the progress again.
          _ = advance(attempt)
        }
        return nil
      } else {
        response = dispatchesNotMoved(resumption, pane: pane)
      }
    case .failed(let pane, let cause):
      if cause == .agentExit, let process = records.suspendedProcess(agentID: record.id) {
        return finishSuspended(attempt, pid: process.pid)
      }
      response = failed(
        cause: cause.rawValue, pane: pane,
        message: "The agent did not resume in its session (\(cause.rawValue)). The saved record is still available.")
    case .waiting, nil:
      return nil
    }
    return finish(attempt, with: response)
  }

  /// Once any caller sees a suspension, a late session report after fg must not claim the record.
  private func finishSuspended(_ attempt: Attempt, pid: pid_t) -> CommandResponse {
    let response = failed(
      cause: "suspended", pane: attempt.surfaceID, pid: pid, message: suspensionMessage(attempt.record.id, pid: pid))
    return finish(attempt, with: response)
  }

  private func finish(_ attempt: Attempt, with response: CommandResponse) -> CommandResponse {
    let record = attempt.record
    attempt.response = response
    attempts[record.id] = nil
    records.dispatchesResumed(agentID: record.id, moved: attempt.assignments)
    records.endResume(agentID: record.id)
    return response
  }

  /// Ends an attempt that no call waits for any more.
  private func settleWithoutCaller(_ agentID: String) {
    guard let attempt = attempts[agentID], attempt.waiters == 0 else { return }
    switch records.resumeProgress(agentID: agentID) {
    case .failed:
      // At once, so that the next call does not get the result of this launch.
      _ = advance(attempt)
    case .hosted:
      // After the report that confirmed the session: the record book still works on it.
      Task { _ = advance(attempt) }
    case .waiting, nil:
      break
    }
  }

  private func processRefusal(
    _ record: AgentRecord, caller: LocalProcessGeneration?
  ) -> CommandResponse? {
    if let process = records.processOfRecord(record) {
      let hosted = UUID(uuidString: record.lastPane).flatMap(paneHostsAgent) == true
      if process.isStopped || (record.state == .gone && hosted) {
        return processStillPresent(record.id, process)
      }
    } else if records.hasForegroundJob(in: record, caller: caller) {
      return refused(.live, "The last pane still has a foreground job. Let it finish before resuming the agent.")
    }
    return nil
  }

  private func suspensionMessage(_ id: String, pid: pid_t) -> String {
    "The agent process (PID \(pid)) is suspended and has not exited. "
      + "Use fg in its pane to continue the process. This does not restore the agent identity. "
      + "End the process before running \(resumeCommand(id))."
  }

  private func resumeCommand(_ id: String) -> String {
    // The text only helps, so a store that cannot be read does not change the result.
    ((try? missionMember(id)) ?? nil).map { $0.assignCommand + " --resume" } ?? "prowl agents resume \(id)"
  }

  private func processStillPresent(_ id: String, _ process: LocalProcessGeneration) -> CommandResponse {
    let message =
      process.isStopped
      ? suspensionMessage(id, pid: process.pid)
      : "The previous agent process (PID \(process.pid)) has not exited. "
        + "End that process, then run \(resumeCommand(id))."
    return failure(
      code: CLIErrorCode.agentResumeRefused, message: message,
      details: AgentsResumeErrorDetails(reason: Refusal.live.rawValue, pid: process.pid))
  }

  /// Refuses while the last pane of the record hosts an agent (an undone close).
  private func lastPaneRefusal(of record: AgentRecord) -> CommandResponse? {
    guard let lastPane = UUID(uuidString: record.lastPane), paneHostsAgent(lastPane) == true else { return nil }
    return refused(.paneLive, Self.rosterRefusalMessage)
  }

  private enum LaunchTarget {
    case ready(AgentProfile, Worktree)
    case refused(CommandResponse)
  }

  /// The Profile and the worktree of the record as they are now.
  private func launchTarget(
    of record: AgentRecord, runtime: AgentProfileRuntime, member: MemberLaunch?
  ) -> LaunchTarget {
    guard let profile = profile(record.profileID) else {
      return .refused(refused(.profileDeleted, "The Profile of the agent no longer exists."))
    }
    guard profile.runtime == runtime else {
      return .refused(
        refused(.runtimeChanged, "The Profile now runs '\(profile.runtime.rawValue)', not '\(record.runtime)'."))
    }
    switch member?.worktree() ?? worktree(record.worktree) {
    case .ready(let worktree):
      return .ready(profile, worktree)
    case .missing:
      return .refused(refused(.worktreeMissing, "The worktree of the agent is gone, archiving, or deleting."))
    case .changed:
      return .refused(refused(.worktreeChanged, "The path of the worktree now holds another worktree."))
    }
  }

  private enum OldAgentWait {
    case ended(waitedMilliseconds: Int)
    case stopped(CommandResponse)
  }

  /// The old process can outlive its pane for a few seconds (Codex shuts down gracefully), and two processes on
  /// one session would conflict. A dispatch that the agent lost settles only after its completion window, and
  /// the resume moves only settled ones. So the new process starts when both ended, within the same budget.
  private func waitForOldAgent(_ record: AgentRecord, timeoutMilliseconds: Int) async -> OldAgentWait {
    var waitedMilliseconds = 0
    while agentProcessRuns(record.id) || dispatchesSettle(record.id) {
      // The new pane needs a part of the budget too: never open one that must time out at once.
      guard waitedMilliseconds + Self.pollMilliseconds < timeoutMilliseconds else {
        if let process = records.processOfRecord(record) {
          return .stopped(processStillPresent(record.id, process))
        }
        return .stopped(refused(.live, "The agent of the record did not end within the timeout."))
      }
      guard await sleep() else {
        return .stopped(failure(code: CLIErrorCode.timeout, message: "The resume was cancelled."))
      }
      waitedMilliseconds += Self.pollMilliseconds
    }
    if records.isLive(record.id) { return .stopped(refused(.live, Self.undoneCloseMessage)) }
    return .ended(waitedMilliseconds: waitedMilliseconds)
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

  private func success(
    record: AgentRecord, profile: AgentProfile, sessionID: String, pane: UUID, moved: [String]
  ) -> CommandResponse {
    let payload = AgentsResumePayload(
      agentID: record.id,
      pane: AgentsResumePane(id: pane.uuidString, handle: paneHandle(pane)),
      runtime: record.runtime,
      sessionID: sessionID,
      profile: AgentsResumeProfile(id: profile.id.uuidString, name: profile.name),
      dispatchIDs: moved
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

  private func failed(cause: String, pane: UUID?, pid: pid_t? = nil, message: String) -> CommandResponse {
    failure(
      code: CLIErrorCode.agentResumeFailed, message: message,
      details: AgentsResumeErrorDetails(
        pid: pid, pane: pane.map { AgentsResumePane(id: $0.uuidString, handle: paneHandle($0)) }, cause: cause))
  }

  /// The agent runs again, but the store did not move all of its dispatches.
  private func dispatchesNotMoved(_ resumption: AgentDispatchResumption, pane: UUID) -> CommandResponse {
    let dispatches =
      resumption.failed.isEmpty ? "its dispatches" : "these dispatches: " + resumption.failed.joined(separator: ", ")
    return failure(
      code: CLIErrorCode.agentResumeFailed,
      message: "The agent runs again in the new pane, but Prowl could not move \(dispatches).",
      details: AgentsResumeErrorDetails(
        pane: AgentsResumePane(id: pane.uuidString, handle: paneHandle(pane)), cause: "dispatches-not-moved",
        dispatchIDs: resumption.failed.isEmpty ? nil : resumption.failed))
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
