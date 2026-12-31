import ComposableArchitecture
import ConcurrencyExtras
import Foundation
import Testing

@testable import Prowl

@MainActor
struct BlockedMergeTests {
  nonisolated enum Change: CaseIterable {
    case none, open, fork, changedHead, changedBranch, noResponse, wrongTarget, wrongNumber, partial
    case switched, detached, extraCommit, dirty, submodule, remoteChanged, movedWhileChecking
  }

  @Test(arguments: Change.allCases, [false, true])
  func onlyTheOriginalMergeAndCheckoutAreSafe(_ change: Change, gitlab: Bool) async {
    let host = gitlab ? "gitlab.com" : "github.com"
    let tree = Worktree(
      id: "/topic", name: "topic", detail: "", workingDirectory: URL(filePath: "/topic"),
      repositoryRootURL: URL(filePath: "/main"))
    let identity = MissionWorktree(id: tree.id, path: tree.id, root: "/main", branch: tree.name, created: Date())
    let route = gitlab ? "-/merge_requests" : "pull"
    let merge = BlockedMerge(tree: identity, number: 72, url: "https://\(host)/org/app/\(route)/72", head: "abc")
    let check = BlockedMergeCheck(
      release: ReleasedMerge(evidence: merge, sequence: 1), tree: tree, repository: "/main", action: .archive,
      account: nil)
    var git = GitClientDependency.testValue
    let versions = LockIsolated(0)
    git.archiveRevision = { worktree in
      let reads = versions.withValue {
        $0 += 1
        return $0
      }
      if change == .detached { return .init(head: "abc", branch: nil) }
      let advanced = change == .extraCommit || (change == .movedWhileChecking && reads > 1)
      return .init(head: advanced ? "def" : "abc", branch: change == .switched ? "other" : worktree.name)
    }
    let queries = LockIsolated(0)
    git.githubRemoteInfos = { _ in
      if change == .remoteChanged && queries.value > 0 { return [] }
      return [.init(host: host, owner: "org", repo: "app"), .init(host: host, owner: "fork", repo: "app")]
    }
    git.removalRisks = { _, head in
      #expect(head == "abc")
      if change == .dirty { return [.init(submodulePath: nil, kind: .uncommittedFiles(1))] }
      if change == .submodule { return [.init(submodulePath: "lib", kind: .unpushedCommits(1))] }
      return []
    }
    var client = GithubCLIClient.testValue
    client.reportQuery = { actual, query, _ in
      queries.withValue { $0 += 1 }
      #expect(host == actual)
      #expect(query.contains(gitlab ? #"mergeRequest(iid: "72")"# : "pullRequest(number: 72)"))
      if change == .noResponse { throw GithubCLIError.unavailable }
      let state = change == .open ? "open" : "merged"
      let source = change == .fork ? "unrelated/app" : "fork/app"
      let target = change == .wrongTarget ? "wrong/app" : "org/app"
      let branch = change == .changedBranch ? "other" : "topic"
      let head = change == .changedHead ? "def" : "abc"
      let errors = change == .partial ? "[{}]" : "[]"
      return """
        {"errors":\(errors),"data":{"target":{"path":"\(target)","request":{
        "number":"\(change == .wrongNumber ? 71 : 72)","state":"\(state)","url":"\(merge.url)",
        "branch":"\(branch)","head":"\(head)","source":{"path":"\(source)"}}}}}
        """
    }
    let hosts = GitlabHosts(gitlab ? [GitlabHost(host: host)] : [])
    await GitlabHosts.$current.withValue(hosts) {
      let safe = await check.inspect(git: git, client: client)
      #expect(safe == (change == .none))
    }
  }
}
