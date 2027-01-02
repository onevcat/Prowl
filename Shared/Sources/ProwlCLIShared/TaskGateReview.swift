import Foundation

/// The verdict and its coverage are independent. Missing samples cannot prove a clean checkout.
public struct TaskGateReview: Codable, Sendable, Equatable {
  public enum Verdict: String, Codable, Sendable {
    case clean
    case notClean = "not clean"
    case decision = "needs user decision"
  }

  public let verdict: Verdict
  public let summary: String?
  public let problem: String?
  public let review: TaskFacts?
  public let end: TaskFacts?

  public struct Decision: Codable, Sendable, Equatable {
    public let actor: String
    /// The agent in `actor`. Only an output has it. Absent when the person accepted the result.
    public var actorAgent: AgentIdentity?
    public let member: String?
    public let reason: String?
    public let facts: TaskFacts

    public init(actor: String, member: String? = nil, reason: String?, facts: TaskFacts) {
      self.member = member
      self.actor = actor
      self.reason = reason
      self.facts = facts
    }

    public var description: String {
      "Accepted by \(member ?? actor) at \(TaskGateReview.version(facts))." + (reason.map { " Reason: \($0)" } ?? "")
    }
  }

  public init(verdict: Verdict, summary: String?, problem: String?, review: TaskFacts?, end: TaskFacts?) {
    self.verdict = verdict
    self.summary = summary
    self.problem = problem
    self.review = review
    self.end = end
  }

  public func covers(_ current: TaskFacts?) -> Bool {
    guard problem == nil, let head = review?.head, !head.isEmpty else { return false }
    return [review, end, current].allSatisfy { $0?.changedFiles == 0 && $0?.head == head }
  }

  public func allowsAcceptanceWithoutReason(at current: TaskFacts?) -> Bool {
    verdict == .clean && covers(current)
  }

  public static func version(_ sample: TaskFacts?) -> String {
    let head = sample?.head ?? "unknown commit"
    guard let count = sample?.changedFiles else { return head + " (unknown changes)" }
    return count == 0 ? head : "\(head) (\(count) uncommitted)"
  }

  public func headline(at current: TaskFacts?) -> String {
    let result = verdict == .decision ? "Question for the lead: needs user decision" : verdict.rawValue
    return result + (covers(current) ? "" : ", coverage not verified")
      + (problem.map { " (\($0))" } ?? "")
  }

  public func report(acceptance: Decision?) -> String {
    var lines = ["At review: \(Self.version(review))", "At gate end: \(Self.version(end))"]
    if let acceptance { lines.append(acceptance.description) }
    if let summary { lines.append("Review summary:\n" + summary) }
    return lines.joined(separator: "\n")
  }
}

extension TaskGateReview.Decision {
  enum CodingKeys: String, CodingKey {
    case actor, member, reason, facts
    case actorAgent = "actor_agent"
  }
}
