import Foundation
import Testing

@testable import ProwlMirror_iOS

/// Profile setup from the phone (docs-ai 099 D1): the repeat rules of a write, and the editor.
@MainActor
struct MirrorProfileEditorTests {
  // MARK: - Repeat rules

  @Test func aLostResponseOnTheSameHostRunRepeatsTheWriteWithItsRequestID() async throws {
    let mac = FakeMac()
    mac.loseResponses = 1
    let requestID = UUID()
    let add = MirrorCommandRequest.Command.profilesAdd(.init(id: UUID().uuidString, name: "Deep", runtime: "claude"))

    let outcome = await mac.channel.write(add, requestID: requestID)

    guard case .answered(let json) = outcome else {
      Issue.record("Expected an answer, got \(outcome)")
      return
    }
    #expect(json.isOK)
    // The repeat carries the same ID, so the Mac answers with its first result: one Profile.
    #expect(mac.sent.map(\.requestID) == [requestID, requestID])
    #expect(mac.reconnects == 1)
    #expect(mac.store.profiles.map(\.name) == ["Codex", "Deep"])
  }

  @Test func aLostResponseAfterAHostRestartIsNotRepeated() async throws {
    let mac = FakeMac()
    mac.loseResponses = 1
    mac.restartsOnReconnect = true
    let add = MirrorCommandRequest.Command.profilesAdd(.init(id: UUID().uuidString, name: "Deep", runtime: "claude"))

    let outcome = await mac.channel.write(add, requestID: UUID())

    guard case .hostRestarted = outcome else {
      Issue.record("Expected hostRestarted, got \(outcome)")
      return
    }
    #expect(mac.sent.count == 1)
  }

  @Test func aMacThatCannotBeReachedEndsTheWriteWithoutARepeat() async throws {
    let mac = FakeMac()
    mac.loseResponses = 1
    mac.reachable = false

    let outcome = await mac.channel.write(.profilesAdd(.init(id: UUID().uuidString)), requestID: UUID())

    guard case .unreachable = outcome else {
      Issue.record("Expected unreachable, got \(outcome)")
      return
    }
    #expect(mac.sent.count == 1)
  }

  // MARK: - New Profile

  @Test func aNewProfileFromFieldsNamesItselfUntilThePersonTypesAName() async throws {
    let mac = FakeMac()
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)
    #expect(editor.loadState == .loading)
    #expect(!editor.canSave)

    await editor.load()

    #expect(editor.loadState == .loaded)
    #expect(editor.canChooseRuntime)
    #expect(editor.runtimeID == "claude")
    #expect(editor.name == "Claude Code")
    editor.model = "claude-opus-5-5"
    #expect(editor.name == "Claude Code · claude-opus-5-5")
    editor.runtimeID = "codex"
    #expect(editor.model.isEmpty)
    #expect(editor.name == "Codex")

    editor.name = "Night Shift"
    editor.model = "gpt-6-luna"
    #expect(editor.name == "Night Shift")
    editor.effort = "high"

    let saved = try #require(await editor.save())

