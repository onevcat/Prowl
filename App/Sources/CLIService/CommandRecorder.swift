#if DEBUG
  import Foundation
  import ProwlCLIShared

  /// Records each command and its answer for a live acceptance run (docs-ai 103.018).
  /// Answers can contain prompts and terminal text, so an ordinary instance never records.
  /// A recording belongs to one process: it starts with a new file and refuses the file of another process.
  @MainActor
  final class CommandRecorder {
    private let store: CoordinationStore
    private let file: URL
    /// A recording with a gap is worse than none: after one failure nothing is added and every read fails.
    private var failure: (any Error)?

    init(store: CoordinationStore, directory: URL) {
      self.store = store
      file = directory.appending(path: "commands.jsonl")
      do {
        try Data().write(to: file, options: .withoutOverwriting)
      } catch {
        failure = error
      }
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
      guard failure == nil else { return await perform() }
      let before = Result { try store.lastEvent() }
      let response = await perform()
      guard failure == nil else { return response }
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
      do {
        return try Data(contentsOf: file).split(separator: UInt8(ascii: "\n"))
          .map { try JSONDecoder().decode(RecordedCommand.self, from: $0) }
      } catch {
        failure = error
        throw error
      }
    }

    private func append(_ command: RecordedCommand) throws {
      let line = try JSONEncoder().encode(command) + Data("\n".utf8)
      let handle = try FileHandle(forWritingTo: file)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: line)
    }
  }
#endif
