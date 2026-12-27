import ArgumentParser
import Foundation
import ProwlCLIShared

/// `prowl agents resume <agent-id>` (docs-ai 103 A6a).
struct AgentsResumeCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "resume",
    abstract: "Start a gone agent again in its native session, with the current settings of its Profile.",
    discussion: """
      In JSON, dispatch_ids lists only dispatches held by this agent that moved to the new pane. \
      For tasks this agent gave out, its giver permissions follow the saved agent identity \
      even when the list is empty.

      After a resume or a session change, "Still open:" lists any questions to answer and \
      submissions to review.
      """
  )

  @Argument(
    help:
      "The agent_id of a record from prowl agents --gone, or its first characters (at least 4) when they are unique.")
  var agentID: String

  @Option(
    name: .customLong("timeout"),
    help: "Seconds to wait for the new pane to host the agent (1 through 300, default: 30).")
  var timeoutSeconds = AgentsResumeInput.defaultTimeoutSeconds

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    let input = AgentsResumeInput(agentID: agentID, timeoutSeconds: timeoutSeconds)
    try CLIExecution.run(command: "agents.resume", output: options.outputMode, colorEnabled: options.colorEnabled) {
      let envelope = CommandEnvelope(output: options.outputMode, command: .agentsResume(input))
      try CLIRunner.execute(envelope) { try Self.validateResumeResponse($0) }
    }
  }

  func validate() throws {
    guard !agentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw ValidationError("agents resume requires an agent ID.")
    }
    guard (1...AgentsResumeInput.maximumTimeoutSeconds).contains(timeoutSeconds) else {
      throw ValidationError("--timeout must be between 1 and \(AgentsResumeInput.maximumTimeoutSeconds) seconds.")
    }
  }

  /// A success must be a resume. An app from before `agents resume` cannot decode the request
  /// and closes the connection, which the transport reports.
  static func validateResumeResponse(_ response: CommandResponse) throws {
    guard response.command == "agents.resume", let data = response.data,
      (try? data.decode(as: AgentsResumePayload.self)) != nil
    else {
      throw ExitError(
        code: CLIErrorCode.agentsFailed,
        message: "The running Prowl app did not answer agents resume. Update or restart Prowl, then retry."
      )
    }
  }
}
