import Foundation
import ProwlCLIShared

extension OutputRenderer {
  static func renderGoneAgents(_ response: CommandResponse, all: Bool) {
    guard let payload = try? response.data?.decode(as: AgentsGonePayload.self) else { return }
    print(goneAgentsText(payload, all: all))
  }

  /// `prowl agents --gone`: the records under the reason why they stopped, each with the command that
  /// resumes it. Within a reason, newest first as the app sends them. Without `all`, only the number of the
  /// agents that a person closed or that stopped long ago, unless they have open tasks.
  static func goneAgentsText(
    _ payload: AgentsGonePayload, all: Bool, now: Date = Date(), timeZone: TimeZone = .current
  ) -> String {
    guard !payload.gone.isEmpty else {
      return "No gone agents."
    }
    let listed = all ? payload.gone : payload.gone.filter { isCurrent($0, now: now) }
    let hidden = payload.gone.count - listed.count
    var parts = listed.isEmpty ? ["No agents were interrupted in the last 7 days."] : []
    // A short ID must be unique among all records, not only the listed ones.
    parts += goneGroups(listed, ids: payload.gone.map(\.agentID), now: now, timeZone: timeZone)
    if hidden > 0 {
      parts.append(
        "\(hidden) more \(hidden == 1 ? "agent" : "agents") with a closed pane, or stopped more than 7 days ago.\n"
          + "To list all: prowl agents --gone --all")
    }
    return parts.joined(separator: "\n\n")
  }

  private static func isCurrent(_ record: AgentsGoneAgent, now: Date) -> Bool {
    if let tasks = record.tasks, tasks.given > 0 || tasks.held > 0 { return true }
    guard record.goneReason != "pane-closed" else { return false }
    guard let changed = try? Date(record.changed, strategy: .iso8601) else { return true }
    return now.timeIntervalSince(changed) <= 7 * 24 * 3_600
  }

  private static func goneGroups(
    _ gone: [AgentsGoneAgent], ids: [String], now: Date, timeZone: TimeZone
  ) -> [String] {
    let titles = [
      ("restart", "Stopped when Prowl quit"), ("agent-exit", "Agent ended"), ("pane-closed", "Pane closed"),
    ]
    let known = Set(titles.map(\.0))
    let others = Set(gone.map(\.goneReason)).subtracting(known).sorted().map { ($0, $0) }
    let names = gone.map(goneProfileName)
    let nameWidth = names.map(\.count).max() ?? 0
    let runtimeWidth = gone.map(\.runtime.count).max() ?? 0

    return (titles + others).compactMap { reason, title in
      let records = gone.filter { $0.goneReason == reason }
      guard !records.isEmpty else { return nil }
      let lines = records.flatMap { record in
        [
          "  " + padded(goneProfileName(record), to: nameWidth) + "  " + padded(record.runtime, to: runtimeWidth)
            + "  \(goneTime(record.changed, now: now, timeZone: timeZone))  \(record.worktree.branch)"
            + goneTasks(record.tasks),
          "    " + resumeHint(record, among: ids),
        ]
      }
      return ([title] + lines).joined(separator: "\n")
    }
  }

  private static func goneProfileName(_ record: AgentsGoneAgent) -> String {
    record.profile.name ?? "(deleted Profile)"
  }

  private static func resumeHint(_ record: AgentsGoneAgent, among ids: [String]) -> String {
    guard AgentsResumeInput.resumableRuntimes.contains(record.runtime) else {
      return "cannot be resumed: Prowl does not support it for \(record.runtime)"
    }
    guard record.sessionID != nil else { return "cannot be resumed: its session is unknown" }
    guard record.profile.name != nil else { return "cannot be resumed: its Profile was deleted" }
    return "prowl agents resume " + shortID(record.agentID, among: ids)
  }

  /// The first 8 characters of `id`, or more when another listed ID starts with them too.
  private static func shortID(_ id: String, among ids: [String]) -> String {
    var length = 8
    while length < id.count, ids.contains(where: { $0 != id && $0.hasPrefix(id.prefix(length)) }) {
      length += 1
    }
    return String(id.prefix(length))
  }

  private static func goneTasks(_ counts: AgentTaskCounts?) -> String {
    guard let counts else { return "" }
    let parts = [(counts.given, "given"), (counts.held, "held")].filter { $0.0 > 0 }
      .map { "\($0.0) \($0.0 == 1 ? "task" : "tasks") \($0.1)" }
    return parts.isEmpty ? "" : "  " + parts.joined(separator: ", ")
  }

  private static func goneTime(_ text: String, now: Date, timeZone: TimeZone) -> String {
    guard let date = try? Date(text, strategy: .iso8601) else { return text }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = calendar
    formatter.timeZone = timeZone
    formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "'today' HH:mm" : "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
  }

  private static func padded(_ text: String, to width: Int) -> String {
    text + String(repeating: " ", count: max(0, width - text.count))
  }
}
