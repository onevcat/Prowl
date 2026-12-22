import Foundation
import ProwlCLIShared

/// Exports the coordination log (docs-ai 103.018).
@MainActor
final class EventsCommandHandler: CommandHandler {
  private let store: CoordinationStore?
  /// The recorded commands, or nil when this instance does not record.
  private let recordedCommands: () throws -> [RecordedCommand]?

  init(store: CoordinationStore?, recordedCommands: @escaping () throws -> [RecordedCommand]? = { nil }) {
    self.store = store
    self.recordedCommands = recordedCommands
  }

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    let name = envelope.command.name
    let schema = "prowl.cli.\(name).v1"
    func failure(_ code: String, _ message: String) -> CommandResponse {
      CommandResponse(
        ok: false, command: name, schemaVersion: schema, error: CommandError(code: code, message: message))
    }
    guard case .eventsExport(let input) = envelope.command, input.isValid else {
      return failure(CLIErrorCode.invalidArgument, "Expected a sequence number and a limit from 1 to 5000.")
    }
    guard let store else {
      return failure(CLIErrorCode.eventsFailed, "Coordination storage is unavailable in this instance.")
    }
    do {
      let data = try RawJSON(encoding: page(input, from: store))
      // The socket drops a response that does not fit in a frame.
      guard data.bytes.count <= WorkflowSizeLimits.transportFrame / 2 else {
        return failure(CLIErrorCode.eventsFailed, "This page is too large. Use a smaller --limit.")
      }
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch {
      return failure(CLIErrorCode.eventsFailed, "Could not read the event log.")
    }
  }

  private func page(_ input: EventsExportInput, from store: CoordinationStore) throws -> EventsExportPayload {
    var events = try store.events(after: input.after, limit: input.limit + 1)
    var next: Int?
    if events.count > input.limit {
      events.removeLast()
      next = events.last?.sequence
    }
    // A command belongs to the page that contains the event before it, so each command is in one page.
    let commands = try recordedCommands()?.filter { $0.after >= input.after && $0.after < next ?? .max }
    return EventsExportPayload(events: events, commands: commands, next: next)
  }
}
