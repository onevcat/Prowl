import Foundation
import Observation

/// One connection to a Host for what is not a pane: pairing, the pane roster, launching.
/// A pane that is opened gets its own `MirrorSession`; this one keeps listing (docs-ai 088).
@MainActor
@Observable
final class MirrorHostSession {
  enum Status: Equatable {
    case idle
    case connecting
    case ready
    case failed(String)

    var label: String {
      switch self {
      case .idle: String(localized: "Not connected")
      case .connecting: String(localized: "Connecting…")
      case .ready: String(localized: "Connected")
      case .failed(let reason): reason
      }
    }
  }

  private(set) var configuration: MirrorSavedConnection
  private(set) var status: Status = .idle
  private(set) var panes: [MirrorPaneDescriptor] = []
  private(set) var capabilities: Set<String> = []
  private(set) var hostRunID: UUID?
  private(set) var lastRefreshedAt: Date?
  /// The Mac's computer name from the last roster (docs-ai 089).
  private(set) var hostName: String?
  /// Called once the Host verified the device; carries the credential-bearing configuration.
  var onVerified: ((MirrorSavedConnection) -> Void)?

  /// False when another attempt cannot help: the Host rejected this device's key. The Host
  /// counts each rejected attempt against this address and stops answering it after 12 in a
  /// minute, which would shut out a new pairing too.
  var retriesAutomatically: Bool {
    if case .failed(let reason) = status { return reason != MirrorConnection.unrecognizedDevice }
    return true
  }

  var supportsConversation: Bool { capabilities.contains("conversation-v1") }
  var supportsLaunch: Bool { capabilities.contains("launch-profile") }
  /// The Host can create and change Agent Profiles for this device (docs-ai 099).
  var supportsProfileEdit: Bool { capabilities.contains("profile-edit-v1") }
  /// The Host can add a folder on the Mac as a project for this device (docs-ai 099).
  var supportsProjectAdd: Bool { capabilities.contains("project-add-v1") }
  var supportsShellLaunch: Bool { capabilities.contains("launch-shell") }
  /// `nil` until the Host listed its capabilities on this connection.
  var supportsPush: Bool? { status == .ready ? capabilities.contains(MirrorPushContract.capability) : nil }

  @ObservationIgnored private var transport: (any MirrorTransport)?
  /// This connection already asked the Host to compress (docs-ai 097).
  @ObservationIgnored private var requestedCompression = false
  @ObservationIgnored private var generation = UUID()
  /// The pane this device just stopped mirroring, and how many rosters may still call it busy.
  @ObservationIgnored private var releasedPane: (id: UUID, rosters: Int)?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  @ObservationIgnored private var pendingCommands: [UUID: PendingCommand] = [:]
  /// A command is in flight or about to go out. The others wait in `commandWaiters`.
  @ObservationIgnored private var commandTurnTaken = false
  @ObservationIgnored private var commandWaiters: [CommandWaiter] = []
  /// This side gave up a command that the Host may still be at work on (a timeout, or a
  /// caller that left). The next command goes on a new connection.
  @ObservationIgnored private var abandonedCommand = false
  @ObservationIgnored private var connectTimeout: Task<Void, Never>?
  /// How long a connection may stay unanswered before it counts as failed.
  static let connectTimeoutDuration: Duration = .seconds(10)
  @ObservationIgnored private let clock: any Clock<Duration>
  @ObservationIgnored private let refreshInterval: Duration
  @ObservationIgnored private let makeTransport: (MirrorSavedConnection) throws -> any MirrorTransport
  @ObservationIgnored private let push: MirrorPushCoordinator
  /// The connection that already asked for push registration; each connection asks once.
  @ObservationIgnored private var pushRegistrationAttempt: UUID?
  /// The push token that this connection registered last.
  @ObservationIgnored private var registeredPushToken: String?
  /// The connection that already replaced a token the Host called gone; once per connection,
  /// so that a Host that keeps refusing cannot make the phone loop.
  @ObservationIgnored private var goneTokenReplacement: UUID?

  private struct PendingCommand {
    let continuation: CheckedContinuation<MirrorJSON, any Error>
    let timeout: Task<Void, Never>
  }