    #expect(saved.name == "Night Shift")
    #expect(saved.runtime == "codex")
    #expect(saved.model == "gpt-6-luna")
    guard case .profilesAdd(let input) = try #require(mac.sent.last?.command) else {
      Issue.record("Expected profilesAdd")
      return
    }
    #expect(
      input
        == .init(
          id: saved.id, name: "Night Shift", runtime: "codex", model: "gpt-6-luna", reasoningEffort: "high",
          executionMode: "standard"))
    #expect(mac.store.profiles.count == 2)
  }

  @Test func aCopySendsItsSourceTheRevisionAndOnlyWhatDiffers() async throws {
    let mac = FakeMac()
    let source = try mac.profile("fixture-profile")
    let editor = MirrorProfileEditorModel(start: .new(duplicating: source), profiles: [source], channel: mac.channel)
    await editor.load()

    #expect(editor.source == source)
    #expect(!editor.canChooseRuntime)
    #expect(editor.runtimeID == "codex")
    #expect(editor.name == "Codex Copy")
    editor.effort = "xhigh"

    let saved = try #require(await editor.save())

    #expect(saved.name == "Codex Copy")
    guard case .profilesAdd(let input) = try #require(mac.sent.last?.command) else {
      Issue.record("Expected profilesAdd")
      return
    }
    #expect(
      input
        == .init(
          id: saved.id, name: "Codex Copy", reasoningEffort: "xhigh", duplicateOf: "fixture-profile",
          sourceRevision: source.revision))

    // "Empty Profile" gives the agent choice back.
    let empty = MirrorProfileEditorModel(start: .new(duplicating: source), profiles: [source], channel: mac.channel)
    await empty.load()
    empty.source = nil
    #expect(empty.canChooseRuntime)
    #expect(empty.name == "Codex")
  }

  @Test func aProfileFromAHostWithoutTheCapabilityIsNoSource() async throws {
    let old = MirrorLaunchProfile(
      id: "old", name: "Old", enabled: true, runtime: "codex", availability: .init(status: "available", reason: nil))
    let editor = MirrorProfileEditorModel(start: .new(duplicating: old), profiles: [old], channel: FakeMac().channel)
    #expect(editor.sources.isEmpty)
    #expect(editor.source == nil)
  }

  // MARK: - Edit

  @Test func anEditSendsOnlyTheChangedFieldsAndAnEmptyValueClears() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(
      profiles: [.init(id: "p", name: "Reviewer", runtime: "claude", model: "claude-opus-5-5", effort: "high")])
    let stored = try mac.profile("p")
    let editor = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await editor.load()
    #expect(editor.isEditing)
    #expect(!editor.canChooseRuntime)
    // Nothing changed yet.
    #expect(!editor.canSave)

    editor.model = ""
    #expect(editor.canSave)
    // The name of an existing Profile never follows the model.
    #expect(editor.name == "Reviewer")

    let saved = try #require(await editor.save())

    #expect(saved.model == nil)
    #expect(saved.effort == "high")
    guard case .profilesUpdate(let input) = try #require(mac.sent.last?.command) else {
      Issue.record("Expected profilesUpdate")
      return
    }
    #expect(input == .init(id: "p", baseRevision: "demo-1", model: ""))
  }

  @Test func unrestrictedIsSavedOnlyAfterThePersonConfirms() async throws {
    let mac = FakeMac()
    let stored = try mac.profile("fixture-profile")
    let editor = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await editor.load()
    editor.executionMode = MirrorProfileEditorModel.unrestrictedMode

    #expect(await editor.save() == nil)

    #expect(editor.confirmation == .init(fromMacSettings: false))
    #expect(editor.error == nil)
    #expect(mac.store.profiles.first?.executionMode == "standard")
    let first = try #require(mac.sent.last)

    // The form cannot change while a save runs, and the confirmation sends the refused
    // request again with the flag only, whatever the form says now.
    editor.name = "Changed after the refusal"
    let saved = try #require(await editor.confirmUnrestricted())
    #expect(saved.name == "Codex")

    #expect(saved.executionMode == "unrestricted")
    #expect(editor.confirmation == nil)
    let second = try #require(mac.sent.last)
    // The confirmed request has another body, so another request ID, and the same revision.
    #expect(second.requestID != first.requestID)
    guard case .profilesUpdate(let input) = second.command else {
      Issue.record("Expected profilesUpdate")
      return
    }
    #expect(
      input == .init(id: "fixture-profile", baseRevision: "demo-1", executionMode: "unrestricted", confirmUnrestricted: true))
  }

  @Test func aChangeOnTheMacKeepsThePersonsEditAndShowsTheNewValues() async throws {
    let mac = FakeMac()
    let stored = try mac.profile("fixture-profile")
    let editor = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await editor.load()
    editor.name = "Night Shift"
    // The Mac changes the model while the sheet is open.
    _ = mac.store.run(.profilesUpdate(.init(id: "fixture-profile", baseRevision: "demo-1", model: "gpt-6-luna")))

    #expect(await editor.save() == nil)

    #expect(editor.notice == "This Profile changed on the Mac. Check the values, then save again.")
    #expect(editor.name == "Night Shift")
    #expect(editor.model == "gpt-6-luna")
    #expect(mac.store.profiles.first?.name == "Codex")

    let saved = try #require(await editor.save())

    #expect(saved.name == "Night Shift")
    #expect(saved.model == "gpt-6-luna")
    #expect(editor.notice == nil)
  }

  @Test func aChangedSourceKeepsWhatThePersonSetForTheCopy() async throws {
    let mac = FakeMac()
    let source = try mac.profile("fixture-profile")
    let editor = MirrorProfileEditorModel(start: .new(duplicating: source), profiles: [source], channel: mac.channel)
    await editor.load()
    editor.model = "gpt-6-luna"
    editor.executionMode = MirrorProfileEditorModel.standardMode
    // The Mac changes the effort of the source while the sheet is open.
    _ = mac.store.run(.profilesUpdate(.init(id: "fixture-profile", baseRevision: "demo-1", reasoningEffort: "high")))

    #expect(await editor.save() == nil)

    #expect(editor.notice == "The Profile to copy changed on the Mac. Check the values, then save again.")
    // The person's model stays; the field that the person did not touch follows the source.
    #expect(editor.model == "gpt-6-luna")
    #expect(editor.effort == "high")
    #expect(editor.source?.revision == "demo-2")
    #expect(editor.sources.first?.revision == "demo-2")
    #expect(editor.name == "Codex Copy")

    let saved = try #require(await editor.save())
    #expect(saved.model == "gpt-6-luna")
    #expect(saved.effort == "high")
  }

  @Test func aFieldThatBothSidesChangedKeepsTheDraftAndShowsTheValueOfTheMac() async throws {
    let mac = FakeMac()
    let stored = try mac.profile("fixture-profile")
    let editor = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await editor.load()
    editor.model = "gpt-6-luna"
    _ = mac.store.run(.profilesUpdate(.init(id: "fixture-profile", baseRevision: "demo-1", model: "gpt-5.6-sol")))

    #expect(await editor.save() == nil)

    #expect(editor.model == "gpt-6-luna")
    #expect(editor.macValues == ["Model: gpt-5.6-sol"])
    #expect(try mac.profile("fixture-profile").model == "gpt-5.6-sol")

    // The person saw the value of the Mac and saves: the draft replaces it.
    let saved = try #require(await editor.save())
    #expect(saved.model == "gpt-6-luna")
    #expect(editor.macValues.isEmpty)
  }

  @Test func aRepeatedAddThatFindsAnOlderDraftKeepsTheNewDraftOpen() async throws {
    let mac = FakeMac()
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)
    await editor.load()
    editor.name = "Deep"
    // The Mac stores the Profile, and no answer and no read reaches the phone.
    mac.loseResponses = 1
    mac.goesOfflineAfterALostResponse = true
    #expect(await editor.save() == nil)
    #expect(editor.error != nil)
    #expect(!editor.isEditing)
    #expect(mac.store.profiles.last?.name == "Deep")

    // The person changes the draft and saves again. The Mac answers with the Profile of the
    // first try and `created` false: that is not the draft.
    mac.reachable = true
    editor.model = "claude-opus-5-5"
    #expect(await editor.save() == nil)

    #expect(editor.isEditing)
    #expect(editor.model == "claude-opus-5-5")
    #expect(editor.notice?.contains("already saved this Profile") == true)
    #expect(try mac.profile(#require(mac.store.profiles.last?.id)).model == nil)

    // The next Save is an update of that Profile with its revision.
    let saved = try #require(await editor.save())
    #expect(saved.name == "Deep")
    #expect(saved.model == "claude-opus-5-5")
    guard case .profilesUpdate(let input) = try #require(mac.sent.last?.command) else {
      Issue.record("Expected profilesUpdate")
      return
    }
    #expect(input == .init(id: saved.id, baseRevision: "demo-1", model: "claude-opus-5-5"))
    #expect(mac.store.profiles.filter { $0.name == "Deep" }.count == 1)
  }

  @Test func aSecondLostAnswerDoesNotPassAnOlderDraftOffAsSaved() async throws {
    let mac = FakeMac()
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)
    await editor.load()
    editor.name = "Deep"
    // The first add is stored; its answer and the read after it are lost.
    mac.loseResponses = 1
    mac.goesOfflineAfterALostResponse = true
    #expect(await editor.save() == nil)

    // The person renames the draft. The answer is lost again, and the Host started again,
    // so the app reads: the Profile ID is there, with the old name.
    mac.reachable = true
    mac.goesOfflineAfterALostResponse = false
    editor.name = "Deeper"
    mac.loseResponses = 1
    mac.restartsOnReconnect = true
    #expect(await editor.save() == nil)

    #expect(editor.name == "Deeper")
    #expect(editor.isEditing)
    #expect(mac.store.profiles.last?.name == "Deep")

    let saved = try #require(await editor.save())
    #expect(saved.name == "Deeper")
    #expect(mac.store.profiles.map(\.name) == ["Codex", "Deeper"])
  }

  @Test func aDraftForAnotherAgentIsNotWrittenIntoTheProfileOfTheEarlierTry() async throws {
    let mac = FakeMac()
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)
    await editor.load()
    #expect(editor.runtimeID == "claude")
    editor.name = "Deep"
    mac.loseResponses = 1
    mac.goesOfflineAfterALostResponse = true
    #expect(await editor.save() == nil)

    // The person switches the agent and saves. The Mac answers with the Claude Profile of
    // the first try (`created` false). An update cannot turn it into a Codex Profile.
    mac.reachable = true
    editor.runtimeID = "codex"
    editor.name = "Deep"
    #expect(await editor.save() == nil)

    #expect(!editor.isEditing)
    #expect(editor.runtimeID == "codex")
    #expect(editor.notice?.contains("stays as it is") == true)

    // The next Save adds the draft as another Profile, with another ID.
    let saved = try #require(await editor.save())
    #expect(saved.runtime == "codex")
    #expect(mac.store.profiles.map(\.runtime) == ["codex", "claude", "codex"])
    #expect(Set(mac.store.profiles.map(\.id)).count == 3)
  }

  /// An add that the Mac refused stored nothing, so it says nothing about a Profile that a
  /// later add of this sheet stored.
  @Test func aRefusedAddDoesNotMarkALaterStoredCopyAsAnEarlierOne() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(
      profiles: [
        .init(id: "a", name: "Alpha", runtime: "codex"),
        .init(id: "b", name: "Beta", runtime: "codex"),
      ])
    let alpha = try mac.profile("a")
    let beta = try mac.profile("b")
    let editor = MirrorProfileEditorModel(start: .new(duplicating: alpha), profiles: [alpha, beta], channel: mac.channel)
    await editor.load()
    editor.executionMode = MirrorProfileEditorModel.unrestrictedMode
    #expect(await editor.save() == nil)
    #expect(editor.confirmation != nil)

    // The person does not confirm, and copies the other Profile instead. The Mac stores
    // that copy; the answer is lost and the Host started again.
    editor.confirmation = nil
    editor.source = beta
    mac.loseResponses = 1
    mac.restartsOnReconnect = true
    let saved = try #require(await editor.save())

    #expect(saved.name == "Beta Copy")
    #expect(mac.store.profiles.map(\.name) == ["Alpha", "Beta", "Beta Copy"])
    #expect(editor.notice == nil)
  }

  /// A read that proves the Mac has no Profile under the ID ends the doubt about the add
  /// that was lost. A later add from another source is then the first one for that ID.
  @Test func aReadThatFindsNoProfileClearsTheOriginOfTheLostAdd() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(
      profiles: [
        .init(id: "a", name: "Alpha", runtime: "codex"),
        .init(id: "b", name: "Beta", runtime: "codex"),
      ])
    let alpha = try mac.profile("a")
    let beta = try mac.profile("b")
    let editor = MirrorProfileEditorModel(start: .new(duplicating: alpha), profiles: [alpha, beta], channel: mac.channel)
    await editor.load()
    // The copy of Alpha does not reach the Mac, which started again. The read works and
    // shows no Profile with the new ID.
    mac.dropRequests = 1
    mac.restartsOnReconnect = true
    #expect(await editor.save() == nil)
    #expect(editor.error != nil)
    #expect(mac.store.profiles.count == 2)

    // The person copies Beta instead. The Mac stores it; the answer is lost and the Host
    // started again, so the app reads and finds the Profile that this request stored.
    editor.source = beta
    mac.loseResponses = 1
    mac.restartsOnReconnect = true
    let saved = try #require(await editor.save())

    #expect(saved.name == "Beta Copy")
    #expect(editor.notice == nil)
    #expect(mac.store.profiles.map(\.name) == ["Alpha", "Beta", "Beta Copy"])
  }

  @Test func anAgentChangeOnTheMacShowsTheAgentAndItsValuesAndKeepsTheName() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(
      profiles: [.init(id: "p", name: "Reviewer", runtime: "claude", model: "claude-opus-5-5", effort: "high")])
    let stored = try mac.profile("p")
    let editor = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await editor.load()
    editor.name = "Night Shift"
    editor.model = "claude-sonnet-5-5"
    // On the Mac the person changes the agent of this Profile, which resets its fields.
    mac.store = MirrorDemoProfileStore(
      profiles: [.init(id: "p", name: "Reviewer", runtime: "codex", model: "gpt-6-luna", version: 2)])

    #expect(await editor.save() == nil)

    #expect(editor.runtimeID == "codex")
    #expect(editor.runtime?.name == "Codex")
    // The model of the draft was a Claude model: the draft shows the values of the Mac.
    #expect(editor.model == "gpt-6-luna")
    #expect(editor.effort.isEmpty)
    #expect(editor.name == "Night Shift")
    #expect(editor.notice?.contains("changed on the Mac to Codex") == true)
    #expect(try mac.profile("p").name == "Reviewer")

    let saved = try #require(await editor.save())
    #expect(saved.name == "Night Shift")
    #expect(saved.runtime == "codex")
    #expect(saved.model == "gpt-6-luna")
  }

  @Test func anAgentChangeFoundAfterALostAnswerIsNamedToo() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(
      profiles: [.init(id: "p", name: "Reviewer", runtime: "claude", model: "claude-opus-5-5")])
    let stored = try mac.profile("p")
    let editor = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await editor.load()
    editor.model = "claude-sonnet-5-5"
    mac.store = MirrorDemoProfileStore(
      profiles: [.init(id: "p", name: "Reviewer", runtime: "codex", model: "gpt-6-luna", version: 2)])
    mac.dropRequests = 1
    mac.restartsOnReconnect = true

    #expect(await editor.save() == nil)

    #expect(editor.error == "The Mac did not confirm the save. Check the connection, then save again.")
    #expect(editor.notice?.contains("changed on the Mac to Codex") == true)
    #expect(editor.runtimeID == "codex")
    #expect(editor.model == "gpt-6-luna")
  }

  // MARK: - A lost response and a Host that started again

  @Test func afterAHostRestartAnAddIsDoneOnlyWhenTheMacHasItsID() async throws {
    let mac = FakeMac()
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)
    await editor.load()
    editor.name = "Deep"

    // The Mac stored the Profile and went down before its answer arrived.
    mac.loseResponses = 1
    mac.restartsOnReconnect = true
    let saved = try #require(await editor.save())

    #expect(saved.name == "Deep")
    #expect(mac.sent.filter { if case .profilesAdd = $0.command { true } else { false } }.count == 1)

    // The Mac went down before it stored anything: the draft stays, and nothing is repeated.
    let other = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)
    await other.load()
    other.name = "Lost"
    mac.dropRequests = 1
    mac.restartsOnReconnect = true
    let writes = mac.sent.count

    #expect(await other.save() == nil)

    #expect(other.error == "The Mac did not confirm the save. Check the connection, then save again.")
    #expect(other.name == "Lost")
    #expect(!mac.store.profiles.contains { $0.name == "Lost" })
    #expect(mac.sent.dropFirst(writes).filter { if case .profilesAdd = $0.command { true } else { false } }.count == 1)

    // The person saves again: the same Profile ID, so the Mac stores one Profile.
    let retried = try #require(await other.save())
    #expect(retried.name == "Lost")
    #expect(mac.store.profiles.filter { $0.name == "Lost" }.count == 1)
  }

  @Test func afterAHostRestartAnUpdateIsDoneOnlyWhenEveryRequestedFieldHasItsValue() async throws {
    let mac = FakeMac()
    mac.store = MirrorDemoProfileStore(
      profiles: [.init(id: "p", name: "Reviewer", runtime: "claude", model: "claude-opus-5-5", effort: "high")])
    let stored = try mac.profile("p")

    // Stored, then the answer was lost: the Mac trims the name and stores no model for "".
    let done = MirrorProfileEditorModel(start: .edit(stored), profiles: [stored], channel: mac.channel)
    await done.load()
    done.name = "Reviewer Two "
    done.model = ""
    mac.loseResponses = 1
    mac.restartsOnReconnect = true
    let saved = try #require(await done.save())
    #expect(saved.name == "Reviewer Two")
    #expect(saved.model == nil)

    // Not stored: the draft stays with the edit, and the unedited field takes the Mac's value.
    let current = try mac.profile("p")
    let lost = MirrorProfileEditorModel(start: .edit(current), profiles: [current], channel: mac.channel)
    await lost.load()
    lost.effort = "low"
    mac.dropRequests = 1
    mac.restartsOnReconnect = true
    _ = mac.store.run(.profilesUpdate(.init(id: "p", baseRevision: current.revision ?? "", name: "Renamed")))

    #expect(await lost.save() == nil)

    #expect(lost.error == "The Mac did not confirm the save. Check the connection, then save again.")
    #expect(lost.effort == "low")
    #expect(lost.name == "Renamed")
    #expect(try mac.profile("p").effort == "high")

    // The Mac changed a field that the person also edited: its value shows next to the error.
    let both = MirrorProfileEditorModel(start: .edit(try mac.profile("p")), profiles: [], channel: mac.channel)
    await both.load()
    both.effort = "low"
    mac.dropRequests = 1
    mac.restartsOnReconnect = true
    _ = mac.store.run(
      .profilesUpdate(.init(id: "p", baseRevision: try mac.profile("p").revision ?? "", reasoningEffort: "max")))
    #expect(await both.save() == nil)
    #expect(both.error != nil)
    #expect(both.effort == "low")
    #expect(both.macValues == ["Reasoning Effort: max"])
  }

  @Test func aRuntimeListThatCannotBeReadOffersARetry() async throws {
    let mac = FakeMac()
    mac.dropRequests = 1
    let editor = MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: [], channel: mac.channel)

    await editor.load()
    guard case .failed = editor.loadState else {
      Issue.record("Expected a failed load")
      return
    }
    #expect(!editor.canSave)

    await editor.load()
    #expect(editor.loadState == .loaded)
  }
}

