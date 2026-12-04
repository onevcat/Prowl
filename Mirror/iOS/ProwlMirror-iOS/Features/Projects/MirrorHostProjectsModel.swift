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
    /// the path of a project on the Mac is another project, and so are the projects of two
    /// hosts at one path.
    var host: Host?
    let worktreeCount: Int
    var id: String { "\(host?.id ?? "")\n\(root)" }
    var isOnTheMac: Bool { host == nil }
  }

  struct Host: Equatable {
    /// The ID of the host profile on the Mac. Two profiles can have the same label, so the
    /// label is only what the row shows. An older Host sends no ID; the label is then the ID.
    let id: String
    let label: String
  }

  private(set) var loadState = LoadState.loading
  /// In the order of the Mac.
  private(set) var projects: [Project] = []
  /// The Mac stored a project that this device added, and could not open it. Such a project
  /// is not in `projects`, so the screen says what happened.
  private(set) var problem: String?
  /// The root of the project that `problem` is about. A list that has this project on the
  /// Mac ends the message: the Mac opened it since.
  private var problemRoot: String?
  let channel: MirrorSetupChannel

  init(channel: MirrorSetupChannel) {
    self.channel = channel
  }

  /// The Mac has no project that a session can start in.
  var hasNoProject: Bool { loadState == .loaded && projects.isEmpty }

  /// The roots of the projects on the Mac, as Add Project needs them for its links and name
  /// checks. It browses the folders of the Mac, so remote projects are left out.
  var rootsOnTheMac: [String] { projects.filter(\.isOnTheMac).map(\.root) }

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
        let host = worktree.host.map { Host(id: $0.profileID ?? $0.label, label: $0.label) }
        if let index = projects.firstIndex(where: { $0.root == root && $0.host?.id == host?.id }) {
          let project = projects[index]
          projects[index] = Project(
            root: root, name: project.name, host: host, worktreeCount: project.worktreeCount + 1)
        } else {
          projects.append(
            Project(root: root, name: MirrorAddProjectModel.name(of: root), host: host, worktreeCount: 1))
        }
      }
      self.projects = projects
      if let problemRoot, projects.contains(where: { $0.isOnTheMac && $0.root == problemRoot }) {
        problem = nil
        self.problemRoot = nil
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
    problemRoot = problem == nil ? nil : MirrorAddProjectModel.trimmed(added.root)
    await load()
  }
}
