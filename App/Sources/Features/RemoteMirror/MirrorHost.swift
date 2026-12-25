import Foundation
import Network
import Observation
import ProwlCLIShared
import Security

@MainActor
@Observable
final class MirrorHost {
  private(set) var isRunning = false
  private(set) var isStarting = false
  private(set) var error: String?
  private(set) var pairingKey = ""
  private(set) var subscriberCount = 0 {
    // Subscription membership changes publish count, including takeovers with an unchanged count.
    didSet { updateDeviceActivity() }
  }
  private var devicePaneIDs: [UUID: Set<UUID>] = [:]
  /// Saved at each valid edit, so that a start at launch uses the endpoint shown in Settings
  /// and never a wider one from an earlier session (docs-ai 091).
  var address: String {
    didSet {
      guard address != oldValue, IPv4Address(address) != nil || IPv6Address(address) != nil else { return }
      defaults.set(address, forKey: "remoteMirrorHostAddress")
    }
  }
  var port: String {
    didSet {
      guard port != oldValue, let number = UInt16(port), number > 0 else { return }
      defaults.set(port, forKey: "remoteMirrorHostPort")
    }
  }
  /// **Send Notifications to Paired Devices** (docs-ai 095). Off by default: the Mac sends
  /// nothing to the push gateway until its user turns this on.
  var pushEnabled: Bool {
    didSet {
      guard pushEnabled != oldValue else { return }
      defaults.set(pushEnabled, forKey: "remoteMirrorPushEnabled")
      sendPushStatus(to: Set(devicePeers.values))
    }
  }
  @ObservationIgnored var commandService: MirrorCommandService?
  @ObservationIgnored private var commandPeers: [UUID: MirrorCommandRequest] = [:]
  @ObservationIgnored private var commandDevices: [UUID: UUID] = [:]
  var onStarted: (() -> Void)?
  var onStopped: (() -> Void)?
  @ObservationIgnored private let enabled: () -> Bool
  @ObservationIgnored private let source: any MirrorPaneSource
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private var listener: NWListener?
  @ObservationIgnored private var retiringListener: NWListener?
  @ObservationIgnored private var peers: [UUID: MirrorConnection] = [:]
  @ObservationIgnored private var pendingPeers: [UUID: MirrorConnection] = [:]
  @ObservationIgnored private var pendingOrder: [UUID] = []
  private(set) var pendingHandshakeCount = 0
  static let maximumPendingHandshakes = 8
  @ObservationIgnored private var subscriptions: [UUID: Subscription] = [:]
  /// `conversation-v1` feeds by pane. A feed outlives its subscription for a while so a
  /// reconnecting client can resume by sequence (docs-ai 087).
  @ObservationIgnored private var conversationFeeds: [UUID: MirrorConversationFeed] = [:]
  @ObservationIgnored private var conversationReleases: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private var screenPromptReads: [UUID: Date] = [:]
  static let conversationFeedRetention: Duration = .seconds(600)
  @ObservationIgnored private var pollTask: Task<Void, Never>?
  private(set) var hostRunID: UUID?
  @ObservationIgnored private var connectionAttempts = MirrorConnectionAttempts()

  private(set) var onlineDeviceIDs: Set<UUID> = []
  private(set) var devices: [MirrorPairedDevice] = []
  /// The last push to each device and how the gateway answered (docs-ai 095 M4). In memory
  /// only; Settings shows it so that a missing notification can be traced.
  private(set) var lastPushes: [UUID: MirrorPushDelivery] = [:]
  /// Set when the saved devices could not be read; an empty `devices` is then not a result.
  private(set) var deviceListError: String?
  /// The device that completed the current pairing window; cleared when a new code is issued.
  private(set) var lastPairedDevice: MirrorPairedDevice?
  private(set) var pairingExpiresAt: Date?
  @ObservationIgnored private var identity: MirrorHostIdentity?
  @ObservationIgnored private var pairingTask: Task<Void, Never>?
  @ObservationIgnored private var challenges: [UUID: Data] = [:]
  @ObservationIgnored private var pendingPairings: [UUID: MirrorDeviceCredential] = [:]
  @ObservationIgnored private var devicePeers: [UUID: UUID] = [:]
  /// Push controls sent on this connection; a connection with an entry understands `pushStatus`.
  @ObservationIgnored private var pushControlCounts: [UUID: Int] = [:]
  /// The token that the gateway no longer knows, by device. Kept in memory only: after a
  /// restart, one more push gets `410` and sets it again.
  @ObservationIgnored private var goneTokens: [UUID: String] = [:]
  @ObservationIgnored private var authenticationDeadlines: [UUID: Task<Void, Never>] = [:]
  @ObservationIgnored private let clock: any Clock<Duration>
  @ObservationIgnored private let loadIdentity: () throws -> MirrorHostIdentity?
  @ObservationIgnored private let saveIdentity: (MirrorHostIdentity) throws -> Void

  func isOnline(_ device: UUID) -> Bool { onlineDeviceIDs.contains(device) }

  func mirroredPanes(for deviceID: UUID) -> [MirrorPaneDescriptor] {
    guard let ids = devicePaneIDs[deviceID], !ids.isEmpty else { return [] }
    return source.panes().filter { ids.contains($0.id) }
  }

  func subscriptionID(for paneID: UUID, deviceID: UUID) -> UUID? {
    subscriptions.first { peerID, subscription in
      devicePeers[peerID] == deviceID && subscription.paneID == paneID
    }?.value.id
  }

  func disconnect(subscriptionID: UUID) {
    // Bind confirmation to the original lease, not a replacement on the same pane.
    guard let (peerID, _) = subscriptions.first(where: { $0.value.id == subscriptionID }),
      let peer = peers[peerID]
    else { return }
    removeSubscription(peerID)
    subscriberCount = subscriptions.count
    if subscriptions.isEmpty {
      pollTask?.cancel()
      pollTask = nil
    }
    cancelCommand(peerID)
    peer.onMessage = nil
    peer.send(
      .failure(.init(error: "This mirror was disconnected by Host.", subscriptionID: subscriptionID)),
      closeAfterSending: true)
  }

  private func updateDeviceActivity() {
    var next: [UUID: Set<UUID>] = [:]
    for (peerID, subscription) in subscriptions {
      guard let deviceID = devicePeers[peerID] else { continue }
      next[deviceID, default: []].insert(subscription.paneID)
    }
    if next != devicePaneIDs { devicePaneIDs = next }
  }

  func cancelPairing() {
    lastPairedDevice = nil
    guard pairingExpiresAt != nil else { return }
    expirePairing()
  }

  func addDevice() {
    guard isRunning, !isStarting else { return }
    do {
      pairingKey = try MirrorPairingCode.generate()
      lastPairedDevice = nil
      pairingExpiresAt = Date().addingTimeInterval(60)
      pairingTask?.cancel()
      let clock = clock
      pairingTask = Task { [weak self] in
        do { try await clock.sleep(for: .seconds(60)) } catch { return }
        self?.expirePairing()
      }
      try rebuildListener()
    } catch {
      ProwlLogger("RemoteMirror").warning("Host device operation failed", error: error)
      self.error = error.localizedDescription
    }
  }

