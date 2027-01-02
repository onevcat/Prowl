import Foundation
import ProwlCLIShared

/// An agent that started Missions and is in none itself. It has no worktree and no team of its own.
nonisolated struct MissionCoordinator: Equatable, Identifiable, Sendable {
  let id: String
  /// The first line of the request. Nil for an agent that the person started by hand; its row has the name of the
  /// Profile.
  var title: String?
  let profileID: String?
  let runtime: String?
  let status: MissionCoordinatorStatus
  /// No agent of it runs. A question or completed work can give the status then.
  var isGone = false
  /// Nil when no pane is open.
  var pane: AgentPane?
  /// The latest one of its own and of its Missions.
  var lastEvent: MissionLastEvent?
  /// False from the end of its work until the person sees its pane. Nil when nothing says that.
  var isSeen: Bool?
  /// The open questions to the person. They end with the row.
  var questionCount = 0
  /// What the person can do now, in the order of the buttons.
  var actions: [MissionCoordinatorAction] = []

  var state: MissionSummaryState { status.state }
  var reason: String { status.text }
  /// The reason is the first line of its oldest question.
  var showsQuestion: Bool { if case .question(.some) = status { true } else { false } }
  /// The person started it in New Mission, and it does not run yet.
  var isNewStart: Bool { status == .starting }

  var rank: MissionRank {
    switch state {
    case .needsYou: .needsYou
    case .problem: .problem
    case .running, .waiting: isNewStart ? .newStart : .inProgress
    // With no pane, the person has nothing to look at.
    case .completed: isSeen == false && pane != nil ? .new : .done
    }
  }

  var place: MissionListPlace { .init(rank: rank, sequence: lastEvent?.sequence ?? 0, id: id) }
}

/// The questions to the person that the coordinator of a pane asked and that have no answer.
nonisolated struct CoordinatorQuestions: Equatable, Sendable {
  /// What a close of the pane does to the row of the coordinator.
  enum Row: Equatable, Sendable {
    /// A Mission of it is open, so the row and the questions stay.
    case stays
    case goesAway
    /// A coordinator that the person started by hand has no row without an open Mission.
    case notListed
  }

  let count: Int
  let row: Row
}

nonisolated extension [CoordinatorQuestions.Row] {
  /// One text for more than one coordinator: a row that goes away is always told.
  var combined: CoordinatorQuestions.Row {
    if contains(.goesAway) { return .goesAway }
    return contains(.notListed) ? .notListed : .stays
  }
}

nonisolated enum MissionCoordinatorAction: Equatable, Hashable, Sendable {
  /// A new agent for a start that failed. The person can change the request first.
  case retry
  /// The last session of the agent with this ID.
  case resume(agentID: String)
  /// Closes the pane and the row.
  case remove
}

/// The state of the coordinator itself, with its cause. The states of its Missions are in their own rows.
nonisolated enum MissionCoordinatorStatus: Equatable, Sendable {
  // Needs you
  case prompt
  /// The first line of its oldest question to the person.
  case question(String?)
  /// It asks for something, or it did not split the request.
  case endedWithoutMission
  // Problem
  case failed(NewMissionCoordinator.Failure)
  case unseen
  case gone
  case goneWithoutMission
  case stoppedByQuit
  case stoppedByQuitWithoutMission
  case runtimeError
  // Running
  case starting
  case reading
  case working
  // Waiting
  case waiting
  case completed

  /// The work below the coordinator.
  enum Work: Sendable {
    /// It never started a Mission.
    case none
    case open
    case completed
  }

  /// The first line that applies gives the state. `stoppedByQuit` says why the agent is gone.
  init(
    state: MissionState, failure: NewMissionCoordinator.Failure? = nil, activity: MemberActivity, isGone: Bool,
    stoppedByQuit: Bool = false, work: Work, question: String? = nil
  ) {
    let isStarting = state == .starting
    self =
      if state == .interrupted {
        .failed(failure ?? .ended)
      } else if let question, !isGone || work == .completed, !activity.isBlocked {
        .question(MissionRow.firstLine(of: question))
      } else if isGone, !isStarting {
        switch work {
        case .none: stoppedByQuit ? .stoppedByQuitWithoutMission : .goneWithoutMission
        case .open: stoppedByQuit ? .stoppedByQuit : .gone
        case .completed: .completed
        }
      } else if activity.isBlocked {
        .prompt
      } else if activity.launch == .unseen {
        .unseen
      } else if isStarting {
        .starting
      } else if activity.isWorking || activity.hasBackgroundWork || activity.launch == .opening
        // After a resume the agent rests until it gets a line.
        || (activity.launch == .ready && work == .none)
      {
        work == .none ? .reading : .working
      } else if activity.failed {
        .runtimeError
      } else if work == .open || activity.heldMessages > 0 {
        .waiting
      } else {
        work == .none ? .endedWithoutMission : .completed
      }
  }

  var state: MissionSummaryState {
    switch self {
    case .prompt, .question, .endedWithoutMission: .needsYou
    case .failed, .unseen, .gone, .goneWithoutMission, .stoppedByQuit, .stoppedByQuitWithoutMission, .runtimeError:
      .problem
    case .starting, .reading, .working: .running
    case .waiting: .waiting
    case .completed: .completed
    }
  }

  var text: String {
    switch self {
    case .prompt: String(localized: "It shows a prompt in its pane and waits for your answer.")
    case .question(let text): text ?? String(localized: "It has a question for you.")
    case .endedWithoutMission: String(localized: "It ended its turn and started no Mission. Answer in its pane.")
    case .failed(.launch(let message)): String(localized: "The coordinator didn’t start: \(message)")
    case .failed(.ended): String(localized: "The coordinator didn’t start: its agent ended at once.")
    case .failed(.quit): String(localized: "Prowl quit before the coordinator started.")
    case .unseen: String(localized: "Prowl has not detected the agent. Check its pane.")
    case .gone: String(localized: "Its agent ended, and its Missions are not completed.")
    case .goneWithoutMission: String(localized: "Its agent ended and started no Mission.")
    case .stoppedByQuit: String(localized: "Prowl quit before its Missions were completed.")
    case .stoppedByQuitWithoutMission: String(localized: "Prowl quit before it started a Mission.")
    case .runtimeError: String(localized: "It stopped with an error. Check its pane before you try again.")
    case .starting: String(localized: "Starting the coordinator…")
    case .reading: String(localized: "It reads your request and the repositories.")
    case .working: String(localized: "It is working.")
    case .waiting: String(localized: "It waits for its Missions.")
    case .completed: String(localized: "All its Missions are completed.")
    }
  }
}
