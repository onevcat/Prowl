import Foundation
import Observation

/// The projects of one Mac, for the management page and for the first steps after pairing
/// (docs-ai 099 D3).
@MainActor
@Observable
final class MirrorHostProjectsModel {
  enum LoadState: Equatable {
    case loading
    case failed(String)
    case loaded
  }

  /// A project root of the Mac, with the number of its worktrees.
  struct Project: Equatable, Identifiable {
    let root: String
    let name: String
    let worktreeCount: Int
    var id: String { root }
  }

  private(set) var loadState = LoadState.loading
  /// In the order of the Mac.
  private(set) var projects: [Project] = []
  /// The Mac stored a project that this device added, and could not open it. Such a project
  /// is not in `projects`, so the screen says what happened.
  private(set) var problem: String?
  let channel: MirrorSetupChannel

  init(channel: MirrorSetupChannel) {
    self.channel = channel
  }

  /// The Mac has no project that a session can start in.
  var hasNoProject: Bool { loadState == .loaded && projects.isEmpty }

  /// The project roots, as Add Project needs them for its links and name checks.
  var roots: [String] { projects.map(\.root) }

  func load() async {
    if projects.isEmpty { loadState = .loading }
    struct Listing: Decodable {
      struct Item: Decodable { let worktree: MirrorLaunchWorktree }
      let items: [Item]
      /// Every worktree, also of a project without a pane. An older Host does not send it.
      let worktrees: [MirrorLaunchWorktree]?
    }
    do {
      let listing = try await channel.read(.list(.init()), as: Listing.self)
      var seen: Set<String> = []
      var order: [String] = []
      var counts: [String: Int] = [:]
      for worktree in listing.worktrees ?? listing.items.map(\.worktree) where seen.insert(worktree.id).inserted {
        let root = MirrorAddProjectModel.trimmed(worktree.rootPath)
        if counts[root] == nil { order.append(root) }
        counts[root, default: 0] += 1
      }
      projects = order.map {
        Project(root: $0, name: MirrorAddProjectModel.name(of: $0), worktreeCount: counts[$0] ?? 1)
      }
      loadState = .loaded
    } catch is CancellationError {
      return
    } catch {
      loadState = .failed(error.localizedDescription)
    }
  }

  /// Add Project closed with a project that the Mac has now: the list is read again.
  func finish(_ added: MirrorAddProjectModel.Added) async {
    problem = added.problem.map {
      String(localized: "Prowl on the Mac added “\(added.name)”, but could not open it: \($0)")
    }
    await load()
  }
}