  private func expirePairing() {
    pairingKey = ""
    pairingExpiresAt = nil
    pairingTask?.cancel()
    pairingTask = nil
    do { if isRunning { try rebuildListener() } } catch {
      ProwlLogger("RemoteMirror").warning("Host device operation failed", error: error)
      self.error = error.localizedDescription
    }
  }

  /// Reads the paired devices for Settings before the first start. It creates no identity.
  func loadDevicesIfNeeded() {
    guard enabled(), identity == nil else { return }
    do {
      let saved = try loadIdentity()
      deviceListError = nil
      guard let saved else { return }
      identity = saved
      devices = saved.devices
    } catch {
      ProwlLogger("RemoteMirror").warning("Host device list is unavailable", error: error)
      deviceListError = String(localized: "Cannot read the paired devices: \(error.localizedDescription)")
    }
  }

  func revoke(_ deviceID: UUID) {
    guard var next = identity else { return }
    next.devices.removeAll { $0.id == deviceID }
    do {
      try saveIdentity(next)
      identity = next
      devices = next.devices
      for (peerID, owner) in commandDevices where owner == deviceID {
        cancelCommand(peerID, includingCreate: true)
      }
      for (peerID, owner) in devicePeers where owner == deviceID {
        peers[peerID]?.close("Device access was revoked.")
      }
      // A stopped listener stays stopped; the next start reads the saved devices.
      if isRunning || isStarting { try rebuildListener() }
    } catch {
      ProwlLogger("RemoteMirror").warning("Host device operation failed", error: error)
      self.error = error.localizedDescription
    }
  }

  /// The Mac user's per-device choice. It persists, and a later `pushRegister` from the phone
  /// does not change it. Returns `false` when the device is unknown or the choice could not be
  /// saved; the Host error then says why.
  @discardableResult
  func setPushAllowed(_ allowed: Bool, for deviceID: UUID) -> Bool {
    guard let device = identity?.devices.first(where: { $0.id == deviceID }) else { return false }
    let value: Bool? = allowed ? nil : false
    guard device.pushAllowedByMac != value else { return true }
    guard updateDevice(deviceID, reportsError: true, { $0.pushAllowedByMac = value }) else { return false }
    sendPushStatus(to: [deviceID])
    return true
  }

  private func updatePushRegistration(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard let deviceID = devicePeers[peer.id] else { throw MirrorProtocolError.invalidMessage }
    // A phone sends this once per connection and when its settings change; many more is a
    // loop, and each change is a Keychain write on the main actor.
    let count = (pushControlCounts[peer.id] ?? 0) + 1
    guard count <= Self.maximumPushControlsPerConnection else { throw MirrorProtocolError.invalidMessage }
    pushControlCounts[peer.id] = count
    let registration: MirrorPushRegistration?
    switch message {
    case .pushRegister(let payload):
      guard MirrorPushRegistration.isValidToken(payload.pushToken), payload.kinds.count <= 16 else {
        throw MirrorProtocolError.invalidMessage
      }
      // A phone that has not seen the `410` yet registers the dead token again; it gets a new
      // one when told.
      if goneTokens[deviceID] == payload.pushToken {
        sendPushStatus(to: [deviceID], tokenGone: true)
        return
      }
      goneTokens[deviceID] = nil
      // No kind this Host knows is the same as turning notifications off.
      registration = MirrorPushRegistration(
        token: payload.pushToken, kinds: Set(payload.kinds.compactMap(MirrorPushKind.init(rawValue:))))
    case .pushUnregister:
      registration = nil
    default:
      throw MirrorProtocolError.invalidMessage
    }
    // The phone repeats its registration on every connection; an unchanged one is not saved
    // again. A failed save leaves the old state, and the reply says so; it is not a Host error
    // that the Mac user caused.
    if devices.first(where: { $0.id == deviceID })?.push != registration {
      updateDevice(deviceID, reportsError: false) { $0.push = registration }
    }
    sendPushStatus(to: [deviceID])
  }

  static let maximumPushControlsPerConnection = 16

  /// The Host UUID, which salts each device's push key; `nil` until the identity is loaded.
  var hostIdentityID: UUID? { identity?.id }

  func recordPush(_ result: MirrorPushGatewayResult, to deviceID: UUID, at date: Date) {
    lastPushes[deviceID] = MirrorPushDelivery(date: date, result: result)
  }

  /// The gateway no longer knows this token (docs-ai 095): forget the registration, unless the
  /// phone registered a newer token meanwhile.
  func dropPushRegistration(_ deviceID: UUID, token: String) {
    guard devices.first(where: { $0.id == deviceID })?.push?.token == token else { return }
    goneTokens[deviceID] = token
    updateDevice(deviceID, reportsError: false) { $0.push = nil }
    sendPushStatus(to: [deviceID], tokenGone: true)
  }

  /// Tells the open connections of these devices the current push state. Only a connection
  /// that has sent a push control gets it: an older client closes on an unknown control, and
  /// another connection's registration does not prove that this one understands it.
  private func sendPushStatus(to deviceIDs: Set<UUID>, tokenGone: Bool = false) {
    for (peerID, deviceID) in devicePeers where deviceIDs.contains(deviceID) && pushControlCounts[peerID] != nil {
      guard let device = devices.first(where: { $0.id == deviceID }) else { continue }
      peers[peerID]?.send(
        .pushStatus(
          .init(
            pushEnabled: pushEnabled, pushAllowedByMac: device.isPushAllowedByMac, registered: device.push != nil,
            tokenGone: tokenGone ? true : nil)))
    }
  }

  /// Persists first, so a failed vault write does not pretend that the change took effect.
  @discardableResult
  private func updateDevice(
    _ deviceID: UUID, reportsError: Bool, _ change: (inout MirrorPairedDevice) -> Void
  ) -> Bool {
    guard var next = identity, let index = next.devices.firstIndex(where: { $0.id == deviceID }) else { return false }
    change(&next.devices[index])
    do {
      try saveIdentity(next)
      identity = next
      devices = next.devices
      return true
    } catch {
      ProwlLogger("RemoteMirror").warning("Host device operation failed", error: error)
      if reportsError { self.error = error.localizedDescription }
      return false
    }
  }

  func revokeAllDevices() {
    guard var next = identity else { return }
    next.devices.removeAll()
    do {
      // Persist first: a failed vault write must not pretend access was revoked.
      try saveIdentity(next)
      identity = next
      devices = []
      error = nil
      pairingTask?.cancel()
      pairingTask = nil
      pairingKey = ""
      pairingExpiresAt = nil
      lastPairedDevice = nil
      pendingPairings.removeAll()
      for peerID in Array(commandPeers.keys) { cancelCommand(peerID, includingCreate: true) }
      // Include unauthenticated peers so an in-flight pairing cannot survive the reset.
      for peer in Array(peers.values) + Array(pendingPeers.values) {
        peer.close("All device access was revoked. Pair again to connect.")
      }
      if isRunning || isStarting { try rebuildListener() }
    } catch {
      ProwlLogger("RemoteMirror").warning("Host device reset failed", error: error)
      self.error = error.localizedDescription
    }
  }

