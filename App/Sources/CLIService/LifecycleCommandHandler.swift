import Foundation
import ProwlCLIShared

struct LifecycleResolvedTarget: Sendable, Equatable {
  let resource: LifecycleResource
  let target: TabResolvedTarget
}

/// The gone record that a Profile launch resumes (`prowl agents resume`, docs-ai 103 A6a).
struct CLIProfileResume: Sendable, Equatable {
  let agentID: String
  let sessionID: String
}

struct CLIProfileLaunchRequest: Sendable, Equatable {
  let resource: LifecycleResource
  let target: TabResolvedTarget
  let profile: AgentProfile
  let prompt: String?
  let path: String?
  let direction: CreatePaneDirection?
  let background: Bool
  /// Present only for a CLI prompted launch. Internal launchers opt in
  /// explicitly rather than inheriting the dispatch protocol by accident.
  let dispatchID: String?
  /// Frozen async preflight result. Nil before preparation and in legacy unit seams.
  var preparedLaunch: PreparedAgentProfileLaunch?
  /// Present only for `prowl agents resume`; the launch has no prompt then.
  let resume: CLIProfileResume?
  /// Only for the launch of a member of a Mission.
  var systemPromptFile: URL?
  /// The commands that the agent runs without a question to the person, when its runtime has such a rule.
  var allowedCommands: [String] = []
  /// The agent becomes a member of a Mission, so Prowl must be able to identify its commands.
  var startsMember = false
  /// The worktree in which the member can commit. Nil for a coordinator.
  var gitWorktreePath: String?
  /// The agent record of a member that gets a new session. The launch starts no record of its own.
  var restartedAgentID: String?
  /// Replaces the prompt that the plan was made with. The ID of a task is not known before the launch.
  var firstText: String?
  /// False only when Prowl let nothing but its own socket through (docs-ai 103.045). Known after the preparation.
  var hasNetwork: Bool { preparedLaunch?.context.request.plan.reachesOnlyProwl != true }

  init(
    resource: LifecycleResource,
    target: TabResolvedTarget,
    profile: AgentProfile,
    prompt: String?,
    path: String?,
    direction: CreatePaneDirection?,
    background: Bool,
    dispatchID: String?,
    preparedLaunch: PreparedAgentProfileLaunch? = nil,
    resume: CLIProfileResume? = nil
  ) {
    self.resource = resource
    self.target = target
    self.profile = profile
    self.prompt = prompt
    self.path = path
    self.direction = direction
    self.background = background
    self.dispatchID = dispatchID
    self.preparedLaunch = preparedLaunch
    self.resume = resume
  }
}

enum CLIProfileLookupError: Error {
  case notFound(String)
  case notUnique(String)
}

enum CLIProfileLaunchFailure: Error, Equatable, Sendable {
  case invalidArgument(String)
  case createFailed(String)

  static func planning(_ error: any Error, profile: AgentProfile) -> Self {
    if let runtimeError = error as? AgentRuntimeError {
      switch runtimeError {
      case .unsupportedStartIntent:
        return .invalidArgument("Agent Profile “\(profile.name)” does not support kickoff prompts.")
      case .unsupportedAgent:
        return .createFailed("Agent Profile “\(profile.name)” uses an unsupported runtime.")
      }
    }
    if let planningError = error as? AgentProfileLaunchPlanError {
      switch planningError {
      case .runtimeUnavailable:
        return .createFailed("Agent Profile “\(profile.name)” uses an unavailable runtime.")
      case .accountIsolationUnsupported:
        return .createFailed("Agent Profile “\(profile.name)” cannot use a dedicated home.")
      case .promptContainsNUL:
        return .invalidArgument("The kickoff prompt must not contain NUL bytes.")
      case .promptArgumentUnavailable:
        return .createFailed("Agent Profile “\(profile.name)” produced an invalid prompted invocation.")
      case .dispatchRequiresPrompt:
        return .createFailed("Agent Profile “\(profile.name)” produced an invalid dispatch launch.")
      case .resumeSessionInvalid:
        return .createFailed("Agent Profile “\(profile.name)” cannot resume a session with this ID.")
      case .homeEscapesBase:
        return .createFailed("Agent Profile “\(profile.name)” resolved outside the managed home directory.")
      case .homeIsSymbolicLink:
        return .createFailed("Agent Profile “\(profile.name)” has a symbolic-link managed home.")
      }
    }
    return .createFailed("Failed to prepare Agent Profile “\(profile.name)”.")
  }

