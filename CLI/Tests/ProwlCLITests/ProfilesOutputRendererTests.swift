import ProwlCLIShared
import XCTest

@testable import prowl

final class ProfilesOutputRendererTests: XCTestCase {
  func testTheListShowsTheModelAndTheFullDescription() {
    func profile(_ name: String, model: String? = nil, description: String? = nil) -> ProfilesCommandProfile {
      ProfilesCommandProfile(
        id: "id-\(name)", name: name, enabled: true, runtime: "claude",
        availability: ProfilesCommandAvailability(status: .available), model: model,
        reasoningEffort: model == nil ? nil : "high", description: description)
    }
    let text = OutputRenderer.renderProfiles(
      .init(
        count: 2,
        profiles: [
          profile("Reviewer", model: "opus", description: "Reviews a change.\n\nNot for \u{1b}[31mnew code."),
          profile("Plain"),
        ]))
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    XCTAssertEqual(lines.count, 5)
    XCTAssertTrue(lines[0].contains("claude  opus · high"))
    XCTAssertEqual(lines[1...3], ["    Reviews a change.", "", "    Not for \\u{1B}[31mnew code."])
    XCTAssertTrue(lines[4].contains("Plain") && !lines[4].contains("·"))
  }
}
