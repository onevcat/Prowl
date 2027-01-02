/// The committed work from `start` to `end`. Each text in it comes from the repository, so it is data.
public struct TaskCommitRange: Codable, Equatable, Sendable {
  public struct Commit: Codable, Equatable, Sendable {
    public let id: String
    public let subject: String

    public init(id: String, subject: String) {
      self.id = id
      self.subject = subject
    }
  }

  public struct File: Codable, Equatable, Sendable {
    public let path: String
    /// Nil for a binary file.
    public let added: Int?
    public let removed: Int?

    public init(path: String, added: Int?, removed: Int?) {
      self.path = path
      self.added = added
      self.removed = removed
    }
  }

  public enum Problem: String, Codable, Sendable {
    /// `start` is not in the history of `end`, for example after a rebase. The commits between them would include
    /// work that is not of this Mission.
    case notAncestor = "not_ancestor"
    /// Git failed, or it did not answer in time.
    case unread
  }

  public static let listLimit = 100

  public let start: String
  public let end: String
  public let content: TaskCommitContent?
  public let problem: Problem?

  public init(start: String, end: String, content: TaskCommitContent) {
    (self.start, self.end, self.content, self.problem) = (start, end, content, nil)
  }

  public init(start: String, end: String, problem: Problem) {
    (self.start, self.end, self.content, self.problem) = (start, end, nil, problem)
  }

  private enum CodingKeys: String, CodingKey {
    case start, end, problem
  }

  /// The JSON is one flat object.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    start = try container.decode(String.self, forKey: .start)
    end = try container.decode(String.self, forKey: .end)
    problem = try container.decodeIfPresent(Problem.self, forKey: .problem)
    content = problem == nil ? try TaskCommitContent(from: decoder) : nil
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(start, forKey: .start)
    try container.encode(end, forKey: .end)
    try container.encodeIfPresent(problem, forKey: .problem)
    try content?.encode(to: encoder)
  }
}

/// The totals count everything. The two lists stop at `TaskCommitRange.listLimit`.
public struct TaskCommitContent: Codable, Equatable, Sendable {
  public let commitCount: Int
  /// A merge can bring the commits and the changes of a different branch into the range.
  public let mergeCount: Int
  public let fileCount: Int
  public let added: Int
  public let removed: Int
  /// The oldest one is first.
  public let commits: [TaskCommitRange.Commit]
  public let files: [TaskCommitRange.File]

  enum CodingKeys: String, CodingKey {
    case added, removed, commits, files
    case commitCount = "commit_count"
    case mergeCount = "merge_count"
    case fileCount = "file_count"
  }

  public init(commits: [TaskCommitRange.Commit], mergeCount: Int, files: [TaskCommitRange.File]) {
    self.commitCount = commits.count
    self.mergeCount = mergeCount
    self.fileCount = files.count
    self.added = files.reduce(0) { $0 + ($1.added ?? 0) }
    self.removed = files.reduce(0) { $0 + ($1.removed ?? 0) }
    self.commits = Array(commits.prefix(TaskCommitRange.listLimit))
    self.files = Array(files.prefix(TaskCommitRange.listLimit))
  }
}

extension TaskFacts {
  private static let commitLines = 20
  private static let fileLines = 30

  /// What a reviewer of the result of a brief needs, for the notice and for `prowl task read`.
  /// `worktree` is the folder for the commands that show the changes.
  public func committedWork(worktree: String) -> [String] {
    guard head != nil else { return [] }
    let ranges = [(sinceStart, "since the Mission started"), (sinceLastResult, "since the last result")]
      .compactMap { range, name in range.map { (range: $0, name: name) } }
    var lines: [String] = []
    if sinceStart == nil {
      lines.append(
        "Prowl has no start commit for this Mission, so it cannot tell which commits are of this Mission.")
    }
    lines += ranges.flatMap { Self.lines($0.range, name: $0.name) }

    let git = "git -C \(shellQuoted(worktree))"
    let readable = ranges.filter { $0.range.problem != .notAncestor && $0.range.start != $0.range.end }
    lines += readable.map { "To see the full change \($0.name): \(git) diff \($0.range.start) \($0.range.end)" }
    if let (range, name) = readable.first {
      // `log -p` shows no patch for a merge commit, so it hides how a conflict was resolved.
      lines.append("To see each commit \(name): \(git) log -p \(range.start)..\(range.end)")
    }
    if let lost = ranges.first(where: { $0.range.problem == .notAncestor })?.range {
      lines.append("To find the commits of this Mission yourself: \(git) log --stat -n 20 \(lost.end)")
    }
    return lines
  }

  private static func lines(_ range: TaskCommitRange, name: String) -> [String] {
    if range.start == range.end { return ["Nothing was committed \(name)."] }
    let title = "Committed \(name)"
    guard let content = range.content else {
      return [
        range.problem == .notAncestor
          ? "\(title): unknown. The commit \(range.start) is not in the history of HEAD, for example after a rebase."
          : "\(title): Prowl could not read the commits in time."
      ]
    }
    var lines = [
      "\(title) (\(short(range.start))..\(short(range.end))): \(count(content.commitCount, "commit")), "
        + "\(count(content.fileCount, "file")), +\(content.added) -\(content.removed)."
    ]
    if content.mergeCount > 0 {
      lines.append(
        "  The range has \(count(content.mergeCount, "merge commit")), so it can include changes of other branches.")
    }
    lines += content.commits.prefix(commitLines).map { "  \(short($0.id)) \($0.subject)" }
    lines += more(content.commitCount - min(content.commits.count, commitLines), "commit")
    lines += content.files.prefix(fileLines).map { file in
      guard let added = file.added, let removed = file.removed else { return "  \(file.path) (binary)" }
      return "  \(file.path) +\(added) -\(removed)"
    }
    lines += more(content.fileCount - min(content.files.count, fileLines), "file")
    return lines
  }

  private static func more(_ number: Int, _ noun: String) -> [String] {
    number > 0 ? ["  and \(number) more \(noun)\(number == 1 ? "" : "s")"] : []
  }

  private static func count(_ number: Int, _ noun: String) -> String {
    "\(number) \(noun)\(number == 1 ? "" : "s")"
  }

  private static func short(_ id: String) -> String { String(id.prefix(10)) }
}
