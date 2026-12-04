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
  let channel: MirrorSetupChannel

  init(channel: MirrorSetupChannel) {
    self.channel = channel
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
      runtimes = try await channel.read(.profilesRuntimes(.init()), as: Runtimes.self).runtimes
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
    struct Stored: Decodable { let profile: MirrorLaunchProfile }
    let add = MirrorCommandRequest.Command.profilesAdd(
      .init(id: UUID().uuidString, name: runtime.name, runtime: runtime.runtime))
    guard case .answered(let json) = await channel.write(add, requestID: UUID()) else {
      // Not confirmed. The list shows what the Mac has; the person can tap again.
      error = String(localized: "The Mac did not confirm the new Profile. Check the connection, then try again.")
      await load()
      return nil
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
