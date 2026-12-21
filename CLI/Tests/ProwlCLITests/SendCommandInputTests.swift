import Foundation
import ProwlCLIShared
import XCTest

@testable import prowl

final class SendCommandInputTests: XCTestCase {
  private func resolve(
    text: String?,
    terminal: Bool = false,
    ready: Bool = true,
    stdin: Data = Data(),
    reads: inout Int
  ) throws -> (String, InputSource) {
    var count = 0
    defer { reads = count }
    return try SendCommand.resolveInput(
      text: text,
      stdinIsTerminal: terminal,
      stdinHasData: { ready },
      readStdin: {
        count += 1
        return stdin
      }
    )
  }

  private func code(_ body: () throws -> Void) -> String? {
    do {
      try body()
      return nil
    } catch {
      return (error as? ExitError)?.code
    }
  }

  func testStdinThatIsNotReadyYetIsReadToTheEnd() throws {
    // A slow writer: nothing to read at the start, the text comes later.
    var reads = 0
    let (text, source) = try resolve(text: nil, ready: false, stdin: Data("echo hi".utf8), reads: &reads)
    XCTAssertEqual(text, "echo hi")
    XCTAssertEqual(source, .stdin)
    XCTAssertEqual(reads, 1)
  }

  func testAClosedEmptyPipeIsEmptyInput() {
    var reads = 0
    XCTAssertEqual(code { _ = try resolve(text: nil, ready: true, stdin: Data(), reads: &reads) }, CLIErrorCode.emptyInput)
    XCTAssertEqual(reads, 1)
  }

  func testATerminalWithoutTextFailsAtOnce() {
    var reads = 0
    XCTAssertEqual(code { _ = try resolve(text: nil, terminal: true, ready: false, reads: &reads) }, CLIErrorCode.emptyInput)
    XCTAssertEqual(reads, 0)
  }

  func testTextWithAPipeThatHasNoInputDoesNotWaitForStdin() throws {
    var reads = 0
    let (text, source) = try resolve(text: "ls", ready: false, reads: &reads)
    XCTAssertEqual(text, "ls")
    XCTAssertEqual(source, .argv)
    XCTAssertEqual(reads, 0)
  }

  func testTextWithStdinThatIsReadyIsRefused() {
    var reads = 0
    XCTAssertEqual(
      code { _ = try resolve(text: "ls", ready: true, stdin: Data("pwd".utf8), reads: &reads) },
      CLIErrorCode.invalidArgument)
    XCTAssertEqual(reads, 0)
  }

  func testTextWithATerminalUsesTheText() throws {
    var reads = 0
    let (text, source) = try resolve(text: "ls", terminal: true, ready: true, reads: &reads)
    XCTAssertEqual(text, "ls")
    XCTAssertEqual(source, .argv)
    XCTAssertEqual(reads, 0)
  }
}
