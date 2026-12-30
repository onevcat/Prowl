import ComposableArchitecture
import ConcurrencyExtras
import Foundation
import Testing

@testable import Prowl

extension DependencyValues {
  mutating func useCleanArchive() {
    uuid = .incrementing
    gitClient.archiveRevision = { .init(head: "abc", branch: $0.name) }
    gitClient.githubRemoteInfos = { _ in [] }
    gitClient.removalRisks = { _, _ in [] }
  }
}

@MainActor
struct ArchiveInspectionTests {
  nonisolated enum Answer: CaseIterable { case merged, otherBranch, laterHead, open, missing, unavailable, disabled }

  private func check(fetches: Bool, legacy: Bool) -> ArchiveInspection {
    let tree = Worktree(
      id: "/topic", name: "topic", detail: "", workingDirectory: URL(filePath: "/topic"),
      repositoryRootURL: URL(filePath: "/main"))
    return ArchiveInspection(
      id: UUID(), target: .init(worktreeID: tree.id, repositoryID: "/main"),
      archive: .init(
        id: tree.id, archivedAt: .distantPast,
        identity: legacy ? nil : .init(tree, revision: .init(head: "abc", branch: tree.name))),
      tree: tree, period: .oneDay, created: nil, fetchesPullRequests: fetches, account: nil)
  }

  @Test(arguments: Answer.allCases, [false, true])
  func onlyTheMergedHeadOfTheCurrentBranchCounts(_ answer: Answer, legacy: Bool) async {
    let check = check(fetches: answer != .disabled, legacy: legacy)
    var git = GitClientDependency.testValue
    git.githubRemoteInfos = { _ in [.init(host: "github.com", owner: "org", repo: "app")] }
    git.archiveRevision = { .init(head: "abc", branch: $0.name) }
    git.removalRisks = { _, head in
      #expect(head == (answer == .merged ? "abc" : nil))
      return head == nil ? [.init(submodulePath: nil, kind: .unpushedCommits(1))] : []
    }
    var client = GithubCLIClient.testValue
    let requests = LockIsolated(0)
    client.batchPullRequests = { _, _, _, names, _, _ in
      requests.withValue { $0 += 1 }
      #expect(names == ["topic"])
      if answer == .unavailable { throw GithubCLIError.unavailable }
      if answer == .missing { return [:] }
      return [
        "topic": GithubPullRequest(
          number: 1, title: "A change", state: answer == .open ? "OPEN" : "MERGED",
          additions: 0, deletions: 0, isDraft: false, reviewDecision: nil, mergeable: nil,
          mergeStateStatus: nil, updatedAt: nil, url: "https://github.com/org/app/pull/1",
          headRefName: answer == .otherBranch ? "other" : "topic", baseRefName: "main", commitsCount: 1,
          authorLogin: "dev", statusCheckRollup: nil, headRefOid: answer == .laterHead ? "def" : "abc")
      ]
    }
    let hold = await check.inspect(git: git, client: client)
    #expect(hold == (answer == .merged ? .safe(onBranch: true) : .keep(.unpushed)))
    #expect(requests.value == (answer == .disabled ? 0 : 1))
  }

  @Test func aChangeDuringTheRiskCheckInvalidatesTheResult() async {
    let check = check(fetches: false, legacy: true)
    let head = LockIsolated("abc")
    var git = GitClientDependency.testValue
    git.archiveRevision = { .init(head: head.value, branch: $0.name) }
    git.removalRisks = { _, _ in
      head.setValue("def")
      return []
    }
    let result = await check.inspect(git: git, client: .testValue)
    #expect(result == .keep(.replaced))
  }

  @Test func aLegacyDetachedCheckoutNeverUsesTheFolderNameAsABranch() async {
    let check = check(fetches: true, legacy: true)
    var git = GitClientDependency.testValue
    git.archiveRevision = { _ in .init(head: "abc", branch: nil) }
    git.githubRemoteInfos = { _ in
      Issue.record("A detached checkout has no branch to look up")
      return []
    }
    git.removalRisks = { _, merged in
      #expect(merged == nil)
      return []
    }
    let result = await check.inspect(git: git, client: .testValue)
    #expect(result == .safe(onBranch: false))
  }

  @Test func olderArchivesHaveNoIdentity() throws {
    let data = Data(#"{"id":"old","archivedAt":0}"#.utf8)
    let archive = try JSONDecoder().decode(ArchivedWorktree.self, from: data)
    #expect(archive.identity == nil)
  }
}
