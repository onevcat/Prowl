#if DEBUG
  import Foundation
  import Testing

  @testable import Prowl

  struct CoordinationWindowExportTests {
    @Test func requiresAnOptInPrivateCopyAndRejectsRedirects() throws {
      let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      let output = root.appending(path: "windows")
      let data = root.appending(path: "data")
      let bundle = root.appending(path: "Prowl Debug.app")
      let domain = "com.onevcat.prowl.acceptance." + UUID().uuidString
      defer { try? FileManager.default.removeItem(at: root) }
      for folder in [output, data, bundle] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      var env = ["PROWL_STUB_ROOT": root.path]
      func location(_ identifier: String) -> URL? {
        CoordinationWindowExport.directory(environment: env, domain: identifier, bundle: bundle, data: data)
      }
      #expect(location(domain) == nil)
      env["PROWL_ACCEPTANCE_WINDOW"] = "1"
      #expect(location("com.onevcat.prowl") == nil)
      #expect(location(domain)?.path == output.path)
      env["PROWL_STUB_ROOT"] = root.deletingLastPathComponent().path
      #expect(location(domain) == nil)
      env["PROWL_STUB_ROOT"] = root.path
      try FileManager.default.removeItem(at: output)
      try FileManager.default.createSymbolicLink(at: output, withDestinationURL: data)
      #expect(location(domain) == nil)
    }
  }
#endif
