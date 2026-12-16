import CoreServices
import Foundation

/// A change that automatic sync reacts to (docs-ai 102 S5).
nonisolated enum ConfigSyncChange: Equatable, Sendable {
  /// A file in `config/`, not in `config/.git/`.
  case config
  /// `sync.json`: a CLI run, a pause or a recovery.
  case state
}

/// An FSEvents stream on `<root>/config` and `<root>/sync.json`. The store watch of 101 watches named
/// files; automatic sync needs the whole `config/` tree, and a `config/` that a rename puts in place.
/// The stream does not watch `<root>` itself: the default worktrees are in `<root>/repos`, and a build
/// there makes many file events that automatic sync does not use.
nonisolated final class ConfigSyncWatch: @unchecked Sendable {
  private let root: String
  private let continuation: AsyncStream<ConfigSyncChange>.Continuation
  private var stream: FSEventStreamRef?
  private let queue = DispatchQueue(label: "com.onevcat.prowl.config-sync-watch")

  /// Starts the watch. It ends when the stream that it returns is no longer iterated.
  static func changes(root: URL) -> AsyncStream<ConfigSyncChange> {
    AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
      let watch = ConfigSyncWatch(root: root, continuation: continuation)
      watch.start()
      continuation.onTermination = { _ in watch.stop() }
    }
  }

  private init(root: URL, continuation: AsyncStream<ConfigSyncChange>.Continuation) {
    // FSEvents reports real paths. `resolvingSymlinksInPath()` drops `/private`, so use realpath.
    let path = root.path(percentEncoded: false)
    self.root =
      (realpath(path, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
      } ?? path).trimmingSuffix("/")
    self.continuation = continuation
  }

  /// The paths that the stream watches. `WatchRoot` reports a `config/` that is removed or put in
  /// place, and FSEvents also watches a path to a file that does not exist yet.
  static func watchedPaths(root: String) -> [String] {
    [root + "/config", root + "/sync.json"]
  }

  /// The change kind of one path from the stream, or `nil` for a path that does not matter.
  static func classify(_ path: String, root: String) -> ConfigSyncChange? {
    let config = root + "/config"
    if path == root + "/sync.json" { return .state }
    guard path == config || path.hasPrefix(config + "/") else { return nil }
    if path == config + "/.git" || path.hasPrefix(config + "/.git/") { return nil }
    if (path as NSString).lastPathComponent == ".DS_Store" { return nil }
    return .config
  }

  private func start() {
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
      guard let info else { return }
      let watch = Unmanaged<ConfigSyncWatch>.fromOpaque(info).takeUnretainedValue()
      let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
      watch.deliver(Array(list.prefix(count)))
    }
    let flags = UInt32(
      kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
        | kFSEventStreamCreateFlagWatchRoot)
    let paths = Self.watchedPaths(root: root) as CFArray
    guard
      let stream = FSEventStreamCreate(
        nil, callback, &context, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags)
    else { return }
    self.stream = stream
    FSEventStreamSetDispatchQueue(stream, queue)
    FSEventStreamStart(stream)
  }

  private func deliver(_ paths: [String]) {
    let kinds = Set(paths.compactMap { Self.classify($0, root: root) })
    for kind in [ConfigSyncChange.state, .config] where kinds.contains(kind) {
      continuation.yield(kind)
    }
  }

  private func stop() {
    queue.sync {
      guard let stream else { return }
      FSEventStreamStop(stream)
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
      self.stream = nil
    }
  }
}

extension String {
  fileprivate nonisolated func trimmingSuffix(_ suffix: String) -> String {
    var value = self
    while value.count > 1, value.hasSuffix(suffix) { value.removeLast(suffix.count) }
    return value
  }
}
