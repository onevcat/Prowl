import Foundation

/// `prowl message <pane> --text -` (docs-ai 103 A2): one line of information for an agent that
/// is already running. A5a sends a pointer to agents with inboxes.
public struct MessageInput: Codable, Sendable, Equatable {
  /// Counted in characters before Prowl renders the line, independently of delivery mode.
  public static let maximumCharacterCount = 4_000

  public enum Question: Codable, Sendable, Equatable {
    case ask(pane: String, task: String?)
    case reply(id: String)
    case withdraw(id: String)
    case forward(id: String)
  }

  public let question: Question?
  public let pane: String
  public let text: String

  public init(pane: String, text: String) {
    question = nil
    self.pane = pane
    self.text = text
  }

  public init(question: Question, text: String = "") {
    // An older app that ignores question must reject the missing target, never send plain text.
    self.pane = ""
    self.question = question
    self.text = text
  }

  public var validationErrorMessage: String? {
    func missing(_ value: String) -> Bool { value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    if question != nil && !pane.isEmpty { return "A question cannot include a separate message target." }
    switch question {
    case .ask(let target, let task):
      if missing(target) || task.map(missing) == true { return "Expected a pane and a nonempty task ID if supplied." }
    case .reply(let id):
      if missing(id) { return "Expected a question ID." }
    case .forward(let id):
      return !missing(id) && text.isEmpty ? nil : "Forwarding requires only a question ID."
    case .withdraw(let id):
      return !missing(id) && text.isEmpty ? nil : "Withdrawal requires only a question ID."
    case nil:
      if missing(pane) { return "message requires a pane handle (pN) or pane UUID." }
    }
    return Self.textErrorMessage(text)
  }

  static func textErrorMessage(_ text: String) -> String? {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "The message is empty."
    }
    guard text.count <= maximumCharacterCount else {
      return "The message exceeds the \(maximumCharacterCount)-character limit."
    }
    guard !text.unicodeScalars.contains(where: isDisallowedScalar) else {
      return "The message must not contain control characters other than newlines and tabs."
    }
    return nil
  }

  /// Escape sequences start with a C0 or C1 control character, so refusing those keeps them out
  /// of the target terminal. Line breaks are allowed here and flattened only for inline delivery.
  private static func isDisallowedScalar(_ scalar: Unicode.Scalar) -> Bool {
    guard scalar.properties.generalCategory == .control else { return false }
    return scalar != "\n" && scalar != "\r" && scalar != "\t"
  }
}

public enum MessageDeliveryStatus: String, Codable, Sendable, Equatable {
  /// Typed into the agent's input box and submitted.
  case delivered
  /// Held until the agent can take it. Only inbox items survive a restart.
  case queued
}

/// Present only when the pane still holds an unconfirmed input generation.
public enum DeliveryQueueReason: String, Codable, Sendable, Equatable {
  case unconfirmedInput = "unconfirmed_input"
}

public struct MessageCommandPayload: Codable, Sendable, Equatable {
  public enum DeliveryMode: String, Codable, Sendable {
    case inline
    case inbox
  }

  /// Missing in receipts from older apps, which only delivered inline.
  public let deliveryMode: DeliveryMode?
  public let status: MessageDeliveryStatus
  public let messageID: String
  public let queueReason: DeliveryQueueReason?
  public let target: TabTarget
  /// The sender as Prowl identified it.
  public let sender: String

  enum CodingKeys: String, CodingKey {
    case status
    case deliveryMode = "delivery_mode"
    case messageID = "message_id"
    case queueReason = "queue_reason"
    case target
    case sender
  }

  public init(
    status: MessageDeliveryStatus, messageID: String, target: TabTarget, sender: String,
    deliveryMode: DeliveryMode = .inline, queueReason: DeliveryQueueReason? = nil
  ) {
    self.deliveryMode = deliveryMode
    self.queueReason = queueReason
    self.status = status
    self.messageID = messageID
    self.target = target
    self.sender = sender
  }
}
