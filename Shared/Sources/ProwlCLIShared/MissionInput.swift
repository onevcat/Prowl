import Foundation

public enum MissionInput: Codable, Sendable, Equatable {
  /// Each Mission that is not closed, or the one with this ID in any state.
  case status(id: String?)
  case log(MissionLogInput)
  case timeline(MissionTimelineInput)
  case start(MissionStartInput)
  case assign(MissionAssignInput)
  case dismiss(MissionDismissInput)
  /// `mission report --kind result`.
  case report(MissionReportInput)
  /// `mission report` with each other kind.
  case message(MissionMessageInput)
  case reply(MissionReplyInput)
  case close(id: String)
  case reopen(id: String)
  /// Brings back the sessions of a Mission and of those below it after a quit.
  case resume(id: String)
  /// Prints the protocol card of the calling member again.
  case card
  /// Prints the rules of a coordinator, for each caller.
  case coordinatorCard
}

public struct MissionLogInput: Codable, Sendable, Equatable {
  public let id: String
  public let after: Int
  public let limit: Int

  public init(id: String, after: Int = 0, limit: Int = EventsExportInput.defaultLimit) {
    self.id = id
    self.after = after
    self.limit = limit
  }

  public var isValid: Bool { EventsExportInput(after: after, limit: limit).isValid }
}

public struct MissionStartInput: Codable, Sendable, Equatable {
  public struct Seat: Codable, Sendable, Equatable {
    public let name: String
    /// The name or the ID of an Agent Profile.
    public let profile: String

    public init(name: String, profile: String) {
      self.name = name
      self.profile = profile
    }

    /// From `<seat>=<profile>`.
    public init?(argument: String) {
      guard let separator = argument.firstIndex(of: "=") else { return nil }
      name = String(argument[..<separator])
      profile = String(argument[argument.index(after: separator)...])
    }
  }

  public enum Place: Codable, Sendable, Equatable {
    /// The worktree of the calling pane.
    case current
    case existing(String)
    case new(WorktreeCreateInput)
  }

  public static let lead = "lead"
  public static let maximumSeats = 6
  public static let maximumProtocolBytes = 32768
  public static let maximumNameLength = 80

  /// The client makes the ID, so a repeated request gives the first result.
  public let id: String
  public let seats: [Seat]
  public let gates: [String: String]?
  public static let reviewLoop = "prowl.review-loop"
  public let place: Place
  /// The first task of the lead.
  public let brief: String?
  /// The instructions of this team. Each member gets the same text.
  public let protocolText: String?
  public let name: String?

  public init(
    id: String = MissionStartInput.makeID(), seats: [Seat], place: Place = .current, brief: String? = nil,
    protocolText: String? = nil, name: String? = nil, gates: [String: String]? = nil
  ) {
    self.id = id
    self.seats = seats
    self.gates = gates
    self.place = place
    self.brief = brief
    self.protocolText = protocolText
    self.name = name
  }

  enum CodingKeys: String, CodingKey {
    case id, seats, place, brief, name, gates
    case protocolText = "protocol"
  }

  public static func makeID() -> String {
    "m" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
  }

  public var validationErrorMessage: String? {
    guard id.wholeMatch(of: /m[0-9a-f]{12}/) != nil else { return "The Mission ID is not valid." }
    guard seats.contains(where: { $0.name == Self.lead }) else { return "A team needs a seat with the name lead." }
    guard seats.count <= Self.maximumSeats else { return "A team has at most \(Self.maximumSeats) seats." }
    for seat in seats {
      // `dev-1` is the name of a member of the seat `dev`.
      guard seat.name.wholeMatch(of: /[a-z][a-z0-9-]{0,31}/) != nil, seat.name.firstMatch(of: /-[0-9]*$/) == nil else {
        return
          "The seat name '\(seat.name)' is not valid. Use a-z, 0-9 and '-'. The end must not be a number after '-'."
      }
      guard !seat.profile.isEmpty else { return "The seat \(seat.name) has no profile." }
    }
    guard Set(seats.map(\.name)).count == seats.count else { return "Each seat must have its own name." }
    if let gates {
      for (seat, workflow) in gates.sorted(by: { $0.key < $1.key }) {
        guard seat != Self.lead else { return "The lead cannot have a gate. Choose a worker seat from --seat." }
        guard seats.contains(where: { $0.name == seat }) else {
          return "Unknown gate seat '\(seat)'. Declare it with --seat \(seat)=<profile>."
        }
        guard workflow == Self.reviewLoop else {
          return "Seat '\(seat)' has no verdict mapping for '\(workflow)'. Use --gate \(seat)=\(Self.reviewLoop)."
        }
      }
    }
    if let brief, let message = MissionText.problem(in: brief, name: "brief") { return message }
    if let protocolText {
      if let message = MissionText.problem(in: protocolText, name: "protocol text", limit: Self.maximumProtocolBytes) {
        return message
      }
    }
    if let name {
      guard !name.trimmingCharacters(in: .whitespaces).isEmpty, name.count <= Self.maximumNameLength,
        !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else { return "The name must be one line of 1 to \(Self.maximumNameLength) characters." }
    }
    return nil
  }
}

