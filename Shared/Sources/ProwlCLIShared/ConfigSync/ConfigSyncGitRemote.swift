import Foundation

/// Text rules for remote URLs and `ls-remote` output (docs-ai 102, "Remote and destination").
nonisolated public enum ConfigSyncGitRemote {
  /// The URL without credentials: `https://user:token@host/x` becomes `https://host/x`.
  public static func redacted(_ url: String) -> String {
    guard let schemeEnd = url.range(of: "://") else { return url }
    let rest = url[schemeEnd.upperBound...]
    let authority = rest.prefix { $0 != "/" }
    guard let atSign = authority.lastIndex(of: "@") else { return url }
    let scheme = url[..<schemeEnd.lowerBound].lowercased()
    let userInfo = authority[..<atSign]
    // An ssh user name (`ssh://git@host`) is not a secret; a password or a token in an http URL is.
    guard scheme.hasPrefix("http") || userInfo.contains(":") else { return url }
    return String(url[..<schemeEnd.upperBound]) + String(rest[rest.index(after: atSign)...])
  }

  /// `owner/name` of a github.com URL, else `nil`.
  public static func githubRepository(_ url: String) -> String? {
    var path: Substring
    if let range = url.range(of: "github.com:"), !url.contains("://") {
      path = url[range.upperBound...]
    } else if let schemeEnd = url.range(of: "://") {
      let rest = url[schemeEnd.upperBound...]
      let authority = rest.prefix { $0 != "/" }
      let host = authority.split(separator: "@").last.map { $0.split(separator: ":").first ?? $0 } ?? authority
      guard host.lowercased() == "github.com" else { return nil }
      path = rest.dropFirst(authority.count)
    } else {
      return nil
    }
    path = path.drop { $0 == "/" }
    if path.hasSuffix(".git") { path = path.dropLast(4) }
    while path.hasSuffix("/") { path = path.dropLast() }
    let parts = path.split(separator: "/")
    guard parts.count == 2 else { return nil }
    return parts.joined(separator: "/")
  }

  /// The branch names of `ls-remote --heads` output, exactly as `refs/heads/<name>`.
  public static func branches(lsRemoteOutput: String) -> [String] {
    lsRemoteOutput.split(whereSeparator: \.isNewline).compactMap { line in
      let fields = line.split(separator: "\t", maxSplits: 1)
      guard fields.count == 2, fields[1].hasPrefix("refs/heads/") else { return nil }
      return String(fields[1].dropFirst("refs/heads/".count))
    }
  }

  /// The object ID of exactly `refs/heads/<branch>` in `ls-remote` output. A short pattern also
  /// matches `refs/heads/archive/<branch>`, so a line counts only when its name is exact.
  public static func tip(of branch: String, lsRemoteOutput: String) -> String? {
    lsRemoteOutput.split(whereSeparator: \.isNewline).lazy.compactMap { line -> String? in
      let fields = line.split(separator: "\t", maxSplits: 1)
      guard fields.count == 2, fields[1] == "refs/heads/\(branch)" else { return nil }
      return String(fields[0])
    }.first
  }

  /// The default branch from `ls-remote --symref <url> HEAD` (`ref: refs/heads/main\tHEAD`).
  public static func defaultBranch(symrefOutput: String) -> String? {
    for line in symrefOutput.split(whereSeparator: \.isNewline) where line.hasPrefix("ref: refs/heads/") {
      let fields = line.dropFirst("ref: refs/heads/".count).split(separator: "\t", maxSplits: 1)
      if fields.count == 2, fields[1] == "HEAD" { return String(fields[0]) }
    }
    return nil
  }

  /// The setup rule for the branch: `--branch`, else the default branch, else `main`.
  public static func selectBranch(
    requested: String?, remoteBranches: [String], defaultBranch: String?
  ) throws -> String {
    if let requested {
      guard remoteBranches.isEmpty || remoteBranches.contains(requested) else {
        throw ConfigSyncError(
          ConfigSyncErrorCode.branchNotFound,
          "The remote has no branch \(requested). Its branches: \(remoteBranches.joined(separator: ", ")).")
      }
      return requested
    }
    if remoteBranches.isEmpty { return "main" }
    if let defaultBranch, remoteBranches.contains(defaultBranch) { return defaultBranch }
    if remoteBranches.contains("main") { return "main" }
    throw ConfigSyncError(
      ConfigSyncErrorCode.branchRequired,
      "Select a branch with --branch. The remote has: \(remoteBranches.joined(separator: ", ")).")
  }
}
