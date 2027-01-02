import Foundation

/// What the person looks at. A start that takes some seconds must not take them away from a new place.
struct PersonPlace: Equatable {
  let selection: SidebarSelection?
  let surfaceID: UUID?
}

/// What the person looked at when the last coordinator started.
struct NewMissionOrigin: Equatable {
  /// `SidebarMissionsFeature.State.newMissionStart`
  let start: Int
  let place: PersonPlace
  /// An earlier retry must not close the selected tab while this start still checks where the person stayed.
  var deferredClose: UUID?
}

extension RepositoriesFeature.State {
  /// The local places that New Mission offers, with the names of the sidebar.
  var newMissionRepositories: [NewMissionRepository] {
    repositories.filter { $0.location.localURL != nil && !Repository.isCoordinatorFolder($0.id) }.map {
      .init(id: PathPolicy.trimmingTrailingSlashes($0.location.path), name: repositoryCustomTitles[$0.id] ?? $0.name)
    }
  }

  /// The worktree in which New Mission can start one Mission.
  var newMissionWorktree: NewMissionWorktree? {
    guard let worktree = selectedTerminalWorktree, worktree.location.localURL != nil,
      !Repository.isCoordinatorFolder(worktree.id)
    else { return nil }
    return .init(
      id: worktree.id, name: worktree.name, path: worktree.location.path, root: worktree.repositoryLocation.path)
  }
}
