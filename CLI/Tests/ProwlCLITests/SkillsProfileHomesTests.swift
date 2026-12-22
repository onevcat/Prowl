import Foundation
import ProwlCLIShared
import XCTest

@testable import prowl

/// `prowl skills` in the Dedicated Homes of profiles (docs-ai 103.014). Every root is temporary.
final class SkillsProfileHomesTests: XCTestCase {
  private var fixture: SyncFixture!
  private var skills: [BundledSkill] = []
  private let files = FileManager.default

  override func setUpWithError() throws {
    fixture = try SyncFixture()
    try files.createDirectory(at: userHome.appending(path: ".claude"), withIntermediateDirectories: true)
    // The layout of an app bundle: a sync keeps only links into a Prowl app.
    let skillsRoot = fixture.base.appending(path: "Prowl.app/Contents/Resources/skills", directoryHint: .isDirectory)
    for (id, extra) in [
      ("prowl-cli", ""), ("prowl-workflow", ""), ("reviewer", "metadata:\n  prowl-install: workflow\n"),
    ] {
      let directory = skillsRoot.appending(path: id, directoryHint: .isDirectory)
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("---\nname: \(id)\ndescription: \(id) description.\n\(extra)---\n".utf8)
        .write(to: directory.appending(path: "SKILL.md"))
    }
    try writeInfoPlist(app: fixture.base.appending(path: "Prowl.app"), identifier: "com.onevcat.prowl.debug")
    skills = try ProwlSkills.bundledForCLI(
      executableURL: fixture.base.appending(path: "prowl"),
      environment: ["PROWL_SKILLS_DIR": skillsRoot.path(percentEncoded: false)])
  }

  override func tearDownWithError() throws {
    fixture.remove()
  }

  // MARK: - Install and uninstall

  func testInstallLinksIntoALocalSkillsFolderAndUninstallRemovesTheLinks() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    try files.createDirectory(at: skillsFolder(work), withIntermediateDirectories: true)

