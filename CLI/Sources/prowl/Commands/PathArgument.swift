// ProwlCLI/Commands/PathArgument.swift

import Foundation

enum PathArgument {
  /// An absolute path goes to the app as typed: in a remote folder it is a path on the host,
  /// which nothing on this Mac may resolve. The app normalizes a local one. A relative path
  /// is resolved against `currentDirectory`. A trailing slash is removed.
  static func normalized(
    _ path: String,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) -> String {
    guard !path.hasPrefix("/") else { return trimmingTrailingSlash(path) }
    let base = URL(fileURLWithPath: currentDirectory, isDirectory: true)
    return trimmingTrailingSlash(
      URL(fileURLWithPath: path, isDirectory: true, relativeTo: base)
        .standardizedFileURL
        .path(percentEncoded: false)
    )
  }

  private static func trimmingTrailingSlash(_ path: String) -> String {
    var value = path
    while value.count > 1, value.hasSuffix("/") {
      value.removeLast()
    }
    return value
  }
}
