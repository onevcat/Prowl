import Foundation

/// What the person already got about the prompt that a pane of a Mission shows.
struct MissionPromptReminder {
  /// The last notification that the agent sent itself.
  var ownNotice: (id: WorktreeTerminalNotification.ID, date: Date)?
  /// The one reminder of the open prompt, from the agent or from the Mission.
  var sent: WorktreeTerminalNotification.ID?
}

/// The reminders of the panes of a Mission (docs-ai 103.039). The Mission reports what it needs, so the turns that
/// Prowl started there end with no sign.
extension WorktreeTerminalState {
  /// An agent can report its prompt itself, some time before or after Prowl sees the prompt.
  static let promptNoticeWindow: TimeInterval = 5

  /// Prowl starts the members, so a turn there is quiet until the person takes part. The person can start a coordinator
  /// with no Return that Prowl sees, so a turn there is quiet only when a delivery started it.
  func isQuietTurn(_ surfaceID: UUID) -> Bool {
    switch missionPaneRole(surfaceID) {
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
    turnAuthors[surfaceID, default: .init()].personSubmitted(isResting: isResting)
  }

  func noteDelivery(surfaceID: UUID) {
    let isResting = isAgentResting(surfaceID)
    // A delivery in a turn of an unknown author does not tell who started that turn.
    guard isResting || turnAuthors[surfaceID] != nil else { return }
    turnAuthors[surfaceID, default: .init()].delivered(isResting: isResting)
  }

  private func isAgentResting(_ surfaceID: UUID) -> Bool {
    surfaceAgentStates[surfaceID]?.isBusy != true
  }

  /// A notification that the program in the pane sent.
  func receiveNotification(title: String, body: String, surfaceID: UUID, at date: Date = .now) {
    guard missionPaneRole(surfaceID) != nil else {
      appendNotification(title: title, body: body, surfaceId: surfaceID)
      return
    }
    guard !isQuietTurn(surfaceID), missionPrompts[surfaceID]?.sent == nil else { return }
    guard let id = appendNotification(title: title, body: body, surfaceId: surfaceID) else { return }
    missionPrompts[surfaceID, default: .init()].ownNotice = (id, date)
  }

  /// The person gets one reminder for one prompt: the one of the agent when it came first, else this one.
  func remindOfMissionPrompt(title: String, body: String, surfaceID: UUID, at date: Date = .now) {
    guard surfaceAgentStates[surfaceID]?.state == .blocked, missionPrompts[surfaceID]?.sent == nil else { return }
    if let own = missionPrompts[surfaceID]?.ownNotice, date.timeIntervalSince(own.date) < Self.promptNoticeWindow {
      missionPrompts[surfaceID] = .init(sent: own.id)
      return
    }
    // Known before the notification changes the number of the Dock.
    let id = UUID()
    missionPrompts[surfaceID] = .init(sent: id)
    appendNotification(title: title, body: body, surfaceId: surfaceID, id: id)
  }

  /// Presses a key for an answer from a phone. The end of the prompt reads its reminder, and a move of the selection
  /// is no answer. Without a reminder of the Mission, the key press reads the notifications of the pane.
  func sendPromptKey(_ token: String, in surfaceID: UUID) -> Bool {
    guard let view = surfaces[surfaceID] else { return false }
    view.isPromptKey = missionPrompts[surfaceID]?.sent != nil
    defer { view.isPromptKey = false }
    return sendKeyToken(token, in: surfaceID)
  }

  /// The prompt has its answer, for example from a phone. Then its reminder is old.
  func endMissionPrompt(surfaceID: UUID) {
    guard let id = missionPrompts.removeValue(forKey: surfaceID)?.sent else { return }
    markNotificationRead(id: id)
  }
}
