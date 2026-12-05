import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import Sharing
import Testing

@testable import Prowl

/// Remote Profile setup through the Mirror command service (docs-ai 099 C1a), with the real
/// `profiles` handler behind the router.
@MainActor
struct MirrorProfileSetupTests {
  private let signer = AgentProfileRevisionSigner()
  private let phone = MirrorCommandDevice(id: UUID(), name: "iPhone")

  private func makeService(maximumRequests: Int = 1024) -> MirrorCommandService {
    var environment = ProfilesCommandHandler.Environment()
    environment.refreshAvailability = {}
    environment.modelCatalog = { AgentModelCatalog.builtIn(for: $0) }
    environment.signer = signer
    let handler = ProfilesCommandHandler(environment: environment) {
      @Shared(.userGlobalSettings) var settings
      return ProfilesRuntimeSnapshot(profiles: settings.agentProfiles, probeResults: [:])
    }
    return MirrorCommandService(router: CLICommandRouter(profilesHandler: handler), maximumRequests: maximumRequests)
  }

  private func request(_ command: MirrorCommandRequest.Command, id: UUID = UUID()) -> MirrorCommandRequest {
    MirrorCommandRequest(requestID: id, request: .init(command: command))
  }

  private final class Changes {
    var items: [(MirrorRemoteChange, MirrorCommandDevice?)] = []
  }

  private func record(_ service: MirrorCommandService) -> Changes {
    let changes = Changes()
    service.onRemoteChange = { change, device in changes.items.append((change, device)) }
    return changes
  }

