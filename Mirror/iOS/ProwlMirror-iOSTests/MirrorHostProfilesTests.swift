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
    // The add does not reach the Mac, and the Mac started again since.
    mac.dropWrites = 1
    mac.restartsOnReconnect = true

    #expect(await model.addDefaultProfile(for: claude) == nil)

    #expect(model.error == "The Mac did not confirm the new Profile. Check the connection, then try again.")
    #expect(model.profiles.map(\.name) == ["Codex"])
    #expect(model.runtimesWithoutProfile.map(\.runtime) == ["claude"])
    #expect(mac.store.profiles.count == 1)
  }

  /// The add is stored and its answer is lost. The read that follows shows the Profile with
  /// the ID of this add: that is a success, with no message left behind.
  @Test func anAddWhoseAnswerIsLostIsDoneWhenTheListHasItsProfile() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel, alwaysLoadsRuntimes: false)
    mac.store = MirrorDemoProfileStore(profiles: [])
    await model.load()
    let claude = try #require(model.runtimesWithoutProfile.first { $0.runtime == "claude" })
    mac.loseWriteResponses = 1
    mac.restartsOnReconnect = true

    let added = try #require(await model.addDefaultProfile(for: claude))

    #expect(added.name == "Claude Code")
    #expect(model.error == nil)
    #expect(!model.hasNoUsableProfile)
    #expect(mac.store.profiles.count == 1)
  }

  /// The list of Profiles proves the add. A read of the runtimes that fails after it has
  /// its own failure and does not bring the "not confirmed" message back.
  @Test func theProfileListConfirmsAnAddAlsoWhenTheRuntimeReadFails() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    await model.load()
    let claude = try #require(model.runtimesWithoutProfile.first)
    mac.loseWriteResponses = 1
    mac.restartsOnReconnect = true
    mac.dropRuntimeReads = 1

    let added = try #require(await model.addDefaultProfile(for: claude))

    #expect(added.name == "Claude Code")
    #expect(model.error == nil)
    guard case .failed = model.loadState else {
      Issue.record("Expected the load to report the failed runtime read")
      return
    }
  }

  /// The same, when the read after the lost answer fails too: the message stays until a
  /// later load shows the Profile.
  @Test func aLaterLoadThatFindsTheProfileRemovesTheUnconfirmedMessage() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    await model.load()
    let claude = try #require(model.runtimesWithoutProfile.first)
    mac.loseWriteResponses = 1
    mac.goesOfflineAfterALostResponse = true

    #expect(await model.addDefaultProfile(for: claude) == nil)
    #expect(model.error != nil)

    // "Try Again" when the Mac is back.
    mac.reachable = true
    await model.load()

    #expect(model.error == nil)
    #expect(model.profiles.map(\.name) == ["Codex", "Claude Code"])
    #expect(model.runtimesWithoutProfile.isEmpty)
  }

  /// The button comes from a list that can be old. A Profile that another screen made for
  /// the agent since then must not get a second one.
  @Test func anAddFromAnOldListMakesNoSecondProfileForTheAgent() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    await model.load()
    let claude = try #require(model.runtimesWithoutProfile.first)
    // New Session, on the same Mac, saves a Claude Code Profile. This model hears nothing.
    _ = mac.store.run(.profilesAdd(.init(id: UUID().uuidString, name: "Claude · Deep", runtime: "claude")))
    #expect(model.runtimesWithoutProfile.map(\.runtime) == ["claude"])

    #expect(await model.addDefaultProfile(for: claude) == nil)

    #expect(!mac.sent.contains { if case .profilesAdd = $0.command { true } else { false } })
    #expect(model.profiles.map(\.name) == ["Codex", "Claude · Deep"])
    #expect(model.runtimesWithoutProfile.isEmpty)
    #expect(model.error == nil)
  }

  @Test func anAddWhoseCheckCannotReadTheMacSendsNothingAndSaysWhy() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel)
    await model.load()
    let claude = try #require(model.runtimesWithoutProfile.first)
    mac.dropRequests = 1

    #expect(await model.addDefaultProfile(for: claude) == nil)

    #expect(model.error != nil)
    #expect(mac.store.profiles.count == 1)
  }

  /// The first steps ask for the agents of the Mac only when no Profile can start a session.
  @Test func theFirstStepsSkipTheRuntimeReadWhenAProfileCanStart() async throws {
    let mac = FakeMac()
    let model = MirrorHostProfilesModel(channel: mac.channel, alwaysLoadsRuntimes: false)
    await model.load()
    #expect(model.loadState == .loaded)
    #expect(!model.hasNoUsableProfile)
    #expect(!mac.sent.contains { $0.command == .profilesRuntimes(.init()) })

    let empty = FakeMac()
    empty.store = MirrorDemoProfileStore(profiles: [])
    let step = MirrorHostProfilesModel(channel: empty.channel, alwaysLoadsRuntimes: false)
    await step.load()
    #expect(step.hasNoUsableProfile)
    #expect(step.runtimesWithoutProfile.map(\.runtime) == ["claude", "codex"])
  }
}
