import Foundation
import Observation

/// The Agent Profiles of one Mac, for the management page and for the first steps after
/// pairing (docs-ai 099 D3).
@MainActor
@Observable
final class MirrorHostProfilesModel {
  enum LoadState: Equatable {
    case loading
    case failed(String)
    case loaded
  }

  private(set) var loadState = LoadState.loading
  private(set) var profiles: [MirrorLaunchProfile] = []
  private(set) var runtimes: [MirrorProfileRuntime] = []
  /// The runtime that a one-tap add is storing now.
  private(set) var adding: String?
  private(set) var error: String?
  /// The ID of a one-tap add whose answer was lost. A list that has a Profile with this ID
  /// shows that the add was stored.
  private var unconfirmedAddID: String?
  let channel: MirrorSetupChannel
  /// False for the first steps after pairing: they need the agents of the Mac only when no
  /// Profile can start a session. `profiles runtimes` makes the Mac look for every agent,
  /// and a New Session that opens meanwhile waits behind it in the command queue.
  private let alwaysLoadsRuntimes: Bool

  init(channel: MirrorSetupChannel, alwaysLoadsRuntimes: Bool = true) {
    self.channel = channel
    self.alwaysLoadsRuntimes = alwaysLoadsRuntimes
  }

  /// No Profile of this Mac can start a session.
  var hasNoUsableProfile: Bool { loadState == .loaded && !profiles.contains(where: \.isAvailable) }

  /// Agents that are installed on the Mac and have no Profile: one tap adds a Profile with
  /// the defaults of the agent.
  var runtimesWithoutProfile: [MirrorProfileRuntime] {
    runtimes.filter { runtime in runtime.isInstalled && !profiles.contains { $0.runtime == runtime.runtime } }
  }

  func load() async {
    if profiles.isEmpty, runtimes.isEmpty { loadState = .loading }
    struct Catalog: Decodable { let profiles: [MirrorLaunchProfile] }
    struct Runtimes: Decodable { let runtimes: [MirrorProfileRuntime] }
    do {
      profiles = try await channel.read(.profiles(.init()), as: Catalog.self).profiles
      // This list has the Profile of an add that got no answer: the add is confirmed now,
      // whatever the read of the runtimes below does.
      if let unconfirmedAddID, profiles.contains(where: { $0.id == unconfirmedAddID }) {
        self.unconfirmedAddID = nil
        error = nil
      }
      if alwaysLoadsRuntimes || !profiles.contains(where: \.isAvailable) {
        runtimes = try await channel.read(.profilesRuntimes(.init()), as: Runtimes.self).runtimes
      }
      loadState = .loaded
    } catch is CancellationError {
      return
    } catch {
      loadState = .failed(error.localizedDescription)
    }
  }

  /// Adds a Profile for an installed agent, named after the agent, with its defaults.
  /// Returns the stored Profile, or nil with `error` set.
  func addDefaultProfile(for runtime: MirrorProfileRuntime) async -> MirrorLaunchProfile? {
    guard adding == nil else { return nil }
    adding = runtime.runtime
    error = nil
    defer { adding = nil }
    // The button comes from a list that can be old: another screen of this app, the Mac or
    // another device can have made a Profile for this agent since. The Mac is asked first,
    // and an agent that has a Profile now gets no second one.
    struct Catalog: Decodable { let profiles: [MirrorLaunchProfile] }
    do {
      profiles = try await channel.read(.profiles(.init()), as: Catalog.self).profiles
    } catch {
      self.error = error.localizedDescription
      return nil
    }
    guard !profiles.contains(where: { $0.runtime == runtime.runtime }) else { return nil }
    struct Stored: Decodable { let profile: MirrorLaunchProfile }
    let id = UUID().uuidString
    let add = MirrorCommandRequest.Command.profilesAdd(.init(id: id, name: runtime.name, runtime: runtime.runtime))
    guard case .answered(let json) = await channel.write(add, requestID: UUID()) else {
      // No answer. The add is stored only when a read shows a Profile with its ID. Until
      // then the screen says that it is not confirmed; a later load that finds the ID
      // removes the message.
      unconfirmedAddID = id
      error = String(localized: "The Mac did not confirm the new Profile. Check the connection, then try again.")
      await load()
      return profiles.first { $0.id == id }
    }
    do {
      switch try MirrorSetupAnswer<Stored>(json) {
      case .success(let stored):
        await load()
        return stored.profile
      case .rejected(let rejection):
        error = rejection.message
      }
    } catch {
      self.error = error.localizedDescription
    }
    return nil
  }
}
