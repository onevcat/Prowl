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

  public enum Kind: String, Codable, Equatable, Sendable, CaseIterable {
    case githubToken = "github_token"
    case openAIKey = "openai_key"
    case anthropicKey = "anthropic_key"
    case slackToken = "slack_token"
    case awsKey = "aws_key"
    case googleKey = "google_key"
    case xAIKey = "xai_key"
    case gitLabToken = "gitlab_token"
    case huggingFaceToken = "hugging_face_token"
    case groqKey = "groq_key"
    case npmToken = "npm_token"
    case stripeKey = "stripe_key"
    case jwt = "jwt"
    /// `scheme://user:password@host`.
    case urlCredentials = "url_credentials"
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
    (.githubToken, #"(?<![A-Za-z0-9_-])(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_-]{20,}"#),
    (.githubToken, #"(?<![A-Za-z0-9_-])github_pat_[A-Za-z0-9_-]{20,}"#),
    (.anthropicKey, #"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{20,}"#),
    (.openAIKey, #"(?<![A-Za-z0-9_-])sk-(?!ant-)[A-Za-z0-9_-]{20,}"#),
    (.slackToken, #"(?<![A-Za-z0-9_-])xox[abprs]-[A-Za-z0-9_-]{20,}"#),
    (.awsKey, #"(?<![A-Za-z0-9_-])(?:AKIA|ASIA)[0-9A-Z]{16}(?![0-9A-Z])"#),
    (.googleKey, #"(?<![A-Za-z0-9_-])AIza[A-Za-z0-9_-]{35}(?![A-Za-z0-9_-])"#),
    // An xAI key has letters and digits only, so `xai-grok-4-fast` (a model name) is not one.
    (.xAIKey, #"(?<![A-Za-z0-9_-])xai-[A-Za-z0-9]{40,}"#),
    (.gitLabToken, #"(?<![A-Za-z0-9_-])glpat-[A-Za-z0-9_-]{20,}"#),
    (.huggingFaceToken, #"(?<![A-Za-z0-9_-])hf_[A-Za-z0-9]{30,}"#),
    (.groqKey, #"(?<![A-Za-z0-9_-])gsk_[A-Za-z0-9]{40,}"#),
    (.npmToken, #"(?<![A-Za-z0-9_-])npm_[A-Za-z0-9]{36}(?![A-Za-z0-9])"#),
    (.stripeKey, #"(?<![A-Za-z0-9_-])(?:sk|rk)_live_[A-Za-z0-9]{20,}"#),
    // Header and payload of a JWT both start with `{"`, which is `eyJ` in base64url.
    (.jwt, #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#),
    // A password that starts with `$ { < % \ #` is a placeholder of a shell, a template or a
    // language (`${TOKEN}`, `{token}`, `\(token)`), and digits and dots only are a port or a
    // version (`host:8080@`, `alpine:3.19@sha256`). `?` and `#` end the authority, so a query is
    // not a password. The scheme has at most 32 characters, so a long line costs linear time.
    (
      .urlCredentials,
      ##"(?<![A-Za-z0-9+.-])[A-Za-z][A-Za-z0-9+.-]{0,31}://[^\s/:@?#"'`]+:(?![${<%\\#])(?![0-9.]+@)[^\s/@?#"'`]+@"##
    ),
    // A whole line: a sentence that only starts with the header is prose, not a key.
    (.privateKey, #"^\s*-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----\s*$"#),
    (.homePath, #"/Users/[^/\s"'`]+/"#),
  ]

  /// The patterns are constants; `testEveryRuleCompiles` checks that none is dropped.
  static let expressions: [(SyncFinding.Kind, NSRegularExpression)] = tokenRules.compactMap { kind, pattern in
    (try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])).map { (kind, $0) }
  }

  static var ruleCount: Int { tokenRules.count }

  /// Every finding in one line: two values on one line are two findings.
  public static func scan(
    line text: String, stage: SyncFinding.Stage, commit: String?, path: String, line: Int?
  ) -> [SyncFinding] {
    let range = NSRange(text.startIndex..., in: text)
    var findings: [SyncFinding] = []
    for (kind, expression) in expressions {
      for match in expression.matches(in: text, range: range) {
        guard let found = Range(match.range, in: text) else { continue }
        let value = text[found].trimmingCharacters(in: .whitespaces)
        let preview =
          kind == .homePath || kind == .privateKey ? value : "\(value.prefix(6))… (\(value.count) characters)"
        findings.append(SyncFinding(stage: stage, commit: commit, path: path, line: line, kind: kind, preview: preview))
      }
    }
    return findings
  }

  /// Physical lines: CRLF and LF both end a line (a Swift `Character` holds CRLF as one), and empty
  /// lines stay, so line numbers are right.
  static func lines(_ text: String) -> [Substring] {
    text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
  }

  /// The findings in the added lines of a unified diff with zero context (`-U0`). With `git log -p`,
  /// the `commit <id>` lines give the commit of each finding. The command runs Git with fixed
  /// prefixes and `core.quotePath=false` (see `GitConfigSyncBackend.diffOptions`). Header lines
  /// count only outside a hunk: the `@@` counts say where a hunk ends, so an added line that looks
  /// like a header (`++ heading`) is content.
  public static func scan(diff: String, stage: SyncFinding.Stage) -> [SyncFinding] {
    var findings: [SyncFinding] = []
    var commit: String?
    var path: String?
    var line = 0
    var oldLeft = 0
    var newLeft = 0
    for text in lines(diff) {
      if oldLeft > 0 || newLeft > 0 {
        if text.hasPrefix("+") {
          newLeft -= 1
          if let path {
            findings += scan(line: String(text.dropFirst()), stage: stage, commit: commit, path: path, line: line)
          }
          line += 1
        } else if text.hasPrefix("-") {
          oldLeft -= 1
        } else if text.hasPrefix(" ") {
          // A context line (the command asks for none, but a joined hunk can have some).
          oldLeft -= 1
          newLeft -= 1
          line += 1
        } else if text.hasPrefix("\\") {
          // "\ No newline at end of file"
        } else {
          oldLeft = 0
          newLeft = 0
        }
        continue
      }
      if text.hasPrefix("commit ") {
        commit = String(text.dropFirst("commit ".count).prefix { !$0.isWhitespace })
        path = nil
      } else if text.hasPrefix("+++ ") {
        path = decodedPath(text.dropFirst("+++ ".count))
      } else if text.hasPrefix("@@ ") {
        // `@@ -a,b +c,d @@`: b removed and d added lines (a missing count is 1), starting at line c.
        let fields = text.split(separator: " ")
        func counts(_ prefix: Character) -> (Int, Int) {
          guard let field = fields.first(where: { $0.first == prefix }) else { return (0, 0) }
          let parts = field.dropFirst().split(separator: ",")
          return (Int(parts.first ?? "") ?? 0, parts.count > 1 ? Int(parts[1]) ?? 0 : 1)
        }
        let (_, removed) = counts("-")
        let (start, added) = counts("+")
        line = start
        oldLeft = removed
        newLeft = added
      }
    }
    return findings
  }

  /// `b/<path>`, or `"b/<path>"` with C escapes for names with special characters. `/dev/null` (a
  /// deleted file) has no path.
  static func decodedPath(_ raw: Substring) -> String? {
    var text = String(raw)
    if text.hasSuffix("\t") { text.removeLast() }
    if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
      var bytes: [UInt8] = []
      var iterator = text.dropFirst().dropLast().utf8.makeIterator()
      while let byte = iterator.next() {
        guard byte == UInt8(ascii: "\\"), let next = iterator.next() else {
          bytes.append(byte)
          continue
        }
        switch next {
        case UInt8(ascii: "n"): bytes.append(10)
        case UInt8(ascii: "t"): bytes.append(9)
        case UInt8(ascii: "0")...UInt8(ascii: "7"):
          // Three octal digits.
          var value = Int(next - UInt8(ascii: "0"))
          for _ in 0..<2 {
            if let digit = iterator.next() { value = value * 8 + Int(digit - UInt8(ascii: "0")) }
          }
          bytes.append(UInt8(truncatingIfNeeded: value))
        default: bytes.append(next)
        }
      }
      text = String(bytes: bytes, encoding: .utf8) ?? text
    }
    guard text.hasPrefix("b/") else { return nil }
    return String(text.dropFirst(2))
  }
}
