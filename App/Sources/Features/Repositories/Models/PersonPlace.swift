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
}

extension RepositoriesFeature.State {
  /// The local places that New Mission offers, with the names of the sidebar.
  var newMissionRepositories: [NewMissionRepository] {
    repositories.filter { $0.location.localURL != nil && !Repository.isCoordinatorFolder($0.id) }.map {
      .init(id: PathPolicy.trimmingTrailingSlashes($0.location.path), name: repositoryCustomTitles[$0.id] ?? $0.name)
    }
  }
}
