// ProwlCLI/Commands/FoldersCommand.swift

import ArgumentParser
import Foundation
import ProwlCLIShared

struct FoldersCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "folders",
    abstract: "Browse folders on the Mac to find a project.",
    subcommands: [FoldersListCommand.self]
  )
}

struct FoldersListCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list",
    abstract: "List the subfolders of one folder. Files are not listed.",
    discussion: """
      macOS protects Desktop, Documents, Downloads, Library (with iCloud Drive) and volumes. \
      A listing does not look inside such a subfolder, except inside a project that Prowl \
      already has: it shows only its name and 'protected, not read'. Name the folder to try \
      it; the error is FOLDER_NEEDS_MAC when macOS denies it or asks on the Mac.
      """
  )

  @Argument(help: "The folder. A relative path starts at the current directory. Omit for the home folder.")
  var path: String?

  @OptionGroup var options: GlobalOptions

  mutating func run() throws {
    try ProjectsCommand.execute(.foldersList(makeInput()), options: options)
  }

  func makeInput(currentDirectory: String = FileManager.default.currentDirectoryPath) -> FoldersListInput {
    FoldersListInput(path: path.map { PathArgument.normalized($0, currentDirectory: currentDirectory) })
  }
}
