import Foundation
import Testing

@testable import ProwlMirror_iOS

/// The projects of one Mac for the management page and the first steps (docs-ai 099 D3).
@MainActor
struct MirrorHostProjectsTests {
  @Test func theListHasOneRowForEachProjectRoot() async throws {
    // An older Host sends `items` only. Two worktrees of one repository are one project, a
    // worktree with two panes counts once, and a remote (SSH) project at the path of a
    // project on the Mac is another project.
    let listing = #"""
      {"ok":true,"data":{"items":[
        {"pane":{"id":"A1"},"worktree":{"id":"/p/Prowl/","name":"main","path":"/p/Prowl/","root_path":"/p/Prowl/"}},
        {"pane":{"id":"A2"},"worktree":{"id":"/p/Prowl/","name":"main","path":"/p/Prowl/","root_path":"/p/Prowl/"}},
        {"pane":{"id":"A3"},"worktree":{"id":"/p/Prowl-m/","name":"mirror","path":"/p/Prowl-m/","root_path":"/p/Prowl/"}},
        {"pane":{"id":"A4"},"worktree":{"id":"/q/Notes","name":"Notes","path":"/q/Notes","root_path":"/q/Notes"}},
        {"pane":{"id":"A5"},"worktree":{"id":"ssh:/p/Prowl","name":"main","path":"/p/Prowl","root_path":"/p/Prowl",
          "host":{"label":"build-box"}}}
      ]}}
      """#
    let json = try JSONDecoder().decode(MirrorJSON.self, from: Data(listing.utf8))
    let model = MirrorHostProjectsModel(channel: MirrorSetupChannel(send: { _, _, _ in json }, reconnect: { true }))
    #expect(model.loadState == .loading)
    #expect(!model.hasNoProject)

    await model.load()

    #expect(model.loadState == .loaded)
    #expect(
      model.projects == [
        .init(root: "/p/Prowl", name: "Prowl", worktreeCount: 2),
        .init(root: "/q/Notes", name: "Notes", worktreeCount: 1),
        .init(root: "/p/Prowl", name: "Prowl", host: "build-box", worktreeCount: 1),
      ])
    // Add Project browses the Mac: the remote project is not a start point.
    #expect(model.rootsOnTheMac == ["/p/Prowl", "/q/Notes"])
  }

  @Test func aMacWithoutAProjectSaysSoOnlyAfterALoad() async throws {
    let mac = FakeProjectMac()
    mac.store = MirrorDemoProjectStore(home: "/Users/me", folders: [], projects: [])
    let model = MirrorHostProjectsModel(channel: mac.channel)
    #expect(!model.hasNoProject)

    await model.load()

    #expect(model.hasNoProject)
  }

  @Test func aFailedLoadIsNotAMacWithoutProjects() async throws {
    let mac = FakeProjectMac()
    mac.store = MirrorDemoProjectStore(home: "/Users/me", folders: [], projects: [])
    mac.dropRequests = 1
    let model = MirrorHostProjectsModel(channel: mac.channel)

    await model.load()

    guard case .failed = model.loadState else {
      Issue.record("Expected a failed load")
      return
    }
    #expect(!model.hasNoProject)

    await model.load()
    #expect(model.hasNoProject)
  }

  @Test func aProjectFromAddProjectIsInTheListAfterTheSheetCloses() async throws {
    let mac = FakeProjectMac()
    let model = MirrorHostProjectsModel(channel: mac.channel)
    await model.load()
    #expect(model.projects.map(\.name) == ["Prowl"])
    let sheet = MirrorAddProjectModel(knownRoots: model.rootsOnTheMac, channel: model.channel)
    await sheet.resolve("/Projects/Kingfisher")
    let added = try #require(await sheet.add())

    await model.finish(added)

    #expect(model.projects.map(\.name) == ["Prowl", "Kingfisher"])
    #expect(model.problem == nil)
  }

  /// The Mac stored the project and could not open it, so `list` does not have it. The
  /// screen keeps the reason: the list alone would look as if the add did nothing.
  @Test func aProjectThatTheMacCouldNotOpenLeavesItsReasonOnScreen() async throws {
    let mac = FakeProjectMac()
    mac.store = MirrorDemoProjectStore(home: "/Users/me", folders: [], projects: [])
    let model = MirrorHostProjectsModel(channel: mac.channel)
    await model.load()

    await model.finish(.init(worktreeID: nil, root: "/Projects/Broken", name: "Broken", problem: "No access."))

    #expect(model.hasNoProject)
    #expect(model.problem == "Prowl on the Mac added “Broken”, but could not open it: No access.")

    // A later add that the Mac opened removes the message.
    await model.finish(.init(worktreeID: nil, root: "/Projects/Broken", name: "Broken"))
    #expect(model.problem == nil)
  }
}
