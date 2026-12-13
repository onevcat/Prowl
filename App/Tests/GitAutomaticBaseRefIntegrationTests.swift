import Foundation
import Testing

@testable import Prowl

struct GitAutomaticBaseRefIntegrationTests {
  @Test func fallsBackToLocalHeadForBareRepo() async throws {
    let tempRoot = URL(filePath: "/tmp", directoryHint: .isDirectory)
    let id = UUID().uuidString
    let bareURL = tempRoot.appending(
      path: "prowl-bare-\(id).git",
      directoryHint: URL.DirectoryHint.isDirectory
    )
    let workURL = tempRoot.appending(
      path: "prowl-work-\(id)",
      directoryHint: URL.DirectoryHint.isDirectory
    )
    defer {
      try? FileManager.default.removeItem(at: bareURL)
      try? FileManager.default.removeItem(at: workURL)
    }

    try runFixtureGit(["init", workURL.path(percentEncoded: false)])
    try runFixtureGit(["-C", workURL.path(percentEncoded: false), "config", "user.email", "test@example.com"])
    try runFixtureGit(["-C", workURL.path(percentEncoded: false), "config", "user.name", "Test User"])

    let readmeURL = workURL.appending(path: "README.md")
    try "hello".write(to: readmeURL, atomically: true, encoding: .utf8)
    try runFixtureGit(["-C", workURL.path(percentEncoded: false), "add", "README.md"])
    try runFixtureGit(["-C", workURL.path(percentEncoded: false), "commit", "-m", "init"])
    try runFixtureGit(["-C", workURL.path(percentEncoded: false), "branch", "-M", "main"])

    try runFixtureGit(["init", "--bare", bareURL.path(percentEncoded: false)])
    try runFixtureGit([
      "-C", workURL.path(percentEncoded: false),
      "remote", "add", "origin", bareURL.path(percentEncoded: false),
    ])
    try runFixtureGit(["-C", workURL.path(percentEncoded: false), "push", "-u", "origin", "main"])
    try runFixtureGit(["--git-dir", bareURL.path(percentEncoded: false), "symbolic-ref", "HEAD", "refs/heads/main"])

    let baseRef = await GitClient.local.automaticWorktreeBaseRef(for: bareURL)
    #expect(baseRef == "main")
  }
}
