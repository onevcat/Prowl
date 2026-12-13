import Foundation

/// A value in the settings that must not be published, or a path of this Mac (docs-ai 102,
/// "Findings").
nonisolated public struct SyncFinding: Codable, Equatable, Sendable {
  public enum Stage: String, Codable, Equatable, Sendable {
    /// In the changes that the command is about to commit.
    case commit
    /// In a commit that the command is about to push.
    case push
  }

  public enum Kind: String, Codable, Equatable, Sendable {
    case githubToken = "github_token"
    case openAIKey = "openai_key"
    case anthropicKey = "anthropic_key"
    case slackToken = "slack_token"
    case awsKey = "aws_key"
    case privateKey = "private_key"
    /// `/Users/<name>/`: a warning, not a block. A workflow can need a path.
    case homePath = "home_path"

    public var blocks: Bool { self != .homePath }
  }

  public let stage: Stage
  public let commit: String?
  public let path: String
  public let line: Int?
  public let kind: Kind
  /// The start of the value and its length; never the whole value.
  public let preview: String

  public init(stage: Stage, commit: String?, path: String, line: Int?, kind: Kind, preview: String) {
    self.stage = stage
    self.commit = commit
    self.path = path
    self.line = line
    self.kind = kind
    self.preview = preview
  }

  public var blocks: Bool { kind.blocks }
}

/// `error.details` of `FINDINGS_BLOCK_COMMIT` and `FINDINGS_BLOCK_PUSH`.
nonisolated public struct SyncFindingsDetails: Codable, Equatable, Sendable {
  public let findings: [SyncFinding]
  public let advice: String

  public init(findings: [SyncFinding], advice: String) {
    self.findings = findings
    self.advice = advice
  }
}

/// Finds tokens, private keys and home paths in added lines.
nonisolated public enum ConfigSyncScanner {
  /// A token needs a boundary before it (the start of the line, or a character that is not a
  /// letter, digit, `_` or `-`) and a minimum length, so that `task-runner` or `risk-free` do not
  /// match.
  private static let tokenRules: [(SyncFinding.Kind, String)] = [
    (.githubToken, #"(?<![A-Za-z0-9_-])(?:ghp|gho|ghu|ghs)_[A-Za-z0-9]{20,}"#),
    (.githubToken, #"(?<![A-Za-z0-9_-])github_pat_[A-Za-z0-9_]{20,}"#),
    (.anthropicKey, #"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{20,}"#),
    (.openAIKey, #"(?<![A-Za-z0-9_-])sk-(?!ant-)[A-Za-z0-9_-]{20,}"#),
    (.slackToken, #"(?<![A-Za-z0-9_-])xox[abprs]-[A-Za-z0-9-]{20,}"#),
    (.awsKey, #"(?<![A-Za-z0-9_-])AKIA[0-9A-Z]{16}(?![0-9A-Z])"#),
    (.privateKey, #"^\s*-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----"#),
    (.homePath, #"/Users/[^/\s"'`]+/"#),
  ]

  /// The patterns are constants; `testEveryRuleCompiles` checks that none is dropped.
  static let expressions: [(SyncFinding.Kind, NSRegularExpression)] = tokenRules.compactMap { kind, pattern in
    (try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])).map { (kind, $0) }
  }

  static var ruleCount: Int { tokenRules.count }

  /// The findings in one line. At most one finding of each kind for each line.
  public static func scan(
    line text: String, stage: SyncFinding.Stage, commit: String?, path: String, line: Int?
  ) -> [SyncFinding] {
    let range = NSRange(text.startIndex..., in: text)
    var findings: [SyncFinding] = []
    for (kind, expression) in expressions where !findings.contains(where: { $0.kind == kind }) {
      guard let match = expression.firstMatch(in: text, range: range), let found = Range(match.range, in: text) else {
        continue
      }
      let value = text[found].trimmingCharacters(in: .whitespaces)
      let preview = kind == .homePath || kind == .privateKey ? value : "\(value.prefix(6))… (\(value.count) characters)"
      findings.append(SyncFinding(stage: stage, commit: commit, path: path, line: line, kind: kind, preview: preview))
    }
    return findings
  }

  /// The findings in the added lines of a unified diff with zero context (`-U0`). With `git log -p`,
  /// the `commit <id>` lines give the commit of each finding.
  public static func scan(diff: String, stage: SyncFinding.Stage) -> [SyncFinding] {
    var findings: [SyncFinding] = []
    var commit: String?
    var path: String?
    var line = 0
    for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
      let text = raw.hasSuffix("\r") ? raw.dropLast() : raw
      if text.hasPrefix("commit ") {
        commit = String(text.dropFirst("commit ".count).prefix { !$0.isWhitespace })
        path = nil
      } else if text.hasPrefix("+++ ") {
        let target = text.dropFirst("+++ ".count)
        path = target.hasPrefix("b/") ? String(target.dropFirst(2)) : nil
      } else if text.hasPrefix("@@ ") {
        // `@@ -a,b +c,d @@`: the added lines start at line c.
        let added = text.split(separator: " ").first { $0.hasPrefix("+") }
        line = added.flatMap { Int($0.dropFirst().split(separator: ",").first ?? "") } ?? 0
      } else if text.hasPrefix("+"), let path {
        findings += scan(line: String(text.dropFirst()), stage: stage, commit: commit, path: path, line: line)
        line += 1
      }
    }
    return findings
  }
}
