import Foundation

/// `prowl events export` reads a page of the coordination log after a sequence number.
public struct EventsExportInput: Codable, Sendable, Equatable {
  public static let limits = 1...5_000
  public static let defaultLimit = 1_000

  public let after: Int
  public let limit: Int

  public init(after: Int = 0, limit: Int = Self.defaultLimit) {
    self.after = after
    self.limit = limit
  }

  public var isValid: Bool { after >= 0 && Self.limits.contains(limit) }
}

/// One committed transition. It names a record and never contains a body.
public struct CoordinationEvent: Codable, Sendable, Equatable {
  public let sequence: Int
  public let time: String
  public let actor: String
  public let kind: String
  public let recordID: String

  public init(sequence: Int, time: String, actor: String, kind: String, recordID: String) {
    self.sequence = sequence
    self.time = time
    self.actor = actor
    self.kind = kind
    self.recordID = recordID
  }

  enum CodingKeys: String, CodingKey {
    case sequence, time, actor, kind
    case recordID = "record_id"
  }
}

/// A command and its answer. Only a private acceptance copy of a Debug build records them.
public struct RecordedCommand: Codable, Sendable {
  /// The actor of an event that this command would write: `pane:<uuid>`, `cli:<pid>` or `app`.
  public let caller: String
  public let command: String
  public let input: RawJSON
  public let response: RawJSON
  /// The last event before the command started and the last event when it ended.
  public let after: Int
  public let through: Int

  public init(caller: String, command: String, input: RawJSON, response: RawJSON, after: Int, through: Int) {
    self.caller = caller
    self.command = command
    self.input = input
    self.response = response
    self.after = after
    self.through = through
  }
}

public struct EventsExportPayload: Codable, Sendable {
  public let events: [CoordinationEvent]
  /// Absent when this instance does not record commands.
  public let commands: [RecordedCommand]?
  /// The `after` of the next page. Absent on the last page.
  public let next: Int?

  public init(events: [CoordinationEvent], commands: [RecordedCommand]?, next: Int?) {
    self.events = events
    self.commands = commands
    self.next = next
  }
}
