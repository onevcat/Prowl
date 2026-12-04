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

  /// A project of the Mac, with the number of its worktrees.
  struct Project: Equatable, Identifiable {
    let root: String
    let name: String
    /// The host of a remote folder (SSH); nil for a folder on the Mac. A remote project at
    /// the path of a project on the Mac is another project.
    var host: String?
    let worktreeCount: Int
    var id: String { "\(host ?? "")\n\(root)" }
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

  /// The roots of the projects on the Mac, as Add Project needs them for its links and name
  /// checks. It browses the folders of the Mac, so remote projects are left out.
  var rootsOnTheMac: [String] { projects.filter { $0.host == nil }.map(\.root) }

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
      var projects: [Project] = []
      for worktree in listing.worktrees ?? listing.items.map(\.worktree) where seen.insert(worktree.id).inserted {
        let root = MirrorAddProjectModel.trimmed(worktree.rootPath)
        let host = worktree.host?.label
        if let index = projects.firstIndex(where: { $0.root == root && $0.host == host }) {
          let project = projects[index]
          projects[index] = Project(
            root: root, name: project.name, host: host, worktreeCount: project.worktreeCount + 1)
        } else {
          projects.append(
            Project(root: root, name: MirrorAddProjectModel.name(of: root), host: host, worktreeCount: 1))
        }
      }
      self.projects = projects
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
