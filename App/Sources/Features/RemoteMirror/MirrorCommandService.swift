import Foundation
import ProwlCLIShared

/// The paired device that sent a remote command: the ID of the authenticated connection,
/// and the name the person gave the device, when the Host still lists it.
nonisolated struct MirrorCommandDevice: Equatable, Sendable {
  let id: UUID
  let name: String?
}

/// A change that a paired device made to the Mac's setup (docs-ai 099). The Mac shows it, so
/// a person who returns to the Mac knows where a new Profile came from.
nonisolated enum MirrorRemoteChange: Equatable, Sendable {
  case profileAdded(name: String, unrestricted: Bool)
  case profileUpdated(name: String, unrestricted: Bool)
  case projectAdded(name: String)

  /// The toast on the Mac. It names the unrestricted mode, so a Profile that can run without
  /// prompts never appears on the Mac unannounced.
  func message(deviceName: String?) -> String {
    let device = deviceName ?? String(localized: "A paired device")
    switch self {
    case .profileAdded(let name, unrestricted: false):
      return String(localized: "\(device) added the Agent Profile “\(name)”")
    case .profileAdded(let name, unrestricted: true):
      return String(localized: "\(device) added the Unrestricted Agent Profile “\(name)”")
    case .profileUpdated(let name, unrestricted: false):
      return String(localized: "\(device) changed the Agent Profile “\(name)”")
    case .profileUpdated(let name, unrestricted: true):
      return String(localized: "\(device) changed the Unrestricted Agent Profile “\(name)”")
    case .projectAdded(let name):
      return String(localized: "\(device) added the project “\(name)”")
    }
  }

  var logLabel: String {
    switch self {
    case .profileAdded(_, let unrestricted): "profile added, unrestricted \(unrestricted)"
    case .profileUpdated(_, let unrestricted): "profile updated, unrestricted \(unrestricted)"
    case .projectAdded: "project added"
    }
  }
}

@MainActor
final class MirrorCommandService {
  private struct Execution {
    let request: MirrorCommandRequest.Request
    let deviceID: UUID?
    let task: Task<MirrorJSON, Never>
  }
  private let router: CLICommandRouter
  private var executions: [UUID: Execution] = [:]
  private let maximumRequests: Int
  private let worktrees: (() -> [ListCommandWorktree])?
  /// Called once for each remote setup change that the Mac stored.
  var onRemoteChange: ((MirrorRemoteChange, MirrorCommandDevice?) -> Void)?

  init(
    router: CLICommandRouter, maximumRequests: Int = 1024,
    worktrees: (() -> [ListCommandWorktree])? = nil
  ) {
    self.router = router
    self.maximumRequests = maximumRequests
    self.worktrees = worktrees
  }

  func execute(
    _ message: MirrorCommandRequest, device: MirrorCommandDevice? = nil,
    authorize: @escaping @MainActor () -> Bool = { true }
  ) async -> MirrorCommandResponse {
    let result = await perform(message, device: device, authorize: authorize)
    return MirrorCommandResponse(requestID: message.requestID, response: result)
  }

  func cancel(_ requestID: UUID) { executions[requestID]?.task.cancel() }

  func receipt(_ requestID: UUID, paneID: UUID) async -> MirrorCommandResponse {
    guard let entry = executions[requestID],
      entry.request.command.targetPaneID == paneID
    else { return .init(requestID: requestID, response: Self.encodingFailure) }
    return .init(requestID: requestID, response: await entry.task.value)
  }

