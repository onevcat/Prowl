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
    let session = UserGlobalSettingsWatchSession(store: store, watch: watch) { subscriber.yield($0) }
    session.start()
    return SharedSubscription { session.cancel() }
  }

  func save(_ value: UserGlobalSettings, context _: SaveContext, continuation: SaveContinuation) {
    do {
      try store.save(value.normalized())
      continuation.resume()
    } catch {
      continuation.resume(throwing: error)
    }
  }

}

nonisolated extension SharedReaderKey where Self == UserGlobalSettingsKey.Default {
  static var userGlobalSettings: Self { Self[UserGlobalSettingsKey(), default: .default] }
}

/// Watches the files of one store. After each change it reads them again, passes on a value
/// that differs, and watches the new set of files (profiles come and go).
nonisolated final class UserGlobalSettingsWatchSession: @unchecked Sendable {
  private let store: UserGlobalSettingsStore
  private let watch: @Sendable ([URL], @escaping @Sendable () -> Void) -> SettingsFileWatch
  private let onValue: @Sendable (UserGlobalSettings) -> Void
  private let lock = NSLock()
  private var current: SettingsFileWatch?
  private var isCancelled = false

  init(
    store: UserGlobalSettingsStore,
    watch: @escaping @Sendable ([URL], @escaping @Sendable () -> Void) -> SettingsFileWatch,
    onValue: @escaping @Sendable (UserGlobalSettings) -> Void
  ) {
    self.store = store
    self.watch = watch
    self.onValue = onValue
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
    if let value = store.reloadIfChanged() {
      onValue(value)
      store.didPublishReload()
    }
    start()
  }
}
