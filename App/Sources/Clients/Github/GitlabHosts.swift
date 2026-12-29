import Foundation
import Synchronization

/// The hosts `glab` is signed in to. A self-managed GitLab can have any host name, so `glab` decides
/// what is GitLab. The set stays empty without `glab`, and GitLab remotes are then ignored.
nonisolated final class GitlabHosts: Sendable {
  /// One set for the app. A test binds its own.
  @TaskLocal static var current = GitlabHosts()

  /// The host as `glab` spells it, by the lowercased names that a git remote can use for it.
  private let hostByName: Mutex<[String: String]>

  init(_ hosts: [GitlabHost] = []) {
    hostByName = Mutex(Self.index(hosts))
  }

  static func contains(_ host: String) -> Bool {
    canonicalHost(host) != nil
  }

  static func canonicalHost(_ host: String) -> String? {
    current.hostByName.withLock { $0[host.lowercased()] }
  }

  static var isEmpty: Bool {
    current.hostByName.withLock { $0.isEmpty }
  }

  static func replace(with hosts: [GitlabHost]) {
    current.hostByName.withLock { $0 = index(hosts) }
  }

  private static func index(_ hosts: [GitlabHost]) -> [String: String] {
    var result: [String: String] = [:]
    for host in hosts {
      if let sshHost = host.sshHost, !sshHost.isEmpty {
        result[sshHost.lowercased()] = host.host
      }
    }
    // A web host wins over the SSH host of another instance.
    for host in hosts {
      result[host.host.lowercased()] = host.host
    }
    return result
  }

  /// `path` is a project path, which can have nested groups, or the path of a page of the project.
  static func remoteInfo(host: String, path: String) -> GithubRemoteInfo? {
    let projectPath = path.firstRange(of: "/-/").map { path[..<$0.lowerBound] } ?? path[...]
    let components = projectPath.split(separator: "/")
    guard components.count >= 2, let repo = components.last else {
      return nil
    }
    return GithubRemoteInfo(
      host: canonicalHost(host) ?? host, owner: components.dropLast().joined(separator: "/"), repo: String(repo))
  }
}

nonisolated struct GitlabHost: Decodable, Equatable, Sendable {
  let host: String
  var sshHost: String?
  var tokenSource: String?
}

nonisolated enum GitlabCLIStatus: Equatable, Sendable {
  case notInstalled
  case outdated
  case notAuthenticated
  case signedIn([String])
  case error(String)
}
