import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct EventsExportTests {
  private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

  @Test func pagesCoverTheLogOnceAndWithoutBodies() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    for index in 1...5 {
      let item = InboxItem(id: "i\(index)", kind: .message, sender: "Reviewer", wake: true)
      try store.enqueueInbox(item, for: "a", body: "private text")
    }
    let router = CLICommandRouter(eventsHandler: EventsCommandHandler(store: store))
    var after = 0
    var pages: [[String]] = []
    while true {
      let response = await router.route(export(after: after, limit: 2))
      #expect(response.command == "events.export")
      let data = try #require(response.data)
      #expect(data.bytes.range(of: Data("private text".utf8)) == nil)
      let page = try data.decode(as: EventsExportPayload.self)
      #expect(page.commands == nil)
      #expect(page.events.allSatisfy { $0.kind == "inbox.queued" && $0.actor == "app" })
      pages.append(page.events.map(\.recordID))
      guard let next = page.next else { break }
      after = next
    }
    #expect(pages == [["i1", "i2"], ["i3", "i4"], ["i5"]])
    let end = await router.route(export(after: 5))
    #expect(try end.data?.decode(as: EventsExportPayload.self).events == [])
  }

  @Test func eventsKeepTheirTimeAndActor() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    #expect(try store.lastEvent() == 0)
    try store.event("dispatch.bound", id: "d", actor: "pane:x", at: Date(timeIntervalSinceReferenceDate: 0.5))
    #expect(try store.lastEvent() == 1)
    #expect(
      try store.events(after: 0, limit: 1) == [
        .init(sequence: 1, time: "2001-01-01T00:00:00.500Z", actor: "pane:x", kind: "dispatch.bound", recordID: "d")
      ])
  }

  @Test func refusesABadRangeOrAMissingStore() async throws {
    let missing = EventsCommandHandler(store: nil)
    for input in [export(after: -1), export(limit: 0), export(limit: 5_001)] {
      #expect(await missing.handle(envelope: input).error?.code == CLIErrorCode.invalidArgument)
    }
    #expect(await missing.handle(envelope: export()).error?.code == CLIErrorCode.eventsFailed)
  }

  @Test func recordsEachCommandWithItsCallerAnswerAndEvents() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let pane = UUID()
    store.locateInbox(agentID: "a", at: pane)
    try store.enqueueInbox(.init(id: "i1", kind: .message, sender: "Reviewer", wake: true), for: "a", body: "text")
    let recorder = CommandRecorder(store: store, directory: root)
    let router = router(store, recorder: recorder, pane: pane)

    _ = await router.route(inbox(.list), context: .init(callerProcessID: 7))
    _ = await router.route(inbox(.read("i1")), context: .init(callerProcessID: 7))
    _ = await router.route(inbox(.read("i1")), context: .init(callerProcessID: 8))
    let response = await router.route(export())

    let page = try #require(response.data).decode(as: EventsExportPayload.self)
    #expect(page.events.map(\.kind) == ["inbox.queued", "inbox.read"])
    let commands = try #require(page.commands)
    let caller = "pane:" + pane.uuidString
    #expect(commands.map(\.caller) == [caller, caller, "cli:8"])
    #expect(commands.map(\.command) == ["inbox", "inbox.read", "inbox.read"])
    #expect(commands.map { [$0.after, $0.through] } == [[1, 1], [1, 2], [2, 2]])
    guard case .inbox(.read("i1")) = try commands[1].input.decode(as: ProwlCLIShared.Command.self) else {
      Issue.record("The recording lost the input")
      return
    }
    let answer = try commands[1].response.decode(as: CommandResponse.self)
    #expect(try answer.data?.decode(as: InboxReadPayload.self).body == "text")
    let refusal = try commands[2].response.decode(as: CommandResponse.self)
    #expect(refusal.error?.code == CLIErrorCode.inboxContextRequired)

  }

  @Test func pagesHaveALongWaitOnceAndInTheOrderOfTheRecording() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let recorder = CommandRecorder(store: store, directory: root)
    let router = router(store, recorder: recorder, pane: UUID())
    func page(after: Int = 0, limit: Int = 1) async throws -> EventsExportPayload {
      try await #require(router.route(export(after: after, limit: limit)).data).decode(as: EventsExportPayload.self)
    }
    func perform(_ caller: String, _ body: () async throws -> Void) async {
      _ = await recorder.record(inbox(.list), caller: caller) {
        do { try await body() } catch { Issue.record(error) }
        return CommandResponse(ok: true, command: "inbox", schemaVersion: "test")
      }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    var pages: [EventsExportPayload] = []
    // The wait starts first, ends last, and is still open when the first page is read.
    await perform("wait") {
      try store.event("one", id: "1", actor: "app")
      await perform("short") { try store.event("two", id: "2", actor: "app") }
      pages.append(try await page())
      try store.event("three", id: "3", actor: "app")
    }
    while let next = pages.last?.next { pages.append(try await page(after: next)) }

    #expect(pages.flatMap(\.events).map(\.sequence) == [1, 2, 3])
    let paged = pages.flatMap { $0.commands ?? [] }
    #expect(paged.map(\.caller) == ["short", "wait"])
    #expect(paged.map { [$0.after, $0.through] } == [[1, 2], [0, 3]])
    let whole = try await page(limit: 10)
    #expect(try encoder.encode(whole.commands) == encoder.encode(paged))
  }

  @Test func aRecordingWithAGapCannotBeExported() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let file = root.appending(path: "commands.jsonl")
    let away = root.appending(path: "away.jsonl")
    let recording = router(store, recorder: .init(store: store, directory: root), pane: UUID())
    _ = await recording.route(inbox(.list))
    #expect(await recording.route(export()).ok)

    try FileManager.default.moveItem(at: file, to: away)
    // The command itself still gets its answer.
    #expect(await recording.route(inbox(.list)).error?.code == CLIErrorCode.inboxContextRequired)
    try FileManager.default.moveItem(at: away, to: file)
    #expect(await recording.route(export()).error?.code == CLIErrorCode.eventsFailed)

    // A new process cannot know that the file has a gap, so it does not continue it.
    let saved = try Data(contentsOf: file)
    let reopened = router(store, recorder: .init(store: store, directory: root), pane: UUID())
    _ = await reopened.route(inbox(.list))
    #expect(await reopened.route(export()).error?.code == CLIErrorCode.eventsFailed)
    #expect(try Data(contentsOf: file) == saved)
  }

  @Test func aFailedReadAlsoEndsTheRecording() async throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let file = root.appending(path: "commands.jsonl")
    let away = root.appending(path: "away.jsonl")
    let recording = router(store, recorder: .init(store: store, directory: root), pane: UUID())
    _ = await recording.route(inbox(.list))
    try FileManager.default.moveItem(at: file, to: away)
    #expect(await recording.route(export()).error?.code == CLIErrorCode.eventsFailed)
    try FileManager.default.moveItem(at: away, to: file)
    #expect(await recording.route(export()).error?.code == CLIErrorCode.eventsFailed)
  }

  @Test func onlyAPrivateCopyCanRecord() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CoordinationStore(baseDirectory: root)
    let copy = root.appending(path: "Prowl Debug.app")
    let environment = [
      "PROWL_STUB_ROOT": root.path, "PROWL_DEBUG_DATA_DIRECTORY": root.appending(path: "data").path,
    ]
    func isPrivate(
      _ id: String? = "com.onevcat.prowl.acceptance.1", _ url: URL? = nil, _ change: [String: String] = [:]
    )
      -> Bool
    {
      PrivateAcceptanceCopy.root(
        bundleID: id, bundle: url ?? copy, environment: environment.merging(change) { $1 }) != nil
    }
    #expect(isPrivate())
    #expect(!isPrivate("com.onevcat.prowl.debug"))
    #expect(!isPrivate(nil))
    #expect(!isPrivate("com.onevcat.prowl.acceptance.1", URL(filePath: "/Applications/Prowl.app")))
    #expect(!isPrivate("com.onevcat.prowl.acceptance.1", nil, ["PROWL_DEBUG_DATA_DIRECTORY": "/tmp/other"]))
    #expect(!isPrivate("com.onevcat.prowl.acceptance.1", nil, ["PROWL_STUB_ROOT": "relative"]))
    #expect(CommandRecorder.privateInstance(store: store) == nil)
  }

  private func router(_ store: CoordinationStore, recorder: CommandRecorder, pane: UUID) -> CLICommandRouter {
    let resolve: AgentSignalCommandHandler.ResolveCaller = { context in
      context.callerProcessID == 7 ? CallerPane(worktreeID: "/repo", surfaceID: pane) : nil
    }
    let router = CLICommandRouter(
      resolveDispatchCaller: resolve, inboxHandler: InboxCommandHandler(store: store, resolveCaller: resolve),
      eventsHandler: EventsCommandHandler(store: store) { try recorder.commands() })
    router.recorder = recorder
    return router
  }

  private func inbox(_ input: InboxInput) -> CommandEnvelope {
    CommandEnvelope(output: .json, command: .inbox(input))
  }

  private func export(after: Int = 0, limit: Int = EventsExportInput.defaultLimit) -> CommandEnvelope {
    CommandEnvelope(output: .json, command: .eventsExport(.init(after: after, limit: limit)))
  }
}
