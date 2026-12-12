import Dependencies
import DependenciesTestSupport
import Foundation
import Sharing
import Testing

@testable import Prowl

struct UserGlobalSettingsKeyTests {
  @Test(.dependencies) func missingFileCreatesDefaultGlobalSettings() throws {
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")

    let loaded = withDependencies {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    } operation: {
      @Shared(.userGlobalSettings) var settings: UserGlobalSettings
      return settings
    }

    #expect(loaded == .default)
    #expect(try storedUserGlobalSettings(anchoredAt: url, in: storage.storage) == .default)
    #expect(storage.data(at: url) == nil)
  }

  @Test(.dependencies) func savingWritesTheSplitFilesAndNotTheLegacyFile() throws {
    let storage = UserGlobalSettingsTestStorage()
    let url = URL(fileURLWithPath: "/tmp/prowl-global-settings-\(UUID().uuidString).json")
    let settings = UserGlobalSettings(customCommands: [
      UserCustomCommand(
        id: "global-build",
        title: "Build",
        systemImage: "hammer",
        command: "make build",
        execution: .split,
        splitDirection: .down,
        closeOnSuccess: true,
        shortcut: UserCustomShortcut(key: "b", modifiers: .init(command: true, shift: true))
      )
    ])

    withDependencies {
      $0.settingsFileStorage = storage.storage
      $0.userGlobalSettingsURL = url
    } operation: {
      @Shared(.userGlobalSettings) var storedSettings: UserGlobalSettings
      $storedSettings.withLock { $0 = settings }
    }

    #expect(try storedUserGlobalSettings(anchoredAt: url, in: storage.storage) == settings)
    #expect(storage.data(at: url) == nil)
  }
}

struct UserGlobalSettingsProblemFilesTests {
  @Test(.dependencies) func fileThatCannotBeReadIsPublishedUntilItIsRepaired() throws {
    let memory = InMemorySettingsFileStorage()
    let fileChanged = LockIsolated<(@Sendable () -> Void)?>(nil)
    let storage = SettingsFileStorage(
      load: { try memory.load($0) },
      save: { try memory.save($0, $1) },
      list: { memory.list($0) },
      remove: { memory.remove($0) },
      watch: { _, onChange in
        fileChanged.setValue(onChange)
        return SettingsFileWatch {}
      }
    )
    let url = URL(filePath: "/tmp/prowl-problems-\(UUID().uuidString)/global.user.json")
    let layout = UserGlobalSettingsLayout(legacyURL: url)
    // An earlier launch made the files; then a merge left conflict markers in one of them.
    _ = try storedUserGlobalSettings(anchoredAt: url, in: storage)
    try memory.save(Data("<<<<<<< HEAD".utf8), layout.commandsURL)

    try withDependencies {
      $0.settingsFileStorage = storage
      $0.userGlobalSettingsURL = url
    } operation: {
      @Shared(.userGlobalSettings) var settings: UserGlobalSettings
      @SharedReader(.userGlobalSettingsProblemFiles) var problems
      #expect(settings.customCommands.isEmpty)
      #expect(problems == [layout.commandsURL.path(percentEncoded: false)])

      try memory.save(Data(#"{"commands":[]}"#.utf8), layout.commandsURL)
      let afterRepair = try #require(fileChanged.value)
      afterRepair()
      #expect(problems.isEmpty)
    }
  }

  @Test func displayPathShortensTheHomeFolder() {
    #expect(
      UserSettingsProblemsSection.displayPath("/Users/me/.prowl/config/commands.json", home: "/Users/me")
        == "~/.prowl/config/commands.json")
    #expect(UserSettingsProblemsSection.displayPath("/tmp/x.json", home: "/Users/me") == "/tmp/x.json")
  }
}

struct UserGlobalSettingsWatchTests {
  @Test(.dependencies) func changeFromAnotherProgramUpdatesTheSharedValue() throws {
    let memory = InMemorySettingsFileStorage()
    let fileChanged = LockIsolated<(@Sendable () -> Void)?>(nil)
    let cancelled = LockIsolated(0)
    let storage = SettingsFileStorage(
      load: { try memory.load($0) },
      save: { try memory.save($0, $1) },
      list: { memory.list($0) },
      remove: { memory.remove($0) },
      watch: { _, onChange in
        fileChanged.setValue(onChange)
        return SettingsFileWatch { cancelled.withValue { $0 += 1 } }
      }
    )
    let url = URL(filePath: "/tmp/prowl-watch-\(UUID().uuidString)/global.user.json")
    let layout = UserGlobalSettingsLayout(legacyURL: url)
    let profile = AgentProfile(name: "Alpha", runtime: .claude)

    try withDependencies {
      $0.settingsFileStorage = storage
      $0.userGlobalSettingsURL = url
    } operation: {
      @Shared(.userGlobalSettings) var settings: UserGlobalSettings
      $settings.withLock { $0.agentProfiles = [profile] }

      // The app's own save changes the files too: it must not change the value.
      let afterOwnSave = try #require(fileChanged.value)
      afterOwnSave()
      #expect(settings.agentProfiles.map(\.name) == ["Alpha"])

      let pulled = Data(#"{"id":"\#(profile.id.uuidString)","name":"Alpha from Git","runtime":"claude"}"#.utf8)
      try memory.save(pulled, layout.profileURL(directoryName: profile.id.uuidString))
      let afterPull = try #require(fileChanged.value)
      afterPull()

      #expect(settings.agentProfiles.map(\.name) == ["Alpha from Git"])
      // Each change starts a new watch for the new set of files.
      #expect(cancelled.value == 2)
    }
  }
}

nonisolated final class UserGlobalSettingsTestStorage: @unchecked Sendable {
  private let lock = NSLock()
  private var dataByURL: [URL: Data] = [:]

  var storage: SettingsFileStorage {
    SettingsFileStorage(load: { try self.load($0) }, save: { try self.save($0, at: $1) })
  }

  func data(at url: URL) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return dataByURL[url]
  }

  private func load(_ url: URL) throws -> Data {
    lock.lock()
    defer { lock.unlock() }
    guard let data = dataByURL[url] else { throw SettingsFileStorageError.missing }
    return data
  }

  private func save(_ data: Data, at url: URL) throws {
    lock.lock()
    defer { lock.unlock() }
    dataByURL[url] = data
  }
}