  static func creation(_ error: AgentProfileLaunchError, profile: AgentProfile) -> Self {
    let message =
      switch error {
      case .homeProvisioningFailed:
        "Failed to provision the managed home for Agent Profile “\(profile.name)”."
      case .splitAnchorUnavailable, .splitCreationFailed(.anchorNotFound):
        "The split anchor for Agent Profile “\(profile.name)” is no longer available."
      case .splitCreationFailed(.insertionFailed):
        "Failed to insert the split for Agent Profile “\(profile.name)”."
      case .splitCreationFailed(.remoteFolder):
        "Agent Profile “\(profile.name)” cannot launch in a remote folder yet."
      case .tabCreationFailed:
        "Failed to create a tab for Agent Profile “\(profile.name)”."
      case .launchedSurfaceMissing:
        "The tab for Agent Profile “\(profile.name)” was created without a terminal surface."
      case .hookRegistrationFailed:
        "The managed signal channel for Agent Profile “\(profile.name)” could not be registered."
      case .surfaceCreationFailed:
        "The terminal surface for Agent Profile “\(profile.name)” could not be created."
      case .preparationCancelled:
        "Agent Profile “\(profile.name)” launch preparation was cancelled."
      case .memberNeedsCodexOptOut:
        "Agent Profile “\(profile.name)” cannot run a member of a Mission: Prowl could not check that this Codex "
          + "accepts --no-daemon (0.156 or later). Try again, or add --no-daemon to the arguments of the profile."
      case .unavailable:
        "Agent Profile “\(profile.name)” cannot launch in a remote folder yet."
      }
    return .createFailed(message)
  }
}

private nonisolated enum LocalDirectoryCheck: Sendable {
  case usable
  case missing
  case notDirectory

  init(path: String) {
    var info = stat()
    if stat(path, &info) == 0 {
      self = info.st_mode & S_IFMT == S_IFDIR ? .usable : .notDirectory
    } else {
      // Another error (for example, macOS denies Prowl the folder) does not show that the
      // folder is missing. The shell in the new tab then reports it.
      self = errno == ENOENT || errno == ENOTDIR ? .missing : .usable
    }
  }
}

@MainActor
final class LifecycleCommandHandler: CommandHandler {
  typealias ResolveCreateTargetProvider = @MainActor (TargetSelector) -> Result<TabResolvedTarget, TargetResolverError>
  typealias ResolveCloseTargetProvider =
    @MainActor (TargetSelector) -> Result<LifecycleResolvedTarget, TargetResolverError>
  typealias CreateTabProvider = @MainActor (TabResolvedTarget, String?) -> TabResolvedTarget?
  typealias CreatePaneProvider = @MainActor (TabResolvedTarget, CreatePaneDirection) -> TabResolvedTarget?
  typealias ProfilesProvider = @MainActor () -> [AgentProfile]
  typealias ResolveCaller = @MainActor (CLICommandContext) -> CallerPane?
  typealias PrepareProfileLaunchProvider =
    @MainActor (CLIProfileLaunchRequest) async -> Result<CLIProfileLaunchRequest, CLIProfileLaunchFailure>
  typealias ProfileLaunchProvider =
    @MainActor (CLIProfileLaunchRequest) -> Result<TabResolvedTarget, CLIProfileLaunchFailure>
  typealias CancelProfilePreparationProvider = @MainActor (CLIProfileLaunchRequest) -> Void
  typealias IssueDispatchProvider =
    @MainActor (DispatchTaskRequest) -> Result<DispatchPendingRecord, AgentDispatchStoreError>
  typealias BindDispatchProvider =
    @MainActor (String, TabResolvedTarget) -> Result<Void, AgentDispatchStoreError>
  typealias CancelDispatchProvider = @MainActor (String) -> Void
  typealias RollbackProfileLaunchProvider = @MainActor (LifecycleResource, TabResolvedTarget) -> Void
  typealias CloseTabProvider = @MainActor (TabResolvedTarget, Bool) async -> Bool
  typealias ClosePaneProvider = @MainActor (TabResolvedTarget, Bool) async -> Bool

