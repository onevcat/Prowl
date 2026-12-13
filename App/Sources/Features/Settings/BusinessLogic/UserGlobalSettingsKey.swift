import Dependencies
import Foundation
import Sharing

nonisolated struct UserGlobalSettingsKeyID: Hashable, Sendable {
  let url: URL
}

nonisolated enum UserGlobalSettingsURLKey: DependencyKey {
  static var liveValue: URL { ProwlPaths.userGlobalSettingsURL }
  static var previewValue: URL { ProwlPaths.userGlobalSettingsURL }
  static var testValue: URL { ProwlPaths.userGlobalSettingsURL }
}

extension DependencyValues {
  nonisolated var userGlobalSettingsURL: URL {
    get { self[UserGlobalSettingsURLKey.self] }
    set { self[UserGlobalSettingsURLKey.self] = newValue }
  }
}

/// `url` is the single file of earlier builds (`~/.prowl/global.user.json`). It anchors the
/// split files that hold the value now, and is the source of the migration (docs-ai 101).
nonisolated struct UserGlobalSettingsKey: SharedKey {
  let url: URL
  private let store: UserGlobalSettingsStore
  private let storage: SettingsFileStorage

  init(url: URL? = nil) {
    @Dependency(\.userGlobalSettingsURL) var userGlobalSettingsURL
    @Dependency(\.settingsFileStorage) var storage
    let url = url ?? userGlobalSettingsURL
    self.url = url
    self.storage = storage
    store = UserGlobalSettingsStore(layout: UserGlobalSettingsLayout(legacyURL: url), storage: storage)
  }

  var id: UserGlobalSettingsKeyID { UserGlobalSettingsKeyID(url: url) }

  func load(context: LoadContext<UserGlobalSettings>, continuation: LoadContinuation<UserGlobalSettings>) {
    do {
      let settings = try store.load(initialValue: (context.initialValue ?? .default).normalized())
      Self.publishProblemFiles(of: store)
      continuation.resume(returning: settings.normalized())
    } catch {
      ProwlLogger("Settings").warning("Unable to load user global settings", error: error)
      continuation.resume(throwing: error)
    }
  }

  /// Follows changes that another program makes to the files (a Git pull, a sync tool, an
  /// editor), so that a restart is not necessary (docs-ai 101).
  func subscribe(
    context _: LoadContext<UserGlobalSettings>, subscriber: SharedSubscriber<UserGlobalSettings>
  ) -> SharedSubscription {
    guard let watch = storage.watch else { return SharedSubscription {} }
    let store = store
    let session = UserGlobalSettingsWatchSession(store: store, watch: watch) { value in
      // A repaired file changes the problem list also when the value stays the same.
      Self.publishProblemFiles(of: store)
      if let value { subscriber.yield(value) }
    }
    session.start()
    return SharedSubscription { session.cancel() }
  }

  func save(_ value: UserGlobalSettings, context _: SaveContext, continuation: SaveContinuation) {
    do {
      try store.save(value.normalized())
      Self.publishProblemFiles(of: store)
      continuation.resume()
    } catch {
      Self.publishProblemFiles(of: store)
      continuation.resume(throwing: error)
    }
  }

}

nonisolated extension UserGlobalSettingsKey {
  /// Makes the files with a problem visible to the Settings pages. Prowl does not save a
  /// change that belongs to one of them, and the user must be able to see that.
  fileprivate static func publishProblemFiles(of store: UserGlobalSettingsStore) {
    let paths = store.problemFiles().map { $0.path(percentEncoded: false) }
    @Shared(.userGlobalSettingsProblemFiles) var published
    guard published != paths else { return }
    $published.withLock { $0 = paths }
  }
}

nonisolated extension SharedReaderKey where Self == InMemoryKey<[String]>.Default {
  /// Paths of the user-global settings files that Prowl cannot read or write (docs-ai 101).
  static var userGlobalSettingsProblemFiles: Self {
    Self[.inMemory("userGlobalSettingsProblemFiles"), default: []]
  }
}

nonisolated extension SharedReaderKey where Self == UserGlobalSettingsKey.Default {
  static var userGlobalSettings: Self { Self[UserGlobalSettingsKey(), default: .default] }
}

/// Watches the files of one store. After each change it reads them again, reports the value
/// when it differs (`nil` when it does not), and watches the new set of files (profiles come
/// and go).
nonisolated final class UserGlobalSettingsWatchSession: @unchecked Sendable {
  private let store: UserGlobalSettingsStore
  private let watch: @Sendable ([URL], @escaping @Sendable () -> Void) -> SettingsFileWatch
  private let onReload: @Sendable (UserGlobalSettings?) -> Void
  private let lock = NSLock()
  private var current: SettingsFileWatch?
  private var isCancelled = false

  init(
    store: UserGlobalSettingsStore,
    watch: @escaping @Sendable ([URL], @escaping @Sendable () -> Void) -> SettingsFileWatch,
    onReload: @escaping @Sendable (UserGlobalSettings?) -> Void
  ) {
    self.store = store
    self.watch = watch
    self.onReload = onReload
  }

  func start() {
    let next = watch(store.watchedPaths()) { [weak self] in self?.filesChanged() }
    let previous: SettingsFileWatch? = lock.withLock {
      guard !isCancelled else { return next }
      defer { current = next }
      return current
    }
    previous?.cancel()
  }

  func cancel() {
    let watch: SettingsFileWatch? = lock.withLock {
      isCancelled = true
      defer { current = nil }
      return current
    }
    watch?.cancel()
  }

  private func filesChanged() {
    guard !lock.withLock({ isCancelled }) else { return }
    let value = store.reloadIfChanged()
    onReload(value)
    if value != nil {
      store.didPublishReload()
    }
    start()
  }
}
