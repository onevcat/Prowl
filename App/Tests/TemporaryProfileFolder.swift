import AppKit
import Foundation
import Testing

@testable import Prowl

/// The portable profile folders in a temporary directory.
nonisolated final class TemporaryProfileFolder: Sendable {
  let root: URL

  init() throws {
    root = FileManager.default.temporaryDirectory.appending(path: "prowl-profile-icons-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  deinit {
    try? FileManager.default.removeItem(at: root)
  }

  var store: AgentProfileIconStore {
    .fileSystemValue { [root] in root.appending(path: "profiles/\($0.uuidString)", directoryHint: .isDirectory) }
  }

  func directory(of id: UUID) -> URL {
    root.appending(path: "profiles/\(id.uuidString)", directoryHint: .isDirectory)
  }

  func files(of id: UUID) -> [String] {
    let path = directory(of: id).path(percentEncoded: false)
    return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
  }

  func write(_ data: Data, name: String) throws -> URL {
    let url = root.appending(path: name)
    try data.write(to: url)
    return url
  }

  func writeSVG() throws -> URL {
    let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>"#
    return try write(Data(svg.utf8), name: "source.svg")
  }

  func writeBitmap(width: Int, height: Int) throws -> URL {
    let bitmap = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    return try write(try #require(bitmap.representation(using: .tiff, properties: [:])), name: "source.tiff")
  }
}
