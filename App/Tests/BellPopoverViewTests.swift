import AppKit
import ComposableArchitecture
import DependenciesTestSupport
import Foundation
import ProwlCLIShared
import SwiftUI
import Testing

@testable import Prowl

/// The rows of the bell popover in a real window.
@Suite(.dependencies)
@MainActor
struct BellPopoverViewTests {
  @Observable
  final class Panes {
    var isOpen = true
  }

  private func makeWindow(_ content: some View) -> NSWindow {
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 440, height: 400), styleMask: [.borderless], backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: content)
    window.contentView?.layoutSubtreeIfNeeded()
    return window
  }

  private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<100 {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return false
  }

  /// A button of SwiftUI answers only the Objective-C methods of accessibility.
  private struct Element {
    let object: NSObject

    private func read(_ key: String) -> Any? {
      object.responds(to: Selector((key))) ? object.value(forKey: key) : nil
    }

    var isButton: Bool { read("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue }
    var label: String? { read("accessibilityLabel") as? String }
    var help: String? { read("accessibilityHelp") as? String }
    var isEnabled: Bool? { object.value(forKey: "accessibilityEnabled") as? Bool }
    var frame: CGRect { (object as AnyObject).accessibilityFrame?() ?? .zero }
    var children: [Element] {
      (read("accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject }.map(Element.init)
    }

    func button(where matches: (Element) -> Bool) -> Element? {
      if isButton, matches(self) { return self }
      for child in children {
        if let found = child.button(where: matches) { return found }
      }
      return nil
    }
  }

  /// SwiftUI makes its accessibility elements only for a client.
  private func setAccessibilityClient(_ isOn: Bool) {
    NSApp.accessibilitySetValue(isOn, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
  }

  private func button(in window: NSWindow, where matches: (Element) -> Bool) -> Element? {
    window.contentView.flatMap { Element(object: $0).button(where: matches) }
  }

  /// A question has the small button in its first line, and a prompt in a pane has only the large one.
  @Test(arguments: [NeedsYouItem.Kind.question(.judgment), .gate("review", isPrompt: true)])
  func openPaneIsOffWhileThePaneIsClosed(_ kind: NeedsYouItem.Kind) async throws {
    let item = NeedsYouItem(
      id: "q", kind: kind, time: Date(timeIntervalSinceReferenceDate: 0), missionID: "m", agentID: "lead", task: nil,
      text: "Text", missionName: "Work")
    var state = NeedsYouFeature.State()
    state.items = [item]
    let store = Store(initialState: state) { NeedsYouFeature() }
    let panes = Panes()
    let window = makeWindow(
      NeedsYouSection(store: store, items: [item], isPinned: true, onEdit: {})
        .environment(\.hasPaneOfNeedsYouItem) { _ in panes.isOpen })
    setAccessibilityClient(true)
    defer { setAccessibilityClient(false) }
    func openPane() -> Element? { button(in: window) { $0.label == "Open Pane" } }
    #expect(await eventually { openPane()?.isEnabled == true })
    #expect(openPane()?.help?.hasPrefix("Go to the pane") == true)
    panes.isOpen = false
    #expect(await eventually { openPane()?.isEnabled == false })
    #expect(openPane()?.help == "The pane is closed")
    panes.isOpen = true
    #expect(await eventually { openPane()?.isEnabled == true })
  }

  @Test func aClickBesideTheTextOpensTheNotification() async throws {
    let notification = WorktreeTerminalNotification(surfaceId: UUID(), title: "", body: "Hi")
    let group = ToolbarNotificationRepositoryGroup(
      id: "/tmp/r", name: "r",
      worktrees: [.init(id: "/tmp/r", name: "r", notifications: [notification], hasUnseenNotifications: true)])
    let selected = LockIsolated<[UUID]>([])
    let window = makeWindow(
      ToolbarNotificationsPopoverView(
        groups: [group], needsYou: nil, isPinned: true, onEdit: {},
        onSelectNotification: { _, notification in selected.withValue { $0.append(notification.id) } },
        onDismissAll: {}))
    // Only a window on the screen list gets a click. This one is outside of the screen.
    window.setFrameOrigin(CGPoint(x: -3_000, y: 0))
    window.orderBack(nil)
    defer { window.close() }
    setAccessibilityClient(true)
    defer { setAccessibilityClient(false) }
    func row() -> Element? { button(in: window) { $0.help == notification.content } }
    #expect(await eventually { row() != nil })
    let frame = window.convertFromScreen(try #require(row()).frame)
    // The popover is at least 320 points wide, and the text ends long before this point.
    let blank = CGPoint(x: frame.minX + 150, y: frame.midY)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      window.sendEvent(
        try #require(
          NSEvent.mouseEvent(
            with: type, location: blank, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)))
    }
    #expect(await eventually { selected.value == [notification.id] })
  }
}
