import AppKit
import ComposableArchitecture
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The icon images of Agent Profiles (docs-ai 053.007). An image is in the portable folder of its
/// profile, `config/profiles/<UUID>/icon-<uuid>.<ext>`, so that it syncs with `profile.json`.
///
/// The folder is in Git for many users and can come from another Mac. Thus an import stores a
/// small image, each import has a new name (two Macs never edit one binary file), and only a file
/// name that this store makes is read or removed.
nonisolated struct AgentProfileIconStore: Sendable {
  /// Stores a copy of the image and returns its file name.
  var importImage: @Sendable (_ sourceURL: URL, _ profileID: UUID) throws -> String
  /// Copies a stored image to the folder of another profile, with the same file name.
  var copyImage: @Sendable (_ filename: String, _ sourceID: UUID, _ destinationID: UUID) throws -> Void
  /// Removes one stored image. The folder goes too when it is empty.
  var removeImage: @Sendable (_ filename: String, _ profileID: UUID) -> Void
  /// Removes the images of a profile, but not `keeping`. The folder goes too when it is empty.
  var removeImages: @Sendable (_ profileID: UUID, _ keeping: String?) -> Void
}

nonisolated extension AgentProfileIconStore {
  static let filePrefix = "icon-"
  /// The largest use is 22 pt. This has room for larger ones and keeps the repository small.
  static let maximumPixelSize = 256
  static let maximumSVGBytes = 512 * 1024

  /// `nil` for a name that this store does not make (`icon-<UUID>.png` or `.svg`). `profile.json`
  /// can come from another Mac and must not point to a different file, and a user can keep files of
  /// their own, such as `icon-source.svg`, in the folder.
  static func imageURL(filename: String, in directory: URL) -> URL? {
    let parts = filename.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[1] == "png" || parts[1] == "svg", parts[0].hasPrefix(filePrefix),
      UUID(uuidString: String(parts[0].dropFirst(filePrefix.count))) != nil
    else { return nil }
    return directory.appending(path: filename, directoryHint: .notDirectory)
  }

  static func fileSystemValue(
    directory: @escaping @Sendable (_ profileID: UUID) -> URL
  ) -> AgentProfileIconStore {
    AgentProfileIconStore(
      importImage: { sourceURL, profileID in
        let (data, fileExtension) = try portableImage(at: sourceURL)
        let folder = directory(profileID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let filename = "\(filePrefix)\(UUID().uuidString.lowercased()).\(fileExtension)"
        try data.write(to: folder.appending(path: filename, directoryHint: .notDirectory), options: [.atomic])
        return filename
      },
      copyImage: { filename, sourceID, destinationID in
        let folder = directory(destinationID)
        guard let source = imageURL(filename: filename, in: directory(sourceID)),
          let destination = imageURL(filename: filename, in: folder)
        else { throw CocoaError(.fileReadInvalidFileName) }
        let data = try Data(contentsOf: source)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: destination, options: [.atomic])
      },
      removeImage: { filename, profileID in
        let folder = directory(profileID)
        guard let url = imageURL(filename: filename, in: folder) else { return }
        // `unlink` does not remove a folder.
        _ = unlink(url.path(percentEncoded: false))
        _ = rmdir(folder.path(percentEncoded: false))
      },
      removeImages: { profileID, keeping in
        let folder = directory(profileID)
        let path = folder.path(percentEncoded: false)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
        for name in names where name != keeping {
          guard let url = imageURL(filename: name, in: folder) else { continue }
          _ = unlink(url.path(percentEncoded: false))
        }
        // `rmdir` keeps a folder that holds other files.
        _ = rmdir(path)
      }
    )
  }

  /// An SVG stays as it is, because it takes the profile color. Each other format becomes a small
  /// PNG without the metadata of the source.
  private static func portableImage(at url: URL) throws -> (data: Data, fileExtension: String) {
    if url.pathExtension.lowercased() == "svg" {
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= maximumSVGBytes else { throw AgentProfileIconError.svgTooLarge }
      let data = try Data(contentsOf: url)
      guard NSImage(data: data)?.isValid == true else { throw AgentProfileIconError.unreadable }
      return (data, "svg")
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
    ]
    let output = NSMutableData()
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
    else { throw AgentProfileIconError.unreadable }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw AgentProfileIconError.unreadable }
    return (output as Data, "png")
  }
}

nonisolated enum AgentProfileIconError: LocalizedError, Equatable {
  case unreadable
  case svgTooLarge

  var errorDescription: String? {
    switch self {
    case .unreadable: String(localized: "Prowl cannot read this file as an image.")
    case .svgTooLarge: String(localized: "The SVG file is larger than 512 KB. Choose a smaller file.")
    }
  }
}

nonisolated extension AgentProfileIconStore: DependencyKey {
  static let liveValue = fileSystemValue(directory: ProwlPaths.agentProfileConfigDirectory(for:))
  static let testValue = AgentProfileIconStore(
    importImage: { _, _ in
      reportIssue("AgentProfileIconStore.importImage is unimplemented")
      throw AgentProfileIconError.unreadable
    },
    copyImage: { _, _, _ in reportIssue("AgentProfileIconStore.copyImage is unimplemented") },
    // A removal follows each icon change, and has no result to test by default.
    removeImage: { _, _ in },
    removeImages: { _, _ in }
  )
}