  private struct CommandWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, any Error>
  }

  enum CommandFailure: LocalizedError {
    case unavailable, disconnected, timedOut
    /// The connection belongs to another run of the Host than the one the command is bound
    /// to. The command was not sent.
    case hostRestarted
    var errorDescription: String? {
      switch self {
      case .unavailable: String(localized: "The Host is not connected or another command is pending.")
      case .disconnected: String(localized: "Connection lost before the Host confirmed the command.")
      case .timedOut: String(localized: "The Host did not confirm the command in time.")
      case .hostRestarted: String(localized: "Prowl on the Mac started again before it confirmed the command.")
      }
    }
  }

  /// Binds the sends of one request to one run of the Host (docs-ai 099). The first send
  /// records the run of the connection it goes out on. A repeat goes out only on a connection
  /// of that run: the Host keeps the first result of a request ID for one run, so on another
  /// run the same ID would be a second write.
  final class CommandRun {
    var id: UUID?
  }

  init(
    configuration: MirrorSavedConnection,
    clock: any Clock<Duration> = ContinuousClock(),
    refreshInterval: Duration = .seconds(3),
    makeTransport: @escaping (MirrorSavedConnection) throws -> any MirrorTransport = {
      MirrorRemoteConnection(configuration: $0)
    },
    push: MirrorPushCoordinator = .shared
  ) {
    self.configuration = configuration
    self.clock = clock
    self.refreshInterval = refreshInterval
    self.makeTransport = makeTransport
    self.push = push
  }

  func start() {
    guard transport == nil else { return }
    status = .connecting
    generation = UUID()
    let attempt = generation
    do {
      let channel = try makeTransport(configuration)
      transport = channel
      requestedCompression = false
      abandonedCommand = false
      channel.onEnrolled = { [weak self] enrolled in
        guard let self, self.generation == attempt else { return }
        self.configuration = enrolled
      }
      channel.onReady = { [weak self] in
        guard let self, self.generation == attempt else { return }
        self.connectTimeout?.cancel()
        self.connectTimeout = nil
        if let verified = self.transport?.verifiedConfiguration { self.configuration = verified }
        self.onVerified?(self.configuration)
        self.send(.list)
        self.scheduleRefresh()
      }
      channel.onMessage = { [weak self] message in
        guard let self, self.generation == attempt else { return }
        self.receive(message)
      }
      channel.onClose = { [weak self] reason in
        guard let self, self.generation == attempt else { return }
        self.connectTimeout?.cancel()
        self.connectTimeout = nil
        self.transport = nil
        self.refreshTask?.cancel()
        self.refreshTask = nil
        self.failPendingCommands(CommandFailure.disconnected)
        self.status = .failed(reason ?? String(localized: "Connection lost."))
      }
      channel.start()
      // A wrong code or a silent Host must not leave the screen on "Connecting…" forever.
      let clock = clock
      connectTimeout = Task { [weak self] in
        do { try await clock.sleep(for: Self.connectTimeoutDuration) } catch { return }
        guard let self, self.generation == attempt, self.status == .connecting else { return }
        self.transport?.close(nil)
        self.transport = nil
        self.status = .failed(String(localized: "The Host did not answer. Check the address, port and code."))
      }
    } catch {
      status = .failed(error.localizedDescription)
    }
  }

  func stop() {
    generation = UUID()
    connectTimeout?.cancel()
    connectTimeout = nil
    refreshTask?.cancel()
    refreshTask = nil
    failPendingCommands(CommandFailure.disconnected)
    let old = transport
    transport = nil
    old?.onClose = nil
    old?.close(nil)
    if status != .idle { status = .idle }
  }

  func retry() {
    stop()
    start()
  }

  /// Returns once this connection is no longer connecting: the Host listed its panes, the
  /// connection failed (also after `connectTimeoutDuration`), or it was stopped.
  func settled() async {
    while status == .connecting {
      await withCheckedContinuation { continuation in
        withObservationTracking { _ = status } onChange: { continuation.resume() }
      }
    }
  }

  func refresh() {
    guard status == .ready else { return }
    send(.list)
  }

  /// This device closed its mirror of `id`. The Host may answer a roster request before it has
  /// seen that connection end, and the row would say "Mirrored elsewhere" about this device.
  /// The next rosters do not mark the pane busy; one asked for now replaces them soon.
  func paneReleased(_ id: UUID) {
    releasedPane = (id, 2)
    if let index = panes.firstIndex(where: { $0.id == id }), panes[index].busy { panes[index].busy = false }
    refresh()
  }

  /// Runs one Host command on this connection, which has no pane subscription.
  ///
  /// A Host allows one command in progress for each connection and closes the connection on
  /// a second one (docs-ai 099, F12). So the commands of every caller wait in one queue and
  /// go out one at a time. A caller that is cancelled while it waits leaves the queue.
  ///
  /// A timeout or a cancellation ends only the wait on the phone: the Host can still be at
  /// work on that command. The next command then goes on a new connection.
  ///
  /// `requestID` is new for each call. A setup write passes the ID that it keeps for a
  /// repeat, and the `run` that binds its sends: the Host answers a repeated ID with its
  /// first result, during one run.
  func command(
    _ command: MirrorCommandRequest.Command, requestID: UUID = UUID(), run: CommandRun? = nil
  ) async throws -> MirrorJSON {
    try await waitForCommandTurn()
    defer { endCommandTurn() }
    if abandonedCommand {
      abandonedCommand = false
      retry()
      await settled()
    }
    guard status == .ready, transport != nil else { throw CommandFailure.unavailable }
    // The run is read here, after the connection is the one that the command goes out on.
    // A caller cannot do this test itself: this call can change the connection first.
    if let run {
      if let bound = run.id {
        guard hostRunID == bound else { throw CommandFailure.hostRestarted }
      } else {
        run.id = hostRunID
      }
    }
    let request = MirrorCommandRequest(requestID: requestID, request: .init(command: command))
    try Task.checkCancellation()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let clock = clock
        let timeout = Task { [weak self] in
          do { try await clock.sleep(for: .seconds(30)) } catch { return }
          self?.abandonCommand(request.requestID, CommandFailure.timedOut)
        }
        pendingCommands[request.requestID] = PendingCommand(continuation: continuation, timeout: timeout)
        send(.command(.init(subscriptionID: nil, commandRequest: request)))
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.abandonCommand(request.requestID, CancellationError()) }
    }
  }

  private func waitForCommandTurn() async throws {
    try Task.checkCancellation()
    guard commandTurnTaken else {
      commandTurnTaken = true
      return
    }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        commandWaiters.append(CommandWaiter(id: id, continuation: continuation))
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        guard let self, let index = self.commandWaiters.firstIndex(where: { $0.id == id }) else { return }
        self.commandWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
      }
    }
  }

  /// Gives the turn to the caller that waited longest, or frees it.
  private func endCommandTurn() {
    guard !commandWaiters.isEmpty else {
      commandTurnTaken = false
      return
    }
    commandWaiters.removeFirst().continuation.resume()
  }

  private func abandonCommand(_ id: UUID, _ error: any Error) {
    guard pendingCommands[id] != nil else { return }
    abandonedCommand = true
    finishCommand(id, .failure(error))
  }

  private func scheduleRefresh() {
    refreshTask?.cancel()
    let clock = clock
    let interval = refreshInterval
    refreshTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await clock.sleep(for: interval) } catch { return }
        guard let self, self.status == .ready else { return }
        self.send(.list)
      }
    }
  }

  private func finishCommand(_ id: UUID, _ result: Result<MirrorJSON, any Error>) {
    guard let pending = pendingCommands.removeValue(forKey: id) else { return }
    pending.timeout.cancel()
    pending.continuation.resume(with: result)
  }

  /// Notification settings changed (docs-ai 095 P3e): register again with the new kinds, or
  /// tell the Host to stop. Hosts without `push-v1` get nothing, since they close on unknown
  /// controls.
  func pushSettingsChanged() {
    guard status == .ready, capabilities.contains(MirrorPushContract.capability) else { return }
    if push.settings.isEnabled {
      pushRegistrationAttempt = nil
      registerForPush()
    } else {
      send(.pushUnregister)
    }
  }

  /// Once per connection: `pushRegister` when notifications are on and the Host has `push-v1`
  /// (docs-ai 095). The Host answers with `pushStatus`.
  private func registerForPush() {
    let attempt = generation
    guard pushRegistrationAttempt != attempt, let credential = configuration.credential else { return }
    pushRegistrationAttempt = attempt
    let capabilities = capabilities
    Task { [weak self, push] in
      let deliverable = { [weak self] in self?.generation == attempt && self?.status == .ready }
      guard
        let message = await push.registration(for: credential, capabilities: capabilities, deliverable: deliverable)
      else { return }
      guard let self, self.generation == attempt, self.status == .ready else { return }
      if case .pushRegister(let payload) = message { self.registeredPushToken = payload.pushToken }
      self.send(message)
    }
  }

  private func failPendingCommands(_ error: any Error) {
    for id in Array(pendingCommands.keys) { finishCommand(id, .failure(error)) }
  }

  private func send(_ message: MirrorMessage) { transport?.send(message, closeAfterSending: false) }

  private func receive(_ message: MirrorMessage) {
    switch message.kind {
    case .panes:
      var listed = (message.panes ?? []).sorted { ($0.projectName ?? "", $0.title) < ($1.projectName ?? "", $1.title) }
      if let released = releasedPane {
        if let index = listed.firstIndex(where: { $0.id == released.id }) { listed[index].busy = false }
        releasedPane = released.rosters > 1 ? (released.id, released.rosters - 1) : nil
      }
      panes = listed
      capabilities = Set(message.capabilities ?? [])
      // The roster repeats every few seconds; compressed, an unchanged list costs a few dozen bytes.
      if capabilities.contains(MirrorWireCompression.capability), !requestedCompression {
        requestedCompression = true
        send(.compress)
      }
      hostRunID = message.hostRunID
      if let name = message.hostName { hostName = name }
      lastRefreshedAt = Date()
      status = .ready
      registerForPush()
    case .commandResult:
      guard let response = message.commandResponse else { return }
      finishCommand(response.requestID, .success(response.response))
    case .ended:
      status = .failed(String(localized: "The Host stopped sharing."))
      transport?.close(nil)
    case .failure:
      status = .failed(message.error ?? String(localized: "The Host rejected the request."))
      transport?.close(nil)
    case .pushStatus:
      guard case .pushStatus(let payload) = message, let hostID = configuration.credential?.hostID else { return }
      push.received(payload, hostID: hostID)
      // The gateway no longer knows the token (docs-ai 095 M3): forget it and register a new one.
      if payload.tokenGone == true, let token = registeredPushToken, goneTokenReplacement != generation {
        goneTokenReplacement = generation
        registeredPushToken = nil
        push.tokenGone(token, hostID: hostID)
        pushRegistrationAttempt = nil
        registerForPush()
      }
    case .ping, .pong:
      break
    default:
      status = .failed(String(localized: "The Host sent an unexpected message."))
      transport?.close(nil)
    }
  }
}
