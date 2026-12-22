#if DEBUG
  import Foundation
  import ProwlCLIShared

  /// Records each command and its answer for a live acceptance run (docs-ai 103.018).
  /// Answers can contain prompts and terminal text, so an ordinary instance never records.
  @MainActor
  final class CommandRecorder {
    private let store: CoordinationStore
    private let file: URL
    /// A recording with a gap is worse than none: after a failed write every read fails.
    private var failure: (any Error)?

    init(store: CoordinationStore, directory: URL) {
      self.store = store
      file = directory.appending(path: "commands.jsonl")
    }

    static func privateInstance(store: CoordinationStore?) -> CommandRecorder? {
      guard ProcessInfo.processInfo.environment["PROWL_ACCEPTANCE_RECORD"] == "1", let store,
        let root = PrivateAcceptanceCopy.root
      else { return nil }
      return CommandRecorder(store: store, directory: root)
    }

    func record(
      _ envelope: CommandEnvelope, caller: String, perform: () async -> CommandResponse
    ) async -> CommandResponse {
      if case .eventsExport = envelope.command { return await perform() }
      let before = Result { try store.lastEvent() }
      let response = await perform()
      do {
        try append(
          RecordedCommand(
            caller: caller, command: envelope.command.name, input: RawJSON(encoding: envelope.command),
            response: RawJSON(encoding: response), after: before.get(), through: store.lastEvent()))
      } catch {
        failure = error
      }
      return response
    }

    func commands() throws -> [RecordedCommand] {
      if let failure { throw failure }
      guard FileManager.default.fileExists(atPath: file.path) else { return [] }
      return try Data(contentsOf: file).split(separator: UInt8(ascii: "\n"))
        .map { try JSONDecoder().decode(RecordedCommand.self, from: $0) }
    }

    private func append(_ command: RecordedCommand) throws {
      let line = try JSONEncoder().encode(command) + Data("\n".utf8)
      guard FileManager.default.fileExists(atPath: file.path) else {
        try line.write(to: file, options: .withoutOverwriting)
        return
      }
      let handle = try FileHandle(forWritingTo: file)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: line)
    }
  }
#endif
