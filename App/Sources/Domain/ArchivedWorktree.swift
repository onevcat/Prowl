import Foundation

nonisolated struct ArchivedWorktree: Codable, Equatable, Sendable, Identifiable {
  let id: Worktree.ID
  let archivedAt: Date
  /// Absent only on archives saved before worktree identity was recorded.
  var identity: Identity?

  nonisolated enum Checkout: Codable, Equatable, Sendable {
    case branch(String)
    case detached(String)

    init(_ revision: GitClient.ArchiveRevision) {
      self = revision.branch.map(Self.branch) ?? .detached(revision.head)
    }
  }

  nonisolated struct Identity: Codable, Equatable, Sendable {
    let root: String
    let checkout: Checkout?
    let created: Date?
    let mergedHead: String?

    init(
      _ worktree: Worktree, revision: GitClient.ArchiveRevision? = nil, merged: GithubPullRequest? = nil,
      verifiedHead: String? = nil
    ) {
      root = worktree.repositoryLocation.path
      checkout = revision.map(Checkout.init)
      created = Self.creationDate(worktree)
      if let verifiedHead, revision?.branch == worktree.name, revision?.head == verifiedHead {
        mergedHead = verifiedHead
      } else if let branch = revision?.branch, let merged, merged.state == "MERGED", merged.headRefName == branch,
        merged.headRefOid == revision?.head
      {
        mergedHead = merged.headRefOid
      } else {
        mergedHead = nil
      }
    }

    static func creationDate(_ worktree: Worktree) -> Date? {
      guard var url = worktree.localURL else { return nil }
      url.removeAllCachedResourceValues()
      return try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
    }

    func matches(_ worktree: Worktree) -> Bool {
      root == worktree.repositoryLocation.path
        && created != nil && created == Self.creationDate(worktree)
    }
  }
}
