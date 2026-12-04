import Foundation
import Testing

@testable import ProwlMirror_iOS

/// The projects of one Mac for the management page and the first steps (docs-ai 099 D3).
@MainActor
struct MirrorHostProjectsTests {
  @Test func theListHasOneRowForEachProjectRoot() async throws {
    // An older Host sends `items` only. Two worktrees of one repository are one project, a
    // worktree with two panes counts once, and a remote (SSH) project at the path of a
    // project on the Mac is another project. Two host profiles with one label are two
    // hosts; two worktrees of one host are one project.
    let listing = #"""
      {"ok":true,"data":{"items":[
        {"pane":{"id":"A1"},"worktree":{"id":"/p/Prowl/","name":"main","path":"/p/Prowl/","root_path":"/p/Prowl/"}},
        {"pane":{"id":"A2"},"worktree":{"id":"/p/Prowl/","name":"main","path":"/p/Prowl/","root_path":"/p/Prowl/"}},
        {"pane":{"id":"A3"},"worktree":{"id":"/p/Prowl-m/","name":"mirror","path":"/p/Prowl-m/","root_path":"/p/Prowl/"}},
        {"pane":{"id":"A4"},"worktree":{"id":"/q/Notes","name":"Notes","path":"/q/Notes","root_path":"/q/Notes"}},
        {"pane":{"id":"A5"},"worktree":{"id":"ssh1:/p/Prowl","name":"main","path":"/p/Prowl","root_path":"/p/Prowl",
          "host":{"profile_id":"h1","label":"build-box"}}},
        {"pane":{"id":"A6"},"worktree":{"id":"ssh1:/p/Prowl-m","name":"m","path":"/p/Prowl-m","root_path":"/p/Prowl",
          "host":{"profile_id":"h1","label":"build-box"}}},
        {"pane":{"id":"A7"},"worktree":{"id":"ssh2:/p/Prowl","name":"main","path":"/p/Prowl","root_path":"/p/Prowl",
          "host":{"profile_id":"h2","label":"build-box"}}}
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
        .init(root: "/p/Prowl", name: "Prowl", host: .init(id: "h1", label: "build-box"), worktreeCount: 2),
        .init(root: "/p/Prowl", name: "Prowl", host: .init(id: "h2", label: "build-box"), worktreeCount: 1),
      ])
    #expect(Set(model.projects.map(\.id)).count == 4)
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

  /// The person solved the problem on the Mac and reads the list again: the project is
  /// there, so the message about it goes. A remote project at the same path is not it.
  @Test func theReasonGoesWhenALaterListHasTheProjectOnTheMac() async throws {
    let mac = ListingMac()
    let model = MirrorHostProjectsModel(channel: mac.channel)
    await model.finish(.init(worktreeID: nil, root: "/Projects/Broken/", name: "Broken", problem: "No access."))
    #expect(model.problem != nil)

    mac.worktrees = #"""
      {"id":"ssh:/Projects/Broken","name":"main","path":"/Projects/Broken","root_path":"/Projects/Broken",
        "host":{"profile_id":"h1","label":"build-box"}}
      """#
    await model.load()
    #expect(model.projects.count == 1)
    #expect(model.problem != nil)

    mac.worktrees = #"""
      {"id":"/Projects/Broken","name":"main","path":"/Projects/Broken","root_path":"/Projects/Broken"}
      """#
    await model.load()
    #expect(model.projects.map(\.name) == ["Broken"])
    #expect(model.problem == nil)
  }
}

/// A Mac whose `list` reports the worktrees that the test sets, as JSON objects.
@MainActor
private final class ListingMac {
  var worktrees = ""

  var channel: MirrorSetupChannel {
    MirrorSetupChannel(
      send: { [self] _, _, _ in
        let listing = #"{"ok":true,"data":{"items":[],"worktrees":[\#(worktrees)]}}"#
        return try JSONDecoder().decode(MirrorJSON.self, from: Data(listing.utf8))
      },
      reconnect: { true })
  }
}
