import Foundation
import ProwlCLIShared

@MainActor
final class InboxCommandHandler: CommandHandler {
  private let store: CoordinationStore?
  private let resolveCaller: AgentSignalCommandHandler.ResolveCaller

  init(store: CoordinationStore?, resolveCaller: @escaping AgentSignalCommandHandler.ResolveCaller) {
    self.store = store
    self.resolveCaller = resolveCaller
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  // Match the context-aware async protocol requirement, which also has a default implementation.
  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    let name = envelope.command.name
    let schema = "prowl.cli.\(name).v1"
    func failure(_ code: String, _ message: String) -> CommandResponse {
      CommandResponse(
        ok: false, command: name, schemaVersion: schema, error: CommandError(code: code, message: message))
    }
    guard case .inbox(let input) = envelope.command else {
      return failure(CLIErrorCode.invalidArgument, "Expected an inbox command.")
    }
    guard let store else {
      return failure(CLIErrorCode.inboxFailed, "Coordination storage is unavailable in this instance.")
    }
    guard context.callerProcessID != nil, let pane = resolveCaller(context),
      let agentID = store.inboxOwner(at: pane.surfaceID)
    else {
      // A closed pane keeps its process for some seconds. An agent that was refused there remembers it after a resume.
      return failure(
        CLIErrorCode.inboxContextRequired,
        "Run this command from the receiving agent's pane. If that pane closed, the item is still unread: "
          + "run the command again when Prowl continues your session.")
    }
    do {
      let data: RawJSON
      switch input {
      case .list:
        data = try RawJSON(encoding: InboxListPayload(items: store.unreadInbox(for: agentID)))
      case .read(let id):
        guard let result = try store.readInbox(id: id, for: agentID) else {
          return failure(CLIErrorCode.inboxNotFound, "This inbox has no item with that ID.")
        }
        data = try RawJSON(encoding: result)
      }
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch {
      return failure(CLIErrorCode.inboxFailed, "Could not read the inbox.")
    }
  }
}
