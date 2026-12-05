import Foundation

/// What Profile and project setup need from the connection to one Mac (docs-ai 099).
struct MirrorSetupChannel {
  /// Sends one command with this request ID on the connection without a pane subscription,
  /// and returns the CLI JSON of the Host. With a `run`, the command goes out only on a
  /// connection of the Host run that the first send with that `run` went to; on another run
  /// it throws `MirrorHostSession.CommandFailure.hostRestarted` and sends nothing.
  var send: (MirrorCommandRequest.Command, UUID, MirrorHostSession.CommandRun?) async throws -> MirrorJSON
  /// Opens the connection again when it is not ready. True when it is ready after that.
  var reconnect: () async -> Bool
}

extension MirrorHostSession {
  var setupChannel: MirrorSetupChannel {
    MirrorSetupChannel(
      send: { [weak self] command, requestID, run in
        guard let self else { throw CommandFailure.unavailable }
        return try await self.command(command, requestID: requestID, run: run)
      },
      reconnect: { [weak self] in
        guard let self else { return false }
        if self.status != .ready, self.status != .connecting { self.retry() }
        await self.settled()
        return self.status == .ready
      }
    )
  }
}

/// One runtime of `profiles runtimes`: what a Profile of it can set.
nonisolated struct MirrorProfileRuntime: Decodable, Equatable, Identifiable {
  struct Model: Decodable, Equatable {
    let id: String
    let reasoningEfforts: [String]?
    enum CodingKeys: String, CodingKey {
      case id
      case reasoningEfforts = "reasoning_efforts"
    }
  }

  let runtime: String
  let name: String
  let availability: MirrorLaunchProfile.Availability
  let supportsModel: Bool
  let supportsReasoningEffort: Bool
  let executionModes: [String]
  let models: [Model]
  let reasoningEfforts: [String]

  var id: String { runtime }
  var isInstalled: Bool { availability.status == "available" }

  /// The efforts to suggest for a model: its own list when the agent's catalog has one.
  func reasoningEfforts(for model: String) -> [String] {
    models.first { $0.id == model }?.reasoningEfforts ?? reasoningEfforts
  }

  enum CodingKeys: String, CodingKey {
    case runtime, name, availability, models
    case supportsModel = "supports_model"
    case supportsReasoningEffort = "supports_reasoning_effort"
    case executionModes = "execution_modes"
    case reasoningEfforts = "reasoning_efforts"
  }
}

/// The answer of the Host to one setup command.
nonisolated enum MirrorSetupAnswer<Payload: Decodable> {
  case success(Payload)
  case rejected(Rejection)

  struct Rejection: Decodable, Equatable {
    struct Details: Decodable, Equatable {
      /// `execution_mode` or `extra_arguments`, for `UNRESTRICTED_NEEDS_CONFIRMATION`.
      var cause: String?
      /// The protected folder, for `FOLDER_NEEDS_MAC`, and why the Mac could not read it:
      /// `denied`, `no_answer` or `not_tried`. A Mac before the tries sends no reason.
      var path: String?
      var reason: String?
      /// The root that the person confirmed and the root that the folder makes now, for
      /// `PROJECT_TARGET_CHANGED`.
      var expectedRoot: String?
      var root: String?
      /// For `PROJECTS_FAILED` of `projects add`: the Mac stored the project, and its load
      /// failed or timed out. `name` is the name of that project.
      var added: Bool?
      var name: String?

      enum CodingKeys: String, CodingKey {
        case cause, path, reason, root, added, name
        case expectedRoot = "expected_root"
      }
    }
    let code: String?
    let message: String
    let details: Details?
  }

  private struct Response: Decodable {
    let ok: Bool
    let data: Payload?
    let error: Rejection?
  }

  init(_ json: MirrorJSON) throws {
    let response = try json.decode(Response.self)
    if response.ok, let payload = response.data {
      self = .success(payload)
    } else if let rejection = response.error {
      self = .rejected(rejection)
    } else {
      throw MirrorSetupFailure.invalidResponse
    }
  }
}

nonisolated enum MirrorSetupFailure: LocalizedError {
  case invalidResponse
  var errorDescription: String? { String(localized: "The Mac returned a result that this app cannot read.") }
}

/// How a setup write ended.
nonisolated enum MirrorSetupWriteOutcome {
  /// The Host answered, with a result or a refusal.
  case answered(MirrorJSON)
  /// The response was lost and the Host started again since. The same request ID gives no
  /// first result there, so the write is not repeated: the caller reads and compares.
  case hostRestarted
  /// The response was lost and the Host is not reachable now.
  case unreachable
  case cancelled
}

extension MirrorSetupChannel {
  /// Sends a setup write and repeats it by the rules of docs-ai 099.
  ///
  /// A repeat goes out only when the new connection belongs to the Host run that got the
  /// request. The Host keeps the first result of a request ID for one run, so the same ID
  /// gives that result and no second write.
  func write(_ command: MirrorCommandRequest.Command, requestID: UUID) async -> MirrorSetupWriteOutcome {
    // The connection tests the run at the moment of each send. A test here would be too
    // early: a send can open a new connection first, for example after a timeout.
    let run = MirrorHostSession.CommandRun()
    // The first send, and two repeats after lost responses.
    for _ in 0..<3 {
      do {
        return .answered(try await send(command, requestID, run))
      } catch is CancellationError {
        return .cancelled
      } catch MirrorHostSession.CommandFailure.hostRestarted {
        return .hostRestarted
      } catch {
        guard !Task.isCancelled else { return .cancelled }
        guard await reconnect() else { return .unreachable }
      }
    }
    return .unreachable
  }

  /// A read. It has a new request ID each time and is never repeated by itself.
  func read<Payload: Decodable>(
    _ command: MirrorCommandRequest.Command, as type: Payload.Type = Payload.self
  ) async throws -> Payload {
    switch try MirrorSetupAnswer<Payload>(try await send(command, UUID(), nil)) {
    case .success(let payload): return payload
    case .rejected(let rejection): throw MirrorSetupReadFailure(message: rejection.message)
    }
  }
}

nonisolated struct MirrorSetupReadFailure: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}
