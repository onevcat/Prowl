import ComposableArchitecture
import Foundation

/// The folder that the coordinators of New Mission share (docs-ai 103.045). It is a plain project that Prowl owns: the
/// lists of projects do not have it, and it is not in the saved list. The panes in it are as in each other project.
nonisolated struct CoordinatorFolderClient: Sendable {
  /// Only a person who uses New Mission has the folder.
  var exists: @Sendable () -> Bool

  var repository: Repository? {
    exists() ? .coordinatorFolder : nil
  }
}

nonisolated extension CoordinatorFolderClient: DependencyKey {
  static let liveValue = CoordinatorFolderClient(
    exists: {
      var isDirectory: ObjCBool = false
      let path = ProwlPaths.coordinatorDirectory.path(percentEncoded: false)
      return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    })

  static let testValue = CoordinatorFolderClient(exists: { false })
}

extension DependencyValues {
  nonisolated var coordinatorFolder: CoordinatorFolderClient {
    get { self[CoordinatorFolderClient.self] }
    set { self[CoordinatorFolderClient.self] = newValue }
  }
}

nonisolated extension Repository {
  /// Always a plain folder, also when it has a `.git` folder.
  static var coordinatorFolder: Repository {
    Repository(
      location: .local(ProwlPaths.coordinatorDirectory), name: "Coordinator", kind: .plain,
      worktrees: [])
  }

  var isCoordinatorFolder: Bool {
    Self.isCoordinatorFolder(id)
  }

  /// The ID of a repository or of its terminal worktree. The two are the same for a plain folder.
  static func isCoordinatorFolder(_ id: String) -> Bool {
    PathPolicy.trimmingTrailingSlashes(id) == coordinatorFolderPath
  }

  private static let coordinatorFolderPath = PathPolicy.trimmingTrailingSlashes(
    ProwlPaths.coordinatorDirectory.path(percentEncoded: false))
}
