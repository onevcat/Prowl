import Foundation
import Testing
@testable import ProwlMirror_iOS

@MainActor
struct MirrorLaunchModelTests {
  @Test func deduplicatesWorktreesAndUsesOnlyAvailableHostProfiles() async {
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create: throw CancellationError()
      default: throw CancellationError()
      }
    }
    await model.load()
    #expect(model.worktrees.count == 1)
    #expect(model.worktreeID == "worktree-1")
    #expect(model.profileID == "available-profile")
    #expect(model.canCreate)
    model.profileID = "disabled-profile"
    #expect(!model.canCreate)
  }

  @Test func launchPreservesMultilinePromptAndUsesOrdinaryBackgroundTab() async throws {
    var requests: [MirrorCommandRequest.Create] = []
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create(let create): requests.append(create); return try json(Self.created)
      default: throw CancellationError()
      }
    }
    await model.load()
    model.prompt = "first\nsecond"
    let pane = try #require(await model.create())
    #expect(pane.title == "Codex")
    #expect(pane.projectName == "Project")
    #expect(requests.count == 1)
    #expect(requests[0].background && requests[0].resource == "tab")
    #expect(requests[0].launch?.prompt == "first\nsecond")
    #expect(requests[0].launch?.profile == "available-profile")
  }

  @Test func lostCreationResponseIsNeverAutomaticallyReplayed() async {
    var calls = 0
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create: calls += 1; throw URLError(.networkConnectionLost)
      default: throw CancellationError()
      }
    }
    await model.load()
    #expect(await model.create() == nil)
    #expect(model.creationUncertain)
    #expect(!model.canCreate)
    await model.load()
    #expect(await model.create() == nil)
    #expect(calls == 1)
  }

  @Test func unconfirmedHostResultBlocksAnotherCreation() async {
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create:
        return try json(#"{"ok":false,"error":{"code":"REMOTE_COMMAND_UNCONFIRMED","message":"Encoding failed"}}"#)
      default: throw CancellationError()
      }
    }
    await model.load()
    #expect(await model.create() == nil)
    #expect(model.creationUncertain)
    #expect(!model.canCreate)
  }

  @Test func explicitRejectionKeepsTheFormEditable() async {
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create: return try json(#"{"ok":false,"error":{"message":"Profile removed"}}"#)
      default: throw CancellationError()
      }
    }
    await model.load()
    #expect(await model.create() == nil)
    #expect(model.error == "Profile removed")
    #expect(!model.creationUncertain)
    #expect(model.canCreate)
  }

  @Test func emptyCatalogAndOversizedPromptCannotLaunch() async {
    let empty = MirrorLaunchModel { _ in try json(#"{"ok":true,"data":{"items":[],"profiles":[]}}"#) }
    await empty.load()
    #expect(!empty.canCreate)
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(Self.profiles) }
      return try json(Self.listing)
    }
    await model.load()
    model.prompt = String(repeating: "你", count: MirrorWire.maximumInput / 3 + 1)
    #expect(!model.canCreate)
  }

  @Test func createdProfilePaneCarriesTheAgentAndANonEmptyTitle() async throws {
    let untitled = #"{"ok":true,"data":{"target":{"worktree":{"id":"worktree-1","name":"main","path":"/Project","root_path":"/Project"},"pane":{"id":"03F5535A-D08C-498C-B70B-C665AC8D02CB","title":""}}}}"#
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create: return try json(untitled)
      default: throw CancellationError()
      }
    }
    await model.load()
    let pane = try #require(await model.create())
    #expect(pane.agent == "codex")
    #expect(pane.conversation == nil)
    #expect(pane.title == "Codex")
    #expect(pane.subtitle == "Codex · main")
  }

  @Test func projectLaunchSelectsAWorktreeOfThatProjectOrNone() async {
    // Two SSH repositories at the same path on different hosts, and a local one first.
    let listing = #"{"ok":true,"data":{"items":[{"pane":{"id":"aaaaaaaa-0000-0000-0000-000000000001"},"worktree":{"id":"/A/","name":"main","path":"/A/","root_path":"/A/"}},{"pane":{"id":"BBBBBBBB-0000-0000-0000-000000000001"},"worktree":{"id":"ssh:1111:/srv/app","name":"main","path":"/srv/app","root_path":"/srv/app"}},{"pane":{"id":"CCCCCCCC-0000-0000-0000-000000000001"},"worktree":{"id":"ssh:2222:/srv/app","name":"main","path":"/srv/app","root_path":"/srv/app"}},{"pane":{"id":"CCCCCCCC-0000-0000-0000-000000000002"},"worktree":{"id":"ssh:2222:/wt/feature","name":"feature","path":"/wt/feature","root_path":"/srv/app"}}]}}"#
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(Self.profiles) }
      return try json(listing)
    }
    await model.load()
    #expect(model.worktreeID == "/A/")
    model.focusProject(paneIDs: ["cccccccc-0000-0000-0000-000000000002", "CCCCCCCC-0000-0000-0000-000000000001"])
    #expect(model.worktreeID == "ssh:2222:/srv/app")
    model.focusProject(paneIDs: ["CCCCCCCC-0000-0000-0000-000000000002"])
    #expect(model.worktreeID == "ssh:2222:/wt/feature")
    model.focusProject(paneIDs: ["DDDDDDDD-0000-0000-0000-000000000001"])
    #expect(model.worktreeID == nil)
    #expect(!model.canCreate)
    // A reload keeps the project restriction instead of falling back to the first worktree.
    await model.load()
    #expect(model.worktreeID == nil)
    model.focusProject(paneIDs: ["BBBBBBBB-0000-0000-0000-000000000001"])
    await model.load()
    #expect(model.worktreeID == "ssh:1111:/srv/app")
  }

  @Test func profilesCarryModelEffortAndIcon() async {
    let catalog = #"{"ok":true,"data":{"profiles":[{"id":"p","name":"Opus","enabled":true,"runtime":"claude","availability":{"status":"available"},"model":"claude-opus-5-5","reasoning_effort":"high","icon":"checkmark.seal"},{"id":"q","name":"Plain","enabled":true,"runtime":"codex","availability":{"status":"available"}}]}}"#
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(catalog) }
      return try json(Self.listing)
    }
    await model.load()
    #expect(model.profiles.first?.model == "claude-opus-5-5")
    #expect(model.profiles.first?.effort == "high")
    #expect(model.profiles.first?.icon == "checkmark.seal")
    #expect(model.profiles.last?.model == nil)
  }

  /// A Profile that the person just saved stays selected over a reload (docs-ai 099, F7),
  /// also when it cannot start, and the typed message stays.
  @Test func aPinnedProfileHasPriorityOverTheDefaultChoice() async {
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(Self.profiles) }
      return try json(Self.listing)
    }
    await model.load()
    #expect(model.profileID == "available-profile")
    model.prompt = "fix it"

    model.pinnedProfileID = "disabled-profile"
    await model.load()
    #expect(model.profileID == "disabled-profile")
    #expect(model.prompt == "fix it")
    #expect(!model.canCreate)

    // A pinned Profile that the Host no longer lists gives way to the default choice.
    model.pinnedProfileID = "gone"
    await model.load()
    #expect(model.profileID == "available-profile")
  }

  /// A project that the person just added stays selected over a reload (docs-ai 099, F7),
  /// before the project the person started from, and the typed message stays.
  @Test func aPinnedWorktreeHasPriorityOverTheRestoredSelection() async {
    let listing =
      #"{"ok":true,"data":{"items":[{"pane":{"id":"AAAAAAAA-0000-0000-0000-000000000001"},"#
      + #""worktree":{"id":"/A/","name":"main","path":"/A/","root_path":"/A/"}}],"#
      + #""worktrees":[{"id":"/A/","name":"main","path":"/A/","root_path":"/A/"},"#
      + #"{"id":"/New/","name":"main","path":"/New/","root_path":"/New/"}]}}"#
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(Self.profiles) }
      return try json(listing)
    }
    model.focusProject(paneIDs: ["AAAAAAAA-0000-0000-0000-000000000001"])
    await model.load()
    #expect(model.worktreeID == "/A/")
    model.prompt = "fix it"

    model.pinnedWorktreeID = "/New/"
    model.focusProject(paneIDs: ["AAAAAAAA-0000-0000-0000-000000000001"])
    await model.load()
    #expect(model.worktreeID == "/New/")
    #expect(model.prompt == "fix it")
    #expect(model.canCreate)

    // A pinned worktree that the Host no longer lists gives way to the restored selection.
    model.pinnedWorktreeID = "gone"
    await model.load()
    #expect(model.worktreeID == "/A/")
  }

  @Test func aFailedLoadIsNotAnEmptyHost() async {
    var fails = true
    let model = MirrorLaunchModel { command in
      if fails { throw CancellationError() }
      if case .profiles = command { return try json(Self.profiles) }
      return try json(Self.listing)
    }
    await model.load()
    #expect(model.loadFailed)
    #expect(model.profiles.isEmpty && model.worktrees.isEmpty)

    fails = false
    await model.load()
    #expect(!model.loadFailed)
    #expect(model.error == nil)
    #expect(!model.profiles.isEmpty)
  }

  @Test func profilesCarryTheFieldsThatAnEditNeeds() async {
    let catalog =
      #"{"ok":true,"data":{"profiles":[{"id":"p","name":"Yolo","enabled":true,"runtime":"codex","#
      + #""availability":{"status":"available"},"revision":"rev","execution_mode":"standard","#
      + #""effective_execution_mode":"unrestricted","has_advanced":true}]}}"#
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(catalog) }
      return try json(Self.listing)
    }
    await model.load()
    let profile = model.profiles.first
    #expect(profile?.revision == "rev")
    #expect(profile?.executionMode == "standard")
    #expect(profile?.effectiveExecutionMode == "unrestricted")
    #expect(profile?.hasAdvanced == true)
  }

  private static let listing = #"{"ok":true,"data":{"items":[{"worktree":{"id":"worktree-1","name":"main","path":"/Project","root_path":"/Project"}},{"worktree":{"id":"worktree-1","name":"main","path":"/Project","root_path":"/Project"}}]}}"#
  private static let profiles = #"{"ok":true,"data":{"profiles":[{"id":"disabled-profile","name":"Disabled","enabled":false,"runtime":"claude","availability":{"status":"available"}},{"id":"available-profile","name":"Codex","enabled":true,"runtime":"codex","availability":{"status":"available"}}]}}"#
  private static let created = #"{"ok":true,"data":{"target":{"worktree":{"id":"worktree-1","name":"main","path":"/Project","root_path":"/Project"},"pane":{"id":"03F5535A-D08C-498C-B70B-C665AC8D02CB","title":"Codex"}}}}"#
}

private func json(_ string: String) throws -> MirrorJSON {
  try JSONDecoder().decode(MirrorJSON.self, from: Data(string.utf8))
}
