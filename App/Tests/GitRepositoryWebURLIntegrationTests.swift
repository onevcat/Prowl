import Foundation
import Testing

@testable import Prowl

struct GitRepositoryWebURLIntegrationTests {
  @Test func returnsNilWhenRepositoryHasNoRemote() async throws {
    let repoURL = try makeTemporaryRepo(namePrefix: "prowl-weburl-no-remote")
    defer { try? FileManager.default.removeItem(at: repoURL) }

    let url = await GitClient.local.repositoryWebURL(for: repoURL)

    #expect(url == nil)
  }

  @Test func returnsNilWhenRemoteCannotBeParsed() async throws {
    let repoURL = try makeTemporaryRepo(namePrefix: "prowl-weburl-unparseable")
    defer { try? FileManager.default.removeItem(at: repoURL) }

    try runFixtureGit([
      "-C", repoURL.path(percentEncoded: false),
      "remote", "add", "origin", "/tmp/local-only/repo.git",
    ])

    let url = await GitClient.local.repositoryWebURL(for: repoURL)

    #expect(url == nil)
  }

  @Test func preservesCustomPortAndPathPrefixFromRemote() async throws {
    let repoURL = try makeTemporaryRepo(namePrefix: "prowl-weburl-port-prefix")
    defer { try? FileManager.default.removeItem(at: repoURL) }

    try runFixtureGit([
      "-C", repoURL.path(percentEncoded: false),
      "remote", "add", "origin", "ssh://git@git.example.com:8443/scm/platform/repo.git",
    ])

    let url = await GitClient.local.repositoryWebURL(for: repoURL)

    #expect(url == URL(string: "https://git.example.com:8443/scm/platform/repo"))
  }
}

private func makeTemporaryRepo(namePrefix: String) throws -> URL {
  let tempRoot = URL(filePath: "/tmp", directoryHint: .isDirectory)
  let repoURL = tempRoot.appending(
    path: "\(namePrefix)-\(UUID().uuidString)",
    directoryHint: URL.DirectoryHint.isDirectory
  )
  try runFixtureGit(["init", repoURL.path(percentEncoded: false)])
  return repoURL
}
