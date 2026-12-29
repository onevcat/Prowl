import Foundation

/// What the person already got about the prompt that a pane of a Mission shows.
struct MissionPromptReminder {
  /// The time of the last notification that the agent sent itself.
  var ownNotice: Date?
  /// The notification of the Mission, while the prompt is open.
  var notification: WorktreeTerminalNotification.ID?
  var isSent = false
}

/// The reminders of the panes of a Mission (docs-ai 103.039). The Mission reports what it needs, so the turns that
/// Prowl started there end with no sign.
extension WorktreeTerminalState {
  /// An agent can report its prompt itself, some time before or after Prowl sees the prompt.
  static let promptNoticeWindow: TimeInterval = 5

  func isQuietTurn(_ surfaceID: UUID) -> Bool {
    isMissionPane(surfaceID) && turnAuthors[surfaceID]?.isPerson != true
  }

  /// In a pane at rest each Return counts, because a recalled prompt has no typed text. In a turn, Return in an empty
  /// line sends nothing.
  func notePersonSubmit(hadText: Bool, surfaceID: UUID) {
    let isResting = isAgentResting(surfaceID)
    guard hadText || isResting else { return }
    turnAuthors[surfaceID, default: .init()].personSubmitted(isResting: isResting)
  }

  func noteDelivery(surfaceID: UUID) {
    turnAuthors[surfaceID]?.delivered(isResting: isAgentResting(surfaceID))
  }

  private func isAgentResting(_ surfaceID: UUID) -> Bool {
    surfaceAgentStates[surfaceID]?.isBusy != true
  }

  /// A notification that the program in the pane sent.
  func receiveNotification(title: String, body: String, surfaceID: UUID, at date: Date = .now) {
    guard isMissionPane(surfaceID) else {
      appendNotification(title: title, body: body, surfaceId: surfaceID)
      return
    }
    guard !isQuietTurn(surfaceID), missionPrompts[surfaceID]?.isSent != true else { return }
    missionPrompts[surfaceID, default: .init()].ownNotice = date
    appendNotification(title: title, body: body, surfaceId: surfaceID)
  }

  /// The person gets one reminder for one prompt: the one of the agent when it came first, else this one.
  func remindOfMissionPrompt(title: String, body: String, surfaceID: UUID, at date: Date = .now) {
    guard surfaceAgentStates[surfaceID]?.state == .blocked, missionPrompts[surfaceID]?.isSent != true else { return }
    if let own = missionPrompts[surfaceID]?.ownNotice, date.timeIntervalSince(own) < Self.promptNoticeWindow { return }
    let id = appendNotification(title: title, body: body, surfaceId: surfaceID)
    missionPrompts[surfaceID] = .init(notification: id, isSent: true)
  }

  /// The prompt has its answer, for example from a phone. Then its reminder is old.
  func endMissionPrompt(surfaceID: UUID) {
    guard let reminder = missionPrompts.removeValue(forKey: surfaceID), let id = reminder.notification else { return }
    markNotificationRead(id: id)
  }
}
