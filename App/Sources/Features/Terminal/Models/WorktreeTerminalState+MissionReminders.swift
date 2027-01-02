import Foundation

/// What the person already got about the prompt that a pane of a Mission shows.
struct MissionPromptReminder {
  struct Notice {
    let id: WorktreeTerminalNotification.ID
    let date: Date
    /// The agent does not say if its notification is about a prompt. A workflow run does.
    var isPrompt = false
  }

  /// The last notification of the agent, or of its workflow run before Prowl saw the prompt.
  var ownNotice: Notice?
  /// The one reminder of the open prompt, from the agent, its workflow run, or the Mission.
  var sent: WorktreeTerminalNotification.ID?
  /// The end of the last prompt that Prowl saw.
  var endedAt: Date?

  /// The first report of a prompt can come this long before Prowl sees it.
  static let reportLead: TimeInterval = 5

  /// An agent can report its prompt itself, some time before or after Prowl sees the prompt.
  func recentNotice(at date: Date) -> Notice? {
    ownNotice.flatMap { date.timeIntervalSince($0.date) < Self.reportLead ? $0 : nil }
  }
}

/// The turn in which a coordinator asked the person (docs-ai 103.045). The question is the reminder of this turn.
struct MissionAskingTurn {
  struct Notice {
    let title: String
    let body: String
    let date: Date
  }

  /// The last notification of the agent, which it can send before Prowl sees its prompt.
  var held: Notice?
}

/// The reminders of the panes of a Mission (docs-ai 103.039). The Mission reports what it needs, so the turns that
/// Prowl started there end with no sign.
extension WorktreeTerminalState {
  /// Prowl starts the members, so a turn there is quiet until the person takes part. The person can start a coordinator
  /// with no Return that Prowl sees, so a turn there is quiet only when a delivery started it.
  func isQuietTurn(_ surfaceID: UUID) -> Bool {
    if askingTurns[surfaceID] != nil { return true }
    return switch missionPaneRole(surfaceID) {
    case .agent: turnAuthors[surfaceID]?.isPerson != true
    case .coordinator: turnAuthors[surfaceID]?.isPerson == false
    case nil: false
    }
  }

  /// In a pane at rest each Return counts, because a recalled prompt has no typed text. In a turn, Return in an empty
  /// line sends nothing.
  func notePersonSubmit(hadText: Bool, surfaceID: UUID) {
    let isResting = isAgentResting(surfaceID)
    guard hadText || isResting else { return }
    // The person waits for the end of this turn now.
    askingTurns.removeValue(forKey: surfaceID)
    let textTime = hadText ? Date.now : nil
    turnAuthors[surfaceID, default: .init()].personSubmitted(isResting: isResting, textTime: textTime)
    answerHandOvers[surfaceID, default: .init()].personSubmitted(textTime: textTime)
  }

  func noteDelivery(surfaceID: UUID) {
    answerHandOvers[surfaceID]?.delivered()
    let isResting = isAgentResting(surfaceID)
    // A delivery in a turn of an unknown author does not tell who started that turn.
    guard isResting || turnAuthors[surfaceID] != nil else { return }
    turnAuthors[surfaceID, default: .init()].delivered(isResting: isResting)
  }

  /// Prowl pressed Enter for the line about these questions, so this is after `noteDelivery`.
  func noteAnswerReminder(_ reminder: AnswerReminder, surfaceID: UUID) {
    turnAuthors[surfaceID]?.endText()
    answerHandOvers[surfaceID]?.reminded(of: Set(reminder.questions), text: reminder.textTime)
  }

  /// The hook of a runtime that names its turns reported the end of a new one.
  func noteHookTurnEnd(startedAt: Date, surfaceID: UUID) {
    turnAuthors[surfaceID]?.hookEndedTurn(startedAt: startedAt)
    answerHandOvers[surfaceID]?.hookEndedTurn(
      startedAt: startedAt, isTextOver: turnAuthors[surfaceID]?.textTime == nil)
  }

  private func isAgentResting(_ surfaceID: UUID) -> Bool {
    surfaceAgentStates[surfaceID]?.isBusy != true
  }

  /// The person got the question that the agent of this pane asked.
  func noteQuestion(surfaceID: UUID) {
    askingTurns[surfaceID] = .init()
  }

  /// A notification that the program in the pane sent.
  func receiveNotification(title: String, body: String, surfaceID: UUID, at date: Date = .now) {
    if askingTurns[surfaceID] != nil {
      askingTurns[surfaceID]?.held = .init(title: title, body: body, date: date)
      return
    }
    guard missionPaneRole(surfaceID) != nil else {
      appendNotification(title: title, body: body, surfaceId: surfaceID)
      return
    }
    let known = missionPrompts[surfaceID]
    guard !isQuietTurn(surfaceID), known?.sent == nil, known?.recentNotice(at: date)?.isPrompt != true,
      let id = appendNotification(title: title, body: body, surfaceId: surfaceID)
    else { return }
    missionPrompts[surfaceID, default: .init()].ownNotice = .init(id: id, date: date)
  }