  private struct Subscription {
    let paneID: UUID
    let id = UUID()
    var representation: MirrorMessage.Representation = .terminal
    var includeViewportText = false
    var includeStyledScrollback = false
    var includeScrollState = false
    var unstableCaptures = 0
    var gate = MirrorFrameGate()
    var textGate = MirrorTextFrameGate()
    var history: MirrorHistory?
    var scroll: ScrollRequest?
    /// `conversation-v1` only: the pane's event feed, the last sequence sent, and the batch
    /// awaiting acknowledgement (docs-ai 087).
    var feed: MirrorConversationFeed?
    /// `text-v1` with `includeScreenPrompt`: the subscription reads the pane's screen prompts
    /// through its conversation feed, and remembers the last one it sent.
    var includeScreenPrompt = false
    var holdsFeed = false
    var sentScreenPrompt: MirrorConversationEvent.Prompt?
    var conversationCursor: UInt64 = 0
    var conversationOutstanding: UInt64?
  }

  private struct ScrollRequest {
    let payload: MirrorMessage.ScrollPayload
    var isReady = false
    var sequence: UInt64?
    var failure: String?

    var isPending: Bool { sequence == nil && failure == nil }
  }

  init(
    source: any MirrorPaneSource, defaults: UserDefaults = .standard,
    enabled: @autoclosure @escaping () -> Bool,
    clock: any Clock<Duration> = ContinuousClock(),
    loadIdentity: @escaping () throws -> MirrorHostIdentity? = {
      try MirrorCredentialVault.load(MirrorHostIdentity.self, account: "host")
    },
    saveIdentity: @escaping (MirrorHostIdentity) throws -> Void = {
      try MirrorCredentialVault.save($0, account: "host")
    }
  ) {
    self.clock = clock
    self.loadIdentity = loadIdentity
    self.saveIdentity = saveIdentity
    self.enabled = enabled
    self.source = source
    self.defaults = defaults
    address = defaults.string(forKey: "remoteMirrorHostAddress") ?? "0.0.0.0"
    port = defaults.string(forKey: "remoteMirrorHostPort") ?? "7880"
    pushEnabled = defaults.bool(forKey: "remoteMirrorPushEnabled")
  }

  func start() {
    // Code security: hidden Mirror UI must not leave a reachable listener.
    guard enabled(), !isStarting, !isRunning, listener == nil else { return }
    error = nil
    guard let portNumber = UInt16(port), portNumber > 0,
      IPv4Address(address) != nil || IPv6Address(address) != nil
    else {
      self.error = String(localized: "Enter a listen address of this Mac and a port between 1 and 65535.")
      return
    }
    do {
      let saved = try loadIdentity() ?? MirrorHostIdentity(id: UUID(), devices: [])
      try saveIdentity(saved)
      identity = saved
      devices = saved.devices
      deviceListError = nil
      hostRunID = UUID()
      isStarting = true
      try rebuildListener()
    } catch {
      ProwlLogger("RemoteMirror").warning("Host start failed", error: error)
      self.error = String(localized: "Cannot start listening: \(error.localizedDescription)")
      isStarting = false
    }
  }

  private func rebuildListener() throws {
    isStarting = true
    if retiringListener != nil { return }
    if listener != nil {
      retireListener()
      return
    }
    try installListener()
  }

  private func retireListener() {
    guard let previous = listener else { return }
    listener = nil
    retiringListener = previous
    previous.stateUpdateHandler = { [weak self, weak previous] state in
      guard case .cancelled = state else { return }
      Task { @MainActor in
        guard let self, let previous, self.retiringListener === previous else { return }
        self.retiringListener = nil
        guard self.hostRunID != nil else { return }
        do { try self.installListener() } catch {
          self.stop()
          self.error = error.localizedDescription
        }
      }
    }
    previous.cancel()
  }

