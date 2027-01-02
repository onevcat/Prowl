// ProwlCLI/main.swift

import ArgumentParser
import Foundation

do {
  var command = try ProwlCommand.parseAsRoot()
  try command.run()
} catch {
  if ProwlCommand.exitCode(for: error) == .validationFailure,
    let hint = SubcommandHint.message(for: Array(CommandLine.arguments.dropFirst()))
  {
    FileHandle.standardError.write(Data("Error: \(hint)\n".utf8))
    exit(ExitCode.validationFailure.rawValue)
  }
  ProwlCommand.exit(withError: error)
}
