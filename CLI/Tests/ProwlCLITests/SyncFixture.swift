import Foundation
import ProwlCLIShared
import XCTest

/// A data root, Git config and bare remotes in a temporary folder for config sync tests.
final class SyncFixture: @unchecked Sendable {
  // Use the same real Git for fixture setup and sync. Make resolves the Xcode
  // executable once so each short command can bypass the /usr/bin/git shim.
  private static let gitPath = [
    ProcessInfo.processInfo.environment["PROWL_TEST_GIT"], "/opt/homebrew/bin/git", "/usr/local/bin/git",
  ].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"

  let base: URL
  let paths: ConfigSyncPaths
  let gitConfig: URL
  let trashed = TrashLog()

  final class TrashLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var value: [URL] { lock.withLock { urls } }
    func append(_ url: URL) { lock.withLock { urls.append(url) } }
  }

  init() throws {
    base = FileManager.default.temporaryDirectory
      .appending(path: "prowl-sync-\(UUID().uuidString)", directoryHint: .isDirectory)
      .resolvingSymlinksInPath()
    paths = ConfigSyncPaths(root: base.appending(path: "root", directoryHint: .isDirectory))
    gitConfig = base.appending(path: "gitconfig")
    try FileManager.default.createDirectory(at: base.appending(path: "home"), withIntermediateDirectories: true)
    try "[user]\n\tname = Test\n\temail = test@example.com\n[init]\n\tdefaultBranch = main\n".write(
      to: gitConfig, atomically: true, encoding: .utf8)
  }

  func remove() {
    try? setRootWritable(true)
    try? FileManager.default.removeItem(at: base)
  }

  var environment: [String: String] {
    [
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
      "HOME": base.appending(path: "home").path(percentEncoded: false),
      "GIT_CONFIG_GLOBAL": gitConfig.path(percentEncoded: false),
      "GIT_CONFIG_NOSYSTEM": "1",
    ]
  }

  /// A second data root next to the first one: another Mac.
  func otherMac(_ name: String = "mac2") -> ConfigSyncPaths {
    ConfigSyncPaths(root: base.appending(path: name, directoryHint: .isDirectory))
  }

  func sync(
    paths: ConfigSyncPaths? = nil, extraEnvironment: [String: String] = [:], ghPath: String? = nil,
    networkTimeout: TimeInterval = 120
  ) -> ConfigSync {
    let paths = paths ?? self.paths
    let environment = environment.merging(extraEnvironment) { $1 }
    let trashed = trashed
    var shell = ConfigSyncShell(gitPath: Self.gitPath, ghPath: ghPath, baseEnvironment: environment)
    shell.networkTimeout = networkTimeout
    return ConfigSync(
      paths: paths, shell: shell,
      trash: { url in
        trashed.append(url)
        try FileManager.default.removeItem(at: url)
      })
  }

  var configLinkPath: String { String(paths.config.path(percentEncoded: false).dropLast()) }

  // MARK: - Files

  func writeProfile(_ name: String, in config: URL? = nil) throws {
    let folder = (config ?? paths.config).appending(path: "profiles/\(name)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "{\"name\":\"\(name)\"}\n".write(to: folder.appending(path: "profile.json"), atomically: true, encoding: .utf8)
  }

  func profileExists(_ name: String) -> Bool {
    exists("profiles/\(name)/profile.json")
  }

  func exists(_ relative: String) -> Bool {
    FileManager.default.fileExists(atPath: paths.config.appending(path: relative).path(percentEncoded: false))
  }

  func exclude() throws -> String {
    try String(contentsOf: paths.config.appending(path: ".git/info/exclude"), encoding: .utf8)
  }

  func setRootWritable(_ writable: Bool) throws {
    try FileManager.default.setAttributes(
      [.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: paths.root.path(percentEncoded: false))
  }

  // MARK: - Git

  @discardableResult
  func run(_ arguments: [String], in directory: URL) throws -> String {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = URL(filePath: Self.gitPath)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    exited.wait()
    guard process.terminationStatus == 0 else {
      throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "git \(arguments)"])
    }
    return String(decoding: data, as: UTF8.self)
  }

  func output(_ arguments: [String], in directory: URL) throws -> [String] {
    try run(arguments, in: directory).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
  }

  func bareRemote(_ name: String) throws -> URL {
    let url = base.appending(path: "remotes/\(name).git", directoryHint: .notDirectory)
    try run(["init", "-q", "--bare", "-b", "main", url.path(percentEncoded: false)], in: base)
    return url
  }

  /// A bare remote with one commit of `profiles` on `branch`, which is also its default branch.
  func populatedRemote(
    _ name: String, profiles: [String], branch: String = "main", prepare: (URL) throws -> Void = { _ in }
  ) throws -> URL {
    let remote = try bareRemote(name)
    let seed = base.appending(path: "seeds/\(name)", directoryHint: .isDirectory)
    try run(["init", "-q", "-b", branch], in: seed)
    for profile in profiles { try writeProfile(profile, in: seed) }
    try prepare(seed)
    try run(["add", "-A"], in: seed)
    try run(["commit", "-qm", "seed"], in: seed)
    try run(["push", "-q", remote.path(percentEncoded: false), "\(branch):\(branch)"], in: seed)
    try run(["symbolic-ref", "HEAD", "refs/heads/\(branch)"], in: remote)
    return remote
  }

  func remoteBranches(_ remote: URL) throws -> [String] {
    try output(["for-each-ref", "--format=%(refname:short)", "refs/heads"], in: remote)
  }

  // MARK: - gh

  private var ghLogURL: URL { base.appending(path: "gh.log") }

  /// A fake `gh` that knows one repository. With `existsAfterCreate`, the repository appears only
  /// after `gh repo create`.
  func fakeGH(
    repositoryURL: String, visibility: String, existsAfterCreate: Bool = false, onCreate: String = ""
  ) throws -> String {
    let script = base.appending(path: "bin/gh")
    let created = base.appending(path: "gh.created").path(percentEncoded: false)
    try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
    let text = """
      #!/bin/sh
      echo "$1 $2" >> '\(ghLogURL.path(percentEncoded: false))'
      case "$1 $2" in
        "repo view")
          if [ "\(existsAfterCreate ? 0 : 1)" = 1 ] || [ -f '\(created)' ]; then
            echo '{"url":"\(repositoryURL)","sshUrl":"\(repositoryURL).git","visibility":"\(visibility)"}'
          else
            echo 'GraphQL: Could not resolve to a Repository with the name' >&2
            exit 1
          fi ;;
        "repo create") touch '\(created)'; \(onCreate) ;;
        "config get") echo https ;;
      esac
      """
    try text.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path(percentEncoded: false))
    return script.path(percentEncoded: false)
  }

  func ghLog() throws -> [String] {
    guard FileManager.default.fileExists(atPath: ghLogURL.path(percentEncoded: false)) else { return [] }
    return try String(contentsOf: ghLogURL, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
  }
}