  private let resolveTabCreationTarget: ResolveCreateTargetProvider
  private let resolveCreateTarget: ResolveCreateTargetProvider
  private let resolveCloseTarget: ResolveCloseTargetProvider
  private let createTab: CreateTabProvider
  private let createBackgroundTab: CreateTabProvider?
  private let createPane: CreatePaneProvider
  private let profiles: ProfilesProvider
  private let resolveCaller: ResolveCaller
  private let prepareAgentProfile: PrepareProfileLaunchProvider
  private let launchAgentProfile: ProfileLaunchProvider
  private let cancelProfilePreparation: CancelProfilePreparationProvider
  private let issueDispatch: IssueDispatchProvider
  private let bindDispatch: BindDispatchProvider
  private let cancelDispatch: CancelDispatchProvider
  private let rollbackProfileLaunch: RollbackProfileLaunchProvider
  private let closeTab: CloseTabProvider
  private let closePane: ClosePaneProvider
  private let closeRules: CLICloseRules

  init(
    resolveCreateTarget: @escaping ResolveCreateTargetProvider,
    resolveCloseTarget: @escaping ResolveCloseTargetProvider,
    createTab: @escaping CreateTabProvider,
    createPane: @escaping CreatePaneProvider,
    createBackgroundTab: CreateTabProvider? = nil,
    resolveTabCreationTarget: ResolveCreateTargetProvider? = nil,
    profiles: @escaping ProfilesProvider = { [] },
    resolveCaller: @escaping ResolveCaller = { _ in nil },
    prepareAgentProfile: @escaping PrepareProfileLaunchProvider = { .success($0) },
    launchAgentProfile: @escaping ProfileLaunchProvider = {
      _ in .failure(.createFailed("Failed to launch the Agent Profile."))
    },
    cancelProfilePreparation: @escaping CancelProfilePreparationProvider = { _ in },
    issueDispatch: @escaping IssueDispatchProvider = { _ in .failure(.capacityExceeded) },
    bindDispatch: @escaping BindDispatchProvider = { _, _ in .failure(.notFound) },
    cancelDispatch: @escaping CancelDispatchProvider = { _ in },
    rollbackProfileLaunch: @escaping RollbackProfileLaunchProvider = { _, _ in },
    closeTab: @escaping CloseTabProvider,
    closePane: @escaping ClosePaneProvider,
    closeRules: CLICloseRules = CLICloseRules()
  ) {
    self.resolveTabCreationTarget = resolveTabCreationTarget ?? resolveCreateTarget
    self.resolveCreateTarget = resolveCreateTarget
    self.resolveCloseTarget = resolveCloseTarget
    self.createTab = createTab
    self.createBackgroundTab = createBackgroundTab
    self.createPane = createPane
    self.profiles = profiles
    self.resolveCaller = resolveCaller
    self.prepareAgentProfile = prepareAgentProfile
    self.launchAgentProfile = launchAgentProfile
    self.cancelProfilePreparation = cancelProfilePreparation
    self.issueDispatch = issueDispatch
    self.bindDispatch = bindDispatch
    self.cancelDispatch = cancelDispatch
    self.rollbackProfileLaunch = rollbackProfileLaunch
    self.closeTab = closeTab
    self.closePane = closePane
    self.closeRules = closeRules
  }