  /// A notification of a workflow run about the pane of a role.
  func receiveNotification(_ notification: WorkflowRuntimeNotification, surfaceID: UUID, at date: Date = .now) {
    if notification.subject == .prompt, missionPaneRole(surfaceID) != nil {
      remindOfPrompt(
        title: notification.title, body: notification.body, surfaceID: surfaceID, at: date,
        workflowRunID: notification.workflowRunID)
    } else {
      appendNotification(
        title: notification.title, body: notification.body, surfaceId: surfaceID,
        treatAsViewedWhenWorktreeIsVisible: notification.treatAsViewedWhenWorktreeIsVisible,
        workflowRunID: notification.workflowRunID)
    }
  }

  func remindOfMissionPrompt(title: String, body: String, surfaceID: UUID, at date: Date = .now) {
    guard surfaceAgentStates[surfaceID]?.state == .blocked else { return }
    remindOfPrompt(title: title, body: body, surfaceID: surfaceID, at: date)
  }

  /// The person gets one reminder for one prompt: the first one of the agent, its workflow run, and the Mission.
  private func remindOfPrompt(
    title: String, body: String, surfaceID: UUID, at date: Date, workflowRunID: UUID? = nil
  ) {
    let id = UUID()
    guard takePromptReminder(id, surfaceID: surfaceID, at: date) else { return }
    appendNotification(title: title, body: body, surfaceId: surfaceID, workflowRunID: workflowRunID, id: id)
  }

  /// Returns true for the first reminder of a prompt. The caller then tells the person.
  func takePromptReminder(
    _ id: WorktreeTerminalNotification.ID = UUID(), surfaceID: UUID, at date: Date = .now
  ) -> Bool {
    let known = missionPrompts[surfaceID]
    guard known?.sent == nil else { return false }
    let own = known?.recentNotice(at: date)
    let id = own?.id ?? id
    // Known before the notification changes the number of the Dock. A run can report the prompt before Prowl sees it,
    // and then no end of the prompt is sure to come.
    missionPrompts[surfaceID] =
      surfaceAgentStates[surfaceID]?.state == .blocked
      ? .init(sent: id) : .init(ownNotice: .init(id: id, date: own?.date ?? date, isPrompt: true))
    return own == nil
  }

  /// For a gate that stopped for a prompt. After a pause the prompt can have its answer while the gate still waits for
  /// Retry. That reminder is not about a prompt, so it must not hold back the one of the next prompt.
  func takeGateReminder(surfaceID: UUID, stoppedAt stop: Date, at date: Date = .now) -> Bool {
    let isBlocked = surfaceAgentStates[surfaceID]?.state == .blocked
    let isAnswered = missionPrompts[surfaceID]?.endedAt.map { $0 > stop } ?? false
    if !isBlocked, isAnswered || date.timeIntervalSince(stop) >= MissionPromptReminder.reportLead { return true }
    return takePromptReminder(surfaceID: surfaceID, at: date)
  }

  /// Presses a key for an answer from a phone. The end of the prompt reads its reminder, and a move of the selection
  /// is no answer. Without a reminder of the Mission, the key press reads the notifications of the pane.
  func sendPromptKey(_ token: String, in surfaceID: UUID) -> Bool {
    guard let view = surfaces[surfaceID] else { return false }
    view.isPromptKey = missionPrompts[surfaceID]?.sent != nil
    defer { view.isPromptKey = false }
    return sendKeyToken(token, in: surfaceID)
  }

  /// Prowl sees a prompt that its workflow run reported before.
  func beginMissionPrompt(surfaceID: UUID) {
    // The question is no reminder of a prompt.
    if let held = askingTurns.removeValue(forKey: surfaceID)?.held,
      Date.now.timeIntervalSince(held.date) < MissionPromptReminder.reportLead
    {
      receiveNotification(title: held.title, body: held.body, surfaceID: surfaceID, at: held.date)
    }
    guard let notice = missionPrompts[surfaceID]?.recentNotice(at: .now), notice.isPrompt else { return }
    missionPrompts[surfaceID] = .init(sent: notice.id)
  }

  /// The prompt has its answer, for example from a phone. Then its reminder is old.
  func endMissionPrompt(surfaceID: UUID) {
    guard let id = missionPrompts.updateValue(.init(endedAt: .now), forKey: surfaceID)?.sent else { return }
    markNotificationRead(id: id)
  }
}
