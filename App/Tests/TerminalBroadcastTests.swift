import AppKit
import GhosttyKit
import Testing

@testable import Prowl

@MainActor
struct TerminalBroadcastTests {
  @Test func onlyThePersonCanSubmitAnotherPanesDraft() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let runtime = GhosttyRuntime(configSource: .file(path: "/dev/null"))
    func pane() -> GhosttySurfaceView {
      GhosttySurfaceView(
        runtime: runtime, workingDirectory: home, context: GHOSTTY_SURFACE_CONTEXT_TAB,
        environment: ["HOME": home.path, "ZDOTDIR": home.path], command: "/bin/cat")
    }
    let primary = pane()
    let follower = pane()
    defer {
      primary.closeSurface()
      follower.closeSurface()
    }
    try #require(primary.surface != nil && follower.surface != nil)
    follower.insertCommittedTextForBroadcast("unfinished")
    try #require(follower.localDraft.mayExist)
    var sent: [MirroredTerminalKey] = []
    primary.onMirroredKey = { sent.append($0) }
    func deliver() {
      for key in sent { _ = follower.applyMirroredKeyForBroadcast(key) }
      sent.removeAll()
    }

    try #require(primary.submitLine(origin: .automated))
    #expect(sent.isEmpty)
    deliver()
    #expect(follower.localDraft.mayExist)
    #expect(follower.localDraft.returns == 0)

    try #require(primary.submitLine(origin: .interactive))
    #expect(sent.map(\.kind) == [.enter])
    deliver()
    #expect(follower.localDraft.returns == 1)
    #expect(follower.localDraft.lastReturnHadText)
    #expect(!follower.localDraft.mayExist)
  }
}
