// ProwlCLI/CLIExecution.swift
// Common command execution wrapper for consistent JSON/text error rendering.

import ArgumentParser
import Foundation
import ProwlCLIShared
@preconcurrency import Rainbow

enum CLIExecution {
  static func run(command: String, output: OutputMode, colorEnabled: Bool = true, _ body: () throws -> Void) throws {
    Rainbow.enabled = colorEnabled
    do {
      try body()
    } catch let error as ExitError {
      OutputRenderer.renderError(
        code: error.code,
        message: error.message,
        command: command,
        mode: output,
        details: error.details
      )
      throw ExitCode.failure
    }
  }

  /// The commands are synchronous; the shared backends are async so that Settings can run them off
  /// the main actor.
  static func blockingAwait<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let box = BlockingResultBox<T>()
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
      do { box.result = .success(try await operation()) } catch { box.result = .failure(error) }
      semaphore.signal()
    }
    semaphore.wait()
    return try box.result!.get()
  }
}

private final class BlockingResultBox<T: Sendable>: @unchecked Sendable {
  var result: Result<T, Error>?
}
