import Foundation
import ProwlCLIShared

/// Shows Missions and their logs (docs-ai 103.029).
@MainActor
final class MissionCommandHandler: CommandHandler {
  private let store: CoordinationStore?
  private let isEnabled: Bool

  init(store: CoordinationStore?, isEnabled: Bool) {
    self.store = store
    self.isEnabled = isEnabled
  }

  // swiftlint:disable:next async_without_await
  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    let name = envelope.command.name
    let schema = "prowl.cli.\(name).v1"
    func failure(_ code: String, _ message: String) -> CommandResponse {
      CommandResponse(
        ok: false, command: name, schemaVersion: schema, error: CommandError(code: code, message: message))
    }
    guard isEnabled else {
      return failure(
        CLIErrorCode.missionsDisabled,
        "Missions are an experiment and are off. Start a Debug build of Prowl with \(MissionSwitch.name)=1.")
    }
    guard case .mission(let input) = envelope.command else {
      return failure(CLIErrorCode.invalidArgument, "Expected a mission command.")
    }
    guard let store else {
      return failure(CLIErrorCode.missionFailed, "Coordination storage is unavailable in this instance.")
    }
    do {
      let data: RawJSON
      switch input {
      case .status(let id):
        data = try RawJSON(encoding: MissionStatusPayload(missions: status(of: id, in: store)))
      case .log(let input):
        guard input.isValid else {
          return failure(CLIErrorCode.invalidArgument, "Expected a sequence number and a limit from 1 to 5000.")
        }
        data = try RawJSON(encoding: log(input, from: store))
      }
      return CommandResponse(ok: true, command: name, schemaVersion: schema, data: data)
    } catch MissionRefusal.notFound {
      return failure(CLIErrorCode.missionNotFound, "No Mission has this ID. Run prowl mission status to list them.")
    } catch {
      return failure(CLIErrorCode.missionFailed, "Could not read the Missions.")
    }
  }

  private func status(of id: String?, in store: CoordinationStore) throws -> [MissionStatus] {
    let missions: [MissionRecord]
    if let id {
      guard let mission = try store.mission(id: id) else { throw MissionRefusal.notFound }
      missions = [mission]
    } else {
      missions = try store.openMissions()
    }
    return try missions.map { mission in
      let agentID: String? = if case .agent(let id) = mission.parent { id } else { nil }
      return MissionStatus(
        id: mission.id, name: mission.name, state: mission.state,
        created: CoordinationStore.eventTime(mission.created),
        worktree: .init(
          id: mission.worktree.id, path: mission.worktree.path, root: mission.worktree.root,
          branch: mission.worktree.branch),
        parent: .init(agentID: agentID),
        seats: mission.seats.map { .init(name: $0.name, profileID: $0.profileID) },
        members: try store.missionMembers(of: mission.id).map {
          .init(
            name: $0.name, seat: $0.seat, lead: $0.isLead, state: $0.state, agentID: $0.agentID,
            paneID: $0.state == .live ? $0.pane?.uuidString : nil)
        })
    }
  }

  private func log(_ input: MissionLogInput, from store: CoordinationStore) throws -> MissionLogPayload {
    guard try store.mission(id: input.id) != nil else { throw MissionRefusal.notFound }
    var events = try store.missionEvents(of: input.id, after: input.after, limit: input.limit + 1)
    var next: Int?
    if events.count > input.limit {
      events.removeLast()
      next = events.last?.sequence
    }
    return MissionLogPayload(id: input.id, events: events, next: next)
  }
}
