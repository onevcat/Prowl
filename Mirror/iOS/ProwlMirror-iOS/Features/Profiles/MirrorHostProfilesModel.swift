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
  let channel: MirrorSetupChannel

  init(channel: MirrorSetupChannel) {
    self.channel = channel
  }

  /// No Profile of this Mac can start a session.
  var hasNoUsableProfile: Bool { loadState == .loaded && !profiles.contains(where: \.isAvailable) }

  func load() async {
    if profiles.isEmpty { loadState = .loading }
    struct Catalog: Decodable { let profiles: [MirrorLaunchProfile] }
    do {
      profiles = try await channel.read(.profiles(.init()), as: Catalog.self).profiles
      loadState = .loaded
    } catch is CancellationError {
      return
    } catch {
      loadState = .failed(error.localizedDescription)
    }
  }
}
