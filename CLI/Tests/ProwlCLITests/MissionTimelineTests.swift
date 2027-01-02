import Foundation
import JSONSchema
import ProwlCLIContracts
import ProwlCLIShared
import XCTest

@testable import prowl

final class MissionTimelineTests: XCTestCase {
  func testSelectorsAndBounds() throws {
    let base = ["mission", "timeline"]
    let byID = ["--coordinator", "id"]
    for options in [[], byID, ["--agent", "a", "--json"], ["--after", "1", "--limit", "5000"]] {
      XCTAssertNoThrow(try ProwlCommand.parseAsRoot(base + options))
    }
    for options in [
      byID + ["--agent", "a"], ["--after", "-1"], ["--limit", "0"], ["--limit", "5001"], ["--agent", ""],
    ] {
      XCTAssertThrowsError(try ProwlCommand.parseAsRoot(base + options))
    }
  }

  func testTimelineHasTwoDistinctShapes() throws {
    let schema = try Schema(instance: XCTUnwrap(String(data: ProwlCLIContractBundle.schemaData, encoding: .utf8)))
    func accepts(_ data: String) throws -> Bool {
      let response = """
        {"ok":true,"command":"mission.timeline","schema_version":"prowl.cli.mission.timeline.v1","data":\(data)}
        """
      return try schema.validate(instance: response).isValid
    }
    XCTAssertTrue(try accepts(#"{"coordinators":[]}"#))
    XCTAssertTrue(try accepts(#"{"coordinator_id":"c","events":[]}"#))
    XCTAssertFalse(try accepts(#"{"coordinators":[],"coordinator_id":"c","events":[]}"#))
    XCTAssertFalse(try accepts(#"{"coordinator_id":"c","events":[],"next":0}"#))
    XCTAssertFalse(try accepts(#"{"coordinator_id":"c","events":[{"text":"hello"}]}"#))
  }
}
