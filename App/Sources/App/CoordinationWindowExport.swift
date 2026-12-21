#if DEBUG
  import AppKit

  /// Optional layout evidence for the private acceptance copy. The scenario
  /// chooses whether to capture, never a window identifier or destination.
  @MainActor
  enum CoordinationWindowExport {
    nonisolated static func directory(
      environment: [String: String], domain: String?, bundle: URL, data: URL?
    ) -> URL? {
      guard environment["PROWL_ACCEPTANCE_WINDOW"] == "1",
        domain?.hasPrefix("com.onevcat.prowl.acceptance.") == true,
        let path = environment["PROWL_STUB_ROOT"], path.hasPrefix("/")
      else { return nil }
      let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
      let output = root.appending(path: "windows")
      guard bundle.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
        data?.resolvingSymlinksInPath().path == root.appending(path: "data").path,
        output.resolvingSymlinksInPath().path == output.path,
        (try? output.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
      else { return nil }
      return output
    }

    static func captureOnLaunch(whenReady: @escaping @MainActor () -> Bool) {
      guard
        let output = directory(
          environment: ProcessInfo.processInfo.environment, domain: Bundle.main.bundleIdentifier,
          bundle: Bundle.main.bundleURL, data: ProwlPaths.debugDataDirectory)
      else { return }
      Task { @MainActor in
        let file = output.appending(path: "\(ProcessInfo.processInfo.processIdentifier).png")
        // A visible main window can still contain only the launch placeholder.
        // Let the restored view draw before asking AppKit for its bitmap.
        var wasReady = false
        for _ in 0..<60 {
          do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
          let ready = whenReady()
          defer { wasReady = ready }
          guard ready, wasReady, let window = MainWindowSurface.mainWindowCandidate(in: NSApp.windows),
            window.isVisible,
            let view = window.contentView?.superview,
            let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)
          else { continue }
          view.cacheDisplay(in: view.bounds, to: image)
          guard let png = image.representation(using: .png, properties: [:]) else { continue }
          do { try png.write(to: file, options: .withoutOverwriting) } catch {
            appLogger.warning("Unable to save the acceptance window.", error: error)
          }
          return
        }
      }
    }
  }
#endif
