import Foundation
import Testing

struct TestDefaultsSuiteTests {
  @Test func theFileStaysOutOfThePreferencesFolder() throws {
    let suite = TestDefaultsSuite()
    defer { suite.remove() }
    suite.defaults.set("value", forKey: "key")
    suite.defaults.synchronize()

    #expect(suite.defaults.persistentDomain(forName: suite.name)?["key"] as? String == "value")
    #expect(
      FileManager.default.fileExists(atPath: suite.name + ".plist"),
      """
      macOS no longer stores a suite whose name is an absolute path at that path. Test suites can \
      leak into ~/Library/Preferences again: change TestDefaultsSuite.
      """)
    let id = URL(filePath: suite.name).lastPathComponent
    let preferences = URL.libraryDirectory.appending(path: "Preferences")
    let leaked = try FileManager.default.contentsOfDirectory(atPath: preferences.path(percentEncoded: false))
      .filter { $0.contains(id) }
    #expect(leaked.isEmpty, "A test suite wrote to ~/Library/Preferences: \(leaked)")
  }

  @Test func removeDeletesTheValuesAndTheDirectory() {
    let suite = TestDefaultsSuite()
    suite.defaults.set("value", forKey: "key")
    suite.defaults.synchronize()

    suite.remove()

    #expect(suite.defaults.persistentDomain(forName: suite.name)?["key"] == nil)
    let directory = URL(filePath: suite.name).deletingLastPathComponent().path(percentEncoded: false)
    #expect(!FileManager.default.fileExists(atPath: directory))
  }
}
