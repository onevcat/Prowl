import Foundation
import ProwlCLIShared

/// The state of a Mission at one moment, from the store and from the live panes.
nonisolated struct MissionWorkSnapshot: Sendable, Equatable {
  struct Member: Sendable, Equatable {
    let agentID: String
    var isLead = false
    var isWorking = false
    var hasBackgroundWork = false
    /// The items that need an action and that the member did not read.
    var unreadItemIDs: [String] = []
  }

  /// A task without a decision that a member gave, to a member or to a child Mission. The brief is not one of them.
  struct Task: Sendable, Equatable {
    let id: String
    let assignment: Int
    var submission: Int?
  }

  struct Question: Sendable, Equatable {
    let id: String
    let asker: String
    let receiver: String
  }

  /// The live members. A member that is gone does nothing, but its tasks and its questions stay.
  var members: [Member] = []
  var tasks: [Task] = []
  /// The questions between members with no answer, also when a member is gone.
  var openQuestions: [Question] = []
}

/// One reason to refuse the `result` report of a Mission, and its accept (docs-ai 103, "Open work").
nonisolated enum MissionOpenWork: Sendable, Hashable {
  case task(id: String, assignment: Int, submission: Int?)
  case question(id: String, receiver: String)
  case unread(itemID: String, agentID: String)
  case working(agentID: String)
  case background(agentID: String)

  /// The list has a stable order: first the work that a person or an agent must settle, then the
  /// work that can end by itself.
  static func list(in mission: MissionWorkSnapshot) -> [MissionOpenWork] {
    mission.tasks.map { .task(id: $0.id, assignment: $0.assignment, submission: $0.submission) }
      + mission.openQuestions.map { .question(id: $0.id, receiver: $0.receiver) }
      + mission.members.flatMap { member in
        member.unreadItemIDs.map { .unread(itemID: $0, agentID: member.agentID) }
      }
      // The lead works while it sends the report.
      + mission.members.filter { $0.isWorking && !$0.isLead }.map { .working(agentID: $0.agentID) }
      + mission.members.filter(\.hasBackgroundWork).map { .background(agentID: $0.agentID) }
  }

  /// `names` has the name of each member by its agent ID.
  func item(names: [String: String]) -> MissionOpenWorkItem {
    switch self {
    case .task(let id, let assignment, let submission):
      .init(kind: .task, id: id, assignment: assignment, submission: submission)
    case .question(let id, let receiver): .init(kind: .question, member: names[receiver], id: id)
    case .unread(let id, let agentID): .init(kind: .unread, member: names[agentID], id: id)
    case .working(let agentID): .init(kind: .working, member: names[agentID])
    case .background(let agentID): .init(kind: .background, member: names[agentID])
    }
  }

  /// A member often works for some seconds after its submission. Only then is a short wait useful.
  static func endsWithTurns(_ work: [MissionOpenWork]) -> Bool {
    !work.isEmpty
      && work.allSatisfy {
        if case .working = $0 { true } else { false }
      }
  }

  static let turnTimeout = Duration.seconds(10)
  static let turnPollInterval = Duration.milliseconds(200)

  /// Waits only while turns that end are the last open work, and returns the list of that moment.
  @MainActor
  static func afterTurns(
    clock: any Clock<Duration> = ContinuousClock(), list: () throws -> [MissionOpenWork]
  ) async throws -> [MissionOpenWork] {
    var work: [MissionOpenWork] = []
    try await wait(clock: clock) {
      work = try list()
      return endsWithTurns(work)
    }
    return work
  }

  /// Waits while `isTurnOpen`, for a limited time.
  @MainActor
  static func wait(clock: any Clock<Duration>, while isTurnOpen: () throws -> Bool) async throws {
    var waited = Duration.zero
    while try isTurnOpen(), waited < turnTimeout {
      try await clock.sleep(for: turnPollInterval)
      waited += turnPollInterval
    }
  }
}
