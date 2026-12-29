import Foundation
import Synchronization

/// The hosts `glab` is signed in to. A self-managed GitLab can have any host name, so `glab` decides
/// what is GitLab. The set stays empty without `glab`, and GitLab remotes are then ignored.
nonisolated enum GitlabHosts {
  private static let hosts = Mutex<Set<String>>([])

  static func contains(_ host: String) -> Bool {
    hosts.withLock { $0.contains(host.lowercased()) }
  }

  static var isEmpty: Bool {
    hosts.withLock { $0.isEmpty }
  }

  static func replace(with newHosts: [String]) {
    hosts.withLock { $0 = Set(newHosts.map { $0.lowercased() }) }
  }

  /// `path` is a project path, which can have nested groups, or the path of a page of the project.
  static func remoteInfo(host: String, path: String) -> GithubRemoteInfo? {
    let projectPath = path.firstRange(of: "/-/").map { path[..<$0.lowerBound] } ?? path[...]
    let components = projectPath.split(separator: "/")
    guard components.count >= 2, let repo = components.last else {
      return nil
    }
    return GithubRemoteInfo(host: host, owner: components.dropLast().joined(separator: "/"), repo: String(repo))
  }
}
