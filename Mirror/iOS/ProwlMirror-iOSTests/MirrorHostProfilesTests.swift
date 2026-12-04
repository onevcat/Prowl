import Foundation
import Testing

@testable import ProwlMirror_iOS

/// The Agent Profiles of one Mac for the management page and the first steps (docs-ai 099 D3).
@MainActor
struct MirrorHostProfilesTests {
  @Test func anInstalledAgentWithoutAProfileGetsOneWithOneTap() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    #expect(model.loadState == .loading)
    #expect(!model.hasNoUsableProfile)

    await model.load()

    #expect(model.loadState == .loaded)
    #expect(model.profiles.map(\.name) == ["Codex"])
    #expect(!model.hasNoUsableProfile)
    // The Mac has Claude Code and Codex installed, and a Profile for Codex only.
    let missing = model.runtimesWithoutProfile
    #expect(missing.map(\.runtime) == ["claude"])

    let added = try #require(await model.addDefaultProfile(for: missing[0]))

    #expect(added.name == "Claude Code")
    #expect(added.runtime == "claude")
    #expect(model.profiles.map(\.name) == ["Codex", "Claude Code"])
    #expect(model.runtimesWithoutProfile.isEmpty)
    #expect(model.error == nil)
    guard case .profilesAdd(let input) = try #require(mac.sent.first { if case .profilesAdd = $0.command { true } else { false } }).command
    else { return }
    #expect(input == .init(id: added.id, name: "Claude Code", runtime: "claude"))
  }

  @Test func aMacWithoutAnyProfileSaysSoOnlyAfterALoad() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(profiles: [])
    let model = MirrorHostProfilesModel(channel: mac.channel)

    await model.load()

    #expect(model.hasNoUsableProfile)
    #expect(model.runtimesWithoutProfile.map(\.runtime) == ["claude", "codex"])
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
    #expect(model.runtimesWithoutProfile.isEmpty)

    await model.load()
    #expect(model.loadState == .loaded)
  }

  @Test func anAddThatTheMacDoesNotConfirmLeavesTheListAsTheMacHasIt() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    await model.load()
    let claude = try #require(model.runtimesWithoutProfile.first)
    // The request does not reach the Mac, and the Mac started again since.
    mac.dropRequests = 1
    mac.restartsOnReconnect = true

    #expect(await model.addDefaultProfile(for: claude) == nil)

    #expect(model.error == "The Mac did not confirm the new Profile. Check the connection, then try again.")
    #expect(model.profiles.map(\.name) == ["Codex"])
    #expect(model.runtimesWithoutProfile.map(\.runtime) == ["claude"])
    #expect(mac.store.profiles.count == 1)
  }
}
