import Foundation
import ProwlCLIShared

/// What the person asks for in New Mission (docs-ai 103.045).
nonisolated struct NewMissionRequest: Equatable, Sendable {
  let text: String
  /// The Profile of the coordinator.
  let profileID: String
  /// The roots of the repositories in which its Missions can work. Nil: each repository.
  var repositories: [String]?
  /// The IDs of the Profiles that its Missions can use. Nil: each enabled Profile.
  var profiles: [String]?

  /// The first line of a request can be a full paragraph.
  static func shortTitle(_ title: String) -> String {
    title.count > 60 ? title.prefix(60).trimmingCharacters(in: .whitespaces) + "…" : title
  }

  /// The name of the coordinator in the list.
  var title: String? { Self.firstLine(of: text) }

  static func firstLine(of text: String) -> String? {
    text.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }
      .first { !$0.isEmpty }
  }
}

nonisolated extension [AgentProfile] {
  /// The names of the Profiles with these IDs that an agent can use now.
  func names(of ids: [String]) -> [String] {
    filter { $0.isEnabled && ids.contains($0.id.uuidString) }.map(\.name)
  }
}

/// An agent that New Mission started, or tried to start. It splits the request into Missions and is their parent.
nonisolated struct NewMissionCoordinator: Equatable, Sendable {
  /// The ID of its row in `missions`, which its Missions have as their parent.
  let id: String
  /// `starting` until Prowl knows its native session, and `interrupted` after a start that failed.
  let state: MissionState
  /// Nil until its pane opened.
  let agentID: String?
  let request: NewMissionRequest
  /// Only while `state` is `interrupted`.
  let failure: Failure?

  func with(state: MissionState, agentID: String? = nil, failure: Failure? = nil) -> Self {
    .init(id: id, state: state, agentID: agentID, request: request, failure: failure)
  }

  nonisolated enum Failure: Codable, Equatable, Sendable {
    /// Prowl could not open the pane.
    case launch(String)
    /// The agent ended before it had a session.
    case ended
    /// Prowl quit before the agent had a session.
    case quit
  }
}

nonisolated enum NewMissionRefusal: Error, Equatable {
  case emptyRequest
  case profileMissing
  /// Prowl cannot resume an agent of this runtime, so its Missions would lose their parent.
  case runtimeNotSupported
  /// Prowl does not show the folder of the coordinators.
  case folderMissing
  case notFound
  /// It runs, or its start is not complete.
  case notFailed
  /// The agent has a session, so it continues with a resume. A new agent would not know what it did.
  case hasSession
  /// Without its row, nobody could find the parent of these Missions.
  case hasOpenMissions
  /// Its pane is not known until the resume ends.
  case isResuming
}