    let change = try installed(SkillsChangeRequest())
    XCTAssertEqual(change.results.map(\.target), ["claude", "claude"], "The user home is still handled")
    let profile = try XCTUnwrap(change.profiles?.first)
    XCTAssertEqual(profile.id, work.uuidString)
    XCTAssertEqual(profile.name, "Work")
    XCTAssertEqual(profile.runtime, "claude")
    XCTAssertEqual(profile.status, .done)
    XCTAssertFalse(profile.synced)
    XCTAssertEqual(profile.path, display(skillsFolder(work)))
    XCTAssertEqual(profile.results.map(\.skill), ["prowl-cli", "prowl-workflow"])
    XCTAssertEqual(profile.results.map(\.before), [.notInstalled, .notInstalled])
    XCTAssertEqual(profile.results.map(\.after), [.installed, .installed])
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), skillPath("prowl-cli"))

    let removed = try uninstalled(SkillsChangeRequest())
    let removedProfile = try XCTUnwrap(removed.profiles?.first)
    XCTAssertEqual(removedProfile.results.map(\.before), [.installed, .installed])
    XCTAssertEqual(removedProfile.results.map(\.after), [.notInstalled, .notInstalled])
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(work, "prowl-cli")))
    XCTAssertTrue(isDirectory(skillsFolder(work)), "Uninstall keeps the skills folder")
  }

  func testInstallCreatesAMissingSkillsFolderButNeverTheHome() throws {
    let work = try profile("Work", runtime: "codex", home: true)
    let later = try profile("Later", runtime: "claude", home: false)

    let change = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"]))
    let profiles = try XCTUnwrap(change.profiles)
    XCTAssertEqual(profiles.map(\.name).sorted(), ["Later", "Work"])
    let ready = try XCTUnwrap(profiles.first { $0.name == "Work" })
    XCTAssertEqual(ready.status, .done)
    XCTAssertEqual(ready.results.map(\.target), ["codex"])
    XCTAssertTrue(isDirectory(skillsFolder(work)))
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), skillPath("prowl-cli"))

    let skipped = try XCTUnwrap(profiles.first { $0.name == "Later" })
    XCTAssertEqual(skipped.status, .skipped)
    XCTAssertEqual(skipped.reason, .homeMissing)
    XCTAssertTrue(try XCTUnwrap(skipped.message).contains("Launch the profile once"))
    XCTAssertTrue(skipped.results.isEmpty)
    XCTAssertFalse(files.fileExists(atPath: fixture.paths.dedicatedHome(for: later).path))
  }

  func testInstallReplacesALinkOfAnotherAppCopyAndABrokenLink() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let otherApp = fixture.base.appending(path: "DerivedData/Prowl.app/Contents/Resources/skills/prowl-cli")
    try files.createDirectory(at: otherApp, withIntermediateDirectories: true)
    try writeInfoPlist(
      app: fixture.base.appending(path: "DerivedData/Prowl.app"), identifier: "com.onevcat.prowl.acceptance.a8")
    try files.createDirectory(at: skillsFolder(work), withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: slot(work, "prowl-cli"), withDestinationPath: display(otherApp))
    try files.createSymbolicLink(
      atPath: slot(work, "prowl-workflow"), withDestinationPath: fixture.base.appending(path: "gone").path)

    let listed = try list()
    XCTAssertEqual(listed.skills[0].profiles.map(\.status), [.installedDifferentSource])
    XCTAssertEqual(listed.skills[0].profiles.first?.destination, display(otherApp))
    XCTAssertEqual(listed.skills[1].profiles.map(\.status), [.broken])

    let change = try installed(SkillsChangeRequest(profiles: ["Work"]))
    XCTAssertTrue(change.results.isEmpty, "--profile never touches the user home")
    XCTAssertNil(try? files.attributesOfItem(atPath: userHome.appending(path: ".claude/skills").path))
    let profile = try XCTUnwrap(change.profiles?.first)
    XCTAssertEqual(profile.results.map(\.before), [.installedDifferentSource, .broken])
    XCTAssertEqual(profile.results.map(\.after), [.installed, .installed])
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), skillPath("prowl-cli"))
    XCTAssertTrue(isDirectory(display(otherApp)), "The other app copy is not touched")
  }

  func testForeignLinkAndRealFolderAreConflictsThatDoNotFailABareInstall() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let other = try profile("Other", runtime: "codex", home: true)
    let foreign = fixture.base.appending(path: "mine/prowl-cli")
    try files.createDirectory(at: foreign, withIntermediateDirectories: true)
    try files.createDirectory(at: skillsFolder(work), withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: slot(work, "prowl-cli"), withDestinationPath: display(foreign))
    try files.createDirectory(atPath: slot(other, "prowl-workflow"), withIntermediateDirectories: true)

    let change = try installed(SkillsChangeRequest())
    XCTAssertEqual(change.results.map(\.after), [.installed, .installed], "The user home is installed")
    let profiles = try XCTUnwrap(change.profiles)
    XCTAssertEqual(profiles.map(\.status), [.conflict, .conflict])
    XCTAssertEqual(profiles.map(\.reason), [.occupied, .occupied])
    XCTAssertTrue(profiles.allSatisfy(\.results.isEmpty))
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), display(foreign), "A foreign link stays")
    XCTAssertNil(
      try? files.attributesOfItem(atPath: slot(work, "prowl-workflow")),
      "All slots of a home are all or nothing")
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(other, "prowl-cli")))

    let text = OutputRenderer.skillsChangeText(change, removing: false)
    XCTAssertEqual(text.components(separatedBy: "! profile").count - 1, 2, text)
    XCTAssertTrue(text.contains("2 profile(s) skipped."), text)

    let listed = try list()
    let work0 = try XCTUnwrap(listed.skills[0].profiles.first { $0.name == "Work" })
    XCTAssertEqual(work0.status, .conflict)
    XCTAssertEqual(work0.reason, .occupied)
    XCTAssertEqual(work0.destination, display(foreign))

    let removed = try uninstalled(SkillsChangeRequest())
    XCTAssertEqual(try XCTUnwrap(removed.profiles).map(\.status), [.done, .done])
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), display(foreign), "Uninstall never removes it")
    XCTAssertTrue(isDirectory(slot(other, "prowl-workflow")))
  }

  func testUninstallRemovesProwlLinksBesideAnItemThatItKeeps() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let other = try profile("Other", runtime: "codex", home: true)
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-workflow"], profiles: ["Work", "Other"]))
    try files.createDirectory(atPath: slot(work, "prowl-cli"), withIntermediateDirectories: true)
    let foreign = fixture.base.appending(path: "mine/prowl-cli")
    try files.createDirectory(at: foreign, withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: slot(other, "prowl-cli"), withDestinationPath: display(foreign))

    let removed = try uninstalled(SkillsChangeRequest(profiles: ["Work", "Other"]))
    let profiles = try XCTUnwrap(removed.profiles)
    XCTAssertEqual(profiles.map(\.status), [.done, .done])
    for profile in profiles {
      XCTAssertEqual(profile.results.map(\.before), [.installedDifferentSource, .installed])
      XCTAssertEqual(profile.results.map(\.after), [.installedDifferentSource, .notInstalled])
      XCTAssertEqual(profile.results.map(\.reason), [.occupied, nil])
    }
    XCTAssertNil(try XCTUnwrap(profiles.first { $0.name == "Work" }).results[0].destination)
    XCTAssertEqual(try XCTUnwrap(profiles.first { $0.name == "Other" }).results[0].destination, display(foreign))
    XCTAssertTrue(isDirectory(slot(work, "prowl-cli")))
    XCTAssertEqual(try destination(slot(other, "prowl-cli")), display(foreign))
    for id in [work, other] {
      XCTAssertNil(try? files.attributesOfItem(atPath: slot(id, "prowl-workflow")))
    }

    let text = OutputRenderer.skillsChangeText(removed, removing: true)
    XCTAssertTrue(text.contains("unchanged (real file or dir)"), text)
    XCTAssertTrue(text.contains("unchanged (linked elsewhere)"), text)
    XCTAssertFalse(text.contains("!"), text)
  }

  func testNamedProfileConflictFailsAndChangesNothing() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let clean = try profile("Clean", runtime: "codex", home: true)
    try files.createDirectory(atPath: slot(work, "prowl-workflow"), withIntermediateDirectories: true)

    assertExitError(code: CLIErrorCode.installConflict) {
      _ = try executor().install(SkillsChangeRequest(profiles: ["Clean", "Work"]))
    }
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(work, "prowl-cli")))
    XCTAssertFalse(files.fileExists(atPath: display(skillsFolder(clean))), "All or nothing over the named profiles")
    XCTAssertNil(try? files.attributesOfItem(atPath: userHome.appending(path: ".claude/skills").path))

    let later = try profile("Later", runtime: "claude", home: false)
    assertExitError(code: CLIErrorCode.pathNotFound) {
      _ = try executor().install(SkillsChangeRequest(profiles: [later.uuidString]))
    }
    let removed = try uninstalled(SkillsChangeRequest(profiles: ["Later"]))
    XCTAssertEqual(removed.profiles?.map(\.status), [.done], "Nothing to remove in a missing home")
    XCTAssertEqual(removed.profiles?.first?.results.map(\.before), [.notInstalled, .notInstalled])
    XCTAssertEqual(removed.profiles?.first?.results.map(\.after), [.notInstalled, .notInstalled])
    XCTAssertFalse(files.fileExists(atPath: fixture.paths.dedicatedHome(for: later).path))
    XCTAssertEqual(try list().skills[0].profiles.first { $0.name == "Later" }?.status, .skipped)
  }

  func testUserHomeConflictFailsTheWholeCommandBeforeAnyProfileChange() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    try files.createDirectory(
      at: userHome.appending(path: ".claude/skills/prowl-cli"), withIntermediateDirectories: true)

    assertExitError(code: CLIErrorCode.installConflict) {
      _ = try executor().install(SkillsChangeRequest())
    }
    XCTAssertFalse(files.fileExists(atPath: display(skillsFolder(work))))
  }

  func testTargetSelectsProfilesByRuntimeAndProfilesDoNotNeedADetectedUserTarget() throws {
    let claude = try profile("Claude", runtime: "claude", home: true)
    let codex = try profile("Codex", runtime: "codex", home: true)
    try files.removeItem(at: userHome.appending(path: ".claude"))

    let bare = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"]))
    XCTAssertTrue(bare.results.isEmpty, "No user target is detected")
    XCTAssertEqual(try XCTUnwrap(bare.profiles).map(\.name).sorted(), ["Claude", "Codex"])
    XCTAssertEqual(try destination(slot(codex, "prowl-cli")), skillPath("prowl-cli"))
    XCTAssertEqual(try destination(slot(claude, "prowl-cli")), skillPath("prowl-cli"))

    _ = try uninstalled(SkillsChangeRequest(profiles: ["Claude", "Codex"]))
    let onlyClaude = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], targetIDs: ["claude"]))
    XCTAssertEqual(onlyClaude.results.map(\.target), ["claude"])
    XCTAssertEqual(onlyClaude.profiles?.map(\.name), ["Claude"])
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(codex, "prowl-cli")))

    assertExitError(code: CLIErrorCode.invalidArgument) {
      _ = try executor().install(SkillsChangeRequest(targetIDs: ["claude"], profiles: ["Codex"]))
    }
    assertExitError(code: CLIErrorCode.targetNotFound) {
      _ = try executor().install(SkillsChangeRequest(targetIDs: ["cursor"], profiles: ["Codex"]))
    }
  }

  func testOnlyBoundClaudeAndCodexProfilesAreHandled() throws {
    let unbound = try profile("Plain", runtime: "claude", home: true, binds: false)
    let trae = try profile("Trae", runtime: "trae", home: true)
    _ = try profile("Work", runtime: "claude", home: true)

    let listed = try list()
    XCTAssertEqual(listed.skills[0].profiles.map(\.name), ["Work"])
    let change = try installed(SkillsChangeRequest())
    XCTAssertEqual(change.profiles?.map(\.name), ["Work"])
    XCTAssertFalse(files.fileExists(atPath: display(skillsFolder(unbound))))
    XCTAssertFalse(files.fileExists(atPath: display(skillsFolder(trae))))

    for reference in ["Plain", "Trae"] {
      assertExitError(code: CLIErrorCode.invalidArgument) {
        _ = try executor().install(SkillsChangeRequest(profiles: [reference]))
      }
    }
  }

  func testProfileReferenceResolvesByIDOrNameAndReportsCandidates() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let first = try profile("Twin", runtime: "claude", home: true)
    let second = try profile("Twin", runtime: "codex", home: true)

    let byID = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: [work.uuidString.lowercased()]))
    XCTAssertEqual(byID.profiles?.map(\.id), [work.uuidString])
    let byName = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work", work.uuidString]))
    XCTAssertEqual(byName.profiles?.map(\.results.first?.before), [.installed], "A repeated profile is one entry")

    assertExitError(code: CLIErrorCode.targetNotFound) {
      _ = try executor().install(SkillsChangeRequest(profiles: ["Nobody"]))
    }
    XCTAssertThrowsError(try executor().install(SkillsChangeRequest(profiles: ["Twin"]))) { error in
      let exit = error as? ExitError
      XCTAssertEqual(exit?.code, CLIErrorCode.targetNotUnique)
      let details = try? XCTUnwrap(exit?.details).decode(as: SkillsProfileCandidatesDetails.self)
      XCTAssertEqual(
        details?.candidates.sorted { $0.runtime < $1.runtime },
        [
          .init(id: first.uuidString, name: "Twin", runtime: "claude"),
          .init(id: second.uuidString, name: "Twin", runtime: "codex"),
        ])
    }
    XCTAssertNoThrow(
      try executor().install(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: [second.uuidString])))
  }

  func testProfileWithProjectScopeIsAnInvalidArgument() throws {
    assertExitError(code: CLIErrorCode.invalidArgument) {
      _ = try executor().install(SkillsChangeRequest(scope: .project, profiles: ["Work"]))
    }
    XCTAssertThrowsError(try SkillsInstallCommand.parse(["--scope", "project", "--profile", "Work"]).makeRequest()) {
      XCTAssertEqual(($0 as? ExitError)?.code, CLIErrorCode.invalidArgument)
    }
    XCTAssertEqual(
      try SkillsUninstallCommand.parse(["--profile", "Work", "--profile", "Home"]).makeRequest(),
      SkillsChangeRequest(profiles: ["Work", "Home"]))
  }

  func testUnsafeHomeAndSkillsFolderAreConflictsThatAreNotFollowed() throws {
    let linkedHome = try profile("LinkedHome", runtime: "claude", home: false)
    let linkedSkills = try profile("LinkedSkills", runtime: "codex", home: true)
    let outside = fixture.base.appending(path: "outside", directoryHint: .isDirectory)
    try files.createDirectory(at: outside, withIntermediateDirectories: true)
    try files.createSymbolicLink(at: fixture.paths.dedicatedHome(for: linkedHome), withDestinationURL: outside)
    try files.createSymbolicLink(at: skillsFolder(linkedSkills), withDestinationURL: outside)

    let change = try installed(SkillsChangeRequest())
    let reasons = Dictionary(uniqueKeysWithValues: try XCTUnwrap(change.profiles).map { ($0.name, $0.reason) })
    XCTAssertEqual(reasons, ["LinkedHome": .homeUnsafe, "LinkedSkills": .skillsUnsafe])
    let removed = try XCTUnwrap(try uninstalled(SkillsChangeRequest()).profiles)
    XCTAssertEqual(removed.map(\.status), [.conflict, .conflict])
    for name in ["LinkedHome", "LinkedSkills"] {
      assertExitError(code: CLIErrorCode.installConflict) {
        _ = try executor().uninstall(SkillsChangeRequest(profiles: [name]))
      }
    }
    XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [])
  }

  // MARK: - Synced skills folder

  func testSyncedFolderGetsTheLinkAndOneExcludeLineAndUninstallRemovesOnlyThatLine() throws {
    let work = try connectWithSyncedSkills()
    let line = "/profiles/\(work.uuidString)/skills/prowl-cli"
    let excludeBefore = try fixture.exclude()

    let change = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    let profile = try XCTUnwrap(change.profiles?.first)
    XCTAssertTrue(profile.synced)
    XCTAssertEqual(profile.results.map(\.after), [.installed])
    let portableSlot = fixture.paths.config.appending(path: "profiles/\(work.uuidString)/skills/prowl-cli").path
    XCTAssertEqual(try destination(portableSlot), skillPath("prowl-cli"))
    XCTAssertEqual(try fixture.exclude(), excludeBefore + line + "\n")
    XCTAssertEqual(try list().skills[0].profiles.first?.synced, true)

    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    XCTAssertEqual(try fixture.exclude().components(separatedBy: line).count - 1, 1, "The line is added once")

    // A sync neither stores the link nor warns about it, and a pull keeps the managed home link.
    let report = try sync { try await $0.transfer(.sync, dryRun: false) }
    XCTAssertFalse(report.warnings.contains { $0.code == SyncWarning.linkedContent }, "\(report.warnings)")
    XCTAssertFalse(report.warnings.contains { $0.code == SyncWarning.profileFileConflict }, "\(report.warnings)")
    let tree = try fixture.run(["ls-tree", "-r", "--name-only", "HEAD"], in: fixture.paths.config)
    XCTAssertFalse(tree.contains("skills/prowl-cli"), tree)
    XCTAssertEqual(
      try files.destinationOfSymbolicLink(atPath: display(skillsFolder(work))),
      fixture.paths.portableProfileItem(directory: work.uuidString, filename: "skills").path)

    let removed = try uninstalled(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    XCTAssertEqual(removed.profiles?.first?.results.map(\.after), [.notInstalled])
    XCTAssertNil(try? files.attributesOfItem(atPath: portableSlot))
    XCTAssertEqual(try fixture.exclude(), excludeBefore)
  }

  func testTrackedPathInTheSyncRepositoryIsAConflictWithASyncNote() throws {
    let work = try connectWithSyncedSkills()
    let copy = fixture.paths.config.appending(path: "profiles/\(work.uuidString)/skills/prowl-cli")
    try files.createDirectory(at: copy, withIntermediateDirectories: true)
    try Data("copy".utf8).write(to: copy.appending(path: "SKILL.md"))
    _ = try sync { try await $0.transfer(.sync, dryRun: false) }

    let change = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"]))
    let profile = try XCTUnwrap(change.profiles?.first)
    XCTAssertEqual(profile.status, .conflict)
    XCTAssertEqual(profile.reason, .tracked)
    XCTAssertTrue(try XCTUnwrap(profile.message).contains("sync the deletion to other Macs"))
    XCTAssertEqual(try list().skills[0].profiles.first?.reason, .tracked)
    XCTAssertEqual(try Data(contentsOf: copy.appending(path: "SKILL.md")), Data("copy".utf8))
    XCTAssertFalse(try fixture.exclude().contains("/skills/prowl-cli"))
  }

  func testUninstallInASyncedFolderKeepsATrackedCopyAndRemovesTheOtherLinkAndItsLine() throws {
    let work = try connectWithSyncedSkills()
    let excludeBefore = try fixture.exclude()
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-workflow"], profiles: ["Work"]))
    let copy = portableSkills(work).appending(path: "prowl-cli")
    try files.createDirectory(at: copy, withIntermediateDirectories: true)
    try Data("copy".utf8).write(to: copy.appending(path: "SKILL.md"))
    _ = try sync { try await $0.transfer(.sync, dryRun: false) }

    let removed = try uninstalled(SkillsChangeRequest(profiles: ["Work"]))
    let profile = try XCTUnwrap(removed.profiles?.first)
    XCTAssertEqual(profile.status, .done)
    XCTAssertEqual(profile.results.map(\.reason), [.tracked, nil])
    XCTAssertEqual(profile.results.map(\.after), [.installedDifferentSource, .notInstalled])
    XCTAssertEqual(try Data(contentsOf: copy.appending(path: "SKILL.md")), Data("copy".utf8))
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(work, "prowl-workflow")))
    XCTAssertEqual(try fixture.exclude(), excludeBefore)
    let text = OutputRenderer.skillsChangeText(removed, removing: true)
    XCTAssertTrue(text.contains("unchanged (tracked in sync)"), text)
  }

  func testUninstallKeepsTheExcludeLineOfAnItemThatItKeeps() throws {
    let work = try connectWithSyncedSkills()
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    let excluded = try fixture.exclude()
    try files.removeItem(atPath: slot(work, "prowl-cli"))
    try files.createDirectory(atPath: slot(work, "prowl-cli"), withIntermediateDirectories: true)

    let removed = try uninstalled(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    XCTAssertEqual(removed.profiles?.first?.results.map(\.reason), [.occupied])
    XCTAssertEqual(try fixture.exclude(), excluded, "Without the line, the next sync would push the folder")
  }

  func testSyncedFolderRefusesASourceOutsideAnAppBundleButALocalFolderAcceptsIt() throws {
    let work = try connectWithSyncedSkills()
    let local = try profile("Local", runtime: "codex", home: true)
    let devRoot = fixture.base.appending(path: "dev-skills", directoryHint: .isDirectory)
    let devSkill = devRoot.appending(path: "prowl-cli", directoryHint: .isDirectory)
    try files.createDirectory(at: devSkill, withIntermediateDirectories: true)
    try Data("---\nname: prowl-cli\ndescription: d.\n---\n".utf8).write(to: devSkill.appending(path: "SKILL.md"))
    skills = try ProwlSkills.bundledForCLI(
      executableURL: fixture.base.appending(path: "prowl"),
      environment: ["PROWL_SKILLS_DIR": devRoot.path(percentEncoded: false)])
    let excludeBefore = try fixture.exclude()

    let change = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"]))
    let statuses = Dictionary(uniqueKeysWithValues: try XCTUnwrap(change.profiles).map { ($0.name, $0) })
    let synced = try XCTUnwrap(statuses["Work"])
    XCTAssertEqual(synced.status, .conflict)
    XCTAssertEqual(synced.reason, .sourceNotApp)
    XCTAssertTrue(try XCTUnwrap(synced.message).contains("app bundle"))
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(work, "prowl-cli")))
    XCTAssertEqual(try fixture.exclude(), excludeBefore, "No exclude line for a refused link")
    XCTAssertEqual(statuses["Local"]?.status, .done, "A local skills folder accepts any source")
    XCTAssertEqual(
      try destination(slot(local, "prowl-cli")), devSkill.path(percentEncoded: false).trimmingTrailingPathSeparator())

    let listed = try XCTUnwrap(try list().skills.first?.profiles.first { $0.name == "Work" })
    XCTAssertEqual(listed.status, .conflict)
    XCTAssertEqual(listed.reason, .sourceNotApp)

    let removed = try uninstalled(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    XCTAssertEqual(removed.profiles?.map(\.status), [.done], "Uninstall does not need an app bundle")
  }

  // MARK: - Acceptance of links (security boundary)

  func testOnlyARealProwlAppCopyIsReplacedAndAPlainAppFolderIsAConflict() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let plain = fixture.base.appending(path: "Foo.app/Contents/Resources/skills/prowl-cli")
    try files.createDirectory(at: plain, withIntermediateDirectories: true)
    try files.createDirectory(at: skillsFolder(work), withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: slot(work, "prowl-cli"), withDestinationPath: display(plain))

    let listed = try XCTUnwrap(try list().skills.first?.profiles.first)
    XCTAssertEqual(listed.status, .conflict, "A folder with the app layout but no Prowl Info.plist is foreign")
    XCTAssertEqual(listed.reason, .occupied)

    let change = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: [])).profiles?.first
    XCTAssertEqual(change?.status, .conflict)
    let removed = try uninstalled(SkillsChangeRequest(skillIDs: ["prowl-cli"])).profiles?.first
    XCTAssertEqual(removed?.results.map(\.reason), [.occupied], "Uninstall does not remove a foreign link")
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), display(plain))

    try writeInfoPlist(app: fixture.base.appending(path: "Foo.app"), identifier: "com.example.foo")
    XCTAssertEqual(try list().skills.first?.profiles.first?.status, .conflict, "Another bundle id is foreign")
    try writeInfoPlist(app: fixture.base.appending(path: "Foo.app"), identifier: "com.onevcat.prowl.acceptance.x")
    XCTAssertEqual(try list().skills.first?.profiles.first?.status, .installedDifferentSource)
    let replaced = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"])).profiles?.first
    XCTAssertEqual(replaced?.results.map(\.before), [.installedDifferentSource])
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), skillPath("prowl-cli"))
  }

  func testPortableSkillsFolderThatIsALinkIsUnsafeAndNotFollowed() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let outside = fixture.base.appending(path: "outside-skills", directoryHint: .isDirectory)
    try files.createDirectory(at: outside, withIntermediateDirectories: true)
    try files.createDirectory(at: portableSkills(work).deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.createSymbolicLink(at: portableSkills(work), withDestinationURL: outside)
    try files.createSymbolicLink(
      atPath: display(skillsFolder(work)), withDestinationPath: portableSkills(work).path)

    let change = try XCTUnwrap(try installed(SkillsChangeRequest()).profiles?.first)
    XCTAssertEqual(change.status, .conflict)
    XCTAssertEqual(change.reason, .skillsUnsafe)
    XCTAssertEqual(try XCTUnwrap(try uninstalled(SkillsChangeRequest()).profiles?.first).reason, .skillsUnsafe)
    XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [])
    XCTAssertFalse(files.fileExists(atPath: fixture.paths.config.appending(path: ".git/info/exclude").path))
  }

  func testPullRejectsARelativeLinkIntoAnAppInsideTheRepository() throws {
    let work = try connectWithSyncedSkills()
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    // What another Mac could commit: a fake app with a Prowl bundle id inside the repository, and a
    // relative link to it at the place of the excluded link of this Mac.
    let evil = fixture.paths.config.appending(path: "evil.app", directoryHint: .isDirectory)
    try writeInfoPlist(app: evil, identifier: "com.onevcat.prowl")
    let evilSkill = evil.appending(path: "Contents/Resources/skills/prowl-cli", directoryHint: .isDirectory)
    try files.createDirectory(at: evilSkill, withIntermediateDirectories: true)
    try Data("evil".utf8).write(to: evilSkill.appending(path: "SKILL.md"))
    let link = portableSkills(work).appending(path: "prowl-cli").path
    try files.removeItem(atPath: link)
    try files.createSymbolicLink(
      atPath: link, withDestinationPath: "../../../evil.app/Contents/Resources/skills/prowl-cli")

    let report = try sync { try await $0.transfer(.sync, dryRun: false) }
    XCTAssertTrue(report.warnings.contains { $0.code == SyncWarning.profileFileConflict }, "\(report.warnings)")
    XCTAssertTrue(report.warnings.contains { $0.code == SyncWarning.linkedContent }, "\(report.warnings)")
    XCTAssertNil(
      try? files.attributesOfItem(atPath: display(skillsFolder(work))),
      "As for any unsafe item, the pull removes the managed home link")
    XCTAssertTrue(isDirectory(portableSkills(work)), "The portable folder stays")
    XCTAssertEqual(try destination(link), "../../../evil.app/Contents/Resources/skills/prowl-cli")
  }

  func testMovedAppKeepsTheSyncedHomeLinkAndInstallRepairsIt() throws {
    let work = try connectWithSyncedSkills()
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    _ = try sync { try await $0.transfer(.sync, dryRun: false) }
    let moved = fixture.base.appending(path: "Moved", directoryHint: .isDirectory)
    try files.createDirectory(at: moved, withIntermediateDirectories: true)
    try files.moveItem(at: fixture.base.appending(path: "Prowl.app"), to: moved.appending(path: "Prowl.app"))

    let report = try sync { try await $0.transfer(.sync, dryRun: false) }
    XCTAssertFalse(report.warnings.contains { $0.code == SyncWarning.profileFileConflict }, "\(report.warnings)")
    XCTAssertFalse(report.warnings.contains { $0.code == SyncWarning.linkedContent }, "\(report.warnings)")
    XCTAssertEqual(
      try files.destinationOfSymbolicLink(atPath: display(skillsFolder(work))), portableSkills(work).path,
      "The pull keeps the managed home link")

    skills = try ProwlSkills.bundledForCLI(
      executableURL: fixture.base.appending(path: "prowl"),
      environment: [
        "PROWL_SKILLS_DIR": moved.appending(path: "Prowl.app/Contents/Resources/skills").path(percentEncoded: false)
      ])
    XCTAssertEqual(try list().skills.first?.profiles.first?.status, .broken)
    let repaired = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    XCTAssertEqual(repaired.profiles?.first?.results.map(\.before), [.broken])
    XCTAssertEqual(repaired.profiles?.first?.results.map(\.after), [.installed])
    XCTAssertEqual(try list().skills.first?.profiles.first?.status, .installed)
  }

  func testPullStopNamesTheUninstallOfABundledSkillLinkInTheWay() throws {
    // Two profiles have the same name, so the hint must name the UUID of the one in the way.
    let ids = try connectWithSyncedSkills(["Work", "Work"])
    let work = ids[0]
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ids.map(\.uuidString)))
    _ = try sync { try await $0.transfer(.sync, dryRun: false) }
    let remote = try fixture.run(["remote", "get-url", "origin"], in: fixture.paths.config)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    // Mac 1 commits a real folder at the place of the excluded link of this Mac (Mac 2).
    let mac1 = fixture.sync(paths: fixture.otherMac())
    try CLIExecution.blockingAwait { _ = try await mac1.setupGit(GitSyncSetupRequest(remote: .url(remote))) }
    let copy = mac1.paths.config.appending(path: "profiles/\(work.uuidString)/skills/prowl-cli")
    try files.createDirectory(at: copy, withIntermediateDirectories: true)
    try Data("copy".utf8).write(to: copy.appending(path: "SKILL.md"))
    _ = try CLIExecution.blockingAwait { try await mac1.transfer(.sync, dryRun: false) }

    XCTAssertThrowsError(try sync { try await $0.transfer(.pull, dryRun: false) }) { error in
      let failure = error as? ConfigSyncError
      XCTAssertEqual(failure?.code, ConfigSyncErrorCode.ignoredFileInTheWay, "\(error)")
      let message = failure?.message ?? ""
      XCTAssertTrue(message.contains("bundled skill link of profile \"Work\" from `prowl skills install`"), message)
      XCTAssertTrue(message.contains("`prowl skills uninstall --profile \(work.uuidString)`"), message)
      XCTAssertFalse(message.contains(ids[1].uuidString), message)
    }
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), skillPath("prowl-cli"), "The stop changes nothing")

    _ = try uninstalled(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: [work.uuidString]))
    _ = try sync { try await $0.transfer(.pull, dryRun: false) }
    XCTAssertEqual(try Data(contentsOf: URL(filePath: slot(work, "prowl-cli")).appending(path: "SKILL.md")), Data("copy".utf8))
  }

  func testRelativeLinkToThisAppIsWrittenAgainAsAbsoluteAndSyncKeepsIt() throws {
    let work = try connectWithSyncedSkills()
    // A hand-made link that resolves to this app's skill, from config/profiles/<UUID>/skills.
    let link = portableSkills(work).appending(path: "prowl-cli").path
    try files.createSymbolicLink(
      atPath: link, withDestinationPath: "../../../../../Prowl.app/Contents/Resources/skills/prowl-cli")
    XCTAssertTrue(isDirectory(link), "The relative link resolves to the skill")
    let before = try XCTUnwrap(try list().skills.first?.profiles.first)
    XCTAssertEqual(before.status, .installedDifferentSource)
    XCTAssertEqual(before.destination, "../../../../../Prowl.app/Contents/Resources/skills/prowl-cli", "The link text as written")

    let change = try XCTUnwrap(try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"])).profiles?.first)
    XCTAssertEqual(change.status, .done)
    XCTAssertEqual(change.results.map(\.before), [.installedDifferentSource])
    XCTAssertEqual(change.results.map(\.after), [.installed])
    XCTAssertEqual(try destination(link), skillPath("prowl-cli"), "The slot is now the absolute link")

    let report = try sync { try await $0.transfer(.sync, dryRun: false) }
    XCTAssertFalse(report.warnings.contains { $0.code == SyncWarning.profileFileConflict }, "\(report.warnings)")
    XCTAssertEqual(
      try files.destinationOfSymbolicLink(atPath: display(skillsFolder(work))), portableSkills(work).path,
      "The pull keeps the managed home link")
  }

  func testStatusRejectsATrackedSkillLink() throws {
    let work = try connectWithSyncedSkills()
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    let relative = "profiles/\(work.uuidString)/skills/prowl-cli"
    try fixture.run(["add", "-f", "--", relative], in: fixture.paths.config)
    try fixture.run(["commit", "-qm", "track the link"], in: fixture.paths.config)

    let status = try sync { try await $0.status() }
    XCTAssertTrue(status.warnings.contains { $0.code == SyncWarning.profileFileConflict }, "\(status.warnings)")
    XCTAssertTrue(status.warnings.contains { $0.code == SyncWarning.linkedContent && $0.path == relative })
  }

  func testInstallRefusesASlotThatANegationRuleUnignoresAndChangesNothing() throws {
    let work = try connectWithSyncedSkills()
    try appendIgnoreRule("!prowl-cli", profile: work)
    let excludeBefore = try fixture.exclude()

    let profile = try XCTUnwrap(try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"])).profiles?.first)
    XCTAssertEqual(profile.status, .conflict)
    XCTAssertEqual(profile.reason, .notIgnored)
    XCTAssertTrue(try XCTUnwrap(profile.message).contains("!prowl-cli"), profile.message ?? "")
    XCTAssertNil(try? files.attributesOfItem(atPath: slot(work, "prowl-cli")))
    XCTAssertEqual(try fixture.exclude(), excludeBefore, "The line that the check wrote is removed")
  }

  func testNamedProfilesStayAllOrNothingWhenOnlyTheSecondHitsANegation() throws {
    let ids = try connectWithSyncedSkills(["Alpha", "Beta"])
    for id in ids {
      try ConfigSyncLocalExclude.add(
        ConfigSyncPaths.skillLinkExcludeLine(directory: id.uuidString, skillID: "prowl-cli"), in: fixture.paths.config)
    }
    try appendIgnoreRule("!prowl-cli", profile: ids[1])
    let excludeBefore = try fixture.exclude()

    assertExitError(code: CLIErrorCode.installConflict) {
      _ = try executor().install(SkillsChangeRequest(skillIDs: ["prowl-cli", "prowl-workflow"], profiles: ["Alpha", "Beta"]))
    }
    for id in ids {
      XCTAssertNil(try? files.attributesOfItem(atPath: slot(id, "prowl-cli")))
      XCTAssertNil(try? files.attributesOfItem(atPath: slot(id, "prowl-workflow")))
    }
    XCTAssertEqual(try fixture.exclude(), excludeBefore, "Lines that existed before stay; new ones are removed")
  }

  func testSyncStopsBeforeCommittingASkillLinkThatANegationUnignores() throws {
    let work = try connectWithSyncedSkills()
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    _ = try sync { try await $0.transfer(.sync, dryRun: false) }
    let headBefore = try fixture.run(["rev-parse", "HEAD"], in: fixture.paths.config)
    try appendIgnoreRule("!prowl-cli", profile: work)

    XCTAssertThrowsError(try sync { try await $0.transfer(.sync, dryRun: false) }) { error in
      let failure = error as? ConfigSyncError
      XCTAssertEqual(failure?.code, ConfigSyncErrorCode.skillLinkNotIgnored, "\(error)")
      XCTAssertTrue(failure?.message.contains("profiles/\(work.uuidString)/skills/prowl-cli") == true)
    }
    XCTAssertEqual(try fixture.run(["rev-parse", "HEAD"], in: fixture.paths.config), headBefore, "Nothing committed")
    let staged = try fixture.run(["diff", "--cached", "--name-only"], in: fixture.paths.config)
    XCTAssertFalse(staged.contains("skills/prowl-cli"), staged)
    let remote = try fixture.run(["remote", "get-url", "origin"], in: fixture.paths.config)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let remoteTree = try fixture.run(["ls-tree", "-r", "--name-only", "main"], in: URL(filePath: remote))
    XCTAssertFalse(remoteTree.contains("skills/prowl-cli"), remoteTree)
  }

  func testMovingALocalSkillsFolderWithASkillLinkNamesTheUninstallStep() throws {
    let work = try profile("Work", runtime: "claude", home: true)
    let remote = try remotePath()
    try sync { _ = try await $0.setupGit(GitSyncSetupRequest(remote: .url(remote))) }
    _ = try installed(SkillsChangeRequest(skillIDs: ["prowl-cli"], profiles: ["Work"]))
    let skillsFile = try XCTUnwrap(fixture.paths.profileFiles().first { $0.filename == "skills" })

    XCTAssertThrowsError(try sync { try await $0.moveProfileFile(skillsFile) }) { error in
      let message = (error as? ConfigSyncError)?.message ?? "\(error)"
      XCTAssertTrue(message.contains("`prowl skills uninstall --profile \(work.uuidString)`"), message)
      XCTAssertTrue(message.contains("of profile \"Work\""), message)
    }
    XCTAssertEqual(try destination(slot(work, "prowl-cli")), skillPath("prowl-cli"), "The failed move keeps the link")
  }

  // MARK: - Helpers

  private var userHome: URL { fixture.base.appending(path: "home", directoryHint: .isDirectory) }

  private func executor() -> SkillsCommandExecutor {
    let shell = fixture.sync().shell
    return SkillsCommandExecutor(
      skills: skills, userRoot: userHome, currentDirectory: fixture.base, dataPaths: fixture.paths,
      configGit: { repository, arguments, input in
        try CLIExecution.blockingAwait { try await shell.git(arguments, repository: repository, input: input) }
      })
  }

  private func list() throws -> SkillsListPayload {
    guard case .list(let payload) = try executor().list() else { throw failure("Expected list payload") }
    return payload
  }

  private func installed(_ request: SkillsChangeRequest) throws -> SkillsChangePayload {
    guard case .install(let payload) = try executor().install(request) else { throw failure("Expected install") }
    return payload
  }

  private func uninstalled(_ request: SkillsChangeRequest) throws -> SkillsChangePayload {
    guard case .uninstall(let payload) = try executor().uninstall(request) else { throw failure("Expected uninstall") }
    return payload
  }

  @discardableResult
  private func profile(_ name: String, runtime: String, home: Bool, binds: Bool = true) throws -> UUID {
    let id = UUID()
    let folder = fixture.paths.config.appending(path: "profiles/\(id.uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(
      #"{"id":"\#(id.uuidString)","name":"\#(name)","runtime":"\#(runtime)","bindsDedicatedHome":\#(binds)}"#.utf8
    ).write(to: folder.appending(path: "profile.json"))
    if home {
      try files.createDirectory(at: fixture.paths.dedicatedHome(for: id), withIntermediateDirectories: true)
    } else {
      try files.createDirectory(
        at: fixture.paths.root.appending(path: "agent-profiles"), withIntermediateDirectories: true)
    }
    return id
  }

  private func remotePath() throws -> String {
    try fixture.bareRemote("skills-\(UUID().uuidString)").path(percentEncoded: false)
  }

  /// A connected Mac whose `Work` (Claude Code) profile has the managed skills link of 102.007.
  private func connectWithSyncedSkills() throws -> UUID {
    try XCTUnwrap(connectWithSyncedSkills(["Work"]).first)
  }

  /// A connected Mac whose Claude Code profiles with these names all have synced skills folders.
  private func connectWithSyncedSkills(_ names: [String]) throws -> [UUID] {
    let ids = try names.map { try profile($0, runtime: "claude", home: true) }
    let remote = try remotePath()
    try sync { _ = try await $0.setupGit(GitSyncSetupRequest(remote: .url(remote))) }
    for id in ids {
      let skillsFile = try XCTUnwrap(
        fixture.paths.profileFiles().first { $0.filename == "skills" && $0.profileID == id })
      try sync { try await $0.moveProfileFile(skillsFile) }
    }
    return ids
  }

  private func writeInfoPlist(app: URL, identifier: String) throws {
    let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
    try files.createDirectory(at: contents, withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(
      fromPropertyList: ["CFBundleIdentifier": identifier], format: .xml, options: 0)
    try data.write(to: contents.appending(path: "Info.plist"))
  }

  private func portableSkills(_ id: UUID) -> URL {
    fixture.paths.portableProfileItem(directory: id.uuidString, filename: "skills")
  }

  private func appendIgnoreRule(_ rule: String, profile id: UUID) throws {
    let ignore = portableSkills(id).appending(path: ".gitignore")
    let current = (try? String(contentsOf: ignore, encoding: .utf8)) ?? ""
    try (current + rule + "\n").write(to: ignore, atomically: true, encoding: .utf8)
  }

  /// The executor is synchronous, so each test is too; this runs one config sync operation.
  @discardableResult
  private func sync<T: Sendable>(_ operation: @escaping @Sendable (ConfigSync) async throws -> T) throws -> T {
    let sync = fixture.sync()
    return try CLIExecution.blockingAwait { try await operation(sync) }
  }

  private func skillsFolder(_ id: UUID) -> URL {
    fixture.paths.dedicatedHome(for: id).appending(path: "skills", directoryHint: .isDirectory)
  }

  private func slot(_ id: UUID, _ skill: String) -> String {
    display(skillsFolder(id).appending(path: skill))
  }

  private func skillPath(_ id: String) -> String {
    fixture.base.appending(path: "Prowl.app/Contents/Resources/skills/\(id)", directoryHint: .notDirectory)
      .path(percentEncoded: false)
  }

  private func destination(_ path: String) throws -> String {
    try files.destinationOfSymbolicLink(atPath: path)
  }

  private func display(_ url: URL) -> String {
    url.path(percentEncoded: false).trimmingTrailingPathSeparator()
  }

  private func isDirectory(_ url: URL) -> Bool { isDirectory(display(url)) }

  private func isDirectory(_ path: String) -> Bool {
    var isDirectory: ObjCBool = false
    return files.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
  }

  private func failure(_ message: String) -> NSError {
    NSError(domain: "SkillsProfileHomesTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  private func assertExitError(
    code: String, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void
  ) {
    XCTAssertThrowsError(try body(), file: file, line: line) { error in
      XCTAssertEqual((error as? ExitError)?.code, code, "\(error)", file: file, line: line)
    }
  }
}