  @Test(.dependencies) func addStoresTheProfileOnceAndTellsTheMac() async throws {
    @Shared(.userGlobalSettings) var settings
    let service = makeService()
    let changes = record(service)
    let id = UUID()
    let add = request(
      .profilesAdd(.init(id: id.uuidString, name: "Deep", runtime: "claude", model: "opus", reasoningEffort: "high")))

    let first = try await service.execute(add, device: phone).response.decode(CommandResponse.self)
    // The response was lost: the client repeats the request with its ID.
    let repeated = try await service.execute(add, device: phone).response.decode(CommandResponse.self)

    #expect(first.command == "profiles.add")
    let payload = try #require(first.data).decode(as: ProfilesWriteCommandPayload.self)
    #expect(payload.created == true)
    #expect(try #require(repeated.data).decode(as: ProfilesWriteCommandPayload.self) == payload)
    #expect(
      settings.agentProfiles
        == [AgentProfile(id: id, name: "Deep", runtime: .claude, model: "opus", reasoningEffort: "high")])
    #expect(changes.items.count == 1)
    #expect(changes.items.first?.0 == .profileAdded(name: "Deep", unrestricted: false))
    #expect(changes.items.first?.1 == phone)
  }

  @Test(.dependencies) func aRetainedResultAnswersOnlyTheDeviceThatSentTheRequest() async throws {
    @Shared(.userGlobalSettings) var settings
    let service = makeService()
    let add = request(.profilesAdd(.init(id: UUID().uuidString, name: "Deep", runtime: "claude")))
    _ = await service.execute(add, device: phone)

    let other = MirrorCommandDevice(id: UUID(), name: "iPad")
    let stolen = try await service.execute(add, device: other).response.decode(CommandResponse.self)

    #expect(stolen.ok == false)
    #expect(stolen.error?.code == "REMOTE_COMMAND_REJECTED")
    #expect(settings.agentProfiles.count == 1)
  }

  @Test(.dependencies) func unrestrictedIsStoredOnlyWithTheConfirmationAndTheToastNamesIt() async throws {
    var source = AgentProfile(name: "Yolo", runtime: .codex)
    source.extraArguments = "--dangerously-bypass-approvals-and-sandbox"
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [source] }
    let service = makeService()
    let changes = record(service)
    let id = UUID().uuidString
    let revision = try signer.revision(of: source)

    // The copy shows Standard, and it runs unrestricted by the Extra Arguments it keeps.
    let refused = try await service.execute(
      request(.profilesAdd(.init(id: id, duplicateOf: source.id.uuidString, sourceRevision: revision))),
      device: phone
    ).response.decode(CommandResponse.self)

    #expect(refused.error?.code == "UNRESTRICTED_NEEDS_CONFIRMATION")
    #expect(
      try #require(refused.error?.details).decode(as: ProfilesUnrestrictedDetails.self).cause == .extraArguments)
    #expect(settings.agentProfiles == [source])
    #expect(changes.items.isEmpty)

    // The person confirms: a new request body, so a new request ID, with the same revision.
    let confirmed = try await service.execute(
      request(
        .profilesAdd(
          .init(id: id, duplicateOf: source.id.uuidString, sourceRevision: revision, confirmUnrestricted: true))),
      device: phone
    ).response.decode(CommandResponse.self)

    #expect(confirmed.ok)
    #expect(settings.agentProfiles.count == 2)
    #expect(changes.items.map(\.0) == [.profileAdded(name: "Yolo Copy", unrestricted: true)])
    #expect(
      changes.items[0].0.message(deviceName: "iPhone")
        == "iPhone added the Unrestricted Agent Profile “Yolo Copy”")
  }

  @Test(.dependencies) func updateChangesTheGivenFieldAndAConflictStoresNothing() async throws {
    let stored = AgentProfile(name: "Reviewer", runtime: .claude)
    @Shared(.userGlobalSettings) var settings
    $settings.withLock { $0.agentProfiles = [stored] }
    let service = makeService()
    let changes = record(service)
    let revision = try signer.revision(of: stored)

    let updated = try await service.execute(
      request(.profilesUpdate(.init(id: stored.id.uuidString, baseRevision: revision, model: "opus"))),
      device: phone
    ).response.decode(CommandResponse.self)
    // A second edit from the old screen carries the old revision.
    let conflict = try await service.execute(
      request(.profilesUpdate(.init(id: stored.id.uuidString, baseRevision: revision, name: "Other"))),
      device: phone
    ).response.decode(CommandResponse.self)

    #expect(updated.command == "profiles.update")
    #expect(conflict.error?.code == "PROFILE_CONFLICT")
    var expected = stored
    expected.model = "opus"
    #expect(settings.agentProfiles == [expected])
    #expect(changes.items.map(\.0) == [.profileUpdated(name: "Reviewer", unrestricted: false)])
    #expect(
      changes.items[0].0.message(deviceName: nil) == "A paired device changed the Agent Profile “Reviewer”")
  }

  @Test(.dependencies) func runtimesIsAReadThatKeepsNoReceipt() async throws {
    let service = makeService(maximumRequests: 0)

    let response = try await service.execute(request(.profilesRuntimes(.init())), device: phone)
      .response.decode(CommandResponse.self)

    #expect(response.command == "profiles.runtimes")
    let payload = try #require(response.data).decode(as: ProfilesRuntimesCommandPayload.self)
    #expect(payload.runtimes.count == AgentProfileRuntime.allCases.count)
    // A write needs a receipt, and this service has no room for one.
    let add = try await service.execute(
      request(.profilesAdd(.init(id: UUID().uuidString, name: "Deep", runtime: "claude"))), device: phone
    ).response.decode(CommandResponse.self)
    #expect(add.error?.code == "REMOTE_COMMAND_REJECTED")
  }

  @Test(.dependencies) func aWriteWithoutAUUIDIsRefusedBeforeItIsRetained() async throws {
    @Shared(.userGlobalSettings) var settings
    let service = makeService(maximumRequests: 1)

    let add = try await service.execute(
      request(.profilesAdd(.init(id: "Deep", name: "Deep", runtime: "claude"))), device: phone
    ).response.decode(CommandResponse.self)
    let update = try await service.execute(
      request(.profilesUpdate(.init(id: "Deep", baseRevision: "rev", model: "opus"))), device: phone
    ).response.decode(CommandResponse.self)

    #expect(add.error?.code == "REMOTE_COMMAND_REJECTED")
    #expect(update.error?.code == "REMOTE_COMMAND_REJECTED")
    // Neither used the one receipt.
    let valid = try await service.execute(
      request(.profilesAdd(.init(id: UUID().uuidString, name: "Deep", runtime: "claude"))), device: phone
    ).response.decode(CommandResponse.self)
    #expect(valid.ok)
    #expect(settings.agentProfiles.count == 1)
  }

  @Test(.dependencies) func aRequestOverTheSizeLimitIsRefusedBeforeItIsRetained() async throws {
    @Shared(.userGlobalSettings) var settings
    let service = makeService(maximumRequests: 1)
    let large = String(repeating: "a", count: MirrorWire.maximumInput + 1)

    let add = try await service.execute(
      request(.profilesAdd(.init(id: UUID().uuidString, name: large, runtime: "claude"))), device: phone
    ).response.decode(CommandResponse.self)
    let update = try await service.execute(
      request(.profilesUpdate(.init(id: UUID().uuidString, baseRevision: "rev", model: large))), device: phone
    ).response.decode(CommandResponse.self)

    #expect(add.error?.code == "REMOTE_COMMAND_REJECTED")
    #expect(update.error?.code == "REMOTE_COMMAND_REJECTED")
    // Neither used the one receipt. A field over the limit of the command keeps the error
    // of the command, and that request is retained.
    let long = try await service.execute(
      request(
        .profilesAdd(.init(id: UUID().uuidString, name: String(repeating: "a", count: 300), runtime: "claude"))),
      device: phone
    ).response.decode(CommandResponse.self)
    #expect(long.command == "profiles.add")
    #expect(long.error?.code == "INVALID_ARGUMENT")
    #expect(settings.agentProfiles.isEmpty)
  }

  @Test func theWireFormHasTheKeysOfTheCLIInputAndOmitsAbsentFields() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let id = "03F5535A-D08C-498C-B70B-C665AC8D02CB"

    let add = try encoder.encode(
      MirrorCommandRequest.Command.profilesAdd(
        .init(id: id, name: "Deep", duplicateOf: id, sourceRevision: "rev", confirmUnrestricted: true)))
    let expectedAdd =
      #"{"profilesAdd":{"_0":{"confirm_unrestricted":true,"duplicate_of":"\#(id)","#
      + #""id":"\#(id)","name":"Deep","source_revision":"rev"}}}"#
    #expect(String(data: add, encoding: .utf8) == expectedAdd)
    let update = try encoder.encode(
      MirrorCommandRequest.Command.profilesUpdate(.init(id: id, baseRevision: "rev", reasoningEffort: "")))
    #expect(
      String(data: update, encoding: .utf8)
        == #"{"profilesUpdate":{"_0":{"base_revision":"rev","id":"\#(id)","reasoning_effort":""}}}"#)
    #expect(
      String(data: try encoder.encode(MirrorCommandRequest.Command.profilesRuntimes(.init())), encoding: .utf8)
        == #"{"profilesRuntimes":{"_0":{}}}"#)
  }

  @Test func aBodyWithAKeyThatStaysOnTheMacDoesNotDecode() throws {
    let id = "03F5535A-D08C-498C-B70B-C665AC8D02CB"
    for body in [
      #"{"profilesAdd":{"_0":{"id":"\#(id)","name":"Deep","runtime":"claude","extra_arguments":"--yolo"}}}"#,
      #"{"profilesUpdate":{"_0":{"id":"\#(id)","base_revision":"rev","environment":{"TOKEN":"x"}}}}"#,
      #"{"profilesUpdate":{"_0":{"id":"\#(id)","base_revision":"rev","runtime":"codex"}}}"#,
    ] {
      #expect(throws: (any Error).self) {
        try JSONDecoder().decode(MirrorCommandRequest.Command.self, from: Data(body.utf8))
      }
    }
    // The same body without the extra key decodes.
    let valid = #"{"profilesAdd":{"_0":{"id":"\#(id)","name":"Deep","runtime":"claude"}}}"#
    #expect(
      try JSONDecoder().decode(MirrorCommandRequest.Command.self, from: Data(valid.utf8))
        == .profilesAdd(.init(id: id, name: "Deep", runtime: "claude")))
  }
}