  private func installListener() throws {
    guard let identity, let portNumber = UInt16(port), portNumber > 0 else {
      throw MirrorProtocolError.invalidMessage
    }
    var keys = identity.devices.map { ($0.id.uuidString, $0.key) }
    if !pairingKey.isEmpty {
      keys.append(("pair", Data(try MirrorPairingCode.normalized(pairingKey).utf8)))
    }
    // An unpairable listener still requires an unpredictable key, never certificate fallback.
    if keys.isEmpty { keys.append(("closed", try MirrorAuthentication.randomKey())) }
    let parameters = try MirrorConnection.parameters(keys: keys)
    let bindHost: NWEndpoint.Host
    if let ipv4 = IPv4Address(address) {
      bindHost = .ipv4(ipv4)
    } else if let ipv6 = IPv6Address(address) {
      bindHost = .ipv6(ipv6)
    } else {
      throw MirrorProtocolError.invalidMessage
    }
    parameters.requiredLocalEndpoint = .hostPort(
      host: bindHost, port: .init(rawValue: portNumber)!)
    let listener = try NWListener(using: parameters)
    self.listener = listener
    isStarting = true
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      Task { @MainActor in
        guard let self, let listener, self.listener === listener else { return }
        switch state {
        case .ready:
          self.isRunning = true
          self.isStarting = false
          self.defaults.set(self.address, forKey: "remoteMirrorHostAddress")
          self.defaults.set(self.port, forKey: "remoteMirrorHostPort")
          self.completePairings()
          self.onStarted?()
        case .failed(let error):
          ProwlLogger("RemoteMirror").warning("Host listener failed", error: error)
          self.stop()
          self.error = MirrorConnectionFailure(error).listenerMessage(address: self.address, port: self.port)
        default: break
        }
      }
    }
    listener.newConnectionHandler = { [weak self, weak listener] connection in
      Task { @MainActor in
        guard let self, let listener, self.listener === listener else {
          connection.cancel()
          return
        }
        self.accept(connection)
      }
    }
    listener.start(queue: .main)
  }

  func stop() {
    onStopped?()
    pairingTask?.cancel()
    pairingTask = nil
    pairingExpiresAt = nil
    lastPairedDevice = nil
    for task in authenticationDeadlines.values { task.cancel() }
    authenticationDeadlines.removeAll()
    challenges.removeAll()
    pendingPairings.removeAll()
    devicePeers.removeAll()
    pushControlCounts.removeAll()
    onlineDeviceIDs.removeAll()
    hostRunID = nil
    retireListener()
    pollTask?.cancel()
    pollTask = nil
    let connections = Array(peers.values)
    let pending = Array(pendingPeers.values)
    pendingPeers.removeAll()
    pendingOrder.removeAll()
    pendingHandshakeCount = 0
    for peer in pending { peer.close() }
    for peerID in commandPeers.keys { cancelCommand(peerID, includingCreate: true) }
    for peer in connections {
      end(peer, reason: .hostStopped)
    }
    peers.removeAll()
    commandPeers.removeAll()
    commandDevices.removeAll()
    subscriptions.removeAll()
    for task in conversationReleases.values { task.cancel() }
    conversationReleases.removeAll()
    for feed in conversationFeeds.values { feed.stop() }
    conversationFeeds.removeAll()
    hostRunID = nil
    subscriberCount = 0
    isRunning = false
    isStarting = false
    pairingKey = ""
    connectionAttempts = MirrorConnectionAttempts()
  }

  private func accept(_ connection: NWConnection) {
    guard listener != nil, case .hostPort(let address, _) = connection.endpoint,
      connectionAttempts.allows(
        source: String(describing: address), now: ProcessInfo.processInfo.systemUptime)
    else {
      connection.cancel()
      return
    }
    let sourceAddress = String(describing: address)
    // Code security: incomplete handshakes never consume authenticated capacity.
    // Evict the oldest pending connection so a silent full pool can still admit a valid client.
    if pendingOrder.count >= Self.maximumPendingHandshakes, let oldest = pendingOrder.first {
      pendingPeers[oldest]?.close()
    }
    let peer = MirrorConnection(connection, handshakeTimeout: .seconds(5))
    pendingPeers[peer.id] = peer
    pendingOrder.append(peer.id)
    pendingHandshakeCount = pendingPeers.count
    peer.onReady = { [weak self, weak peer] in
      guard let self, let peer, self.pendingPeers[peer.id] === peer else { return }
      self.pendingPeers.removeValue(forKey: peer.id)
      self.pendingOrder.removeAll { $0 == peer.id }
      self.pendingHandshakeCount = self.pendingPeers.count
      guard self.listener != nil, self.peers.count < 16 else {
        peer.close()
        return
      }
      do {
        guard let identity = self.identity else { throw MirrorProtocolError.invalidMessage }
        let nonce = try MirrorAuthentication.randomKey()
        self.peers[peer.id] = peer
        self.challenges[peer.id] = nonce
        peer.send(.challenge(.init(hostID: identity.id, nonce: nonce)))
        let clock = self.clock
        self.authenticationDeadlines[peer.id] = Task { [weak peer] in
          do { try await clock.sleep(for: .seconds(5)) } catch { return }
          peer?.close("Device authentication timed out.")
        }
      } catch { peer.close(error.localizedDescription) }
    }
    peer.onHandshakeFailure = { [weak self, weak peer] in
      guard let self, let peer, self.pendingPeers[peer.id] === peer else { return }
      self.connectionAttempts.recordFailure(
        source: sourceAddress, now: ProcessInfo.processInfo.systemUptime)
    }
    peer.onMessage = { [weak self, weak peer] message in
      guard let self, let peer, self.peers[peer.id] === peer else { return }
      if self.devicePeers[peer.id] == nil {
        self.authenticate(message, peer: peer)
      } else {
        self.handle(message, from: peer)
      }
    }
    peer.onClose = { [weak self, weak peer] _ in
      guard let self, let peer else { return }
      self.pendingPeers.removeValue(forKey: peer.id)
      self.pendingOrder.removeAll { $0 == peer.id }
      self.pendingHandshakeCount = self.pendingPeers.count
      self.authenticationDeadlines.removeValue(forKey: peer.id)?.cancel()
      self.challenges.removeValue(forKey: peer.id)
      self.pendingPairings.removeValue(forKey: peer.id)
      self.devicePeers.removeValue(forKey: peer.id)
      self.pushControlCounts.removeValue(forKey: peer.id)
      self.onlineDeviceIDs = Set(self.devicePeers.values)
      self.cancelCommand(peer.id)
      self.peers.removeValue(forKey: peer.id)
      // Accepted create requests can outlive a lost connection. Keep their device
      // ownership until completion so explicit revoke or stop can still cancel them.
      self.removeSubscription(peer.id)
      self.subscriberCount = self.subscriptions.count
      if self.subscriptions.isEmpty {
        self.pollTask?.cancel()
        self.pollTask = nil
      }
    }
    peer.start()
  }

  private func authenticate(_ message: MirrorMessage, peer: MirrorConnection) {
    do {
      guard var identity, let nonce = challenges[peer.id] else {
        throw MirrorProtocolError.invalidMessage
      }
      switch message {
      case .authenticate(let request):
        // Code security: TLS membership alone is insufficient; prove this specific device's secret.
        guard let device = identity.devices.first(where: { $0.id == request.deviceID }),
          MirrorAuthentication.verify(
            request.proof, key: device.key, challenge: .init(hostID: identity.id, nonce: nonce), purpose: "device",
            identity: device.id.uuidString)
        else {
          throw MirrorProtocolError.invalidMessage
        }
        if let index = identity.devices.firstIndex(where: { $0.id == device.id }) {
          identity.devices[index].lastSeen = Date()
        }
        try saveIdentity(identity)
        self.identity = identity
        devices = identity.devices
        devicePeers[peer.id] = device.id
        onlineDeviceIDs = Set(devicePeers.values)
        challenges.removeValue(forKey: peer.id)
        authenticationDeadlines.removeValue(forKey: peer.id)?.cancel()
        peer.send(.authenticated(identity.id))
      case .pair(let request):
        guard let expires = pairingExpiresAt, expires > Date(), !pairingKey.isEmpty,
          !request.name.isEmpty, request.name.utf8.count <= 240,
          !request.name.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
          }),
          identity.devices.count < 64,
          MirrorAuthentication.verify(
            request.proof,
            key: Data(try MirrorPairingCode.normalized(pairingKey).utf8),
            challenge: .init(hostID: identity.id, nonce: nonce), purpose: "pair", identity: request.name)
        else {
          throw MirrorProtocolError.invalidMessage
        }
        let device = MirrorPairedDevice(
          id: UUID(), name: request.name,
          key: try MirrorAuthentication.randomKey(), pairedAt: Date(),
          platform: request.platform.flatMap(MirrorDevicePlatform.init(rawValue:)))
        identity.devices.append(device)
        try saveIdentity(identity)
        self.identity = identity
        devices = identity.devices
        // Consume before any other peer can pair; a lost response requires a new pairing window.
        pendingPairings[peer.id] = .init(hostID: identity.id, deviceID: device.id, key: device.key)
        expirePairing()
      default: throw MirrorProtocolError.invalidMessage
      }
    } catch {
      if case .hostPort(let address, _) = peer.connection.endpoint {
        connectionAttempts.recordFailure(
          source: String(describing: address), now: ProcessInfo.processInfo.systemUptime)
      }
      peer.close("Device authentication failed or pairing expired.")
    }
  }

  private func completePairings() {
    let pending = pendingPairings
    pendingPairings.removeAll()
    for (peerID, credential) in pending {
      guard devices.contains(where: { $0.id == credential.deviceID }) else {
        peers[peerID]?.close("Device access was revoked.")
        continue
      }
      // The client reconnects immediately with this key, so the replacement listener must be ready.
      peers[peerID]?.send(.paired(credential), closeAfterSending: true)
      lastPairedDevice = devices.first { $0.id == credential.deviceID }
    }
  }

  private func handle(_ message: MirrorMessage, from peer: MirrorConnection) {
    do {
      guard let hostRunID else { throw MirrorProtocolError.invalidMessage }
      switch message.kind {
      case .list:
        let busy = Set(subscriptions.values.map(\.paneID))
        // Copy the source descriptor whole: rebuilding it field by field dropped new fields (#1040).
        let panes = source.panes().map { pane in
          var listed = pane
          listed.busy = busy.contains(pane.id)
          return listed
        }
        peer.send(
          .panes(
            .init(
              panes: panes,
              capabilities: [
                "vt-v1", "text-v1", "conversation-v1", "takeover", "refresh", MirrorPushContract.capability,
                MirrorWireCompression.capability,
              ]
                + (commandService != nil
                  ? [
                    "launch-profile", "launch-shell", "agents-dispatch", "agent-input", "prompt-respond", "agent-keys",
                    "shell-send", "shell-keys", "profile-edit-v1", "project-add-v1",
                  ] : [])
                + (source.supportsBoundedHistory ? ["history"] : [])
                + (source.supportsRemoteScroll ? ["remote-scroll"] : [])
                + (source.supportsViewportText ? ["viewport-text-v1"] : [])
                + (source.supportsStyledScrollback ? ["styled-scrollback-v1"] : [])
                + (source.supportsScrollState ? ["scroll-state-v1"] : []), hostRunID: hostRunID,
              hostName: MirrorHostAddresses.computerName)))
      case .command:
        try handleCommand(message, peer: peer)
      case .commandReceipt:
        try handleReceipt(message, peer: peer)
      case .subscribe:
        try subscribe(message, peer: peer)
      case .acknowledge:
        try acknowledge(message, peer: peer)
      case .refresh:
        try refresh(message, peer: peer)
      case .input:
        try writeInput(message, peer: peer)
      case .scroll:
        try scroll(message, peer: peer)
      case .history:
        try sendHistory(message, to: peer)
      case .pushRegister, .pushUnregister:
        try updatePushRegistration(message, peer: peer)
      case .compress:
        try peer.startCompressing()
      default: throw MirrorProtocolError.invalidMessage
      }
    } catch { peer.close(error.localizedDescription) }
  }

  private func refresh(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard var subscription = subscription(for: message, peer: peer) else {
      throw MirrorProtocolError.invalidMessage
    }
    subscription.gate.requestRefresh()
    subscription.textGate.requestRefresh()
    subscriptions[peer.id] = subscription
  }

  private func writeInput(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard let subscription = subscription(for: message, peer: peer),
      subscription.representation == .terminal, let bytes = message.bytes,
      !bytes.isEmpty, bytes.count <= MirrorWire.maximumInput
    else { throw MirrorProtocolError.invalidMessage }
    try source.write(bytes, to: subscription.paneID)
  }

  private func scroll(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard var subscription = subscription(for: message, peer: peer), case .scroll(let request) = message else {
      throw MirrorProtocolError.invalidMessage
    }
    if let previous = subscription.scroll, previous.payload.requestID == request.requestID {
      guard previous.payload.direction == request.direction else { throw MirrorProtocolError.invalidMessage }
      if let sequence = previous.sequence {
        peer.send(
          .scrollResult(.init(requestID: request.requestID, sequence: sequence, subscriptionID: subscription.id)))
      } else if let failure = previous.failure {
        peer.send(.failure(.init(error: failure, subscriptionID: subscription.id, requestID: request.requestID)))
      }
      return
    }
    guard subscription.scroll?.isPending != true else {
      peer.send(
        .failure(
          .init(
            error: "SCROLL_BUSY: Wait for the current scroll to finish.", subscriptionID: subscription.id,
            requestID: request.requestID)))
      return
    }
    guard source.supportsRemoteScroll, subscription.feed == nil else {
      peer.send(
        .failure(
          .init(
            error: "SCROLL_UNAVAILABLE: Host cannot scroll this pane.", subscriptionID: subscription.id,
            requestID: request.requestID)))
      return
    }
    subscription.scroll = ScrollRequest(payload: request)
    do {
      try source.scroll(request.direction, to: subscription.paneID)
    } catch {
      let failure = "SCROLL_UNAVAILABLE: Host could not scroll this pane."
      subscription.scroll?.failure = failure
      subscriptions[peer.id] = subscription
      peer.send(.failure(.init(error: failure, subscriptionID: subscription.id, requestID: request.requestID)))
      return
    }
    subscriptions[peer.id] = subscription
    let clock = clock
    Task { @MainActor [weak self, weak peer] in
      // TUI mouse input is processed asynchronously. Return a later capture, not
      // the screen that was present synchronously when the wheel event was sent.
      do { try await clock.sleep(for: .milliseconds(200)) } catch { return }
      guard let self, let peer, var current = self.subscriptions[peer.id], current.id == request.subscriptionID,
        current.scroll?.payload.requestID == request.requestID, current.scroll?.isPending == true
      else { return }
      current.scroll?.isReady = true
      self.subscriptions[peer.id] = current
      self.poll()
      // Prefer a changed screen, but a boundary/no-op must also finish. This
      // bounded refresh is not a receipt from the application processing input.
      do { try await clock.sleep(for: .milliseconds(600)) } catch { return }
      guard var latest = self.subscriptions[peer.id], latest.id == request.subscriptionID,
        latest.scroll?.payload.requestID == request.requestID, latest.scroll?.isPending == true
      else { return }
      latest.gate.requestRefresh()
      latest.textGate.requestRefresh()
      self.subscriptions[peer.id] = latest
      self.poll()
    }
  }

  private func handleCommand(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard let service = commandService, let request = message.commandRequest
    else { throw MirrorProtocolError.invalidMessage }
    let lease: UUID?
    // Code security: commands cannot escape the authenticated connection’s current pane lease.
    if let paneID = request.request.command.targetPaneID {
      guard let active = subscription(for: message, peer: peer),
        paneID == active.paneID
      else { throw MirrorProtocolError.invalidMessage }
      lease = active.id
    } else {
      if subscriptions[peer.id] != nil {
        guard case .list = request.request.command,
          let active = subscription(for: message, peer: peer)
        else { throw MirrorProtocolError.invalidMessage }
        lease = active.id
      } else {
        lease = nil
      }
    }
    if let pending = commandPeers[peer.id] {
      guard pending == request else { throw MirrorProtocolError.invalidMessage }
      return
    }
    if case .promptRespond(let answer) = request.request.command, let paneID = UUID(uuidString: answer.pane) {
      answerPrompt(answer, paneID: paneID, request: request, peer: peer, lease: lease)
      return
    }
    if case .agentKeys(let input) = request.request.command, let paneID = UUID(uuidString: input.pane) {
      pressKeys(input, paneID: paneID, request: request, peer: peer, lease: lease)
      return
    }
    if case .send(let input) = request.request.command, let paneID = UUID(uuidString: input.selector.value) {
      runShellLine(input, paneID: paneID, request: request, peer: peer, lease: lease)
      return
    }
    commandPeers[peer.id] = request
    commandDevices[peer.id] = devicePeers[peer.id]
    let peerID = peer.id
    let device = devicePeers[peer.id].map { deviceID in
      MirrorCommandDevice(id: deviceID, name: devices.first { $0.id == deviceID }?.name)
    }
    Task { @MainActor [weak self, weak peer] in
      let response = await service.execute(request, device: device) { [weak self, weak peer] in
        guard let self, let peer, self.peers[peer.id] === peer else { return false }
        return lease == nil || self.subscriptions[peer.id]?.id == lease
      }
      guard let self else { return }
      self.commandPeers.removeValue(forKey: peerID)
      self.commandDevices.removeValue(forKey: peerID)
      guard let peer, self.peers[peerID] === peer else { return }
      peer.send(.commandResult(.init(commandResponse: response)))
    }
  }

  /// Answers a screen prompt for the pane this connection mirrors (docs-ai 089 S4). Only the
  /// prompt the feed has open can be answered, and the source asks before every key whether this
  /// connection still owns the pane and that prompt is still open; a refusal never retries.
  private func answerPrompt(
    _ answer: MirrorCommandRequest.PromptRespond, paneID: UUID, request: MirrorCommandRequest,
    peer: MirrorConnection, lease: UUID?
  ) {
    commandPeers[peer.id] = request
    let peerID = peer.id
    let isLive: @MainActor () -> Bool = { [weak self, weak peer] in
      guard let self, let peer, self.peers[peerID] === peer else { return false }
      guard lease == nil || self.subscriptions[peerID]?.id == lease else { return false }
      return self.conversationFeeds[paneID]?.openScreenPromptID == answer.prompt
    }
    Task { @MainActor [weak self, weak peer] in
      guard let self else { return }
      let result: MirrorPromptAnswer
      let choice = MirrorPromptChoice.target(answer.choice)
      if let choice, isLive(), let contentID = self.conversationFeeds[paneID]?.screenPrompt?.id {
        result = await self.source.answerPrompt(contentID, choice: choice, in: paneID, isLive: isLive)
      } else if choice != nil, lease == nil || self.subscriptions[peerID]?.id == lease {
        result = .refused(code: "PROMPT_CLOSED", message: String(localized: "The prompt is no longer open on the Mac."))
      } else {
        result = .refused(code: "PROMPT_CLOSED", message: String(localized: "The mirror no longer owns this pane."))
      }
      self.commandPeers.removeValue(forKey: peerID)
      let response: MirrorJSON
      switch result {
      case .delivered(let option, let permission):
        self.conversationFeeds[paneID]?.noteScreenAnswer(
          promptID: answer.prompt, option: option, permission: permission)
        response = Self.promptAnswered(answer)
      case .submitted:
        self.conversationFeeds[paneID]?.noteScreenAnswer(
          promptID: answer.prompt, option: MirrorPromptChoice.submitOption, permission: false)
        response = Self.promptAnswered(answer)
      case .toggled:
        // The menu stays open; the next screen read sends the new boxes with the same prompt id.
        response = Self.promptAnswered(answer)
      case .refused(let code, let message):
        response = MirrorCommandService.failure(message, code: code)
      }
      guard let peer, self.peers[peerID] === peer else { return }
      peer.send(.commandResult(.init(commandResponse: .init(requestID: request.requestID, response: response))))
    }
  }

  private static func promptAnswered(_ answer: MirrorCommandRequest.PromptRespond) -> MirrorJSON {
    .object([
      "ok": .bool(true), "command": .string("prompt.respond"),
      "schema_version": .string("prowl.remote.command.v1"),
      "data": .object(["prompt": .string(answer.prompt), "choice": .string(answer.choice)]),
    ])
  }

  /// Presses allow-listed keys for the pane this connection mirrors (docs-ai 089 S5).
  private func pressKeys(
    _ input: MirrorCommandRequest.AgentKeys, paneID: UUID, request: MirrorCommandRequest,
    peer: MirrorConnection, lease: UUID?
  ) {
    commandPeers[peer.id] = request
    let peerID = peer.id
    let isLive: @MainActor () -> Bool = { [weak self, weak peer] in
      guard let self, let peer, self.peers[peerID] === peer else { return false }
      return lease == nil || self.subscriptions[peerID]?.id == lease
    }
    Task { @MainActor [weak self, weak peer] in
      guard let self else { return }
      let refusal: String?
      if !input.isAllowed {
        refusal = String(localized: "Only navigation and control keys can be sent from a mirror.")
      } else if !isLive() {
        refusal = String(localized: "The mirror no longer owns this pane.")
      } else {
        refusal = await self.source.pressKeys(input.keys, in: paneID, isLive: isLive)
      }
      self.commandPeers.removeValue(forKey: peerID)
      let response: MirrorJSON =
        if let refusal {
          MirrorCommandService.failure(refusal, code: "KEYS_REFUSED")
        } else {
          .object([
            "ok": .bool(true), "command": .string("agent.keys"),
            "schema_version": .string("prowl.remote.command.v1"),
            "data": .object(["keys": .array(input.keys.map { .string($0) })]),
          ])
        }
      guard let peer, self.peers[peerID] === peer else { return }
      peer.send(.commandResult(.init(commandResponse: .init(requestID: request.requestID, response: response))))
    }
  }

  /// Runs a command in the shell pane this connection mirrors (capability `shell-send`). The
  /// source checks that the shell is at its prompt and clears the line first.
  private func runShellLine(
    _ input: MirrorShellInput, paneID: UUID, request: MirrorCommandRequest, peer: MirrorConnection, lease: UUID?
  ) {
    commandPeers[peer.id] = request
    let peerID = peer.id
    let isLive: @MainActor () -> Bool = { [weak self, weak peer] in
      guard let self, let peer, self.peers[peerID] === peer else { return false }
      return lease == nil || self.subscriptions[peerID]?.id == lease
    }
    Task { @MainActor [weak self, weak peer] in
      guard let self else { return }
      let refusal: String?
      if !input.trailingEnter || input.wait || input.captureOutput
        || input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || input.text.utf8.count > MirrorWire.maximumInput
      {
        refusal = String(localized: "Send one command line from a mirror.")
      } else if let invalid = DispatchInput(pane: input.selector.value, prompt: input.text).validationErrorMessage {
        refusal = invalid
      } else if !isLive() {
        refusal = String(localized: "The mirror no longer owns this pane.")
      } else {
        refusal = await self.source.sendShellLine(input.text, in: paneID, isLive: isLive)
      }
      self.commandPeers.removeValue(forKey: peerID)
      let response: MirrorJSON =
        if let refusal {
          MirrorCommandService.failure(refusal, code: "SHELL_REFUSED")
        } else {
          .object([
            "ok": .bool(true), "command": .string("send"),
            "schema_version": .string("prowl.remote.command.v1"),
            "data": .object([
              "input": .object([
                "bytes": .number(Double(input.text.utf8.count)), "trailing_enter_sent": .bool(true),
              ])
            ]),
          ])
        }
      guard let peer, self.peers[peerID] === peer else { return }
      peer.send(.commandResult(.init(commandResponse: .init(requestID: request.requestID, response: response))))
    }
  }

  private func cancelCommand(_ peerID: UUID, includingCreate: Bool = false) {
    guard let request = commandPeers[peerID],
      includingCreate || request.request.command.targetPaneID != nil
    else {
      return
    }
    commandService?.cancel(request.requestID)
  }

  private func handleReceipt(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard let active = subscription(for: message, peer: peer),
      let requestID = message.commandReceiptID, let service = commandService
    else {
      throw MirrorProtocolError.invalidMessage
    }
    Task { @MainActor [weak self, weak peer] in
      let response = await service.receipt(requestID, paneID: active.paneID)
      guard let self, let peer, self.subscriptions[peer.id]?.id == active.id else { return }
      peer.send(.commandResult(.init(commandResponse: response)))
    }
  }

  private func subscription(for message: MirrorMessage, peer: MirrorConnection) -> Subscription? {
    guard let subscription = subscriptions[peer.id] else { return nil }
    guard message.subscriptionID == subscription.id else { return nil }
    return subscription
  }

  private func acknowledge(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard var subscription = subscription(for: message, peer: peer), let sequence = message.sequence
    else {
      throw MirrorProtocolError.invalidMessage
    }
    if subscription.feed != nil {
      guard subscription.conversationOutstanding == sequence else { throw MirrorProtocolError.invalidMessage }
      subscription.conversationOutstanding = nil
    } else if subscription.representation == .text {
      try subscription.textGate.acknowledge(sequence)
    } else {
      try subscription.gate.acknowledge(sequence)
    }
    subscriptions[peer.id] = subscription
  }

  private func subscribe(_ message: MirrorMessage, peer: MirrorConnection) throws {
    guard let hostRunID, let paneID = message.paneID, let representation = message.representation,
      source.panes().contains(where: { $0.id == paneID })
    else { throw MirrorProtocolError.invalidMessage }
    // A peer may subscribe its own pane again to switch representation; another pane is invalid.
    let own = subscriptions[peer.id]
    guard own == nil || own?.paneID == paneID else { throw MirrorProtocolError.invalidMessage }
    let previous = subscriptions.first { $0.value.paneID == paneID && $0.key != peer.id }
    guard previous == nil || message.intent == .takeover else {
      peer.send(
        .failure(
          .init(error: "PANE_BUSY: This pane already has a remote mirror.", subscriptionID: nil)))
      return
    }
    var next = Subscription(
      paneID: paneID, representation: representation,
      includeViewportText: representation == .terminal && message.includeViewportText == true
        && source.supportsViewportText,
      includeStyledScrollback: representation == .terminal && message.includeViewportText == true
        && message.includeStyledScrollback == true && source.supportsStyledScrollback,
      includeScrollState: message.includeScrollState == true && source.supportsScrollState,
      includeScreenPrompt: representation == .text && message.includeScreenPrompt == true)
    if representation == .conversation {
      guard let feed = conversationFeed(for: paneID) else {
        peer.send(
          .failure(
            .init(
              error: "CONVERSATION_UNSUPPORTED: This pane has no supported agent; use text-v1.",
              subscriptionID: nil)))
        return
      }
      next.feed = feed
    }
    // Prepare and encode before revoking the old lease. Capture failure leaves it intact.
    let first = next.feed == nil ? try capture(&next) : nil
    if let first { _ = try MirrorWire.encode(first) }
    if let previous {
      removeSubscription(previous.key)
      if let oldPeer = peers[previous.key] { end(oldPeer, reason: .takenOver) }
    }
    conversationReleases.removeValue(forKey: paneID)?.cancel()
    subscriptions[peer.id] = next
    subscriberCount = subscriptions.count
    peer.send(.subscribed(.init(paneID: paneID, subscriptionID: next.id, hostRunID: hostRunID)))
    if let first { send(first, subscription: next, to: peer) }
    if next.feed != nil { sendConversationSnapshot(since: message.since, peerID: peer.id) }

    if pollTask == nil {
      let clock = clock
      pollTask = Task { [weak self] in
        while !Task.isCancelled {
          do { try await clock.sleep(for: .milliseconds(200)) } catch { return }
          self?.poll()
        }
      }
    }
  }

  private func end(_ peer: MirrorConnection, reason: MirrorMessage.EndReason) {
    cancelCommand(peer.id)
    peer.send(.ended(.init(reason: reason)), closeAfterSending: true)
  }

  private func capture(_ subscription: inout Subscription) throws -> MirrorMessage? {
    if let scroll = subscription.scroll, scroll.isPending, !scroll.isReady { return nil }
    do {
      let frame = try captureAvailable(&subscription)
      subscription.unstableCaptures = 0
      return frame
    } catch MirrorPaneSourceError.captureChanged {
      subscription.unstableCaptures += 1
      guard subscription.unstableCaptures < 10 else { throw MirrorProtocolError.invalidMessage }
      return nil
    }
  }

  private func captureAvailable(_ subscription: inout Subscription) throws -> MirrorMessage? {
    if subscription.representation == .text {
      guard subscription.textGate.outstanding == nil else { return nil }
      let captured = try source.textSnapshot(subscription.paneID)
      let text = captured.text
      let bounds = subscription.includeScrollState ? captured.scrollBounds : nil
      guard
        let sequence = subscription.textGate.offer(
          text, columns: captured.columns, rows: captured.rows, truncated: captured.truncated, scrollBounds: bounds)
      else { return nil }
      return .textFrame(
        .init(
          columns: captured.columns, rows: captured.rows, truncated: captured.truncated,
          sequence: sequence, text: text, subscriptionID: subscription.id, scrollBounds: bounds))
    }
    guard subscription.gate.outstanding == nil else { return nil }
    var frame = try source.snapshot(
      subscription.paneID, styledScrollback: subscription.includeStyledScrollback)
    if !subscription.includeViewportText { frame.viewportText = nil }
    if !subscription.includeScrollState { frame.scrollBounds = nil }
    guard let sequence = subscription.gate.offer(frame) else { return nil }
    return .frame(.init(frame: frame, sequence: sequence, subscriptionID: subscription.id))
  }

  private func send(_ message: MirrorMessage, subscription: Subscription, to peer: MirrorConnection) {
    if subscription.includeViewportText, case .frame(let payload) = message {
      peer.send(
        .viewport(
          .init(
            styledScrollback: payload.frame.styledScrollback, text: payload.frame.viewportText,
            sequence: payload.sequence, subscriptionID: subscription.id)))
    }
    if subscription.includeScrollState, let sequence = message.sequence {
      let bounds: MirrorScrollBounds?
      switch message {
      case .frame(let payload): bounds = payload.frame.scrollBounds
      case .textFrame(let payload): bounds = payload.scrollBounds
      default: bounds = nil
      }
      peer.send(
        .scrollState(
          .init(
            atTop: bounds?.atTop, atBottom: bounds?.atBottom, sequence: sequence, subscriptionID: subscription.id)))
    }
    peer.send(message)
  }

  private func sendHistory(_ message: MirrorMessage, to peer: MirrorConnection) throws {
    guard var subscription = subscription(for: message, peer: peer) else {
      throw MirrorProtocolError.invalidMessage
    }
    if message.historyID == nil {
      do {
        do {
          guard source.supportsBoundedHistory else { throw MirrorProtocolError.invalidMessage }
          let captured = try source.boundedRetainedText(subscription.paneID)
          subscription.history = MirrorHistory(text: captured.text, truncated: captured.truncated)
        } catch {
          peer.send(
            .failure(
              .init(
                error: "HISTORY_UNAVAILABLE: Cannot capture history within the supported limits.",
                subscriptionID: subscription.id)))
          return
        }
      }
    }
    guard let history = subscription.history,
      message.historyID == nil || message.historyID == history.id
    else {
      throw MirrorProtocolError.invalidMessage
    }
    let page = try history.page(before: message.offset ?? history.lines.count)
    subscriptions[peer.id] = subscription
    peer.send(
      .historyPage(
        .init(
          historyID: history.id, offset: page.start, lines: page.lines, total: history.lines.count,
          subscriptionID: subscription.id, capturedAt: history.capturedAt,
          truncated: history.truncated)))
  }

  private func poll() {
    for (id, var subscription) in subscriptions {
      guard let peer = peers[id] else { continue }
      guard source.panes().contains(where: { $0.id == subscription.paneID }) else {
        removeSubscription(id)
        subscriberCount = subscriptions.count
        end(peer, reason: .paneClosed)
        continue
      }
      if subscription.feed != nil {
        pollConversation(&subscription, peer: peer)
        subscriptions[id] = subscription
        continue
      }
      do {
        if let frame = try capture(&subscription) {
          var result: MirrorMessage?
          if let scroll = subscription.scroll, scroll.isPending, scroll.isReady, let sequence = frame.sequence {
            subscription.scroll?.sequence = sequence
            result = .scrollResult(
              .init(requestID: scroll.payload.requestID, sequence: sequence, subscriptionID: subscription.id))
          }
          subscriptions[id] = subscription
          send(frame, subscription: subscription, to: peer)
          if let result { peer.send(result) }
        } else {
          subscriptions[id] = subscription
        }
      } catch {
        peer.close("Host pane is unavailable: \(error.localizedDescription)")
        continue
      }
      if subscription.includeScreenPrompt {
        let prompt = screenPrompt(for: &subscription)
        if prompt != subscription.sentScreenPrompt {
          subscription.sentScreenPrompt = prompt
          peer.send(.screenPrompt(.init(prompt: prompt, subscriptionID: subscription.id)))
        }
        subscriptions[id] = subscription
      }
    }
  }

  // MARK: - conversation-v1 (docs-ai 087)

  @discardableResult
  private func removeSubscription(_ peerID: UUID) -> Subscription? {
    guard let removed = subscriptions.removeValue(forKey: peerID) else { return nil }
    if removed.feed != nil || removed.holdsFeed { scheduleConversationRelease(paneID: removed.paneID) }
    return removed
  }

  /// The menu a text subscription's agent waits on (docs-ai 089 S4). The pane's conversation
  /// feed reads it from the screen, as for Chat, so an answer from Terminal is checked the same
  /// way; the subscription keeps the feed alive until it ends.
  private func screenPrompt(for subscription: inout Subscription) -> MirrorConversationEvent.Prompt? {
    guard let feed = conversationFeed(for: subscription.paneID) else { return nil }
    subscription.holdsFeed = true
    syncConversation(feed, pane: source.agentState(subscription.paneID), paneID: subscription.paneID)
    return feed.openScreenPromptPayload
  }

  private func conversationFeed(for paneID: UUID) -> MirrorConversationFeed? {
    if let feed = conversationFeeds[paneID] { return feed }
    guard let pane = source.agentState(paneID), let agent = pane.detectedAgent,
      MirrorConversationAdapters.supports(agent)
    else { return nil }
    let feed = MirrorConversationFeed()
    conversationFeeds[paneID] = feed
    syncConversation(feed, pane: pane, paneID: paneID)
    return feed
  }

  /// Keeps a feed tailing after its subscription ends, then releases it unless another
  /// subscription took it over.
  private func scheduleConversationRelease(paneID: UUID) {
    conversationReleases[paneID]?.cancel()
    let clock = clock
    conversationReleases[paneID] = Task { @MainActor [weak self] in
      do { try await clock.sleep(for: Self.conversationFeedRetention) } catch { return }
      guard let self, !self.subscriptions.values.contains(where: { $0.paneID == paneID }) else { return }
      self.conversationReleases.removeValue(forKey: paneID)
      self.conversationFeeds.removeValue(forKey: paneID)?.stop()
    }
  }

  /// Points the feed at the pane's current transcript and agent state. A changed transcript
  /// (`/clear`, `/new`, resume) restarts the tail with `session.changed`.
  private func syncConversation(_ feed: MirrorConversationFeed, pane: PaneAgentState?, paneID: UUID) {
    let transcript = pane.flatMap { pane -> MirrorConversationFeed.Transcript? in
      guard let agent = pane.detectedAgent, let url = MirrorConversationAdapters.transcriptURL(for: pane) else {
        return nil
      }
      return .init(url: url, agent: agent)
    }
    feed.follow(transcript, reason: .switched)
    if let pane { feed.observe(pane) }
    observeScreenPrompt(feed, pane: pane, paneID: paneID)
  }

  /// While the agent is blocked, reads its menu from the screen (docs-ai 089 S4), at most every
  /// `screenPromptInterval`. The transcript does not hold a waiting prompt (Claude Code
  /// 2.1.318 writes it only once answered), and the screen is what the answer must match.
  private func observeScreenPrompt(_ feed: MirrorConversationFeed, pane: PaneAgentState?, paneID: UUID) {
    guard pane?.state == .blocked else {
      screenPromptReads.removeValue(forKey: paneID)
      feed.observeScreen(nil)
      return
    }
    let now = Date()
    if let last = screenPromptReads[paneID], now.timeIntervalSince(last) < Self.screenPromptInterval { return }
    screenPromptReads[paneID] = now
    feed.observeScreen((try? source.activeText(paneID)).flatMap(MirrorScreenPrompt.parse))
  }

  static let screenPromptInterval: TimeInterval = 0.5

  private func sendConversationSnapshot(since: UInt64?, peerID: UUID) {
    guard var subscription = subscriptions[peerID], let feed = subscription.feed, let peer = peers[peerID] else {
      return
    }
    let snapshot = feed.log.snapshot(since: since)
    subscription.conversationCursor = snapshot.latestSequence
    subscription.conversationOutstanding = snapshot.events.isEmpty ? nil : snapshot.latestSequence
    subscriptions[peerID] = subscription
    peer.send(
      .conversationSnapshot(
        .init(
          events: snapshot.events, gap: snapshot.gap, sequence: snapshot.latestSequence,
          subscriptionID: subscription.id, session: snapshot.session)))
  }

  /// Sends the events appended since the cursor once the previous batch is acknowledged. A gap
  /// (the client fell behind the log's retention) is sent as a fresh snapshot.
  private func pollConversation(_ subscription: inout Subscription, peer: MirrorConnection) {
    guard let feed = subscription.feed else { return }
    syncConversation(feed, pane: source.agentState(subscription.paneID), paneID: subscription.paneID)
    guard subscription.conversationOutstanding == nil else { return }
    let batch = feed.log.snapshot(since: subscription.conversationCursor)
    guard !batch.events.isEmpty else { return }
    subscription.conversationCursor = batch.latestSequence
    subscription.conversationOutstanding = batch.latestSequence
    if batch.gap {
      peer.send(
        .conversationSnapshot(
          .init(
            events: batch.events, gap: true, sequence: batch.latestSequence, subscriptionID: subscription.id,
            session: batch.session)))
    } else {
      peer.send(
        .conversationEvents(
          .init(events: batch.events, sequence: batch.latestSequence, subscriptionID: subscription.id)))
    }
  }
}

nonisolated struct MirrorConnectionAttempts {
  private var failures: [String: [TimeInterval]] = [:]

  mutating func allows(source: String, now: TimeInterval) -> Bool {
    guard now.isFinite else { return false }
    prune(now: now)
    return (failures[source]?.count ?? 0) < 12
  }

  mutating func recordFailure(source: String, now: TimeInterval) {
    guard now.isFinite else { return }
    prune(now: now)
    // Bound bookkeeping even when many source addresses fail authentication.
    if failures[source] == nil, failures.count >= 256,
      let oldest = failures.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) })?.key
    {
      failures.removeValue(forKey: oldest)
    }
    if (failures[source]?.count ?? 0) < 12 { failures[source, default: []].append(now) }
  }

  private mutating func prune(now: TimeInterval) {
    failures = failures.compactMapValues { times in
      let recent = times.filter { now < $0 + 60 }
      return recent.isEmpty ? nil : recent
    }
  }
}
