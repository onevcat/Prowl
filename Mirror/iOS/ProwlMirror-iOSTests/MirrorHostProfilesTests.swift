import Foundation
import Testing

@testable import ProwlMirror_iOS

/// The Agent Profiles of one Mac for the management page and the first steps (docs-ai 099 D3).
@MainActor
struct MirrorHostProfilesTests {
  @Test func theListLoadsTheProfilesOfTheMac() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    #expect(model.loadState == .loading)
    #expect(!model.hasNoUsableProfile)

    await model.load()

    #expect(model.loadState == .loaded)
    #expect(model.profiles.map(\.name) == ["Codex"])
    #expect(!model.hasNoUsableProfile)
    // The list asks for the Profiles only: the editor asks for the agents when it opens.
    #expect(!mac.sent.contains { $0.command == .profilesRuntimes(.init()) })
  }

  @Test func aMacWithoutAnyProfileSaysSoOnlyAfterALoad() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(profiles: [])
    let model = MirrorHostProfilesModel(channel: mac.channel)

    await model.load()

    #expect(model.hasNoUsableProfile)
  }

  @Test func aFailedLoadIsNotAMacWithoutProfiles() async throws {
    let mac = FakeMac()
    mac.dropRequests = 1
    let model = MirrorHostProfilesModel(channel: mac.channel)

    await model.load()

    guard case .failed = model.loadState else {
      Issue.record("Expected a failed load")
      return
    }
    #expect(!model.hasNoUsableProfile)

    await model.load()
    #expect(model.loadState == .loaded)
  }

  /// A Profile that the editor saved is in the list after the next load, which the page
  /// runs when the sheet closes.
  @Test func aProfileSavedInTheEditorIsListedAfterALoad() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(profiles: [])
    let model = MirrorHostProfilesModel(channel: mac.channel)
    await model.load()
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: model.profiles, channel: mac.channel)
    await editor.load()
    // Nothing is stored while the sheet is open: Cancel leaves the Mac as it was.
    #expect(mac.store.profiles.isEmpty)

    editor.runtimeID = "claude"
    let saved = try #require(await editor.save())
    await model.load()

    #expect(model.profiles.map(\.id) == [saved.id])
    #expect(!model.hasNoUsableProfile)
  }
}