public struct MissionAssignInput: Codable, Sendable, Equatable {
  /// What happens to the session of the member. Without one, the task goes to its current session.
  public enum Session: String, Codable, Sendable {
    /// A member that is gone continues its native session.
    case resume
    /// A member gets a new session. For a seat, one more member starts.
    case new
  }

  /// A seat, or a member such as `dev-1`.
  public let target: String
  /// The Mission, when the caller is its parent. The lead gives none.
  public let mission: String?
  /// Optional with a session, because the member keeps its open tasks.
  public let prompt: String?
  public let session: Session?

  public init(target: String, mission: String? = nil, prompt: String? = nil, session: Session? = nil) {
    self.target = target
    self.mission = mission
    self.prompt = prompt
    self.session = session
  }

  public var validationErrorMessage: String? {
    guard !target.isEmpty else { return "Name a seat or a member." }
    guard let prompt else { return session == nil ? "Give the task with --prompt." : nil }
    return MissionText.problem(in: prompt, name: "task")
  }
}

public struct MissionDismissInput: Codable, Sendable, Equatable {
  /// A member such as `dev-1`, not a seat.
  public let member: String
  /// Cancels the tasks that the member holds, and ends the questions to it.
  public let force: Bool

  public init(member: String, force: Bool = false) {
    self.member = member
    self.force = force
  }
}

public struct MissionReportInput: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable, CaseIterable {
    case result
  }

  public let kind: Kind
  public let outcome: DispatchCompletionOutcome
  public let summary: String
  /// Without both, the report answers the current brief.
  public let task: String?
  public let assignment: Int?
  /// Sends the report although the Mission has open work. The submission then lists that work.
  public let force: Bool

  public init(
    kind: Kind, outcome: DispatchCompletionOutcome, summary: String, task: String? = nil, assignment: Int? = nil,
    force: Bool = false
  ) {
    self.force = force
    self.kind = kind
    self.outcome = outcome
    self.summary = summary
    self.task = task
    self.assignment = assignment
  }

  public var validationErrorMessage: String? {
    guard (task == nil) == (assignment == nil), task?.isEmpty != true, assignment.map({ $0 > 0 }) != false else {
      return "Supply --task and a positive --assignment together, or neither."
    }
    return DispatchCompleteInput(dispatchID: nil, outcome: outcome, summary: summary).validationErrorMessage
  }
}

/// Who must answer a question of the lead of a Mission.
public enum MissionQuestionKind: String, Codable, Sendable, CaseIterable {
  /// The party above decides, or passes it on.
  case judgment
  /// Only the person can approve. It goes to the person from each depth.
  case approval
  /// Prowl asks it when a task was returned too often. A decision about the task answers it, not a text.
  case returnLimit = "return_limit"
}

/// The lead speaks to the party above it. The caller is the lead, so no Mission is named.
public struct MissionMessageInput: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable, CaseIterable {
    /// Information only. It wakes nobody.
    case progress
    case question
  }

  public let kind: Kind
  /// Only the person can answer the question.
  public let approval: Bool
  public let task: String?
  public let text: String

  public init(kind: Kind, approval: Bool = false, task: String? = nil, text: String) {
    self.kind = kind
    self.approval = approval
    self.task = task
    self.text = text
  }

  public var validationErrorMessage: String? {
    if kind == .progress, approval || task != nil { return "Only a question has an approval or a task." }
    if task?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { return "The task ID is empty." }
    return MessageInput.textErrorMessage(text)
  }
}

public struct MissionReplyInput: Codable, Sendable, Equatable {
  public let id: String
  public let text: String
  /// The lead that asked passes on what the person typed in its pane.
  public let fromPerson: Bool?

  public init(id: String, text: String, fromPerson: Bool? = nil) {
    self.id = id
    self.text = text
    self.fromPerson = fromPerson
  }

  public var validationErrorMessage: String? {
    if id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Expected a question ID." }
    return MessageInput.textErrorMessage(text)
  }
}

private enum MissionText {
  static func problem(in text: String, name: String, limit: Int = DispatchInput.maximumPromptUTF8ByteCount) -> String? {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "The \(name) is empty." }
    guard text.utf8.count <= limit else { return "The \(name) has more than \(limit) bytes." }
    let isControl = { (scalar: Unicode.Scalar) in
      scalar != "\n" && scalar != "\t" && CharacterSet.controlCharacters.contains(scalar)
    }
    return text.unicodeScalars.contains(where: isControl) ? "The \(name) contains control characters." : nil
  }
}
