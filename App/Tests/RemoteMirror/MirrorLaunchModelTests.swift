import Foundation
import Testing

@testable import Prowl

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
      case .create(let create):
        requests.append(create)
        return try json(Self.created)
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
      case .create:
        calls += 1
        throw URLError(.networkConnectionLost)
      default: throw CancellationError()
      }
    }
    await model.load()
    #expect(await model.create() == nil)
    #expect(model.creationUncertain)
    #expect(!model.canCreate)
    let warning = model.error
    await model.load()
    #expect(model.error == warning)
    #expect(await model.create() == nil)
    #expect(calls == 1)
  }

  @Test func unconfirmedHostResultBlocksAnotherCreation() async {
    let model = MirrorLaunchModel { command in
      switch command {
      case .list: return try json(Self.listing)
      case .profiles: return try json(Self.profiles)
      case .create:
        return try json(
          #"""
          {
            "ok": false,
            "error": {
              "code": "REMOTE_COMMAND_UNCONFIRMED",
              "message": "Encoding failed"
            }
          }
          """#
        )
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
    let empty = MirrorLaunchModel { _ in try json(#"{"ok":true,"data":{"items":[],"profiles":[]}}"#)
    }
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

  @Test func shellCreationUsesDormantWorktreesAndNeedsNoProfileOrPrompt() async throws {
    var captured: MirrorCommandRequest.Create?
    let model = MirrorLaunchModel(supportsShell: true) { command in
      switch command {
      case .list:
        return try json(
          #"""
          {
            "ok": true,
            "data": {
              "items": [],
              "worktrees": [
                {
                  "id": "dormant",
                  "name": "feature",
                  "path": "/Project/feature",
                  "root_path": "/Project"
                }
              ]
            }
          }
          """#
        )
      case .profiles: return try json(#"{"ok":true,"data":{"profiles":[]}}"#)
      case .create(let request):
        captured = request
        return try json(Self.created)
      default: throw CancellationError()
      }
    }
    await model.load()
    #expect(model.worktreeID == "dormant")
    #expect(model.canCreate)
    model.prompt = "Do not send this to the shell"
    #expect(await model.create() != nil)
    #expect(captured?.launch == nil)
    #expect(captured?.background == true)
    model.kind = .agent
    #expect(!model.canCreate)
  }

  @Test func catalogFailureClearsStaleLaunchSelections() async {
    var fails = false
    let model = MirrorLaunchModel { command in
      if fails { throw CancellationError() }
      if case .profiles = command { return try json(Self.profiles) }
      return try json(Self.listing)
    }
    await model.load()
    #expect(model.canCreate)
    fails = true
    await model.load()
    #expect(!model.canCreate)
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

  /// A project that the person just added stays selected over a reload (docs-ai 099, F7).
  @Test func aPinnedWorktreeHasPriorityOverTheRestoredSelection() async {
    let listing =
      #"{"ok":true,"data":{"items":[{"worktree":{"id":"/A/","name":"main","path":"/A/","root_path":"/A/"}}],"#
      + #""worktrees":[{"id":"/A/","name":"main","path":"/A/","root_path":"/A/"},"#
      + #"{"id":"/New/","name":"main","path":"/New/","root_path":"/New/"}]}}"#
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(Self.profiles) }
      return try json(listing)
    }
    await model.load()
    #expect(model.worktreeID == "/A/")

    model.pinnedWorktreeID = "/New/"
    model.worktreeID = "/A/"
    await model.load()
    #expect(model.worktreeID == "/New/")

    model.pinnedWorktreeID = "gone"
    await model.load()
    #expect(model.worktreeID == "/New/")
  }

  /// The Mac has the added project B, and the add did not say its worktree. A load finds B by
  /// its root on the Mac; until one does, nothing is selected, not the project A the person
  /// started from (docs-ai 099).
  @Test func anAddedProjectWithoutItsWorktreeIsFoundByItsRoot() async {
    let projectA = #"{"id":"/A/","name":"main","path":"/A/","root_path":"/A/"}"#
    let sshB =
      #"{"id":"ssh:/B/","name":"main","path":"/B/","root_path":"/B/","host":{"profile_id":"b1","label":"srv"}}"#
    let bFeature = #"{"id":"/B-x/","name":"x","path":"/B-x/","root_path":"/B/"}"#
    let projectB = #"{"id":"/B/","name":"main","path":"/B/","root_path":"/B/"}"#
    var worktrees: [String]? = [projectA]
    let model = MirrorLaunchModel { command in
      if case .profiles = command { return try json(Self.profiles) }
      guard let worktrees else { throw CancellationError() }
      return try json(#"{"ok":true,"data":{"items":[],"worktrees":["# + worktrees.joined(separator: ",") + "]}}")
    }
    await model.load()
    #expect(model.worktreeID == "/A/")

    // The list after the add fails.
    model.pinnedProjectRoot = "/B"
    worktrees = nil
    await model.load()
    #expect(model.loadFailed)
    #expect(!model.canCreate)

    // B is not in the list yet: no selection.
    worktrees = [projectA, sshB]
    await model.load()
    #expect(model.worktreeID == nil)
    #expect(!model.canCreate)
    #expect(model.pinnedProjectRoot == "/B")

    // B is in the list: its main worktree on the Mac, not the SSH project at the same path.
    worktrees = [projectA, sshB, bFeature, projectB]
    await model.load()
    #expect(model.worktreeID == "/B/")
    #expect(model.pinnedWorktreeID == "/B/")
    #expect(model.pinnedProjectRoot == nil)
    #expect(model.worktrees.first { $0.id == "ssh:/B/" }?.isOnTheMac == false)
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

  private static let listing =
    #"""
    {
      "ok": true,
      "data": {
        "items": [
          {
            "worktree": {
              "id": "worktree-1",
              "name": "main",
              "path": "/Project",
              "root_path": "/Project"
            }
          },
          {
            "worktree": {
              "id": "worktree-1",
              "name": "main",
              "path": "/Project",
              "root_path": "/Project"
            }
          }
        ]
      }
    }
    """#
  private static let profiles =
    #"""
    {
      "ok": true,
      "data": {
        "profiles": [
          {
            "id": "disabled-profile",
            "name": "Disabled",
            "enabled": false,
            "runtime": "claude",
            "availability": {
              "status": "available"
            }
          },
          {
            "id": "available-profile",
            "name": "Codex",
            "enabled": true,
            "runtime": "codex",
            "availability": {
              "status": "available"
            }
          }
        ]
      }
    }
    """#
  private static let created =
    #"""
    {
      "ok": true,
      "data": {
        "target": {
          "worktree": {
            "id": "worktree-1",
            "name": "main",
            "path": "/Project",
            "root_path": "/Project"
          },
          "pane": {
            "id": "03F5535A-D08C-498C-B70B-C665AC8D02CB",
            "title": "Codex"
          }
        }
      }
    }
    """#
}

private func json(_ string: String) throws -> MirrorJSON {
  try JSONDecoder().decode(MirrorJSON.self, from: Data(string.utf8))
}