  func handle(envelope: CommandEnvelope) async -> CommandResponse {
    await handle(envelope: envelope, context: CLICommandContext())
  }

  func handle(envelope: CommandEnvelope, context: CLICommandContext) async -> CommandResponse {
    switch envelope.command {
    case .create(let input):
      return await handleCreate(input, context: context)
    case .close(let input):
      return await handleClose(input, context: context)
    default:
      return errorResponse(
        command: envelope.command.name, code: CLIErrorCode.invalidArgument, message: "Invalid command.")
    }
  }

  private func handleCreate(_ input: CreateInput, context: CLICommandContext) async -> CommandResponse {
    if let launch = input.launch, launch.notify == true, launch.interactive || launch.prompt == nil {
      return errorResponse(
        command: "create", code: CLIErrorCode.invalidArgument, message: "--notify requires a prompted dispatch.")
    }
    if let launch = input.launch, launch.serves != nil, launch.interactive || launch.prompt == nil {
      return errorResponse(
        command: "create", code: CLIErrorCode.invalidArgument, message: "--serves requires a prompted dispatch.")
    }
    if let prompt = input.launch?.prompt {
      if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return errorResponse(
          command: "create",
          code: CLIErrorCode.emptyInput,
          message: "The kickoff prompt is empty."
        )
      }
      if prompt.contains("\0") {
        return errorResponse(
          command: "create",
          code: CLIErrorCode.invalidArgument,
          message: "The kickoff prompt must not contain NUL bytes."
        )
      }
      if prompt.utf8.count > CreateLaunchInput.maximumPromptUTF8ByteCount {
        return errorResponse(
          command: "create",
          code: CLIErrorCode.invalidArgument,
          message: "The kickoff prompt exceeds the 256 KiB UTF-8 limit."
        )
      }
    }
    switch input.resource {
    case .tab:
      return await handleCreateTab(input, context: context)
    case .pane:
      return await handleCreatePane(input)
    }
  }

  /// The worktree that owns the new tab. Without one, it is the worktree of the caller's pane,
  /// never the focused one: the focus can change before the command runs.
  private func tabOwner(_ selector: TargetSelector, context: CLICommandContext) -> TargetSelector? {
    switch selector {
    case .worktree: selector
    case .none: resolveCaller(context).map { .worktree($0.worktreeID) }
    case .tab, .pane, .auto: nil
    }
  }

  private func handleCreateTab(_ input: CreateInput, context: CLICommandContext) async -> CommandResponse {
    guard input.direction == nil, let owner = tabOwner(input.selector, context: context) else {
      return errorResponse(
        command: "create",
        code: CLIErrorCode.invalidArgument,
        message:
          "Outside a Prowl pane, create tab requires a worktree. It does not accept a pane, a tab, or a direction."
      )
    }
    guard input.launch != nil || !input.background || createBackgroundTab != nil else {
      return backgroundRequiresProfileError()
    }

    let target: TabResolvedTarget
    switch resolveTabCreationTarget(owner) {
    case .success(let resolved):
      target = resolved
    case .failure(let error):
      return error.commandResponse(command: "create")
    }
    let path: String?
    switch await tabDirectory(input.path, target: target) {
    case .success(let directory): path = directory
    case .failure(let error): return errorResponse(command: "create", code: error.code, message: error.message)
    }
    if let launch = input.launch {
      return await handleProfileLaunch(
        input: input,
        launch: launch,
        target: target,
        path: path
      )
    }
    let create = input.background ? createBackgroundTab : createTab
    guard let createdTarget = create?(target, path) else {
      return errorResponse(
        command: "create", code: CLIErrorCode.createFailed, message: "Failed to create tab.")
    }
    return success(command: "create", resource: .tab, target: createdTarget)
  }

  private struct TabDirectoryError: Error {
    let code: String
    let message: String
  }

  /// The folder that a new tab starts in. The worktree only owns the tab, as it does for a
  /// pane that changes its directory, so a local folder can be anywhere on this Mac.
  private func tabDirectory(
    _ path: String?, target: TabResolvedTarget
  ) async -> Result<String?, TabDirectoryError> {
    guard let path else { return .success(nil) }
    // A remote folder's path is on its host: nothing on this Mac can check that it exists, so it
    // must be inside the folder by its text (docs-ai 084 C3c). An Agent Profile launch refuses a
    // remote folder with its own reason.
    if RepositoryLocation.hasRemoteForm(target.worktreeID) {
      guard let allowed = allowedTabPath(path, worktreePath: target.worktreePath, isRemote: true) else {
        return .failure(
          .init(code: CLIErrorCode.pathNotAllowed, message: "Tab path must be inside the remote folder."))
      }
      return .success(allowed)
    }
    let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    // A volume that does not answer must not stop the main thread.
    switch await Task.detached(operation: { LocalDirectoryCheck(path: directory) }).value {
    case .usable: return .success(directory)
    case .missing:
      return .failure(.init(code: CLIErrorCode.pathNotFound, message: "No folder at \(directory)."))
    case .notDirectory:
      return .failure(.init(code: CLIErrorCode.pathNotDirectory, message: "\(directory) is not a folder."))
    }
  }

  private func handleCreatePane(_ input: CreateInput) async -> CommandResponse {
    guard case .pane = input.selector, input.path == nil, let direction = input.direction else {
      return errorResponse(
        command: "create",
        code: CLIErrorCode.invalidArgument,
        message: "create pane requires a pane target and an explicit direction."
      )
    }
    guard input.launch != nil || !input.background else {
      return backgroundRequiresProfileError()
    }

    let anchor: TabResolvedTarget
    switch resolveCreateTarget(input.selector) {
    case .success(let resolved):
      anchor = resolved
    case .failure(let error):
      return error.commandResponse(command: "create")
    }

    if let launch = input.launch {
      return await handleProfileLaunch(
        input: input,
        launch: launch,
        target: anchor,
        path: nil
      )
    }
    guard let createdTarget = createPane(anchor, direction) else {
      return errorResponse(command: "create", code: CLIErrorCode.createFailed, message: "Failed to create pane.")
    }
    return success(
      command: "create",
      resource: .pane,
      target: createdTarget,
      anchor: anchor,
      direction: direction
    )
  }

  private func handleProfileLaunch(
    input: CreateInput,
    launch: CreateLaunchInput,
    target: TabResolvedTarget,
    path: String?
  ) async -> CommandResponse {
    let profile: AgentProfile
    switch Self.resolveProfile(launch.profile, in: profiles()) {
    case .success(let resolved):
      profile = resolved
    case .failure(.notFound(let message)):
      return errorResponse(command: "create", code: CLIErrorCode.profileNotFound, message: message)
    case .failure(.notUnique(let message)):
      return errorResponse(command: "create", code: CLIErrorCode.profileNotUnique, message: message)
    }

    let request = CLIProfileLaunchRequest(
      resource: input.resource,
      target: target,
      profile: profile,
      prompt: launch.prompt,
      path: path,
      direction: input.direction,
      background: input.background,
      dispatchID: nil
    )
    let preparation = await preparedProfileRequest(request)
    if let response = preparation.response { return response }
    guard let preparedRequest = preparation.request else {
      return errorResponse(
        command: "create",
        code: CLIErrorCode.createFailed,
        message: "Failed to prepare the Agent Profile launch."
      )
    }

    if Task.isCancelled {
      cancelProfilePreparation(preparedRequest)
      return cancelledPreparationResponse()
    }
    // An interactive kickoff (Remote Mirror) has a person reading the reply; nothing waits on a receipt.
    let dispatchResult = launch.interactive ? (record: nil, response: nil) : issuedDispatch(launch)
    if let response = dispatchResult.response {
      cancelProfilePreparation(preparedRequest)
      return response
    }
    let dispatch = dispatchResult.record
    let pairedRequest = CLIProfileLaunchRequest(
      resource: preparedRequest.resource,
      target: preparedRequest.target,
      profile: preparedRequest.profile,
      prompt: preparedRequest.prompt,
      path: preparedRequest.path,
      direction: preparedRequest.direction,
      background: preparedRequest.background,
      dispatchID: dispatch?.id,
      preparedLaunch: preparedRequest.preparedLaunch
    )
    let createdTarget: TabResolvedTarget
    switch launchAgentProfile(pairedRequest) {
    case .success(let target):
      createdTarget = target
    case .failure(.invalidArgument(let message)):
      if let dispatch { cancelDispatch(dispatch.id) }
      cancelProfilePreparation(preparedRequest)
      return errorResponse(command: "create", code: CLIErrorCode.invalidArgument, message: message)
    case .failure(.createFailed(let message)):
      if let dispatch { cancelDispatch(dispatch.id) }
      cancelProfilePreparation(preparedRequest)
      return errorResponse(command: "create", code: CLIErrorCode.createFailed, message: message)
    }
    if let dispatch {
      switch bindDispatch(dispatch.id, createdTarget) {
      case .success:
        break
      case .failure:
        rollbackProfileLaunch(input.resource, createdTarget)
        cancelDispatch(dispatch.id)
        return errorResponse(
          command: "create",
          code: CLIErrorCode.createFailed,
          message: "The prompted Agent Profile launch could not be bound to its dispatch receipt."
        )
      }
    }
    return success(
      command: "create",
      resource: input.resource,
      target: createdTarget,
      anchor: input.resource == .pane ? target : nil,
      direction: input.direction,
      launch: LifecycleCommandLaunch(
        profileID: profile.id.uuidString,
        profileName: profile.name,
        agent: profile.runtime.agent.rawValue
      ),
      dispatch: dispatch,
      warnings: preparedRequest.preparedLaunch?.warnings
    )
  }

  private func preparedProfileRequest(
    _ request: CLIProfileLaunchRequest
  ) async -> (request: CLIProfileLaunchRequest?, response: CommandResponse?) {
    switch await prepareAgentProfile(request) {
    case .success(let prepared):
      return (prepared, nil)
    case .failure(.invalidArgument(let message)):
      return (nil, errorResponse(command: "create", code: CLIErrorCode.invalidArgument, message: message))
    case .failure(.createFailed(let message)):
      return (nil, errorResponse(command: "create", code: CLIErrorCode.createFailed, message: message))
    }
  }

  private func cancelledPreparationResponse() -> CommandResponse {
    errorResponse(
      command: "create",
      code: CLIErrorCode.createFailed,
      message: "Agent Profile launch preparation was cancelled."
    )
  }

  private func issuedDispatch(
    _ launch: CreateLaunchInput
  ) -> (record: DispatchPendingRecord?, response: CommandResponse?) {
    guard let prompt = launch.prompt else { return (nil, nil) }
    switch issueDispatch(.init(prompt: prompt, serves: launch.serves, notify: launch.notify == true)) {
    case .failure(.inboxRequired):
      return (
        nil,
        errorResponse(
          command: "create", code: CLIErrorCode.inboxContextRequired, message: DispatchTaskRequest.inboxRequired)
      )
    case .failure(.parentRequired):
      return (
        nil,
        errorResponse(command: "create", code: CLIErrorCode.taskIDRequired, message: DispatchTaskRequest.parentRequired)
      )
    case .failure(.invalidParent):
      return (
        nil,
        errorResponse(command: "create", code: CLIErrorCode.invalidArgument, message: DispatchTaskRequest.invalidParent)
      )
    case .success(let record):
      return (record, nil)
    case .failure:
      return (
        nil,
        errorResponse(
          command: "create",
          code: CLIErrorCode.dispatchCapacityExceeded,
          message: "All dispatch receipt slots are occupied by pending work; "
            + "complete or abandon a dispatch before launching another prompted task."
        )
      )
    }
  }

  static func resolveProfile(
    _ reference: String, in allProfiles: [AgentProfile]
  ) -> Result<AgentProfile, CLIProfileLookupError> {
    if let id = UUID(uuidString: reference),
      let profile = allProfiles.first(where: { $0.id == id })
    {
      guard profile.isEnabled else {
        return .failure(.notFound("Agent Profile “\(profile.name)” is disabled."))
      }
      return .success(profile)
    }
    let enabledProfiles = allProfiles.filter(\.isEnabled)
    let named = enabledProfiles.filter { $0.name == reference }
    switch named.count {
    case 1:
      return .success(named[0])
    case 0:
      return .failure(.notFound("No enabled Agent Profile matches “\(reference)”."))
    default:
      return .failure(.notUnique("Multiple enabled Agent Profiles are named “\(reference)”; use a UUID."))
    }
  }

  private func backgroundRequiresProfileError() -> CommandResponse {
    errorResponse(
      command: "create",
      code: CLIErrorCode.invalidArgument,
      message: "--background requires an Agent Profile launch."
    )
  }

  private func handleClose(_ input: CloseInput, context: CLICommandContext) async -> CommandResponse {
    guard !input.selector.isNone else {
      return errorResponse(
        command: "close",
        code: CLIErrorCode.invalidArgument,
        message: "close requires an explicit pane or tab target."
      )
    }

    let resolved: LifecycleResolvedTarget
    switch resolveCloseTarget(input.selector) {
    case .success(let target):
      resolved = target
    case .failure(let error):
      return error.commandResponse(command: "close")
    }

    let close =
      switch resolved.resource {
      case .tab: closeTab
      case .pane: closePane
      }
    do {
      let unseen = try await closeRules.close(
        resolved, force: input.force, context: context, failureCode: CLIErrorCode.closeFailed, using: close)
      return success(
        command: "close", resource: resolved.resource, target: resolved.target,
        warnings: unseen.isEmpty ? nil : [Self.unseenResultWarning(unseen)])
    } catch {
      return CommandResponse(
        ok: false, command: "close", schemaVersion: "prowl.cli.close.v1", error: error.error)
    }
  }

  private static func unseenResultWarning(_ panes: [String]) -> LifecycleCommandWarning {
    let noun = panes.count == 1 ? "pane" : "panes"
    return .init(
      code: .unseenResult,
      message: "Prowl closed \(panes.count) \(noun) with an agent result that nobody viewed in Prowl: "
        + panes.joined(separator: ", "))
  }

  private func success(
    command: String,
    resource: LifecycleResource,
    target: TabResolvedTarget,
    anchor: TabResolvedTarget? = nil,
    direction: CreatePaneDirection? = nil,
    launch: LifecycleCommandLaunch? = nil,
    dispatch: DispatchPendingRecord? = nil,
    warnings: [LifecycleCommandWarning]? = nil
  ) -> CommandResponse {
    do {
      return try CommandResponse(
        ok: true,
        command: command,
        schemaVersion: "prowl.cli.\(command).v1",
        data: RawJSON(
          encoding: LifecycleCommandPayload(
            resource: resource,
            anchor: anchor.map { makePayloadTarget(from: $0) },
            direction: direction,
            launch: launch,
            dispatch: dispatch,
            warnings: warnings,
            target: makePayloadTarget(from: target)
          )
        )
      )
    } catch {
      return errorResponse(command: command, code: CLIErrorCode.createFailed, message: "Failed to encode response.")
    }
  }

  private func makePayloadTarget(from target: TabResolvedTarget) -> TabTarget {
    TabTarget(from: target)
  }

  private func errorResponse(command: String, code: String, message: String) -> CommandResponse {
    CommandResponse(
      ok: false,
      command: command,
      schemaVersion: "prowl.cli.\(command).v1",
      error: CommandError(code: code, message: message)
    )
  }
}

extension CreatePaneDirection {
  var terminalSplitDirection: UserCustomSplitDirection {
    switch self {
    case .right: .right
    case .left: .left
    case .upward: .top
    case .down: .down
    }
  }
}
