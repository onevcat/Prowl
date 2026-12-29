import AppKit
import Testing

@testable import Prowl

/// A command that shows a pane is no look of the person (docs-ai 103.036).
@MainActor
struct CommandFocusTests {
  @Test func onlyThePersonEndsTheEffectOfACommand() {
    let center = NotificationCenter()
    let focus = CommandFocus(center: center)
    #expect(!focus.isUnattended)
    focus.commandShowedWindow()
    // The command itself brings the app to the front.
    center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    #expect(focus.isUnattended)
    focus.personActed()
    #expect(!focus.isUnattended)
    focus.commandShowedWindow()
    focus.commandShowedWindow()
    #expect(focus.isUnattended)
    // The person went to another app. A later return is an act of the person.
    center.post(name: NSApplication.didResignActiveNotification, object: nil)
    #expect(!focus.isUnattended)
    focus.commandShowedWindow()
    #expect(focus.isUnattended)
  }

  @Test func aKeyPressInTheAppIsAnActOfThePerson() throws {
    let focus = CommandFocus(center: NotificationCenter())
    focus.commandShowedWindow()
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
        characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
    NSApp.sendEvent(event)
    #expect(!focus.isUnattended)
  }
}
