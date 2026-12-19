import AppKit
import Foundation
import Testing

@testable import Prowl

struct AgentProfileIconStoreTests {
  private let profileID = UUID()

  @Test func aLargeBitmapBecomesASmallPNG() throws {
    let folder = try TemporaryProfileFolder()
    let filename = try folder.store.importImage(try folder.writeBitmap(width: 1024, height: 512), profileID)

    #expect(filename.hasPrefix("icon-") && filename.hasSuffix(".png"))
    let data = try Data(contentsOf: folder.directory(of: profileID).appending(path: filename))
    let stored = try #require(NSBitmapImageRep(data: data))
    #expect(stored.pixelsWide == 256)
    #expect(stored.pixelsHigh == 128)
  }

  @Test func anSVGStaysAsItIs() throws {
    let folder = try TemporaryProfileFolder()
    let source = try folder.writeSVG()
    let filename = try folder.store.importImage(source, profileID)

    #expect(RepositoryIconSource.userImage(filename: filename).isTintable)
    let stored = try Data(contentsOf: folder.directory(of: profileID).appending(path: filename))
    #expect(try stored == Data(contentsOf: source))
  }

  @Test func filesThatAreNotUsableImagesAreRefused() throws {
    let folder = try TemporaryProfileFolder()
    let text = try folder.write(Data("text".utf8), name: "a.png")
    #expect(throws: AgentProfileIconError.unreadable) { try folder.store.importImage(text, profileID) }
    let large = try folder.write(Data(count: AgentProfileIconStore.maximumSVGBytes + 1), name: "a.svg")
    #expect(throws: AgentProfileIconError.svgTooLarge) { try folder.store.importImage(large, profileID) }
    #expect(folder.files(of: profileID).isEmpty)
  }

  @Test func removalKeepsTheOtherFilesOfTheProfile() throws {
    let folder = try TemporaryProfileFolder()
    let source = try folder.writeSVG()
    let old = try folder.store.importImage(source, profileID)
    let current = try folder.store.importImage(source, profileID)
    _ = try folder.write(Data("{}".utf8), name: "profiles/\(profileID.uuidString)/profile.json")

    folder.store.removeImages(profileID, current)
    #expect(folder.files(of: profileID) == [current, "profile.json"])
    #expect(!folder.files(of: profileID).contains(old))

    folder.store.removeImages(profileID, nil)
    #expect(folder.files(of: profileID) == ["profile.json"])
  }

  /// The profile folder belongs to the user too: a similar name does not make a file ours.
  @Test func removalKeepsFilesAndFoldersWithASimilarName() throws {
    let folder = try TemporaryProfileFolder()
    let stale = try folder.store.importImage(try folder.writeSVG(), profileID)
    let directory = folder.directory(of: profileID)
    let generatedName = "icon-\(UUID().uuidString.lowercased()).png"
    for name in ["icon-originals", generatedName] {
      let url = directory.appending(path: name, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      try Data("keep".utf8).write(to: url.appending(path: "a.svg"))
    }
    try Data("keep".utf8).write(to: directory.appending(path: "icon-source.svg"))

    folder.store.removeImages(profileID, nil)
    folder.store.removeImage("icon-source.svg", profileID)
    folder.store.removeImage(generatedName, profileID)

    #expect(!folder.files(of: profileID).contains(stale))
    #expect(folder.files(of: profileID) == ["icon-originals", generatedName, "icon-source.svg"].sorted())
    for name in ["icon-originals", generatedName] {
      let kept = directory.appending(path: "\(name)/a.svg").path(percentEncoded: false)
      #expect(FileManager.default.fileExists(atPath: kept))
    }
  }

  @Test func theFolderGoesWithTheLastImage() throws {
    let folder = try TemporaryProfileFolder()
    _ = try folder.store.importImage(try folder.writeSVG(), profileID)
    folder.store.removeImages(profileID, nil)
    let path = folder.directory(of: profileID).path(percentEncoded: false)
    #expect(!FileManager.default.fileExists(atPath: path))
  }

  /// `profile.json` can come from another Mac, so a file name in it is not trusted.
  @Test func onlyNamesOfTheStoreAreUsed() throws {
    let folder = try TemporaryProfileFolder()
    _ = try folder.store.importImage(try folder.writeSVG(), profileID)
    let outside = try folder.write(Data(), name: "profiles/icon-outside.png")
    _ = try folder.write(Data("{}".utf8), name: "profiles/\(profileID.uuidString)/profile.json")

    for name in ["profile.json", "../icon-outside.png", "icon-/../../icon-outside.png", ""] {
      #expect(AgentProfileIconStore.imageURL(filename: name, in: folder.root) == nil)
      folder.store.removeImage(name, profileID)
      #expect(throws: (any Error).self) { try folder.store.copyImage(name, profileID, UUID()) }
    }
    #expect(FileManager.default.fileExists(atPath: outside.path(percentEncoded: false)))
    #expect(folder.files(of: profileID).contains("profile.json"))
  }
}
