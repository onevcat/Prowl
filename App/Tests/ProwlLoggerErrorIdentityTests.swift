import Foundation
import Testing

@testable import Prowl

struct ProwlLoggerErrorIdentityTests {
  @Test func cocoaErrorShowsDomainAndCode() {
    let error = CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: "/Users/private/secret"])

    #expect(ProwlLogger.errorIdentity(error) == "error_domain=NSCocoaErrorDomain error_code=513")
  }

  @Test func swiftErrorShowsTypeAndCaseWithoutItsData() {
    let identity = ProwlLogger.errorIdentity(ErrorIdentitySampleError.failed(output: "token=PRIVATE"))

    // The module is one of several test bundles, so do not write its name here.
    let type = String(reflecting: ErrorIdentitySampleError.self)
    #expect(identity.hasPrefix("error_domain=\(type) error_code="))
    #expect(!identity.contains("PRIVATE"))
  }
}

enum ErrorIdentitySampleError: Error {
  case failed(output: String)
}
