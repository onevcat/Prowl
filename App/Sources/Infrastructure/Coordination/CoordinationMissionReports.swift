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

/// Only a failed check at delivery can explain missing evidence. Older submissions have neither field.
nonisolated enum MissionReportIssue: String, Codable, Sendable {
  case dirty, missing
}

extension CoordinationStore {
  func captureReportEvidence(
    for id: String, task: AgentDispatchBinding.Assignment,
    submission: inout AgentDispatchBinding.Submission,
    checkout: TaskFactReader.Reading, humanInput: UUID
  ) throws {
    let facts = submission.facts
    guard task.isBrief == true, task.giver == TaskParty.person.stored,
      submission.outcome == .succeeded,
      facts.openWork?.isEmpty != false, !checkout.skippedForCapacity, let tree = checkout.worktree,
      let missionID = task.mission, let mission = try mission(id: missionID),
      mission.parent == .person, mission.worktree.isSame(as: tree) == true,
      try missionHumanInputVersion(of: missionID) == humanInput
    else { return }
    guard facts.changedFiles == 0, let head = facts.head,
      head.count == 40 || head.count == 64, head.allSatisfy(\.isHexDigit), let branch = checkout.branch
    else {
      submission.reportIssue = (facts.changedFiles ?? 0) > 0 ? .dirty : .missing
      return
    }
    // Only member tasks have submission gates. A brief with a gate would require a new policy.
    submission.report = .init(
      mission: missionID, task: id, assignment: task.assignment,
      submission: (task.submissions?.count ?? 0) + 1, gateAttempt: nil,
      humanInput: humanInput, worktree: tree, branch: branch, head: head)
  }

  func unlinkedReport(in id: String) throws -> MissionReportEvidence? {
    guard let report = try pendingReport(in: id),
      try mission(id: id)?.reportLink?.report != report,
      // The delivery snapshot ended the previous typing batch. A refresh only observes later input.
      pendingActivity.isEmpty, try storedActivity(of: id)?.humanInput == report.humanInput
    else { return nil }
    return report
  }
}

nonisolated struct MissionMergeNotice: Equatable {
  let report: MissionReportEvidence
  let text: String
}

extension CoordinationStore {
  /// The identity check also guards late responses after a return or manual decision.
  func pendingReport(in id: String) throws -> MissionReportEvidence? {
    guard let mission = try mission(id: id), mission.state != .closed, mission.parent == .person,
      let brief = try currentBrief(of: id),
      case .completed(let taskID, .succeeded, _, _, _) = brief.record,
      let task = brief.binding?.task, task.giver == TaskParty.person.stored,
      let report = task.current?.report, report.mission == id, report.task == taskID,
      report.assignment == task.assignment, report.submission == task.number,
      mission.worktree.isSame(as: report.worktree) == true,
      try latestGate(taskID, submission: report.submission)?.attempt == report.gateAttempt
    else { return nil }
    return report
  }

  func mergeCloseReason(for mission: MissionRecord) throws -> String? {
    guard mission.state != .closed, mission.parent == .person,
      let brief = try currentBrief(of: mission.id),
      case .completed(_, .succeeded, _, _, _) = brief.record,
      let task = brief.binding?.task, task.giver == TaskParty.person.stored
    else { return nil }
    if let report = task.current?.report {
      guard let notice = mergeReasons[mission.id], notice.report == report,
        showsMergeReason(mission.worktree)
      else { return nil }
      return notice.text
    }
    guard let issue = task.current?.reportIssue, showsMergeReason(mission.worktree) else { return nil }
    let reason: MissionMergeReason = issue == .dirty ? .dirtyAtDelivery : .missing
    return reason.text(afterMerge: false, gitlab: false)
  }

  func showMergeReason(_ text: String?, for report: MissionReportEvidence) throws {
    let id = report.mission
    let next = text.map { MissionMergeNotice(report: report, text: $0) }
    guard mergeReasons[id] != next, try pendingReport(in: id) == report else { return }
    mergeReasons[id] = next
    missionListChanged()
  }
}
