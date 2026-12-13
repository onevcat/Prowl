// ProwlCLI/ExitError.swift
// CLI-specific error that carries an error code for JSON output.

import Foundation
import ProwlCLIShared

struct ExitError: Error, CustomStringConvertible {
  let code: String
  let message: String
  /// `error.details` of the JSON envelope.
  var details: RawJSON?

  var description: String { message }
}
