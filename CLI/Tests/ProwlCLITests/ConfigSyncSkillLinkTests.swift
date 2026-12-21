import Foundation
import ProwlCLIShared
import XCTest

@testable import prowl

/// The acceptance rule of bundled skill links in a synced skills folder (docs-ai 103.014).
final class ConfigSyncSkillLinkTests: XCTestCase {
  private var fixture: SyncFixture!
  private let files = FileManager.default
  private let id = UUID()

  override func setUpWithError() throws {
    fixture = try SyncFixture()
    try fixture.run(["init", "-q", "-b", "main"], in: fixture.paths.config)
    try files.createDirectory(at: skills, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    fixture.remove()
  }

  // MARK: - ProwlSkills.isProwlAppSkill

  func testAppSkillNeedsAnAbsolutePathToARealProwlBundleOutsideTheDataRoot() throws {
    let debug = try app("Prowl Debug.app", identifier: "com.onevcat.prowl.debug")
    let release = try app("Prowl.app", identifier: "com.onevcat.prowl")
    let acceptance = try app("Accept.app", identifier: "com.onevcat.prowl.acceptance.k1")
    let lookalike = try app("Lookalike.app", identifier: "com.onevcat.prowlx")
    let foreign = try app("Foo.app", identifier: "com.example.foo")
    let noPlist = try app("Bare.app", identifier: nil)
    let inRepository = try app("evil.app", identifier: "com.onevcat.prowl", in: fixture.paths.config)
    let root = fixture.paths.root

    for good in [debug, release, acceptance] {
      XCTAssertTrue(ProwlSkills.isProwlAppSkill(good, skillID: "prowl-cli", outside: root), good)
    }
    for bad in [lookalike, foreign, noPlist, inRepository] {
      XCTAssertFalse(ProwlSkills.isProwlAppSkill(bad, skillID: "prowl-cli", outside: root), bad)
    }
    XCTAssertFalse(ProwlSkills.isProwlAppSkill(debug, skillID: "other", outside: root), "Another skill id")
    XCTAssertFalse(
      ProwlSkills.isProwlAppSkill("Prowl.app/Contents/Resources/skills/prowl-cli", skillID: "prowl-cli", outside: root))
    XCTAssertFalse(
      ProwlSkills.isProwlAppSkill(
        fixture.base.appending(path: "Gone.app/Contents/Resources/skills/prowl-cli").path, skillID: "prowl-cli",
        outside: root),
      "A path that does not exist has no bundle to check")

    // An outside path that resolves into the repository is judged by its real path.
    let alias = fixture.base.appending(path: "alias")
    try files.createSymbolicLink(at: alias, withDestinationURL: fixture.paths.config)
    XCTAssertFalse(
      ProwlSkills.isProwlAppSkill(
        alias.appending(path: "evil.app/Contents/Resources/skills/prowl-cli").path, skillID: "prowl-cli",
        outside: root))
  }

  func testDanglingAppSkillIsAcceptedOnlyWhenNothingCanRedirectIt() throws {
    let root = fixture.paths.root
    func dangling(_ path: String, _ skill: String = "prowl-cli") -> Bool {
      ProwlSkills.isDanglingAppSkill(path, skillID: skill, outside: root)
    }
    let gone = fixture.base.appending(path: "Gone.app/Contents/Resources/skills/prowl-cli").path
    XCTAssertTrue(dangling(gone), "The app moved away")
    XCTAssertFalse(dangling(gone, "other"), "Another skill id")
    XCTAssertFalse(dangling(fixture.base.appending(path: "Gone/Contents/Resources/skills/prowl-cli").path))
    XCTAssertFalse(dangling("Gone.app/Contents/Resources/skills/prowl-cli"), "Relative")
    XCTAssertFalse(dangling(root.appending(path: "Gone.app/Contents/Resources/skills/prowl-cli").path), "In the root")
    XCTAssertFalse(dangling(try app("Live.app", identifier: nil)), "A path that exists is not dangling")

    let alias = fixture.base.appending(path: "alias")
    try files.createSymbolicLink(at: alias, withDestinationURL: fixture.paths.config)
    XCTAssertFalse(
      dangling(alias.appending(path: "Gone.app/Contents/Resources/skills/prowl-cli").path),
      "An existing link outside the root that leads into it")

    let parent = fixture.base.appending(path: "Leaf.app/Contents/Resources/skills", directoryHint: .isDirectory)
    try files.createDirectory(at: parent, withIntermediateDirectories: true)
    try files.createSymbolicLink(
      atPath: parent.appending(path: "prowl-cli").path,
      withDestinationPath: fixture.paths.config.appending(path: "later").path)
    XCTAssertFalse(dangling(parent.appending(path: "prowl-cli").path), "A dangling link at the leaf")

    let relative = "profiles/\(id.uuidString)/skills/prowl-cli"
    try files.createSymbolicLink(atPath: skills.appending(path: "prowl-cli").path, withDestinationPath: gone)
    try ConfigSyncLocalExclude.add(
      ConfigSyncPaths.skillLinkExcludeLine(directory: id.uuidString, skillID: "prowl-cli"), in: fixture.paths.config)
    XCTAssertTrue(fixture.paths.isExcludedSkillLink(relative, ignored: [relative]))
    XCTAssertFalse(fixture.paths.isExcludedSkillLink(relative, ignored: []))
  }

  // MARK: - ConfigSyncIgnoreCheck

  func testIgnoreCheckReadsEachRecordAndNotTheExitCode() throws {
    let config = fixture.paths.config
    for name in ["ignored", "negated", "tracked", "plain"] {
      try files.createSymbolicLink(atPath: skills.appending(path: name).path, withDestinationPath: "/tmp")
    }
    let prefix = "profiles/\(id.uuidString)/skills"
    try fixture.run(["add", "-f", "--", "\(prefix)/tracked"], in: config)
    for name in ["ignored", "negated", "tracked"] {
      try ConfigSyncLocalExclude.add("/\(prefix)/\(name)", in: config)
    }
    try "!negated\n".write(to: skills.appending(path: ".gitignore"), atomically: true, encoding: .utf8)
    let paths = ["ignored", "negated", "tracked", "plain", "missing"].map { "\(prefix)/\($0)" }

    let output = try CLIExecution.blockingAwait { [fixture] in
      try await fixture!.sync().shell.git(
        ConfigSyncIgnoreCheck.arguments, repository: config, input: ConfigSyncIgnoreCheck.input(paths))
    }
    XCTAssertTrue(output.succeeded, "Exit code 0 although only one path is ignored")
    let results = try XCTUnwrap(ConfigSyncIgnoreCheck.parse(output, paths: paths))
    XCTAssertEqual(paths.map { results[$0]?.ignored }, [true, false, false, false, false])
    XCTAssertEqual(results["\(prefix)/negated"]?.rule?.hasSuffix(":1:!negated"), true)
    XCTAssertNil(results["\(prefix)/plain"]?.rule)

    XCTAssertNil(ConfigSyncIgnoreCheck.parse(output, paths: Array(paths.dropLast())), "One record for each path")
    XCTAssertNil(
      ConfigSyncIgnoreCheck.parse(.init(succeeded: false, stdout: "", stderr: "fatal: bad"), paths: paths))
  }

  // MARK: - ConfigSyncPaths.isExcludedSkillLink

  func testExcludedSkillLinkNeedsEveryRule() throws {
    let good = try app("Prowl.app", identifier: "com.onevcat.prowl")
    let evil = try app("evil.app", identifier: "com.onevcat.prowl", in: fixture.paths.config)
    let relative = "profiles/\(id.uuidString)/skills/prowl-cli"
    let link = skills.appending(path: "prowl-cli").path
    let line = ConfigSyncPaths.skillLinkExcludeLine(directory: id.uuidString, skillID: "prowl-cli")
    let paths = fixture.paths
    func setLink(_ destination: String) throws {
      try? files.removeItem(atPath: link)
      try files.createSymbolicLink(atPath: link, withDestinationPath: destination)
    }

    try setLink(good)
    XCTAssertFalse(paths.isExcludedSkillLink(relative, ignored: [relative]), "No exclude line")
    try ConfigSyncLocalExclude.add(line, in: paths.config)
    XCTAssertTrue(paths.isExcludedSkillLink(relative, ignored: [relative]))
    XCTAssertFalse(paths.isExcludedSkillLink(relative, ignored: []), "Git does not ignore it (tracked or negated)")
    XCTAssertFalse(paths.isExcludedSkillLink(relative, ignored: nil), "Unknown Git state")

    try setLink("../../../evil.app/Contents/Resources/skills/prowl-cli")
    XCTAssertFalse(paths.isExcludedSkillLink(relative, ignored: [relative]), "A relative link")
    try setLink(evil)
    XCTAssertFalse(paths.isExcludedSkillLink(relative, ignored: [relative]), "An app inside the repository")
    try setLink(try app("Bare.app", identifier: nil))
    XCTAssertFalse(paths.isExcludedSkillLink(relative, ignored: [relative]), "No Prowl Info.plist")
  }

  // MARK: - Helpers

  private var skills: URL {
    fixture.paths.config.appending(path: "profiles/\(id.uuidString)/skills", directoryHint: .isDirectory)
  }

  /// A fake app with the skill `prowl-cli`; returns the absolute skill path.
  private func app(_ name: String, identifier: String?, in folder: URL? = nil) throws -> String {
    let app = (folder ?? fixture.base).appending(path: name, directoryHint: .isDirectory)
    let skill = app.appending(path: "Contents/Resources/skills/prowl-cli", directoryHint: .isDirectory)
    try files.createDirectory(at: skill, withIntermediateDirectories: true)
    if let identifier {
      let data = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
      try data.write(to: app.appending(path: "Contents/Info.plist"))
    }
    return skill.path(percentEncoded: false).trimmingTrailingPathSeparator()
  }
}
