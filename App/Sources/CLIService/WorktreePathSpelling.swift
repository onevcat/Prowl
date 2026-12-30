import Foundation
import ProwlCLIShared

/// One folder can have more than one path: `/tmp/a` is `/private/tmp/a`, and a person can have links. `pwd` and Git
/// often give a different one than the path that Prowl has.
nonisolated enum WorktreePathSpelling {
  /// The paths of `paths` that name the same folder as `reference`, or only `reference` itself. A path that is in
  /// `paths` already always wins, so this asks the disk only for a reference that names nothing yet. `paths` are local
  /// folders. Two projects can be links to one folder, so the caller must refuse more than one match.
  static func known(_ reference: String, in paths: [String]) -> [String] {
    guard reference.hasPrefix("/"),
      !paths.contains(where: { ListCommandHost.selector(reference, namesPath: $0, host: nil) }),
      let folder = resolved(reference)
    else { return [reference] }
    let known = paths.filter { resolved($0) == folder }
    return known.isEmpty ? [reference] : known
  }

  private static func resolved(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}
