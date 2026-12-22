import Foundation

/// A `UserDefaults` suite in a temporary directory, for one test. Call `remove()` when the test ends.
///
/// A suite with a plain name leaves a file in `~/Library/Preferences` after each run:
/// `removePersistentDomain` only empties the domain, and `cfprefsd` writes the empty file again
/// after a delete. This type depends on behavior that Apple does not document: a suite name that is
/// an absolute path puts the file at that path. `TestDefaultsSuiteTests` checks it.
nonisolated struct TestDefaultsSuite {
  /// The absolute path of the suite's file without `.plist`. It is also the name of the domain.
  let name: String
  let defaults: UserDefaults
  private let directory: URL

  init() {
    let id = "ProwlTestDefaults-\(UUID().uuidString)"
    directory = FileManager.default.temporaryDirectory.appending(path: id, directoryHint: .isDirectory)
    name = directory.appending(path: id).path(percentEncoded: false)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      fatalError("Cannot create \(directory): \(error)")
    }
    // The initializer fails only for the global domain and the main bundle identifier.
    defaults = UserDefaults(suiteName: name)!
  }

  func remove() {
    defaults.removePersistentDomain(forName: name)
    try? FileManager.default.removeItem(at: directory)
  }
}
