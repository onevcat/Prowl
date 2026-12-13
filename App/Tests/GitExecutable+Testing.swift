import Foundation

@testable import Prowl

nonisolated extension GitExecutable {
  static let testExecutable = GitExecutable(url: URL(fileURLWithPath: "/usr/bin/git"), searchPath: "/usr/bin:/bin")
}
