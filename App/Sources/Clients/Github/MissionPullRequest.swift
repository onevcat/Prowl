import Foundation

/// The detail shown in a worktree row can be the best of several matches. A result needs exactly one.
nonisolated struct MissionPullRequest: Codable, Equatable {
  enum Platform: String, Codable {
    case github, gitlab
  }

  let platform: Platform
  let host: String
  let target: String
  let source: String
  let branch: String
  let head: String
  let number: Int
  let url: String

  static func query(_ remote: GithubRemoteInfo, branch: String, platform: Platform) -> String {
    let name = escapeGraphQLString(branch)
    let owner = escapeGraphQLString(remote.owner)
    let repo = escapeGraphQLString(remote.repo)
    switch platform {
    case .github:
      return """
        query {
          target: repository(owner: "\(owner)", name: "\(repo)") {
            path: nameWithOwner
            requests: pullRequests(headRefName: "\(name)", states: [OPEN], first: 100) {
              pageInfo { hasNextPage }
              nodes {
                number state url branch: headRefName head: headRefOid
                source: headRepository { path: nameWithOwner }
              }
            }
          }
        }
        """
    case .gitlab:
      return """
        query {
          target: project(fullPath: "\(owner)/\(repo)") {
            path: fullPath
            requests: mergeRequests(sourceBranches: ["\(name)"], state: opened, first: 100) {
              pageInfo { hasNextPage }
              nodes {
                number: iid state url: webUrl branch: sourceBranch head: diffHeadSha
                source: sourceProject { path: fullPath }
              }
            }
          }
        }
        """
    }
  }

  private struct Source: Decodable { let path: String }
  private struct Page: Decodable { let hasNextPage: Bool }
  private struct Payload: Decodable { let target: Target }
  private struct Target: Decodable {
    let path: String
    let requests: Requests
  }
  private struct Requests: Decodable {
    let pageInfo: Page
    let nodes: [Node]
  }
  private struct Node: Decodable {
    let number: Number
    let state: String
    let url: String
    let branch: String
    let head: String
    let source: Source
  }
  private struct Number: Decodable {
    let value: Int
    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let integer = try? container.decode(Int.self) {
        value = integer
      } else if let integer = Int(try container.decode(String.self)) {
        value = integer
      } else {
        throw Failure.unconfirmed
      }
    }
  }
  private struct ErrorEntry: Decodable {}
  private struct Response: Decodable {
    let data: Payload
    let errors: [ErrorEntry]?
  }

  enum Failure: Error { case unconfirmed }

  /// Only a complete empty response means there was no candidate on this remote. Everything else
  /// that cannot be verified must stop the search, even if another remote gave a good answer.
  static func match(
    _ output: String, platform: Platform, target: GithubRemoteInfo, sources: [GithubRemoteInfo],
    version: (branch: String, head: String)
  ) throws -> Self? {
    let (branch, head) = version
    let response = try JSONDecoder().decode(Response.self, from: Data(output.utf8))
    let project = response.data.target
    let requests = project.requests
    guard response.errors?.isEmpty != false, !requests.pageInfo.hasNextPage,
      project.path.lowercased() == "\(target.owner)/\(target.repo)".lowercased(),
      requests.nodes.count <= 1
    else { throw Failure.unconfirmed }
    guard let node = requests.nodes.first else { return nil }
    let number = node.number.value
    let route = platform == .github ? "pull" : "-/merge_requests"
    guard number > 0, node.state.lowercased() == (platform == .github ? "open" : "opened"),
      node.branch == branch, node.head == head,
      sources.contains(where: {
        $0.host.lowercased() == target.host.lowercased()
          && "\($0.owner)/\($0.repo)".lowercased() == node.source.path.lowercased()
      }),
      let link = URL(string: node.url), link.scheme == "https",
      link.host?.lowercased() == target.host.lowercased(),
      link.user == nil, link.password == nil, link.path == "/\(project.path)/\(route)/\(number)"
    else { throw Failure.unconfirmed }
    return Self(
      platform: platform, host: target.host, target: project.path, source: node.source.path,
      branch: branch, head: head, number: number, url: node.url)
  }
}

nonisolated extension MissionPullRequest {
  enum Status: Equatable {
    case open, closed, merged
    case changed(afterMerge: Bool)
  }

  nonisolated var reference: String { platform == .github ? "PR #\(number)" : "MR !\(number)" }

  func matches(_ remote: GithubRemoteInfo, path: String) -> Bool {
    host.lowercased() == remote.host.lowercased()
      && path.lowercased() == "\(remote.owner)/\(remote.repo)".lowercased()
  }

  func detailQuery(_ remote: GithubRemoteInfo) -> String {
    let owner = escapeGraphQLString(remote.owner)
    let repo = escapeGraphQLString(remote.repo)
    switch platform {
    case .github:
      return """
        query {
          target: repository(owner: "\(owner)", name: "\(repo)") {
            path: nameWithOwner
            request: pullRequest(number: \(number)) {
              number state url branch: headRefName head: headRefOid
              source: headRepository { path: nameWithOwner }
            }
          }
        }
        """
    case .gitlab:
      return """
        query {
          target: project(fullPath: "\(owner)/\(repo)") {
            path: fullPath
            request: mergeRequest(iid: "\(number)") {
              number: iid state url: webUrl branch: sourceBranch head: diffHeadSha
              source: sourceProject { path: fullPath }
            }
          }
        }
        """
    }
  }

  private struct DetailProject: Decodable {
    let path: String
    let request: Node
  }

  private struct DetailPayload: Decodable { let target: DetailProject }
  private struct Detail: Decodable {
    let errors: [ErrorEntry]?
    let data: DetailPayload
  }

  func status(in output: String) throws -> Status {
    let response = try JSONDecoder().decode(Detail.self, from: Data(output.utf8))
    let project = response.data.target
    let item = project.request
    guard response.errors?.isEmpty != false, project.path == target, item.number.value == number,
      item.url == url, item.source.path == source
    else { throw Failure.unconfirmed }
    guard item.branch == branch, item.head == head else {
      return .changed(afterMerge: item.state.lowercased() == "merged")
    }
    switch item.state.lowercased() {
    case "merged": return .merged
    case "closed": return .closed
    case "open" where platform == .github, "opened" where platform == .gitlab: return .open
    default: throw Failure.unconfirmed
    }
  }
}
