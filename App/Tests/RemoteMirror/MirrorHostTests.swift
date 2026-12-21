import Clocks
import CryptoKit
import Foundation
import Network
import Observation
import ProwlCLIShared
import Testing

@testable import Prowl

@MainActor
struct MirrorHostTests {
  @Test func disabledHostNeverStartsOrGeneratesCredentials() {
    let host = MirrorHost(source: Source(), defaults: .mirrorTests, enabled: false)
    host.start()
    #expect(!host.isStarting)
    #expect(!host.isRunning)
    #expect(host.pairingKey.isEmpty)
    #expect(host.hostRunID == nil)
  }

  @Test func hostReadsTheSwitchAtEachStart() {
    enum Failure: Error { case unavailable }
    var enabled = false
    var attempts = 0
    // The identity load fails, so that an allowed start opens no listener.
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: enabled,
      loadIdentity: {
        attempts += 1
        throw Failure.unavailable
      }, saveIdentity: { _ in })
    host.start()
    #expect(attempts == 0)
    #expect(host.error == nil)
    enabled = true
    host.start()
    #expect(attempts == 1)
    #expect(host.error != nil)
  }

  @Test func devicesLoadForSettingsWithoutAStartAndRevokeKeepsTheListenerStopped() {
    var saved: MirrorHostIdentity? = Self.identity
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true,
      loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.loadDevicesIfNeeded()
    #expect(host.devices == Self.identity.devices)
    #expect(host.hostRunID == nil)
    host.revoke(Self.identity.devices[0].id)
    #expect(host.devices.isEmpty)
    #expect(saved?.devices.isEmpty == true)
    #expect(!host.isStarting)
    #expect(!host.isRunning)
    #expect(host.error == nil)
  }

  @Test func endpointEditedWhileStoppedIsRestoredWithoutAStart() throws {
    let suite = "MirrorEndpointTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = MirrorHost(source: Source(), defaults: defaults, enabled: true)
    #expect(first.address == "0.0.0.0")
    first.address = "127.0.0.1"
    first.port = "7999"
    let second = MirrorHost(source: Source(), defaults: defaults, enabled: true)
    #expect(second.address == "127.0.0.1")
    #expect(second.port == "7999")
    // A value that cannot start a listener does not replace the saved one.
    second.port = "port"
    second.address = "not an address"
    let third = MirrorHost(source: Source(), defaults: defaults, enabled: true)
    #expect(third.address == "127.0.0.1")
    #expect(third.port == "7999")
  }

  @Test func failedDeviceReadIsReportedAndCanBeRetriedWithoutAStart() {
    enum Failure: Error { case locked }
    var attempts = 0
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true,
      loadIdentity: {
        attempts += 1
        if attempts == 1 { throw Failure.locked }
        return Self.identity
      }, saveIdentity: { _ in })
    host.loadDevicesIfNeeded()
    #expect(host.devices.isEmpty)
    #expect(host.deviceListError != nil)
    #expect(host.hostRunID == nil)
    host.loadDevicesIfNeeded()
    #expect(host.devices == Self.identity.devices)
    #expect(host.deviceListError == nil)
    #expect(host.hostRunID == nil)
    #expect(!host.isStarting)
  }

  @Test func missingIdentityIsAnEmptyDeviceListNotAFailure() {
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { nil }, saveIdentity: { _ in })
    host.loadDevicesIfNeeded()
    #expect(host.devices.isEmpty)
    #expect(host.deviceListError == nil)
  }

  @Test func devicesStayUnreadWhileTheSwitchIsOff() {
    var loads = 0
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: false,
      loadIdentity: {
        loads += 1
        return Self.identity
      }, saveIdentity: { _ in })
    host.loadDevicesIfNeeded()
    #expect(loads == 0)
    #expect(host.devices.isEmpty)
  }

  @Test func initialHostStartDoesNotRetryIdentityFailure() async {
    enum Failure: Error { case unavailable }
    var attempts = 0
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true,
      loadIdentity: {
        attempts += 1
        throw Failure.unavailable
      }, saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = "7880"
    defer { host.stop() }
    await #expect(throws: (any Error).self) { try await MirrorTestPort.startHost(host) }
    #expect(attempts == 1)
    #expect(host.port == "7880")
    #expect(!host.isRunning)
    #expect(host.error != nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func hostDisconnectPreservesOtherMirrorsAndRejectsStaleConfirmation() async throws {
    let source = Source()
    source.includesOtherPane = true
    let suite = "MirrorDisconnectTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: source, defaults: defaults, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let first = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    let other = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer {
      first.connection.close()
      other.connection.close()
    }
    var firstMessages = first.messages.makeAsyncIterator()
    var otherMessages = other.messages.makeAsyncIterator()
    first.connection.send(.subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree)))
    let lease = try #require(await firstMessages.next()?.subscriptionID)
    #expect(await firstMessages.next()?.kind == .textFrame)
    other.connection.send(.subscribe(.init(paneID: source.otherID, representation: .text, intent: .ifFree)))
    #expect(await otherMessages.next()?.kind == .subscribed)
    #expect(await otherMessages.next()?.kind == .textFrame)
    let deviceID = Self.identity.devices[0].id
    #expect(host.subscriptionID(for: source.id, deviceID: deviceID) == lease)
    #expect(host.subscriptionID(for: source.id, deviceID: UUID()) == nil)
    host.disconnect(subscriptionID: lease)
    #expect(host.subscriberCount == 1)
    #expect(host.mirroredPanes(for: deviceID).map(\.id) == [source.otherID])
    #expect(host.isRunning)
    #expect(host.devices.count == 1)
    #expect(await firstMessages.next()?.error == "This mirror was disconnected by Host.")
    #expect(await firstMessages.next() == nil)
    #expect(source.input.isEmpty)
    other.connection.send(.list)
    #expect(await otherMessages.next()?.kind == .panes)

    let replacement = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { replacement.connection.close() }
    var replacementMessages = replacement.messages.makeAsyncIterator()
    replacement.connection.send(.subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree)))
    let newLease = try #require(await replacementMessages.next()?.subscriptionID)
    #expect(await replacementMessages.next()?.kind == .textFrame)
    host.disconnect(subscriptionID: lease)
    #expect(host.subscriptionID(for: source.id, deviceID: deviceID) == newLease)
    #expect(host.subscriberCount == 2)
    replacement.connection.send(.list)
    #expect(await replacementMessages.next()?.kind == .panes)
  }

  @Test(.timeLimit(.minutes(1)))
  func fullSilentHandshakePoolStillAllowsAuthenticatedSubscription() async throws {
    let source = Source()
    let suite = "MirrorHandshakeTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: source, defaults: defaults, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    var silent: [NWConnection] = []
    defer {
      for connection in silent { connection.cancel() }
      host.stop()
    }
    try await MirrorTestPort.startHost(host)
    for _ in 0..<MirrorHost.maximumPendingHandshakes {
      let connection = NWConnection(
        host: "127.0.0.1", port: .init(rawValue: UInt16(host.port)!)!, using: .tcp)
      silent.append(connection)
      connection.start(queue: .main)
    }
    for await full in Observations({
      host.pendingHandshakeCount == MirrorHost.maximumPendingHandshakes
    }) where full {
      break
    }
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { client.connection.close() }
    var messages = client.messages.makeAsyncIterator()
    client.connection.send(
      .subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    #expect(await messages.next()?.kind == .subscribed)
    #expect(await messages.next()?.kind == .frame)
    #expect(host.subscriberCount == 1)
    #expect(host.pendingHandshakeCount < MirrorHost.maximumPendingHandshakes)
    host.stop()
    #expect(host.pendingHandshakeCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func explicitTakeoverRevokesOldOwnerAndTextReplacesRatherThanAppends() async throws {
    let source = Source()
    let suite = "MirrorTakeoverTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: source, defaults: defaults, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let first = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    let second = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer {
      first.connection.close()
      second.connection.close()
    }
    var firstMessages = first.messages.makeAsyncIterator()
    var secondMessages = second.messages.makeAsyncIterator()
    first.connection.send(
      .subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    _ = try #require(await firstMessages.next()?.subscriptionID)
    #expect(await firstMessages.next()?.kind == .frame)
    second.connection.send(.list)
    let list = try #require(await secondMessages.next())
    #expect(list.hostRunID != nil)
    #expect(source.reads == 1)
    second.connection.send(
      .subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree)))
    #expect(await secondMessages.next()?.error?.hasPrefix("PANE_BUSY") == true)
    #expect(source.reads == 1)
    second.connection.send(
      .subscribe(.init(paneID: source.id, representation: .text, intent: .takeover)))
    let lease = try #require(await secondMessages.next())
    #expect(lease.kind == .subscribed)
    #expect(lease.hostRunID == host.hostRunID)
    let frame = try #require(await secondMessages.next())
    #expect(frame.text == "thinking")
    #expect(frame.subscriptionID == lease.subscriptionID)
    #expect(await firstMessages.next()?.reason == .takenOver)
    #expect(host.subscriberCount == 1)
    source.text = ""
    second.connection.send(
      .acknowledge(
        .init(
          sequence: try #require(frame.sequence), subscriptionID: try #require(lease.subscriptionID)
        )))
    let cleared = try #require(await secondMessages.next())
    #expect(cleared.kind == .textFrame)
    #expect(cleared.text == "")
    // A text mirror may not bypass mobile submit validation with raw input.
    second.connection.send(
      .input(.init(bytes: Data([3]), subscriptionID: try #require(lease.subscriptionID))))
    #expect(await secondMessages.next() == nil)
    #expect(source.input.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func failedTakeoverCaptureKeepsExistingOwner() async throws {
    let source = Source()
    source.textUnavailable = true
    let suite = "MirrorFailedTakeoverTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: source, defaults: defaults, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let first = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    let second = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer {
      first.connection.close()
      second.connection.close()
    }
    var firstMessages = first.messages.makeAsyncIterator()
    var secondMessages = second.messages.makeAsyncIterator()
    first.connection.send(
      .subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    let firstLease = try #require(await firstMessages.next()?.subscriptionID)
    #expect(await firstMessages.next()?.kind == .frame)
    second.connection.send(.list)
    _ = await secondMessages.next()
    second.connection.send(
      .subscribe(.init(paneID: source.id, representation: .text, intent: .takeover)))
    #expect(await secondMessages.next() == nil)
    first.connection.send(.input(.init(bytes: Data([3]), subscriptionID: firstLease)))
    first.connection.send(.history(.init(historyID: nil, offset: nil, subscriptionID: firstLease)))
    #expect(await firstMessages.next()?.kind == .historyPage)
    #expect(source.input == Data([3]))
    #expect(host.subscriberCount == 1)
  }

  @Test(.timeLimit(.minutes(1))) func subscriptionIsExclusiveAndDiscoveryDoesNotReadTerminal()
    async throws
  {
    let source = Source()
    let suite = "MirrorHostTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: source, defaults: defaults, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    #expect(source.reads == 0)
    let first = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    let second = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer {
      first.connection.close()
      second.connection.close()
    }
    var firstMessages = first.messages.makeAsyncIterator()
    var secondMessages = second.messages.makeAsyncIterator()
    first.connection.send(.list)
    let list = try #require(await firstMessages.next())
    #expect(list.kind == .panes)
    #expect(source.reads == 0)
    first.connection.send(
      .subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    let firstLease = try #require(await firstMessages.next()?.subscriptionID)
    let frame = try #require(await firstMessages.next())
    #expect(frame.kind == .frame)
    #expect(host.subscriberCount == 1)
    second.connection.send(
      .subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    let failure = try #require(await secondMessages.next())
    #expect(failure.kind == .failure)
    #expect(failure.error?.hasPrefix("PANE_BUSY") == true)
    first.connection.send(.input(.init(bytes: Data([3]), subscriptionID: firstLease)))
    first.connection.send(.history(.init(historyID: nil, offset: nil, subscriptionID: firstLease)))
    let history = try #require(await firstMessages.next())
    #expect(history.kind == .historyPage)
    #expect(source.input == Data([3]))
    #expect(source.reads == 1)
    host.stop()
    #expect(host.subscriberCount == 0)
    #expect(!host.isRunning)
    #expect(source.panes().count == 1)
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "revoke", "revoke-all", "stop", "disconnect-revoke", "disconnect-revoke-all", "disconnect-stop", "disconnect",
    ])
  func authorityRemovalCancelsPreparedProfile(mode: String) async throws {
    let suite = "MirrorCreateCancellation-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    let profile = AgentProfile(name: "Reviewer", runtime: .codex)
    let target = TabResolvedTarget(
      worktreeID: "worktree-1", worktreeName: "Fixture", worktreePath: "/tmp/fixture",
      worktreeRootPath: "/tmp/fixture", worktreeKind: "git", tabID: "tab-1", tabTitle: "Fixture",
      tabSelected: true, paneID: UUID().uuidString, paneTitle: "Fixture", paneCWD: "/tmp/fixture",
      paneFocused: true)
    let started = AsyncStream.makeStream(of: Void.self)
    var preparation: CheckedContinuation<Void, Never>?
    var preparations = 0
    var issues = 0
    var launches = 0
    var cleanups = 0
    let handler = LifecycleCommandHandler(
      resolveCreateTarget: { _ in .success(target) },
      resolveCloseTarget: { _ in .success(.init(resource: .pane, target: target)) },
      createTab: { _, _ in nil }, createPane: { _, _ in nil }, profiles: { [profile] },
      prepareAgentProfile: { request in
        preparations += 1
        await withCheckedContinuation { continuation in
          preparation = continuation
          started.continuation.yield(())
        }
        // Preparation can complete successfully even after its caller was cancelled.
        return .success(request)
      },
      launchAgentProfile: { _ in
        launches += 1
        return .success(target)
      },
      cancelProfilePreparation: { _ in cleanups += 1 },
      issueDispatch: { _ in
        issues += 1
        return .success(
          DispatchPendingRecord(id: "test-dispatch", createdAt: "2026-09-13T00:00:00Z"))
      },
      bindDispatch: { _, _ in .success(()) },
      closeTab: { _, _ in true }, closePane: { _, _ in true })
    let service = MirrorCommandService(router: CLICommandRouter(createHandler: handler))
    host.commandService = service
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    // A repeated command reads a retained result only as the device that sent the request.
    let device = try #require(host.onlineDeviceIDs.first.map { MirrorCommandDevice(id: $0, name: nil) })
    defer { peer.connection.close() }
    let request = MirrorCommandRequest(
      requestID: UUID(),
      request: .init(
        command: .create(
          .init(worktreeID: target.worktreeID, profileID: profile.id.uuidString, prompt: "Review")))
    )
    peer.connection.send(.command(.init(commandRequest: request)))
    var preparationEvents = started.stream.makeAsyncIterator()
    _ = await preparationEvents.next()
    if mode.hasPrefix("disconnect") {
      peer.connection.close()
      for await offline in Observations({ host.onlineDeviceIDs.isEmpty }) where offline { break }
    }
    if mode.hasSuffix("revoke") { host.revoke(Self.identity.devices[0].id) }
    if mode.hasSuffix("revoke-all") { host.revokeAllDevices() }
    if mode.hasSuffix("stop") { host.stop() }
    try #require(preparation != nil)
    preparation?.resume()
    preparation = nil
    // Await the original retained execution. A duplicate must never restart preparation.
    let response = await service.execute(request, device: device)
    let cancelled = mode != "disconnect"
    #expect(try response.response.decode(CommandResponse.self).ok == !cancelled)
    #expect(preparations == 1)
    // A phone launch is interactive (docs-ai 089): it never issues a dispatch receipt.
    #expect(issues == 0)
    #expect(launches == (cancelled ? 0 : 1))
    #expect(cleanups == (cancelled ? 1 : 0))
    _ = await service.execute(request, device: device)
    #expect(preparations == 1)
    #expect(launches == (cancelled ? 0 : 1))
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["takeover", "disconnect", "host-disconnect", "revoke", "stop"])
  func authorityLossCancelsDispatchBeforeInput(mode: String) async throws {
    let source = Source()
    let suite = "MirrorDispatchCancellation-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: source, defaults: defaults, enabled: true, loadIdentity: { Self.identity }, saveIdentity: { _ in })
    let target = TabResolvedTarget(
      worktreeID: "worktree-1", worktreeName: "Fixture", worktreePath: "/tmp/fixture",
      worktreeRootPath: "/tmp/fixture", worktreeKind: "git", tabID: "tab-1", tabTitle: "Fixture",
      tabSelected: true, paneID: source.id.uuidString, paneTitle: "Fixture", paneCWD: "/tmp/fixture", paneFocused: true)
    let agent = ActiveAgentEntry(
      id: source.id, worktreeID: target.worktreeID, worktreeName: "Fixture",
      workingDirectory: URL(fileURLWithPath: "/tmp/fixture"), tabID: TerminalTabID(rawValue: UUID()),
      paneTitle: "Fixture", surfaceID: source.id, paneIndex: 0, iconLookupToken: "claude", agent: .claude,
      rawState: .working, displayState: .working, lastChangedAt: Date())
    let ended = AgentSignal(
      kind: .turnEnded, source: .hook(runtime: .claude, event: "Stop"), confidence: .exact,
      timestamp: Date(), sessionID: nil, detail: nil, claimedOrigin: nil)
    let observed = AsyncStream.makeStream(of: Void.self)
    var observations = 0
    var issues = 0
    var deliveries = 0
    let handler = AgentDispatchCommandHandler(
      resolveTarget: { _ in .success(target) },
      conditionSnapshot: { _ in
        observations += 1
        return AgentConditionSnapshot(
          agent: agent, signal: ended, revision: 1, isLive: true, signals: .empty)
      },
      issueDispatch: { _, _ in
        issues += 1
        return .success(.init(record: .pending(id: "j1", createdAt: Date()), binding: nil))
      },
      deliverPrompt: { _, _, _, _ in
        observed.continuation.yield(())
        do { try await Task.sleep(for: .seconds(30)) } catch { return .notInserted }
        deliveries += 1
        return .submitted(replacedDraft: nil)
      })
    let service = MirrorCommandService(router: CLICommandRouter(agentsDispatchHandler: handler))
    host.commandService = service
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    // A repeated command reads a retained result only as the device that sent the request.
    let device = try #require(host.onlineDeviceIDs.first.map { MirrorCommandDevice(id: $0, name: nil) })
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree)))
    let lease = try #require(await messages.next()?.subscriptionID)
    #expect(await messages.next()?.kind == .textFrame)
    let request = MirrorCommandRequest(
      requestID: UUID(),
      request: .init(
        command: .agentsDispatch(.init(pane: source.id.uuidString, prompt: "Review"))))
    peer.connection.send(.command(.init(subscriptionID: lease, commandRequest: request)))
    var observationsIterator = observed.stream.makeAsyncIterator()
    _ = await observationsIterator.next()
    var replacement: Peer?
    defer { replacement?.connection.close() }
    switch mode {
    case "takeover":
      let next = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
      replacement = next
      var nextMessages = next.messages.makeAsyncIterator()
      next.connection.send(.subscribe(.init(paneID: source.id, representation: .text, intent: .takeover)))
      #expect(await nextMessages.next()?.kind == .subscribed)
    case "disconnect":
      peer.connection.close()
      for await offline in Observations({ host.onlineDeviceIDs.isEmpty }) where offline { break }
    case "host-disconnect": host.disconnect(subscriptionID: lease)
    case "revoke": host.revoke(Self.identity.devices[0].id)
    default: host.stop()
    }
    let response = await service.execute(request, device: device)
    #expect(try response.response.decode(CommandResponse.self).ok == false)
    #expect(issues == 1)
    #expect(deliveries == 0)
    let previousObservations = observations
    _ = await service.execute(request, device: device)
    #expect(observations == previousObservations)
    #expect(issues == 1 && deliveries == 0)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [MirrorMessage.Representation.terminal, .text])
  func remoteScrollForcesFreshFrameAndDeduplicatesRequests(representation: MirrorMessage.Representation) async throws {
    let source = Source()
    let clock = TestClock()
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, clock: clock, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.list)
    #expect(await messages.next()?.capabilities?.contains("remote-scroll") == true)
    peer.connection.send(.subscribe(.init(paneID: source.id, representation: representation, intent: .ifFree)))
    let lease = try #require(await messages.next()?.subscriptionID)
    let initial = try #require(await messages.next())
    let initialSequence = try #require(initial.sequence)
    let request = MirrorMessage.ScrollPayload(requestID: UUID(), direction: .upward, subscriptionID: lease)
    peer.connection.send(.scroll(request))
    peer.connection.send(.scroll(request))
    let busyID = UUID()
    peer.connection.send(.scroll(.init(requestID: busyID, direction: .downward, subscriptionID: lease)))
    let busy = try #require(await messages.next())
    #expect(busy.error?.hasPrefix("SCROLL_BUSY:") == true)
    #expect(busy.scrollRequestID == busyID)
    #expect(busy.subscriptionID == lease)
    #expect(source.scrolls == [.upward])
    await clock.advance(by: .milliseconds(200))
    // Scroll completion must respect the original outstanding frame's ACK.
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
    peer.connection.send(.acknowledge(.init(sequence: initialSequence, subscriptionID: lease)))
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
    await clock.advance(by: .milliseconds(600))
    let changed = try #require(await messages.next())
    let result = try #require(await messages.next())
    #expect(changed.kind == initial.kind)
    #expect(changed.sequence == initialSequence + 1)
    #expect(changed.frame == initial.frame)
    #expect(changed.text == initial.text)
    #expect(result.kind == .scrollResult)
    #expect(result.sequence == changed.sequence)
    #expect(result.scrollRequestID == request.requestID)
    #expect(result.subscriptionID == lease)
    peer.connection.send(.scroll(request))
    let replay = try #require(await messages.next())
    #expect(replay.kind == .scrollResult)
    #expect(replay.sequence == result.sequence)
    #expect(source.scrolls == [.upward])
    peer.connection.send(.acknowledge(.init(sequence: try #require(changed.sequence), subscriptionID: lease)))
    let downID = UUID()
    peer.connection.send(.scroll(.init(requestID: downID, direction: .downward, subscriptionID: lease)))
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
    await clock.advance(by: .milliseconds(800))
    let downFrame = try #require(await messages.next())
    let downResult = try #require(await messages.next())
    #expect(downFrame.sequence == initialSequence + 2)
    #expect(downResult.scrollRequestID == downID)
    #expect(downResult.sequence == downFrame.sequence)
    #expect(source.scrolls == [.upward, .downward])
    #expect(source.input.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func unavailableScrollReturnsCorrelatedFailureWithoutClosingConnection(fails: Bool) async throws {
    let source = Source()
    source.supportsRemoteScroll = fails
    source.scrollUnavailable = fails
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, loadIdentity: { Self.identity }, saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.list)
    #expect(await messages.next()?.capabilities?.contains("remote-scroll") == fails)
    peer.connection.send(.subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree)))
    let lease = try #require(await messages.next()?.subscriptionID)
    #expect(await messages.next()?.kind == .textFrame)
    let request = MirrorMessage.ScrollPayload(requestID: UUID(), direction: .upward, subscriptionID: lease)
    for _ in 0..<2 {
      peer.connection.send(.scroll(request))
      let failure = try #require(await messages.next())
      #expect(failure.error?.hasPrefix("SCROLL_UNAVAILABLE:") == true)
      #expect(failure.scrollRequestID == request.requestID)
      #expect(failure.subscriptionID == lease)
    }
    #expect(source.scrolls.count == (fails ? 1 : 0))
    peer.connection.send(.history(.init(historyID: nil, offset: nil, subscriptionID: lease)))
    #expect(await messages.next()?.lines == ["earlier", "now"])
    #expect(source.input.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func scrollRejectsStaleLeaseBeforeSendingInput() async throws {
    let source = Source()
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, loadIdentity: { Self.identity }, saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree)))
    #expect(await messages.next()?.kind == .subscribed)
    #expect(await messages.next()?.kind == .textFrame)
    peer.connection.send(.scroll(.init(requestID: UUID(), direction: .upward, subscriptionID: UUID())))
    #expect(await messages.next() == nil)
    #expect(source.scrolls.isEmpty)
    #expect(source.input.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func viewportMetadataRequiresTerminalOptIn(optedIn: Bool) async throws {
    let source = Source()
    source.viewportText = "earlier"
    let clock = TestClock()
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, clock: clock, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.list)
    #expect(await messages.next()?.capabilities?.contains("viewport-text-v1") == true)
    peer.connection.send(
      .subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree, includeViewportText: optedIn)))
    let lease = try #require(await messages.next()?.subscriptionID)
    if optedIn {
      let viewport = try #require(await messages.next())
      #expect(viewport.kind == .viewport)
      #expect(viewport.viewportText == "earlier")
      #expect(viewport.sequence == 1)
      #expect(viewport.subscriptionID == lease)
    }
    #expect(await messages.next()?.kind == .frame)
    peer.connection.send(.acknowledge(.init(sequence: 1, subscriptionID: lease)))
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
    source.viewportText = ""
    await clock.advance(by: .milliseconds(200))
    if optedIn {
      #expect(await messages.next()?.viewportText == "")
      #expect(await messages.next()?.sequence == 2)
      peer.connection.send(.acknowledge(.init(sequence: 2, subscriptionID: lease)))
      peer.connection.send(.list)
      #expect(await messages.next()?.kind == .panes)
      source.viewportText = nil
      await clock.advance(by: .milliseconds(200))
      let clear = try #require(await messages.next())
      #expect(clear.kind == .viewport)
      #expect(clear.viewportText == nil)
      #expect(clear.sequence == 3)
      #expect(await messages.next()?.sequence == 3)
    }
    // An old terminal client never receives the additive control, including
    // when only native scrollback changes and the active VT bytes stay equal.
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
  }

  @Test(.timeLimit(.minutes(1))) func textSubscriptionNeverReceivesViewportMetadata() async throws {
    let source = Source()
    source.viewportText = "earlier"
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, loadIdentity: { Self.identity }, saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(
      .subscribe(.init(paneID: source.id, representation: .text, intent: .ifFree, includeViewportText: true)))
    #expect(await messages.next()?.kind == .subscribed)
    #expect(await messages.next()?.kind == .textFrame)
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [1, 20])
  func inconsistentCaptureRetriesAreBounded(failures: Int) async throws {
    let source = Source()
    source.unstableCaptures = failures
    let clock = TestClock()
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, clock: clock, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    #expect(await messages.next()?.kind == .subscribed)
    await clock.advance(by: .seconds(2))
    if failures == 1 {
      #expect(await messages.next()?.kind == .frame)
    } else {
      #expect(await messages.next() == nil)
      #expect(source.unstableCaptures == failures - 10)
    }
  }

  @Test(.timeLimit(.minutes(1))) func failedFrameSendDoesNotResurrectClosedLease() async throws {
    let source = Source()
    let clock = TestClock()
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, clock: clock, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    let lease = try #require(await messages.next()?.subscriptionID)
    #expect(await messages.next()?.sequence == 1)
    peer.connection.send(.acknowledge(.init(sequence: 1, subscriptionID: lease)))
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
    source.frameBytes = Data(repeating: 65, count: MirrorWire.maximumPayload)
    await clock.advance(by: .milliseconds(200))
    #expect(await messages.next() == nil)
    #expect(host.subscriberCount == 0)
    source.frameBytes = Data("thinking".utf8)
    let replacement = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { replacement.connection.close() }
    var replacementMessages = replacement.messages.makeAsyncIterator()
    replacement.connection.send(.subscribe(.init(paneID: source.id, representation: .terminal, intent: .ifFree)))
    #expect(await replacementMessages.next()?.kind == .subscribed)
    #expect(await replacementMessages.next()?.kind == .frame)
    #expect(host.subscriberCount == 1)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [MirrorMessage.Representation.terminal, .text], [false, true])
  func scrollStateRequiresOptInAndTracksBoundaryOnlyChanges(
    representation: MirrorMessage.Representation, optedIn: Bool
  ) async throws {
    let source = Source()
    source.scrollBounds = .init(atTop: false, atBottom: true)
    let clock = TestClock()
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, clock: clock, loadIdentity: { Self.identity },
      saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.list)
    #expect(await messages.next()?.capabilities?.contains("scroll-state-v1") == true)
    peer.connection.send(
      .subscribe(
        .init(
          paneID: source.id, representation: representation, intent: .ifFree, includeScrollState: optedIn)))
    let lease = try #require(await messages.next()?.subscriptionID)
    if optedIn {
      let state = try #require(await messages.next())
      #expect(state.kind == .scrollState)
      #expect(state.scrollBounds == source.scrollBounds)
      #expect(state.sequence == 1)
      #expect(state.subscriptionID == lease)
    }
    let first = try #require(await messages.next())
    #expect(first.kind == (representation == .text ? .textFrame : .frame))
    peer.connection.send(.acknowledge(.init(sequence: 1, subscriptionID: lease)))
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
    source.scrollBounds = .init(atTop: true, atBottom: false)
    await clock.advance(by: .milliseconds(200))
    if optedIn {
      #expect(await messages.next()?.scrollBounds == source.scrollBounds)
      let changed = try #require(await messages.next())
      #expect(changed.sequence == 2)
      #expect(changed.frame == first.frame)
      #expect(changed.text == first.text)
      peer.connection.send(.acknowledge(.init(sequence: 2, subscriptionID: lease)))
      peer.connection.send(.list)
      #expect(await messages.next()?.kind == .panes)
      source.scrollBounds = nil
      await clock.advance(by: .milliseconds(200))
      let unknown = try #require(await messages.next())
      #expect(unknown.kind == .scrollState)
      #expect(unknown.scrollBounds == .init())
      #expect(unknown.sequence == 3)
      #expect(await messages.next()?.sequence == 3)
    }
    peer.connection.send(.list)
    #expect(await messages.next()?.kind == .panes)
  }

  @Test(.timeLimit(.minutes(1))) func sourceWithoutScrollStateIgnoresOptIn() async throws {
    let source = Source()
    source.supportsScrollState = false
    let host = MirrorHost(
      source: source, defaults: .mirrorTests, enabled: true, loadIdentity: { Self.identity }, saveIdentity: { _ in })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let peer = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { peer.connection.close() }
    var messages = peer.messages.makeAsyncIterator()
    peer.connection.send(.list)
    #expect(await messages.next()?.capabilities?.contains("scroll-state-v1") == false)
    peer.connection.send(
      .subscribe(
        .init(
          paneID: source.id, representation: .text, intent: .ifFree, includeScrollState: true)))
    #expect(await messages.next()?.kind == .subscribed)
    #expect(await messages.next()?.kind == .textFrame)
  }

  @MainActor private final class Source: MirrorPaneSource {
    let id = UUID()
    let otherID = UUID()
    var includesOtherPane = false
    var reads = 0
    var input = Data()
    var text = "thinking"
    var frameBytes = Data("thinking".utf8)
    var textUnavailable = false
    var supportsViewportText = true
    var supportsScrollState = true
    var scrollBounds: MirrorScrollBounds?
    var viewportText: String?
    var unstableCaptures = 0
    var supportsRemoteScroll = true
    var scrollUnavailable = false
    var scrolls: [MirrorMessage.ScrollDirection] = []
    func scroll(_ direction: MirrorMessage.ScrollDirection, to id: UUID) throws {
      #expect(id == self.id)
      scrolls.append(direction)
      if scrollUnavailable { throw MirrorProtocolError.invalidMessage }
    }
    func activeText(_ id: UUID) throws -> String {
      if textUnavailable { throw MirrorProtocolError.invalidMessage }
      reads += 1
      return text
    }
    func textSnapshot(_ id: UUID) throws -> MirrorTextSnapshot {
      .init(text: try activeText(id), scrollBounds: scrollBounds)
    }
    func panes() -> [MirrorPaneDescriptor] {
      let primary = MirrorPaneDescriptor(id: id, title: "Fixture", directory: "/", busy: false)
      return includesOtherPane
        ? [primary, MirrorPaneDescriptor(id: otherID, title: "Other", directory: "/", busy: false)] : [primary]
    }
    func snapshot(_ id: UUID) throws -> MirrorFrame {
      reads += 1
      if unstableCaptures > 0 {
        unstableCaptures -= 1
        throw MirrorPaneSourceError.captureChanged
      }
      return MirrorFrame(
        columns: 80, rows: 24, bytes: frameBytes, viewportText: viewportText, scrollBounds: scrollBounds)
    }
    func write(_ bytes: Data, to id: UUID) throws { input.append(bytes) }
    var supportsBoundedHistory: Bool { true }
    func boundedRetainedText(_ id: UUID) throws -> MirrorRetainedText {
      .init(text: "earlier\nnow", truncated: false)
    }
  }

  @Test func pushSwitchIsOffByDefaultAndPersists() throws {
    let suite = "MirrorPushSwitchTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = MirrorHost(source: Source(), defaults: defaults, enabled: false)
    #expect(!first.pushEnabled)
    first.pushEnabled = true
    #expect(MirrorHost(source: Source(), defaults: defaults, enabled: false).pushEnabled)
  }

  @Test(.timeLimit(.minutes(1)))
  func pushRegistrationPersistsAndTheMacChoiceSurvivesANewRegistration() async throws {
    let suite = "MirrorPushTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var saved = Self.identity
    var saves = 0
    let deviceID = Self.identity.devices[0].id
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved },
      saveIdentity: {
        saved = $0
        saves += 1
      })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { client.connection.close() }
    var messages = client.messages.makeAsyncIterator()
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"

    client.connection.send(.list)
    guard case .panes(let panes) = await messages.next() else {
      Issue.record("Expected panes")
      return
    }
    #expect(panes.capabilities.contains("push-v1"))

    client.connection.send(.pushRegister(.init(pushToken: token, kinds: ["blocked", "done", "someday"])))
    var reply = try #require(Self.pushStatus(await messages.next()))
    #expect(!reply.pushEnabled && reply.pushAllowedByMac && reply.registered)
    #expect(saved.devices[0].push?.token == token)
    #expect(saved.devices[0].push?.kinds == [.blocked, .done])
    // The same registration on a new connection is not saved again.
    let savesAfterFirst = saves
    client.connection.send(.pushRegister(.init(pushToken: token, kinds: ["done", "blocked"])))
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(reply.registered && saves == savesAfterFirst)

    // Mac-side changes reach the open connection at once.
    #expect(host.setPushAllowed(false, for: deviceID))
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(!reply.pushAllowedByMac && reply.registered)
    host.pushEnabled = true
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(reply.pushEnabled)
    #expect(saved.devices[0].pushAllowedByMac == false)
    // An unchanged choice is not saved again; an unknown device reports failure.
    let savesBeforeRepeat = saves
    #expect(host.setPushAllowed(false, for: deviceID) && saves == savesBeforeRepeat)
    #expect(!host.setPushAllowed(false, for: UUID()))
    client.connection.send(.pushRegister(.init(pushToken: token, kinds: ["blocked"])))
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(reply.pushEnabled && !reply.pushAllowedByMac && reply.registered)
    #expect(saved.devices[0].pushAllowedByMac == false)
    #expect(saved.devices[0].push?.kinds == [.blocked])

    client.connection.send(.pushUnregister)
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(!reply.registered)
    #expect(saved.devices[0].push == nil)
    // Turning the device back on restores the default, not a stored `true`.
    #expect(host.setPushAllowed(true, for: deviceID))
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(reply.pushAllowedByMac && !reply.registered)
    #expect(saved.devices[0].pushAllowedByMac == nil)

    client.connection.send(.pushRegister(.init(pushToken: token, kinds: ["someday"])))
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(!reply.registered && saved.devices[0].push == nil)

    // A registration survives a restart and goes away with the device.
    client.connection.send(.pushRegister(.init(pushToken: token, kinds: ["done"])))
    reply = try #require(Self.pushStatus(await messages.next()))
    #expect(reply.registered)
    let restarted = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    restarted.loadDevicesIfNeeded()
    #expect(restarted.devices.first?.push?.kinds == [.done])
    host.revoke(deviceID)
    #expect(saved.devices.isEmpty)
    #expect(host.error == nil)
  }

  @Test(.timeLimit(.minutes(1))) func pushStatusReachesOnlyConnectionsThatUsePushControls() async throws {
    var saved = Self.identity
    let deviceID = Self.identity.devices[0].id
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { saved },
      saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    // An older client of the same device never sends a push control and must not get one.
    let legacy = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { legacy.connection.close() }
    let current = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { current.connection.close() }
    var legacyMessages = legacy.messages.makeAsyncIterator()
    var currentMessages = current.messages.makeAsyncIterator()
    current.connection.send(
      .pushRegister(.init(pushToken: "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE", kinds: ["blocked"])))
    #expect(Self.pushStatus(await currentMessages.next())?.registered == true)
    host.pushEnabled = !host.pushEnabled
    #expect(Self.pushStatus(await currentMessages.next()) != nil)
    #expect(host.setPushAllowed(false, for: deviceID))
    #expect(Self.pushStatus(await currentMessages.next())?.pushAllowedByMac == false)
    #expect(host.setPushAllowed(true, for: deviceID))
    #expect(Self.pushStatus(await currentMessages.next())?.pushAllowedByMac == true)
    host.pushEnabled = !host.pushEnabled
    #expect(Self.pushStatus(await currentMessages.next()) != nil)
    // The legacy connection is still open and its next message answers its own request.
    legacy.connection.send(.list)
    #expect(await legacyMessages.next()?.kind == .panes)
  }

  @Test(.timeLimit(.minutes(1))) func failedSaveOfAPhoneRegistrationIsNotAHostError() async throws {
    enum Failure: Error { case locked }
    var failSaves = false
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { Self.identity },
      saveIdentity: { _ in if failSaves { throw Failure.locked } })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { client.connection.close() }
    var messages = client.messages.makeAsyncIterator()
    failSaves = true
    client.connection.send(
      .pushRegister(.init(pushToken: "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE", kinds: ["blocked"])))
    let reply = try #require(Self.pushStatus(await messages.next()))
    #expect(!reply.registered)
    #expect(host.error == nil)
    // The Mac user's own change reports the failure.
    #expect(!host.setPushAllowed(false, for: Self.identity.devices[0].id))
    #expect(host.error != nil)
  }

  @Test(.timeLimit(.minutes(1))) func aTokenTheGatewayNoLongerKnowsIsRefusedUntilTheDeviceRegistersAnother()
    async throws
  {
    var saved = Self.identity
    let deviceID = Self.identity.devices[0].id
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { saved },
      saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { client.connection.close() }
    var messages = client.messages.makeAsyncIterator()
    let dead = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    let fresh = "ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210-_ZyXwV"

    client.connection.send(.pushRegister(.init(pushToken: dead, kinds: ["blocked"])))
    let first = Self.pushStatus(await messages.next())
    #expect(first?.registered == true && first?.tokenGone == nil)

    // The gateway answered 410: the connected phone hears it at once.
    host.dropPushRegistration(deviceID, token: dead)
    let dropped = Self.pushStatus(await messages.next())
    #expect(dropped?.registered == false && dropped?.tokenGone == true)

    // A phone that registers the dead token again is told so, and nothing is saved.
    client.connection.send(.pushRegister(.init(pushToken: dead, kinds: ["blocked"])))
    let refused = Self.pushStatus(await messages.next())
    #expect(refused?.registered == false && refused?.tokenGone == true)
    #expect(saved.devices[0].push == nil)

    // A new token is saved, and the dead one is no longer remembered.
    client.connection.send(.pushRegister(.init(pushToken: fresh, kinds: ["blocked"])))
    let replaced = Self.pushStatus(await messages.next())
    #expect(replaced?.registered == true && replaced?.tokenGone == nil)
    #expect(saved.devices[0].push?.token == fresh)
    client.connection.send(.pushRegister(.init(pushToken: dead, kinds: ["blocked"])))
    #expect(Self.pushStatus(await messages.next())?.tokenGone == nil)
    #expect(saved.devices[0].push?.token == dead)
  }

  @Test(.timeLimit(.minutes(1))) func aClientThatAsksGetsCompressedMessagesAndOthersDoNot() async throws {
    var saved = Self.identity
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { saved },
      saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let compressing = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { compressing.connection.close() }
    let plain = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    defer { plain.connection.close() }
    var compressed = compressing.messages.makeAsyncIterator()
    var uncompressed = plain.messages.makeAsyncIterator()

    compressing.connection.send(.list)
    guard case .panes(let first) = await compressed.next() else {
      Issue.record("Expected panes")
      return
    }
    #expect(first.capabilities.contains(MirrorWireCompression.capability))
    #expect(compressing.connection.compressedMessagesReceived == 0)

    compressing.connection.send(.compress)
    compressing.connection.send(.compress)
    for _ in 0..<3 {
      compressing.connection.send(.list)
      #expect(await compressed.next()?.kind == .panes)
    }
    // Asking twice is harmless; every reply after the request came compressed.
    #expect(compressing.connection.compressedMessagesReceived == 3)

    plain.connection.send(.list)
    #expect(await uncompressed.next()?.kind == .panes)
    #expect(plain.connection.compressedMessagesReceived == 0)
  }

  @Test(.timeLimit(.minutes(1))) func pushControlsArePerConnectionLimited() async throws {
    var saved = Self.identity
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { saved },
      saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    var messages = client.messages.makeAsyncIterator()
    for _ in 0..<MirrorHost.maximumPushControlsPerConnection {
      client.connection.send(.pushUnregister)
      #expect(Self.pushStatus(await messages.next()) != nil)
    }
    client.connection.send(.pushUnregister)
    #expect(await messages.next() == nil)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func invalidPushRegistrationClosesTheConnectionAndStoresNothing(tooManyKinds: Bool) async throws {
    var saved = Self.identity
    let host = MirrorHost(
      source: Source(), defaults: .mirrorTests, enabled: true, loadIdentity: { saved },
      saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    var messages = client.messages.makeAsyncIterator()
    client.connection.send(
      .pushRegister(
        tooManyKinds
          ? .init(
            pushToken: "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE", kinds: Array(repeating: "blocked", count: 17))
          : .init(pushToken: "not a token", kinds: ["blocked"])))
    #expect(await messages.next() == nil)
    #expect(saved.devices[0].push == nil)
  }

  enum PushGate: String, CaseIterable, Sendable {
    case open, mirrorOff, hostStopped, switchOff, notRegistered, disallowed
  }

  @Test(.timeLimit(.minutes(1)), arguments: PushGate.allCases)
  func pushSenderContactsTheGatewayOnlyWhenEveryGateIsOpen(gate: PushGate) async throws {
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    var identity = Self.identity
    if gate != .notRegistered { identity.devices[0].push = MirrorPushRegistration(token: token, kinds: [.blocked]) }
    if gate == .disallowed { identity.devices[0].pushAllowedByMac = false }
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = gate != .switchOff
    defer { host.stop() }
    if gate != .hostStopped { try await MirrorTestPort.startHost(host) }
    let gateway = RecordingPushGateway()
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { false }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { gate != .mirrorOff }, paneStates: { states },
      paneDetails: { _, _ in .init(title: "demo · main", stateChangedAt: nil) }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    #expect(sender.isActive == (gate == .open))
    // The user leaves, then a prompt opens: an open gate sends one push.
    presence.screenLockChanged(true)
    states[pane] = .blocked
    sender.refresh()
    await sender.settle()
    let calls = await gateway.calls
    if gate == .open {
      #expect(calls.count == 1)
      let call = try #require(calls.first)
      #expect(call.token == token)
      let sealed = try #require(Data(base64Encoded: call.sealed))
      #expect(sealed.prefix(16) == withUnsafeBytes(of: Self.identity.id.uuid) { Data($0) })
      let key = MirrorPushCrypto.key(deviceSecret: Self.identity.devices[0].key, hostID: Self.identity.id)
      let content = try JSONDecoder().decode(
        MirrorPushContent.self,
        from: ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed.dropFirst(16)), using: key))
      #expect(content.kind == .blocked && content.paneID == pane && content.title == "demo · main")
      #expect(call.collapseID == MirrorPushCrypto.collapseID(paneID: pane, key: key))
      #expect(!call.collapseID.contains(pane.uuidString))
    } else {
      #expect(calls.isEmpty)
      #expect(!presence.isRunning)
    }
  }

  @Test(.timeLimit(.minutes(1))) func pushSenderDropsARegistrationThatTheGatewayNoLongerKnows() async throws {
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(token: token, kinds: [.blocked])
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let gateway = RecordingPushGateway(result: .tokenGone)
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { false }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    presence.screenLockChanged(true)
    states[pane] = .blocked
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.count == 1)
    #expect(saved.devices[0].push == nil)
    // Settings shows what happened to the last push.
    #expect(host.lastPushes[identity.devices[0].id]?.result == .tokenGone)
    // With no registration left, the sender stops and makes no further requests.
    sender.refresh()
    #expect(!sender.isActive)
  }

  @Test func aFailureReasonKeepsOnlyAShortCode() {
    let messy = Data(#"{"error":"try-later","reason":"Bad Device\nToken <b>"}"#.utf8)
    #expect(URLSessionMirrorPushGateway.reason(messy) == "BadDeviceTokenb")
    let long = Data(#"{"error":"\#(String(repeating: "x", count: 100))"}"#.utf8)
    #expect(URLSessionMirrorPushGateway.reason(long)?.count == 64)
    #expect(URLSessionMirrorPushGateway.reason(Data("not json".utf8)) == nil)
    #expect(URLSessionMirrorPushGateway.reason(Data(#"{"error":"💥"}"#.utf8)) == nil)
  }

  @Test func theLastPushNamesWhyItFailed() {
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let time = date.formatted(date: .omitted, time: .shortened)
    #expect(MirrorPushDelivery(date: date, result: .accepted).summary == "Last notification sent at \(time)")
    #expect(
      MirrorPushDelivery(date: date, result: .failed(reason: "ServiceUnavailable")).summary
        == "Last notification at \(time) failed (ServiceUnavailable)")
    #expect(
      MirrorPushDelivery(date: date, result: .tokenGone).summary
        == "Last notification at \(time) not delivered · open Prowl Mirror on the device")
  }

  enum LateGate: String, CaseIterable, Sendable {
    case switchOff, disallowed, userBack
  }

  @Test(.timeLimit(.minutes(1)), arguments: LateGate.allCases)
  func aGateClosedAfterAPushWasQueuedStopsTheRequest(gate: LateGate) async throws {
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(
      token: "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE", kinds: [.blocked])
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let gateway = RecordingPushGateway()
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { false }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    presence.screenLockChanged(true)
    states[pane] = .blocked
    sender.refresh()
    // The push is queued; close a gate before its task runs.
    switch gate {
    case .switchOff: host.pushEnabled = false
    case .disallowed: host.setPushAllowed(false, for: identity.devices[0].id)
    case .userBack: presence.screenLockChanged(false)
    }
    await sender.settle()
    #expect(await gateway.calls.isEmpty)
    // The prompt is still open. Once every gate is open again and the user is away, it is
    // sent once: the skipped push was held again, not counted as delivered.
    switch gate {
    case .switchOff: host.pushEnabled = true
    case .disallowed: host.setPushAllowed(true, for: identity.devices[0].id)
    case .userBack: presence.screenLockChanged(true)
    }
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.count == 1)
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.count == 1)
  }

  @Test(.timeLimit(.minutes(1))) func aDeviceAllowedWhileTheUserIsAlreadyAwayGetsTheOpenPromptAtOnce() async throws {
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    let other = "ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210_-ZyXwV"
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(token: token, kinds: [.done])
    let second = MirrorPairedDevice(
      id: UUID(), name: "Second", key: Data(repeating: 9, count: 32), pairedAt: Date(),
      push: MirrorPushRegistration(token: other, kinds: [.blocked]), pushAllowedByMac: false)
    identity.devices.append(second)
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let gateway = RecordingPushGateway()
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { false }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    presence.screenLockChanged(true)
    states[pane] = .blocked
    sender.refresh()
    #expect(host.setPushAllowed(true, for: second.id))
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.map(\.token) == [other])
  }

  @Test(.timeLimit(.minutes(1))) func aPromptOpenedWhileStoppedIsSentWhenTheSenderStartsAgainWhileAway() async throws {
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(token: token, kinds: [.blocked])
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let gateway = RecordingPushGateway()
    let first = UUID()
    let later = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [first: .working, later: .working]
    var locked = true
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { locked }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    states[first] = .blocked
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.count == 1)
    host.pushEnabled = false
    sender.refresh()
    states[later] = .blocked
    host.pushEnabled = true
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.count == 2)
    // Starting again with nothing new sends nothing.
    host.pushEnabled = false
    sender.refresh()
    host.pushEnabled = true
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.count == 2)
    locked = false
  }

  @Test(.timeLimit(.minutes(1))) func aPromptThatClosedBeforeThePhoneLeftIsNotSentLate() async throws {
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(
      token: "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE", kinds: [.blocked])
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    let gateway = RecordingPushGateway()
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { false }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    presence.screenLockChanged(true)
    // Held: the phone is connected.
    states[pane] = .blocked
    sender.refresh()
    // The prompt is answered and the phone leaves before the next refresh.
    states[pane] = .working
    client.connection.close()
    for await online in Observations({ host.isOnline(identity.devices[0].id) }) where !online { break }
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func aDeviceAllowedAgainWhileAPromptIsOpenGetsItWhenTheUserLeaves() async throws {
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    let other = "ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210_-ZyXwV"
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(token: token, kinds: [.blocked])
    identity.devices.append(
      .init(
        id: UUID(), name: "Second", key: Data(repeating: 9, count: 32), pairedAt: Date(),
        push: MirrorPushRegistration(token: other, kinds: [.blocked]), pushAllowedByMac: false))
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let gateway = RecordingPushGateway()
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { false }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    states[pane] = .blocked
    sender.refresh()
    #expect(host.setPushAllowed(true, for: identity.devices[1].id))
    sender.refresh()
    sender.refresh()
    presence.screenLockChanged(true)
    await sender.settle()
    #expect(await Set(gateway.calls.map(\.token)) == [token, other])
    #expect(await gateway.calls.count == 2)
  }

  @Test(.timeLimit(.minutes(1))) func aLateTokenGoneForAnOldTokenKeepsTheNewRegistrationAndItsPrompts() async throws {
    let old = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    let new = "ZyXwVuTsRqPoNmLkJiHgFeDcBa9876543210_-ZyXwV"
    var identity = Self.identity
    identity.devices[0].push = MirrorPushRegistration(token: old, kinds: [.blocked])
    var saved = identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let gateway = HoldingPushGateway()
    let first = UUID()
    let second = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [first: .working, second: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { true }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    // A push with the old token is in flight.
    states[first] = .blocked
    sender.refresh()
    var started = gateway.started.makeAsyncIterator()
    _ = await started.next()
    // Meanwhile the phone connects with a new token, and another prompt opens while it is online.
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    var messages = client.messages.makeAsyncIterator()
    client.connection.send(.pushRegister(.init(pushToken: new, kinds: ["blocked"])))
    #expect(Self.pushStatus(await messages.next())?.registered == true)
    sender.refresh()
    states[second] = .blocked
    sender.refresh()
    // The old request ends with 410.
    await gateway.release(.tokenGone)
    await sender.settle()
    #expect(saved.devices[0].push?.token == new)
    // The phone leaves: the prompt held while it was online goes out once, with the new token.
    client.connection.close()
    for await online in Observations({ host.isOnline(identity.devices[0].id) }) where !online { break }
    sender.refresh()
    await sender.settle()
    #expect(await gateway.tokens == [old, new])
  }

  /// Scenario 4 of docs-ai 095 `test-scenarios.md`: while the phone is connected it sees the
  /// prompt itself, so the Host holds the push; once the phone disconnects, the prompt that
  /// still waits is sent once.
  @Test(.timeLimit(.minutes(1))) func aPromptHeldWhileThePhoneIsConnectedIsSentOnceItDisconnects() async throws {
    let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"
    var saved = Self.identity
    let suite = "MirrorPushSenderTests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let host = MirrorHost(
      source: Source(), defaults: defaults, enabled: true, loadIdentity: { saved }, saveIdentity: { saved = $0 })
    host.address = "127.0.0.1"
    host.port = String(try MirrorTestPort.unusedPort())
    host.pushEnabled = true
    defer { host.stop() }
    try await MirrorTestPort.startHost(host)
    let client = try await Peer(port: UInt16(host.port)!, key: host.pairingKey)
    var messages = client.messages.makeAsyncIterator()
    client.connection.send(.pushRegister(.init(pushToken: token, kinds: ["blocked"])))
    #expect(Self.pushStatus(await messages.next())?.registered == true)

    let gateway = RecordingPushGateway()
    let pane = UUID()
    var states: [UUID: MirrorPushPlanner.PaneState] = [pane: .working]
    let presence = MacPresenceMonitor(
      idleSeconds: { 0 }, screenLocked: { true }, displayAsleep: { false }, observesSystem: false)
    let sender = MirrorPushSender(
      host: host, enabled: { true }, paneStates: { states }, paneDetails: { _, _ in nil }, presence: presence,
      gateway: gateway)
    defer { sender.stop() }
    sender.refresh()
    states[pane] = .blocked
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.isEmpty)

    client.connection.close()
    for await online in Observations({ host.isOnline(Self.identity.devices[0].id) }) where !online { break }
    sender.refresh()
    await sender.settle()
    sender.refresh()
    await sender.settle()
    #expect(await gateway.calls.map(\.token) == [token])
  }

  private actor HoldingPushGateway: MirrorPushGateway {
    private(set) var tokens: [String] = []
    private var held: CheckedContinuation<MirrorPushGatewayResult, Never>?
    nonisolated let started: AsyncStream<Void>
    private let startedContinuation: AsyncStream<Void>.Continuation

    init() { (started, startedContinuation) = AsyncStream.makeStream() }

    /// The first request waits until `release`; later ones are accepted at once.
    func push(token: String, collapseID: String, sealed: String) async -> MirrorPushGatewayResult {
      tokens.append(token)
      guard tokens.count == 1 else { return .accepted }
      startedContinuation.yield()
      return await withCheckedContinuation { held = $0 }
    }

    func release(_ result: MirrorPushGatewayResult) {
      held?.resume(returning: result)
      held = nil
    }
  }

  private actor RecordingPushGateway: MirrorPushGateway {
    private(set) var calls: [PushGatewayCall] = []
    let result: MirrorPushGatewayResult

    init(result: MirrorPushGatewayResult = .accepted) { self.result = result }

    func push(token: String, collapseID: String, sealed: String) -> MirrorPushGatewayResult {
      calls.append(.init(token: token, collapseID: collapseID, sealed: sealed))
      return result
    }
  }

  private static func pushStatus(_ message: MirrorMessage?) -> MirrorMessage.PushStatusPayload? {
    guard case .pushStatus(let payload) = message else { return nil }
    return payload
  }

  private static let identity = MirrorHostIdentity(
    id: UUID(),
    devices: [
      .init(id: UUID(), name: "Test device", key: Data(repeating: 7, count: 32), pairedAt: Date())
    ])

  @MainActor private final class Peer {
    let connection: MirrorConnection
    let messages: AsyncStream<MirrorMessage>
    init(port: UInt16, key: String) async throws {
      let stream = AsyncStream.makeStream(of: MirrorMessage.self)
      let ready = AsyncStream.makeStream(of: Bool.self)
      messages = stream.stream
      let device = MirrorHostTests.identity.devices[0]
      let peer = MirrorConnection(
        NWConnection(
          host: "127.0.0.1", port: .init(rawValue: port)!,
          using: try MirrorConnection.parameters(keys: [(device.id.uuidString, device.key)])))
      connection = peer
      peer.onMessage = { message in
        switch message {
        case .challenge(let challenge):
          peer.send(
            .authenticate(
              .init(
                deviceID: device.id,
                proof: MirrorAuthentication.proof(
                  key: device.key, host: challenge.hostID,
                  nonce: challenge.nonce, purpose: "device", identity: device.id.uuidString))))
        case .authenticated: ready.continuation.yield(true)
        default: stream.continuation.yield(message)
        }
      }
      peer.onClose = { _ in
        ready.continuation.yield(false)
        stream.continuation.finish()
      }
      peer.start()
      var readiness = ready.stream.makeAsyncIterator()
      try #require(await readiness.next() == true)
      ready.continuation.finish()
    }
  }
}

private struct PushGatewayCall: Sendable {
  let token: String
  let collapseID: String
  let sealed: String
}