  private func perform(
    _ message: MirrorCommandRequest, device: MirrorCommandDevice?,
    authorize: @escaping @MainActor () -> Bool
  ) async -> MirrorJSON {
    guard authorize() else { return failure("The mirror no longer owns this pane.") }
    // Code security: remote requests expose only catalog reads and ordinary Shell or Profile-backed tabs.
    guard message.request.output == "json" else { return failure("Command is not allowed.") }
    if let existing = executions[message.requestID] {
      // Code security: a repeated `command` gets the retained result only on a connection of
      // the device that made the request. A client repeats a setup write with its request ID
      // after a lost response (docs-ai 099), and another device must not read that result
      // with the same ID. `receipt(_:paneID:)` keeps its own rule, the pane lease.
      guard existing.request == message.request, existing.deviceID == device?.id else {
        return failure("Request ID was reused with different parameters.")
      }
      return await existing.task.value
    }
    if let refusal = validate(message.request.command) { return refusal }
    let retainsReceipt: Bool
    switch message.request.command {
    case .list, .profiles, .profilesRuntimes, .projectsSuggest, .foldersList, .projectsResolve:
      retainsReceipt = false
    default: retainsReceipt = true
    }
    guard !retainsReceipt || executions.count < maximumRequests else {
      return failure(
        "The remote command request limit has been reached. Restart Prowl before issuing more commands."
      )
    }
    do {
      let data = try JSONEncoder().encode(message.request)
      let envelope = Self.personalKickoff(try JSONDecoder().decode(CommandEnvelope.self, from: data))
      let task = Task { @MainActor [router, worktrees, weak self] in
        guard authorize(), !Task.isCancelled else {
          return Self.failure("The mirror no longer owns this pane.")
        }
        let response = await router.route(envelope)
        if let change = Self.remoteChange(for: message.request.command, response: response) {
          self?.onRemoteChange?(change, device)
        }
        do {
          let json = try JSONDecoder().decode(MirrorJSON.self, from: JSONEncoder().encode(response))
          if case .list = message.request.command, response.ok, let worktrees,
            case .object(var envelope) = json, case .object(var data) = envelope["data"]
          {
            data["worktrees"] = try JSONDecoder().decode(MirrorJSON.self, from: JSONEncoder().encode(worktrees()))
            envelope["data"] = .object(data)
            return .object(envelope)
          }
          return json
        } catch {
          return Self.encodingFailure
        }
      }
      // Code security: reserve the ID before awaiting; duplicates share the original operation.
      // Keep mutation receipts for the App lifetime rather than evicting and replaying them.
      // Fresh catalog reads do not consume this bounded mutation budget.
      if retainsReceipt {
        executions[message.requestID] = Execution(request: message.request, deviceID: device?.id, task: task)
      }
      return await task.value
    } catch { return failure("Invalid command request.") }
  }

  private func validate(_ command: MirrorCommandRequest.Command) -> MirrorJSON? {
    switch command {
    case .list, .profiles, .profilesRuntimes: break
    case .projectsSuggest, .foldersList, .projectsResolve, .projectsAdd:
      return Self.projectRefusal(command)
    case .profilesAdd(let input):
      // The command checks every field and answers with its own errors. The Host checks what
      // must hold before the request is retained for the App lifetime: an ID that makes a
      // repeat safe, and a bounded size.
      guard UUID(uuidString: input.id) != nil else { return failure("Invalid Profile ID.") }
      guard
        Self.isBounded([
          input.name, input.runtime, input.model, input.reasoningEffort, input.executionMode,
          input.duplicateOf, input.sourceRevision,
        ])
      else { return failure("The Profile request is too large.") }
    case .profilesUpdate(let input):
      guard UUID(uuidString: input.id) != nil else { return failure("Invalid Profile ID.") }
      guard
        Self.isBounded([
          input.baseRevision, input.name, input.model, input.reasoningEffort, input.executionMode,
        ])
      else { return failure("The Profile request is too large.") }
    case .agentsInput(let input), .agentsDispatch(let input):
      guard UUID(uuidString: input.pane) != nil, input.prompt.utf8.count <= MirrorWire.maximumInput
      else {
        return failure("Invalid dispatch target or prompt size.")
      }
    case .send:
      return failure(
        "Host cannot verify an empty shell command line. Use an Agent Profile or control the shell on Host."
      )
    case .promptRespond, .agentKeys:
      // The Mirror Host handles these itself; they never reach the CLI router.
      return failure("Prompt answers and keys go to the Mirror Host.")
    case .create(let input):
      guard input.resource == "tab", input.background,
        input.launch == nil || input.launch?.profile.isEmpty == false,
        (input.launch?.prompt?.utf8.count ?? 0) <= MirrorWire.maximumInput
      else { return failure("Choose a valid Host Profile and a prompt within the size limit.") }
    }
    return nil
  }

