#if DEBUG
  import Foundation

  /// The signed app copy of `private_bundle` in `scripts/acceptance/run.py`. Test switches work only there.
  nonisolated enum PrivateAcceptanceCopy {
    /// The directory of the run, or nil when this process is not such a copy with its own data directory.
    static var root: URL? {
      root(
        bundleID: Bundle.main.bundleIdentifier, bundle: Bundle.main.bundleURL,
        environment: ProcessInfo.processInfo.environment)
    }

    static func root(bundleID: String?, bundle: URL, environment: [String: String]) -> URL? {
      guard bundleID?.hasPrefix("com.onevcat.prowl.acceptance.") == true,
        let path = environment["PROWL_STUB_ROOT"], path.hasPrefix("/"),
        let data = environment["PROWL_DEBUG_DATA_DIRECTORY"], data.hasPrefix("/")
      else { return nil }
      let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
      guard bundle.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
        URL(fileURLWithPath: data, isDirectory: true).resolvingSymlinksInPath().path
          == root.appending(path: "data").path
      else { return nil }
      return root
    }
  }
#endif