/// A Mac behind a `MirrorSetupChannel`: the in-memory Profile store, the first result for a
/// repeated request ID, and the two ways a response gets lost.
@MainActor
final class FakeMac {
  struct Sent {
    let command: MirrorCommandRequest.Command
    let requestID: UUID
  }
  struct Lost: Error {}

  var store = MirrorDemoProfileStore(profiles: [.init(id: "fixture-profile", name: "Codex", runtime: "codex")])
  private(set) var sent: [Sent] = []
  private(set) var reconnects = 0
  /// The next sends reach the Mac, and their answers do not arrive.
  var loseResponses = 0
  /// The next sends do not reach the Mac.
  var dropRequests = 0
  /// The next adds and updates do not reach the Mac; reads do.
  var dropWrites = 0
  /// The next `profiles runtimes` reads do not reach the Mac.
  var dropRuntimeReads = 0
  /// The next adds and updates reach the Mac, and their answers do not arrive; reads work.
  var loseWriteResponses = 0
  var reachable = true
  var goesOfflineAfterALostResponse = false
  /// The next reconnect finds a Host that started again: a new run, and no retained results.
  var restartsOnReconnect = false
  private var runID = UUID()
  private var results: [UUID: MirrorJSON] = [:]

  var channel: MirrorSetupChannel {
    MirrorSetupChannel(
      send: { [self] command, requestID, run in
        // As the session does: the run is tested when the command is about to go out.
        if let run {
          if let bound = run.id {
            guard bound == runID else { throw MirrorHostSession.CommandFailure.hostRestarted }
          } else {
            run.id = runID
          }
        }
        sent.append(Sent(command: command, requestID: requestID))
        guard reachable else { throw Lost() }
        let isWrite: Bool =
          switch command {
          case .profilesAdd, .profilesUpdate: true
          default: false
          }
        if isWrite, dropWrites > 0 {
          dropWrites -= 1
          throw Lost()
        }
        if case .profilesRuntimes = command, dropRuntimeReads > 0 {
          dropRuntimeReads -= 1
          throw Lost()
        }
        if dropRequests > 0 {
          dropRequests -= 1
          throw Lost()
        }
        let result: MirrorJSON
        if let first = results[requestID] {
          result = first
        } else {
          let answer = store.run(command)
          result = try #require(answer)
        }
        results[requestID] = result
        if loseResponses > 0 || (isWrite && loseWriteResponses > 0) {
          if loseResponses > 0 { loseResponses -= 1 } else { loseWriteResponses -= 1 }
          if goesOfflineAfterALostResponse { reachable = false }
          throw Lost()
        }
        return result
      },
      reconnect: { [self] in
        reconnects += 1
        guard reachable else { return false }
        if restartsOnReconnect {
          restartsOnReconnect = false
          runID = UUID()
          results = [:]
        }
        return true
      }
    )
  }

  func profile(_ id: String) throws -> MirrorLaunchProfile {
    struct Catalog: Decodable {
      struct Data: Decodable { let profiles: [MirrorLaunchProfile] }
      let data: Data
    }
    let answer = store.run(.profiles(.init()))
    let catalog = try #require(answer).decode(Catalog.self)
    return try #require(catalog.data.profiles.first { $0.id == id })
  }
}

extension MirrorJSON {
  fileprivate var isOK: Bool {
    if case .object(let object) = self, case .bool(true) = object["ok"] { return true }
    return false
  }
}