  /// A person starts a mirror session and reads the reply, so a Profile launch is interactive: the
  /// prompt goes in as typed, without a dispatch receipt and its completion protocol (docs-ai 089).
  static func personalKickoff(_ envelope: CommandEnvelope) -> CommandEnvelope {
    guard case .create(let input) = envelope.command, let launch = input.launch else { return envelope }
    return CommandEnvelope(
      output: envelope.output,
      command: .create(
        CreateInput(
          resource: input.resource, selector: input.selector, path: input.path, direction: input.direction,
          launch: CreateLaunchInput(profile: launch.profile, prompt: launch.prompt, interactive: true),
          background: input.background)))
  }

  /// The paths of a project command, before the command runs (docs-ai 099 C1b).
  private static func projectRefusal(_ command: MirrorCommandRequest.Command) -> MirrorJSON? {
    let paths: [String] =
      switch command {
      case .foldersList(let input): input.path.map { [$0] } ?? []
      case .projectsResolve(let input): [input.path]
      case .projectsAdd(let input): [input.path, input.expectedRoot]
      default: []
      }
    return paths.lazy.compactMap(refusal(path:)).first
  }

  /// A remote path names a folder on the Mac in full: no path relative to an unknown
  /// directory, and a bounded size.
  private static func refusal(path: String) -> MirrorJSON? {
    guard path.hasPrefix("/") else { return failure("The path must be absolute.") }
    guard path.utf8.count <= MirrorWire.maximumInput, !path.contains("\0") else {
      return failure("The path is not valid.")
    }
    return nil
  }

  private static func isBounded(_ fields: [String?]) -> Bool {
    fields.reduce(0) { $0 + ($1?.utf8.count ?? 0) } <= MirrorWire.maximumInput
  }

  /// The change to show on the Mac: a Profile that this request stored. A repeat that found
  /// the Profile already there (`created` false) stored nothing.
  static func remoteChange(
    for command: MirrorCommandRequest.Command, response: CommandResponse
  ) -> MirrorRemoteChange? {
    // A project that this request added; a repeat or a folder the Mac had stored nothing.
    if case .projectsAdd = command {
      if response.ok, let project = try? response.data?.decode(as: ProjectsCommandProject.self) {
        return project.alreadyAdded ? nil : .projectAdded(name: project.name)
      }
      // The project was stored, but did not load in time: the list of the Mac changed all the same.
      if let added = try? response.error?.details?.decode(as: ProjectsAddedDetails.self), added.added {
        return .projectAdded(name: added.name)
      }
      return nil
    }
    guard response.ok, let payload = try? response.data?.decode(as: ProfilesWriteCommandPayload.self) else {
      return nil
    }
    let unrestricted = payload.profile.effectiveExecutionMode == .unrestricted
    switch command {
    case .profilesAdd where payload.created == true:
      return .profileAdded(name: payload.profile.name, unrestricted: unrestricted)
    case .profilesUpdate:
      return .profileUpdated(name: payload.profile.name, unrestricted: unrestricted)
    default:
      return nil
    }
  }

  private func failure(_ message: String) -> MirrorJSON { Self.failure(message) }

  private static let encodingFailure = failure(
    "Could not encode the command result. Check Host before retrying.",
    code: "REMOTE_COMMAND_UNCONFIRMED")

  static func failure(_ message: String, code: String = "REMOTE_COMMAND_REJECTED")
    -> MirrorJSON
  {
    .object([
      "ok": .bool(false), "command": .string("remote"),
      "schema_version": .string("prowl.remote.command.v1"),
      "error": .object(["code": .string(code), "message": .string(message)]),
    ])
  }
}
