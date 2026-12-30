import Foundation
import ProwlCLIShared

/// Stored with the submission. Missing evidence on older results cannot be inferred from today's checkout.
nonisolated struct MissionReportEvidence: Codable, Equatable {
  let mission: String
  let task: String
  let assignment: Int
  let submission: Int
  let gateAttempt: Int?
  let humanInput: UUID
  let worktree: MissionWorktree
  let branch: String
  let head: String
}

nonisolated struct MissionReportLink: Codable, Equatable {
  let report: MissionReportEvidence
  let request: MissionPullRequest
}

extension CoordinationStore {
  func reportEvidence(
    for id: String, task: AgentDispatchBinding.Assignment,
    submission: AgentDispatchBinding.Submission,
    checkout: TaskFactReader.Reading, humanInput: UUID
  ) throws -> MissionReportEvidence? {
    let facts = submission.facts
    guard task.isBrief == true, task.giver == TaskParty.person.stored,
      submission.outcome == .succeeded,
      facts.openWork?.isEmpty != false, facts.changedFiles == 0, let head = facts.head,
      head.count == 40 || head.count == 64, head.allSatisfy(\.isHexDigit),
      let branch = checkout.branch, let tree = checkout.worktree,
      let missionID = task.mission, let mission = try mission(id: missionID),
      mission.parent == .person, mission.worktree.isSame(as: tree) == true,
      try missionHumanInputVersion(of: missionID) == humanInput
    else { return nil }
    // Only member tasks have submission gates. A brief with a gate would require a new policy.
    return .init(
      mission: missionID, task: id, assignment: task.assignment,
      submission: (task.submissions?.count ?? 0) + 1, gateAttempt: nil,
      humanInput: humanInput, worktree: tree, branch: branch, head: head)
  }

  func unlinkedReport(in id: String) throws -> MissionReportEvidence? {
    guard let mission = try mission(id: id), mission.state != .closed, mission.parent == .person,
      let brief = try currentBrief(of: id),
      case .completed(let taskID, .succeeded, _, _, _) = brief.record,
      let task = brief.binding?.task, task.giver == TaskParty.person.stored,
      let report = task.current?.report,
      report.mission == id, report.task == taskID, report.assignment == task.assignment,
      report.submission == task.number,
      mission.reportLink?.report != report, mission.worktree.isSame(as: report.worktree) == true,
      try latestGate(taskID, submission: report.submission)?.attempt == report.gateAttempt,
      // The delivery snapshot ended the previous typing batch. A refresh only observes later input.
      pendingActivity.isEmpty, try storedActivity(of: id)?.humanInput == report.humanInput
    else { return nil }
    return report
  }
}
