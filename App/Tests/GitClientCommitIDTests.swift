import Foundation
import Testing

@testable import Prowl

/// `commitID(of:for:)` must work with the Git of a remote host, which can be older than 2.30.
/// Before 2.30, `rev-parse` does not know `--end-of-options` and exits 1 for each ref.
struct GitClientCommitIDTests {
  private let repoRoot = URL(fileURLWithPath: "/tmp/repo")

  @Test func aRefGoesToRevParseWithoutEndOfOptions() async throws {
    let store = ShellCallStore()
    let client = makeClient(store: store) { _ in
      ShellOutput(stdout: "0123456789abcdef0123456789abcdef01234567\n", stderr: "", exitCode: 0)
    }

    let commit = try await client.commitID(of: "origin/main", for: repoRoot)

    #expect(commit == "0123456789abcdef0123456789abcdef01234567")
    // The shell gets `/usr/bin/env`, the environment and the path of git before them.
    let calls = await store.calls
    #expect(calls.count == 1)
    #expect(calls.first?.suffix(6) == ["-C", "/tmp/repo", "rev-parse", "--verify", "--quiet", "origin/main^{commit}"])
    #expect(calls.first?.contains("--end-of-options") == false)
  }

  /// With `--quiet`, exit code 1 is the answer that the ref names no commit.
  @Test func exitCodeOneIsARefWithoutACommit() async throws {
    let store = ShellCallStore()
    let client = makeClient(store: store) { _ in
      throw ShellClientError(command: "git rev-parse", stdout: "", stderr: "", exitCode: 1)
    }

    #expect(try await client.commitID(of: "origin/gone", for: repoRoot) == nil)
    #expect(await store.calls.count == 1)
  }

  @Test func anotherExitCodeIsAnError() async {
    let client = makeClient(store: ShellCallStore()) { _ in
      throw ShellClientError(command: "git rev-parse", stdout: "", stderr: "fatal: not a git repository", exitCode: 128)
    }

    await #expect(throws: GitClientError.self) {
      try await client.commitID(of: "HEAD", for: repoRoot)
    }
  }

  /// No branch or tag name starts with `-`. Git would read such a ref as an option, so it
  /// names no commit, and git does not run.
  @Test(arguments: ["-h", "--detach", "-"])
  func aRefThatStartsWithADashNamesNoCommit(_ ref: String) async throws {
    let store = ShellCallStore()
    let client = makeClient(store: store) { _ in
      ShellOutput(stdout: "0123456789abcdef0123456789abcdef01234567\n", stderr: "", exitCode: 0)
    }

    #expect(try await client.commitID(of: ref, for: repoRoot) == nil)
    #expect(await store.calls.isEmpty)
  }

  private func makeClient(
    store: ShellCallStore,
    answer: @escaping @Sendable ([String]) throws -> ShellOutput
  ) -> GitClient {
    let shell = ShellClient(
      run: { _, arguments, _ in
        await store.record(arguments)
        return try answer(arguments)
      },
      runLoginImpl: { _, _, _, _ in ShellOutput(stdout: "", stderr: "", exitCode: 0) }
    )
    return GitClient(shell: shell, resolveGit: { _ in .testExecutable })
  }
}
