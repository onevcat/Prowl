import ArgumentParser
import XCTest

@testable import prowl

final class SubcommandHintTests: XCTestCase {
  func testAWordThatIsNoSubcommandNamesTheClosestOnes() {
    let help = "\n  See 'prowl mission --help' for more information."
    XCTAssertEqual(
      hint("mission show"),
      "Unknown subcommand 'show' of 'prowl mission'. Did you mean: prowl mission status, prowl mission log, prowl mission timeline?"
        + help)
    XCTAssertEqual(hint("mission show --json"), hint("mission show"))
    XCTAssertEqual(hint("mission --json show m1"), hint("mission show"))
    XCTAssertEqual(
      hint("mission staus"), "Unknown subcommand 'staus' of 'prowl mission'. Did you mean: prowl mission status?" + help)
    XCTAssertEqual(hint("task show x")?.contains("Did you mean: prowl task read?"), true)
    XCTAssertEqual(hint("sync setup gitt")?.contains("Did you mean: prowl sync setup git?"), true)
  }

  func testAWordLikeNoSubcommandListsThemAll() {
    XCTAssertEqual(
      hint("agents frobnicate")?.contains("Its subcommands are: "), true)
    // An internal command is not for a caller.
    XCTAssertEqual(hint("agents frobnicate")?.contains("_hook"), false)
  }

  func testAnErrorOfADifferentKindKeepsItsText() {
    for line in [
      "", "some-path", "some-path other", "mission", "mission status --bogus", "mission log", "mission --bogus show",
      "canvas layout bogus", "agents --bogus",
    ] {
      XCTAssertNil(hint(line), line)
    }
  }

  /// The hint is only for arguments that the parser refuses.
  func testEachSuggestionExists() throws {
    for group in ProwlCommand.configuration.subcommands where !group.configuration.subcommands.isEmpty {
      for word in ["show", "get", "list", "new", "remove", "history", "complete", "reject"] {
        let path = [group._commandName, word]
        guard let text = SubcommandHint.message(for: path), let start = text.range(of: "Did you mean: ") else { continue }
        for command in text[start.upperBound...].prefix(while: { $0 != "?" }).split(separator: ", ") {
          let name = String(try XCTUnwrap(command.split(separator: " ").last))
          XCTAssertTrue(group.configuration.subcommands.contains { $0._commandName == name }, String(command))
        }
      }
    }
  }

  private func hint(_ line: String) -> String? {
    SubcommandHint.message(for: line.split(separator: " ").map(String.init))
  }
}
