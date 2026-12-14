import Foundation

@testable import Prowl

nonisolated extension GitExecutable {
  static let testExecutable = GitExecutable(url: URL(fileURLWithPath: "/usr/bin/git"), searchPath: "/usr/bin:/bin")

  // Make resolves Git once. Real repositories run many short commands, so
  // give their scripts the same executable and avoid the system shim.
  static let xcodeGit: GitExecutable? = {
    let environment = ProcessInfo.processInfo.environment
    guard let path = environment["PROWL_TEST_GIT"], path.hasPrefix("/"),
      FileManager.default.isExecutableFile(atPath: path)
    else { return nil }
    let url = URL(filePath: path)
    let directory = url.deletingLastPathComponent().path(percentEncoded: false)
    return GitExecutable(url: url, searchPath: directory + ":" + (environment["PATH"] ?? "/usr/bin:/bin"))
  }()
}

/// Run real Git for fixture setup without user hooks, signing or config.
@discardableResult
nonisolated func runFixtureGit(_ arguments: [String], in directory: URL? = nil) throws -> String {
  let process = Process()
  process.executableURL = (GitExecutable.xcodeGit ?? .testExecutable).url
  process.currentDirectoryURL = directory
  process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
  var environment = ProcessInfo.processInfo.environment
  environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
  environment["GIT_CONFIG_NOSYSTEM"] = "1"
  process.environment = environment
  let pipe = Pipe()
  process.standardOutput = pipe
  process.standardError = pipe
  // Avoid one run-loop wait per command and drain output before waiting for exit.
  let exited = DispatchSemaphore(value: 0)
  process.terminationHandler = { _ in exited.signal() }
  try process.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  exited.wait()
  guard let output = String(data: data, encoding: .utf8) else {
    throw CocoaError(.fileReadInapplicableStringEncoding)
  }
  guard process.terminationStatus == 0 else {
    throw NSError(
      domain: "GitFixture", code: Int(process.terminationStatus),
      userInfo: [NSLocalizedDescriptionKey: "git \(arguments): \(output)"])
  }
  return output
}
