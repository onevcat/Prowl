import Foundation

struct TerminalCloseProtectionCandidate: Equatable {
  let hasAgent: Bool
  let agentDisplayState: AgentDisplayState?
  let commandRunningDuration: TimeInterval?
  var editingAge: TimeInterval?
  var hasMarkedText = false
  var questions: CoordinatorQuestions?
}

enum TerminalCloseProtectionReason: Equatable, Hashable {
  case recentInput
  case agentActive
  case longRunningCommand
}

/// One pane whose close needs a confirmation, with the reasons.
struct TerminalCloseProtectedPane: Equatable {
  let surfaceID: UUID
  let tabID: TerminalTabID
  let reasons: Set<TerminalCloseProtectionReason>
}

/// What a close without a person ends: an archive from the CLI (docs-ai 013.003), or a close from an agent.
struct TerminalUnattendedCloseCheck: Equatable {
  struct Pane: Equatable {
    let surfaceID: UUID
    let tabID: TerminalTabID
  }

  /// The panes that the command does not close without `--force`.
  var protectedPanes: [TerminalCloseProtectedPane] = []
  /// The panes with an agent result that nobody saw in Prowl. They do not stop the command:
  /// a caller reads a result with `prowl read`, which does not mark it as seen.
  var unseenResultPanes: [Pane] = []
}

struct TerminalCloseConfirmationDecision: Equatable {
  let protectedPaneCount: Int
  let reasons: Set<TerminalCloseProtectionReason>
  /// One for each pane whose coordinator asked the person.
  var questions: [CoordinatorQuestions] = []

  var requiresConfirmation: Bool {
    protectedPaneCount > 0
  }
}

enum TerminalCloseConfirmationPolicy {
  static let recentEditingThreshold: TimeInterval = 10
  static let longRunningCommandThreshold: TimeInterval = 10

  /// `protectsUnseenResult` false: an agent that is done with a result that nobody saw is
  /// not protected. Only a close without a person uses it, because nobody there views panes.
  static func decision(
    for candidates: [TerminalCloseProtectionCandidate],
    threshold: TimeInterval = Self.longRunningCommandThreshold,
    protectsUnseenResult: Bool = true
  ) -> TerminalCloseConfirmationDecision {
    var protectedPaneCount = 0
    var reasons: Set<TerminalCloseProtectionReason> = []

    for candidate in candidates {
      var paneReasons: Set<TerminalCloseProtectionReason> = []
      if candidate.hasMarkedText || candidate.editingAge.map({ $0 <= recentEditingThreshold }) == true {
        paneReasons.insert(.recentInput)
      }
      if let reason = protectionReason(
        for: candidate, threshold: threshold, protectsUnseenResult: protectsUnseenResult)
      {
        paneReasons.insert(reason)
      }
      guard !paneReasons.isEmpty || candidate.questions != nil else { continue }
      protectedPaneCount += 1
      reasons.formUnion(paneReasons)
    }

    return TerminalCloseConfirmationDecision(
      protectedPaneCount: protectedPaneCount,
      reasons: reasons,
      questions: candidates.compactMap(\.questions)
    )
  }

  /// Alert body for a close prompt. Always names the worktree: the prompt can
  /// be triggered from the sidebar against a worktree whose tabs are not
  /// visible, so the target's identity must be part of the confirmation.
  static func informativeMessage(
    for decision: TerminalCloseConfirmationDecision,
    worktreeName: String
  ) -> String {
    [closeMessage(for: decision, worktreeName: worktreeName), questionsMessage(for: decision.questions)]
      .compactMap(\.self).joined(separator: " ")
  }

  private static func questionsMessage(for questions: [CoordinatorQuestions]) -> String? {
    guard !questions.isEmpty else { return nil }
    let count = questions.reduce(0) { $0 + $1.count }
    let isOne = questions.count == 1
    let open =
      switch (isOne, count) {
      case (true, 1): String(localized: "The coordinator has 1 question without an answer.")
      case (true, _): String(localized: "The coordinator has \(count) questions without an answer.")
      case (false, _): String(localized: "\(questions.count) coordinators have \(count) questions without an answer.")
      }
    let row: String? =
      switch (questions.map(\.row).combined, isOne) {
      case (.stays, true):
        String(localized: "Its row stays. You can still answer. The coordinator gets your answer when you resume it.")
      case (.stays, false):
        String(
          localized: "Their rows stay. You can still answer. The coordinators get your answers when you resume them.")
      case (.goesAway, true): String(localized: "Its row goes away too.")
      case (.goesAway, false): String(localized: "A row with no open Mission goes away too.")
      case (.notListed, _): nil
      }
    return [open, row].compactMap(\.self).joined(separator: " ")
  }

  private static func closeMessage(
    for decision: TerminalCloseConfirmationDecision, worktreeName: String
  ) -> String {
    let paneText =
      decision.protectedPaneCount == 1
      ? String(localized: "pane")
      : String(localized: "panes")
    if decision.reasons.isEmpty {
      let template = String(localized: "This will close %lld %@ in “%@”.")
      return String(format: template, decision.protectedPaneCount, paneText, worktreeName)
    }
    let reasonText: String
    if decision.reasons.contains(.recentInput) {
      var activities = [String(localized: "recent input")]
      if decision.reasons.contains(.agentActive) {
        activities.append(String(localized: "active agent work or an unseen agent result"))
      }
      if decision.reasons.contains(.longRunningCommand) {
        activities.append(String(localized: "a command that has been running for at least 10 seconds"))
      }
      let activitiesList = activities.joined(separator: ", ")
      let template = String(localized: "This will close %lld %@ in “%@” with %@. Closing may lose unsubmitted input.")
      return String(format: template, decision.protectedPaneCount, paneText, worktreeName, activitiesList)
    } else if decision.reasons == Set([.agentActive]) {
      reasonText = String(localized: "active agent work or an unseen agent result")
    } else if decision.reasons == Set([.longRunningCommand]) {
      reasonText = String(localized: "a command that has been running for at least 10 seconds")
    } else {
      reasonText = String(localized: "active agent work, unseen agent results, or long-running commands")
    }
    let template = String(localized: "This will close %lld %@ in “%@” with %@.")
    return String(format: template, decision.protectedPaneCount, paneText, worktreeName, reasonText)
  }
  private static func protectionReason(
    for candidate: TerminalCloseProtectionCandidate,
    threshold: TimeInterval,
    protectsUnseenResult: Bool
  ) -> TerminalCloseProtectionReason? {
    if candidate.hasAgent {
      switch candidate.agentDisplayState {
      case .working, .blocked:
        return .agentActive
      case .done:
        return protectsUnseenResult ? .agentActive : nil
      case .idle, .none:
        return nil
      }
    }

    guard let duration = candidate.commandRunningDuration, duration >= threshold else {
      return nil
    }
    return .longRunningCommand
  }
}
