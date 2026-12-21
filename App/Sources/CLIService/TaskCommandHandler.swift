import Foundation
import ProwlCLIShared

@MainActor
final class TaskCommandHandler: CommandHandler {
  private let store: AgentDispatchStore
  private let resolveCaller: AgentDispatchCompleteCommandHandler.ResolveCaller
  private let formatter = AgentDispatchCompleteCommandHandler.makeFormatter()

  init(store: AgentDispatchStore, resolveCaller: @escaping AgentDispatchCompleteCommandHandler.ResolveCaller) {
    self.store = store
    self.resolveCaller = resolveCaller
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    let name = envelope.command.name
    let schema = "prowl.cli.\(name).v1"
    func failure(_ code: String, _ message: String, details: RawJSON? = nil) -> CommandResponse {
      CommandResponse(
        ok: false, command: name, schemaVersion: schema,
        error: CommandError(code: code, message: message, details: details))
    }
    guard case .task(let input) = envelope.command else {
      return failure(CLIErrorCode.invalidArgument, "Expected a task command.")
    }
    if let message = input.validationErrorMessage { return failure(CLIErrorCode.invalidArgument, message) }
    guard context.callerProcessID != nil, let caller = resolveCaller(context)?.surfaceID else {
      return failure(CLIErrorCode.dispatchContextRequired, "Run this command in the pane holding the task.")
    }
    do {
      let item = try store.ownedTask(id: input.id, caller: caller)
      guard let binding = item.binding, let task = binding.task else { throw AgentDispatchStoreError.notFound }
      let data: RawJSON
      switch input.action {
      case .read:
        data = try RawJSON(
          encoding: TaskReadPayload(
            id: input.id, assignment: task.assignment, giver: task.giver, target: binding.target,
            prompt: store.taskBody(id: input.id, caller: caller), state: item.record.state))
      case .done, .fail:
        guard let version = input.assignment, let summary = input.summary else {
          return failure(CLIErrorCode.invalidArgument, "Missing assignment or summary.")
        }
        guard version == task.assignment else {
          struct Current: Encodable {
            let assignment: Int
            let record: DispatchRecordPayload
          }
          return failure(
            CLIErrorCode.taskStaleAssignment,
            "Task \(input.id) is \(item.record.state.rawValue) at assignment \(task.assignment). Read it again.",
            details: try RawJSON(encoding: Current(assignment: task.assignment, record: item.payload(using: formatter)))
          )
        }
        let result = try store.answerTask(
          id: input.id, caller: caller, assignment: version,
          outcome: input.action == .done ? .succeeded : .failed, summary: summary)
        guard case .completed(let receipt) = result.snapshot.payload(using: formatter) else {
          throw AgentDispatchStoreError.storageFailed
        }
        data = try RawJSON(
          encoding: DispatchCompleteCommandPayload(
            target: binding.target, receipt: receipt, replayed: result.replayed))
      }
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch AgentDispatchStoreError.notFound {
      return failure(CLIErrorCode.dispatchNotFound, "No task with that ID.")
    } catch AgentDispatchStoreError.sourceMismatch {
      return failure(CLIErrorCode.dispatchSourceMismatch, "This pane does not hold that assignment.")
    } catch AgentDispatchStoreError.alreadyCompleted {
      return failure(CLIErrorCode.dispatchAlreadyCompleted, "The task was already answered differently.")
    } catch AgentDispatchStoreError.alreadyTerminal {
      return failure(CLIErrorCode.dispatchAlreadyTerminal, "The task is no longer open.")
    } catch {
      return failure(CLIErrorCode.dispatchFailed, "The task could not be read or saved.")
    }
  }

  static func legacyRefusal(store: AgentDispatchStore, caller: UUID) -> CommandError? {
    let pending = store.pendingDispatches(surfaceID: caller)
    if pending.count == 1, pending.first?.binding?.task == nil { return nil }
    struct Open: Encodable {
      let id: String
      let assignment: Int?
    }
    let tasks = pending.map { Open(id: $0.record.id, assignment: $0.binding?.task?.assignment) }
    return CommandError(
      code: tasks.isEmpty ? CLIErrorCode.dispatchNotFound : CLIErrorCode.taskIDRequired,
      message: tasks.isEmpty
        ? "This pane has no open tasks."
        : "Use prowl task read <id>, then task done or fail with --assignment. Open tasks: "
          + tasks.map(\.id).joined(separator: ", "),
      details: try? RawJSON(encoding: ["tasks": tasks]))
  }
}
