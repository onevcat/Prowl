import UIKit
import XCTest

final class ProwlMirror_iOSUITests: XCTestCase {
  // MARK: - Helpers

  /// Opens the pane actions menu and taps one of its items.
  @MainActor
  private func tapPaneAction(_ app: XCUIApplication, _ label: String) {
    app.descendants(matching: .any).matching(identifier: "pane-actions").firstMatch.tap()
    let item = app.buttons[label]
    XCTAssertTrue(item.waitForExistence(timeout: 5), "menu item \(label)")
    item.tap()
  }

  /// The toolbar button that switches Chat and Terminal (docs-ai 089 S2); `label` is the
  /// view it opens.
  @MainActor
  private func segment(_ app: XCUIApplication, _ label: String) -> XCUIElement {
    app.buttons.matching(identifier: "pane-mode").matching(
      NSPredicate(format: "label == %@", label == "Screen" ? "Terminal" : label)
    ).firstMatch
  }

  @MainActor
  private func paneTitle(_ app: XCUIApplication, contains text: String) -> Bool {
    let title = app.descendants(matching: .any).matching(identifier: "pane-title").firstMatch
    expectation(for: NSPredicate(format: "label CONTAINS %@", text), evaluatedWith: title)
    waitForExpectations(timeout: 5)
    return title.label.contains(text)
  }

  @MainActor
  private func attach(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  private func waitForOrientation(_ app: XCUIApplication, wide: Bool) {
    expectation(
      for: NSPredicate { _, _ in wide ? app.frame.width > app.frame.height : app.frame.height > app.frame.width },
      evaluatedWith: nil)
    waitForExpectations(timeout: 10)
  }

  // MARK: - Screen (text-v1)

  @MainActor
  func testHostBoundariesDisableOnlyTheReachedDirection() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-scroll-boundary-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let scrollUp = app.buttons["mirror-scroll-up"]
    let scrollDown = app.buttons["mirror-scroll-down"]
    XCTAssertTrue(scrollUp.waitForExistence(timeout: 10))
    func page(_ number: Int) -> XCUIElement {
      app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page \(number)\n")).firstMatch
    }
    XCTAssertTrue(scrollUp.isEnabled)
    XCTAssertFalse(scrollDown.isEnabled)
    // The buttons float over the lower reader, above Latest; the top keeps only the title bar.
    XCTAssertGreaterThan(scrollUp.frame.minY, app.frame.midY)
    XCTAssertLessThan(scrollUp.frame.maxY, scrollDown.frame.minY)
    scrollUp.tap()
    XCTAssertTrue(page(-1).waitForExistence(timeout: 5))
    XCTAssertTrue(scrollUp.isEnabled && scrollDown.isEnabled)
    scrollUp.tap()
    XCTAssertTrue(page(-2).waitForExistence(timeout: 5))
    XCTAssertFalse(scrollUp.isEnabled)
    XCTAssertTrue(scrollDown.isEnabled)
    attach("Scroll buttons at Host scroll boundary")
    scrollDown.tap()
    XCTAssertTrue(page(-1).waitForExistence(timeout: 5))
    XCTAssertTrue(scrollUp.isEnabled && scrollDown.isEnabled)
    scrollDown.tap()
    XCTAssertTrue(page(0).waitForExistence(timeout: 5))
    XCTAssertTrue(scrollUp.isEnabled)
    XCTAssertFalse(scrollDown.isEnabled)
    tapPaneAction(app, "History")
    XCTAssertTrue(app.buttons["Load Earlier 200 Lines"].waitForExistence(timeout: 5))
    XCTAssertFalse(scrollUp.exists)
    tapPaneAction(app, "Live Output")
    XCTAssertTrue(scrollUp.waitForExistence(timeout: 5))
    XCTAssertTrue(scrollUp.isEnabled)
    XCTAssertFalse(scrollDown.isEnabled)
  }

  @MainActor
  func testOldHostShowsNoScrollButtonsAndKeepsTheLocalReader() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-no-scroll-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let text = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page 0\n")).firstMatch
    XCTAssertTrue(text.waitForExistence(timeout: 10))
    // A Host without remote scrolling gets no buttons, rather than buttons that never work.
    XCTAssertFalse(app.buttons["mirror-scroll-up"].exists)
    XCTAssertFalse(app.buttons["mirror-scroll-down"].exists)
    app.scrollViews["mirror-live-scroll"].swipeDown()
    app.scrollViews["mirror-live-scroll"].swipeUp()
    XCTAssertTrue(text.exists)
    // The short screen fits, so its end stays in view and there is nothing to return to.
    XCTAssertFalse(app.buttons["mirror-latest"].exists)
  }

  /// The reader follows the newest output while its end is in view. Latest shows only after
  /// scrolling away, not for a drag down at the end, and a tap returns to the end.
  @MainActor
  func testTerminalLatestShowsOnlyAwayFromTheEnd() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-scroll-long-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let reading = app.scrollViews["mirror-live-scroll"]
    let latest = app.buttons["mirror-latest"]
    XCTAssertTrue(reading.waitForExistence(timeout: 10))
    XCTAssertFalse(latest.exists)
    reading.swipeUp()
    XCTAssertFalse(latest.waitForExistence(timeout: 2))
    reading.swipeDown(velocity: .fast)
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    attach("Terminal away from the end")
    latest.tap()
    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: latest)
    waitForExpectations(timeout: 5)
  }

  @MainActor
  func testSelectingTextDoesNotScrollTheHost() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-scroll-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let text = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page 0\n")).firstMatch
    XCTAssertTrue(text.waitForExistence(timeout: 10))
    let start = text.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.25))
    start.press(forDuration: 1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 140)))
    XCTAssertTrue(text.exists)
    XCTAssertTrue(
      app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch.exists)
    XCTAssertFalse(
      app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page -1\n")).firstMatch.exists)
    attach("Text selection leaves Host scroll unchanged")
  }

  @MainActor
  func testRemoteScrollAlwaysRevealsTheTopWhileInteriorDragStaysLocal() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-scroll-long-fixture",
    ]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let scrollUp = app.buttons["mirror-scroll-up"]
    let reading = app.scrollViews["mirror-live-scroll"]
    XCTAssertTrue(scrollUp.waitForExistence(timeout: 10))
    scrollUp.tap()
    let earlier = app.staticTexts["Remote -1 marker 1"]
    expectation(
      for: NSPredicate { _, _ in
        earlier.exists && earlier.isHittable && earlier.frame.minY >= reading.frame.minY
          && earlier.frame.maxY <= reading.frame.maxY
      }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
    reading.swipeUp()
    let sameScreen = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote -1 marker "))
    XCTAssertTrue(sameScreen.allElementsBoundByIndex.contains { $0.isHittable })
    app.buttons["mirror-scroll-down"].tap()
    let later = app.staticTexts["Remote 0 marker 1"]
    expectation(
      for: NSPredicate { _, _ in
        later.exists && later.isHittable && later.frame.minY >= reading.frame.minY
          && later.frame.maxY <= reading.frame.maxY
      }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
  }

  @MainActor
  func testRemoteScrollShowsLoadingAndKeepsHistoryIndependent() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-scroll-hold-fixture",
    ]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let scrollUp = app.buttons["mirror-scroll-up"]
    let scrollDown = app.buttons["mirror-scroll-down"]
    let progress = app.descendants(matching: .any).matching(identifier: "mirror-scroll-progress").firstMatch
    XCTAssertTrue(scrollUp.waitForExistence(timeout: 10))
    scrollUp.tap()
    XCTAssertTrue(progress.waitForExistence(timeout: 5))
    XCTAssertFalse(scrollUp.isEnabled)
    XCTAssertFalse(scrollDown.isEnabled)
    attach("Remote scroll loading")
    releaseHeldScrolls()
    let olderPage = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page -1\n")).firstMatch
    XCTAssertTrue(olderPage.waitForExistence(timeout: 8))
    XCTAssertFalse(progress.exists)
    scrollDown.tap()
    XCTAssertTrue(progress.waitForExistence(timeout: 5))
    tapPaneAction(app, "History")
    XCTAssertTrue(app.staticTexts["Loaded lines 202–401"].waitForExistence(timeout: 5))
    XCTAssertFalse(scrollUp.exists)
    // Host confirms the downward scroll while History is open.
    releaseHeldScrolls()
    app.buttons["Load Earlier 200 Lines"].tap()
    XCTAssertTrue(app.staticTexts["Loaded lines 2–401"].waitForExistence(timeout: 5))
    tapPaneAction(app, "Live Output")
    let latestPage = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page 0\n")).firstMatch
    XCTAssertTrue(latestPage.waitForExistence(timeout: 8))
    XCTAssertTrue(scrollUp.isEnabled)
    XCTAssertTrue(scrollDown.isEnabled)
  }

  @MainActor
  func testRemoteScrollButtonsLeaveLocalGesturesAndHistoryUnchanged() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-scroll-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let scrollUp = app.buttons["mirror-scroll-up"]
    let down = app.buttons["mirror-scroll-down"]
    XCTAssertTrue(scrollUp.waitForExistence(timeout: 10))
    XCTAssertTrue(scrollUp.isEnabled)
    func page(_ number: Int) -> XCUIElement {
      app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remote page \(number)\n")).firstMatch
    }
    scrollUp.tap()
    XCTAssertTrue(page(-1).waitForExistence(timeout: 5))
    down.tap()
    XCTAssertTrue(page(0).waitForExistence(timeout: 5))
    XCTAssertGreaterThan(scrollUp.frame.minY, app.frame.midY)
    let reading = app.scrollViews["mirror-live-scroll"]
    reading.swipeDown()
    XCTAssertTrue(page(0).exists)
    reading.swipeUp()
    XCTAssertTrue(page(0).exists)
    attach("Remote scroll controls")
    tapPaneAction(app, "History")
    XCTAssertTrue(app.buttons["Load Earlier 200 Lines"].waitForExistence(timeout: 5))
    XCTAssertFalse(scrollUp.exists)
    XCTAssertFalse(down.exists)
    app.buttons["Load Earlier 200 Lines"].tap()
    XCTAssertTrue(app.staticTexts["Loaded lines 2–401"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testLargeFrozenTableShowsRowsAndScrolls() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-large-table-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    XCTAssertTrue(app.buttons["Expand"].waitForExistence(timeout: 10))
    app.buttons["Expand"].tap()
    XCTAssertTrue(app.navigationBars["Frozen detail"].waitForExistence(timeout: 5))
    let detail = app.scrollViews["mirror-frozen-table"]
    XCTAssertTrue(detail.waitForExistence(timeout: 5))
    let first = detail.staticTexts["Row 0"]
    XCTAssertTrue(first.waitForExistence(timeout: 5))
    XCTAssertTrue(first.isHittable)
    detail.swipeUp()
    let rows = detail.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Row "))
    XCTAssertTrue(
      rows.allElementsBoundByIndex.contains { row in
        let index = Int(row.label.dropFirst(4)) ?? -1
        return index > 10 && row.frame.minY > detail.frame.minY
          && row.frame.maxY < detail.frame.maxY && row.isHittable
      })
    attach("Large frozen table after scrolling")
    app.buttons["Done"].tap()
    XCTAssertTrue(app.buttons["mirror-scroll-up"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testReadingHistoryDetails() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    XCTAssertTrue(app.buttons["Expand"].firstMatch.waitForExistence(timeout: 10))
    attach("Fixture live reading")
    app.buttons["Expand"].firstMatch.tap()
    XCTAssertTrue(app.buttons["Copy"].waitForExistence(timeout: 5))
    attach("Fixture frozen code detail")
    app.buttons["Done"].tap()
    tapPaneAction(app, "History")
    XCTAssertTrue(app.staticTexts["Loaded lines 202–401"].waitForExistence(timeout: 5))
    app.buttons["Load Earlier 200 Lines"].tap()
    XCTAssertTrue(app.staticTexts["Loaded lines 2–401"].waitForExistence(timeout: 5))
    attach("Fixture history paging")
    tapPaneAction(app, "Live Output")
    XCTAssertTrue(app.buttons["Expand"].firstMatch.waitForExistence(timeout: 5))
  }

  // MARK: - Composer

  @MainActor
  func testComposerExpandsOnFocusAndCollapsesWithoutLosingDraft() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input")
      .firstMatch
    XCTAssertTrue(input.waitForExistence(timeout: 10))
    let collapsedHeight = input.frame.height
    input.tap()
    input.typeText("First line\nSecond line\nThird line")
    XCTAssertGreaterThan(input.frame.height, collapsedHeight)
    app.buttons["mirror-dismiss-keyboard"].tap()
    expectation(
      for: NSPredicate { _, _ in input.frame.height <= collapsedHeight + 2 }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
    input.tap()
    XCTAssertTrue(app.buttons["Send"].isEnabled)
    app.buttons["Send"].tap()
    // A delivered message clears the draft; the composer shows no note for a plain success (089 S2).
    expectation(for: NSPredicate(format: "enabled == false"), evaluatedWith: app.buttons["Send"])
    waitForExpectations(timeout: 5)
    XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch.exists)
  }

  /// Send grows with Dynamic Type; the text must end before it (089 S2-R3). Hide Keyboard floats
  /// above the field, away from Send and Stop.
  @MainActor
  func testComposerTextStaysClearOfItsButtonsAtAccessibilitySizes() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--mirror-ui-fixture", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
    ]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    XCTAssertTrue(input.waitForExistence(timeout: 10))
    input.tap()
    let dismiss = app.buttons["mirror-dismiss-keyboard"]
    XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
    input.typeText("git log --oneline --graph --decorate --all")
    attach("Composer at accessibility size")
    XCTAssertLessThanOrEqual(input.frame.maxX, app.buttons["mirror-send"].frame.minX + 0.5)
    XCTAssertLessThanOrEqual(dismiss.frame.maxY, input.frame.minY)
  }

  @MainActor
  func testMultilineDraftRequiresExplicitSend() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input")
      .firstMatch
    XCTAssertTrue(input.waitForExistence(timeout: 10))
    input.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap()
    XCTAssertTrue(app.buttons["mirror-dismiss-keyboard"].waitForExistence(timeout: 5))
    input.typeText("First line\nSecond line")
    XCTAssertTrue(app.buttons["Send"].isEnabled)
    app.buttons["Send"].tap()
    expectation(for: NSPredicate(format: "enabled == false"), evaluatedWith: app.buttons["Send"])
    waitForExpectations(timeout: 5)
  }

  // MARK: - Conversation (conversation-v1)

  /// Claude Code's visible thinking reads like a reply between the steps, in secondary type.
  @MainActor
  func testVisibleThinkingShowsAsItsOwnRow() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let thought = app.descendants(matching: .any).matching(identifier: "conversation-thought").firstMatch
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
    for _ in 0..<12 where !(thought.exists && thought.isHittable) {
      app.swipeDown()
    }
    XCTAssertTrue(thought.exists)
    XCTAssertTrue(thought.label.contains("iOS decoder") || app.staticTexts.containing(
      NSPredicate(format: "label CONTAINS 'iOS decoder'")).firstMatch.exists)
    attach("Visible thinking between steps")
  }

  @MainActor
  func testConversationFixtureRendersTheChatAndSwitchesToTheScreen() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
    let steps = app.descendants(matching: .any).matching(identifier: "conversation-steps").firstMatch
    XCTAssertTrue(steps.waitForExistence(timeout: 5))
    XCTAssertTrue(paneTitle(app, contains: "Idle"))
    attach("Claude conversation, latest")
    segment(app, "Screen").tap()
    XCTAssertTrue(app.buttons["mirror-scroll-up"].waitForExistence(timeout: 5))
    XCTAssertFalse(assistant.exists)
    attach("Same pane as the terminal screen")
    segment(app, "Chat").tap()
    XCTAssertTrue(assistant.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["mirror-scroll-up"].exists)
  }

  /// The chat opens at its end, also when the snapshot arrives late and in batches.
  @MainActor
  func testChatOpensAtTheEndWithoutTheLatestButton() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude", "--mirror-ui-slow-snapshot"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let last = lastChatEntry(app)
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: last)
    waitForExpectations(timeout: 5)
    XCTAssertFalse(app.buttons["conversation-latest"].exists)
    attach("Chat opened at its end")
  }

  /// Latest shows only away from the end: not for a drag down at the end, and a tap reaches it.
  @MainActor
  func testLatestButtonShowsOnlyAwayFromTheEnd() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let last = lastChatEntry(app)
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    let scroll = app.descendants(matching: .any).matching(identifier: "conversation-scroll").firstMatch
    let latest = app.buttons["conversation-latest"]
    scroll.swipeUp()
    XCTAssertFalse(latest.waitForExistence(timeout: 2))
    scroll.swipeDown(velocity: .fast)
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    attach("Away from the end")
    latest.tap()
    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: latest)
    waitForExpectations(timeout: 5)
    XCTAssertTrue(last.isHittable)
  }

  /// Hide Keyboard and Latest float in one row above the field, with the same size: Hide Keyboard
  /// at its leading edge, Latest at its trailing edge.
  @MainActor
  func testHideKeyboardAndLatestShareOneRowAboveTheField() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let last = lastChatEntry(app)
    XCTAssertTrue(last.waitForExistence(timeout: 10))
    let scroll = app.descendants(matching: .any).matching(identifier: "conversation-scroll").firstMatch
    let latest = app.buttons["conversation-latest"]
    scroll.swipeDown(velocity: .fast)
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    input.tap()
    let dismiss = app.buttons["mirror-dismiss-keyboard"]
    XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
    // Let the keyboard and the row settle before measuring.
    expectation(
      for: NSPredicate { _, _ in abs(dismiss.frame.midY - latest.frame.midY) < 2 }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
    attach("Hide Keyboard and Latest")
    XCTAssertLessThan(dismiss.frame.maxX, latest.frame.minX)
    XCTAssertEqual(dismiss.frame.size.width, latest.frame.size.width, accuracy: 0.5)
    XCTAssertEqual(dismiss.frame.size.height, latest.frame.size.height, accuracy: 0.5)
    XCTAssertLessThan(abs(dismiss.frame.minX - input.frame.minX), 24)
    // The text view ends before Send; Send marks the field's trailing edge.
    XCTAssertLessThan(abs(latest.frame.maxX - app.buttons["mirror-send"].frame.maxX), 24)
    XCTAssertLessThanOrEqual(latest.frame.maxY, input.frame.minY)
    dismiss.tap()
    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: dismiss)
    waitForExpectations(timeout: 5)
    XCTAssertTrue(latest.exists)
  }

  /// A refused message explains why above the field, on its own background, not over the chat.
  @MainActor
  func testRefusedMessageExplainsAboveTheField() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude", "--mirror-ui-refuse-input"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    XCTAssertTrue(input.waitForExistence(timeout: 10))
    input.tap()
    input.typeText("Run the tests again")
    app.buttons["mirror-send"].tap()
    let note = app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch
    XCTAssertTrue(note.waitForExistence(timeout: 5))
    XCTAssertTrue(note.label.contains("existing draft"))
    XCTAssertLessThanOrEqual(note.frame.maxY, input.frame.minY)
    attach("Refused message")
  }

  /// A draft in the Mac's input box turns the refusal into a decision: the card shows the draft
  /// and Replace sends the message with the draft stashed on the Mac (docs-ai 090).
  @MainActor
  func testDraftOnTheMacOffersReplaceAndBringHere() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude", "--mirror-ui-refuse-input-draft"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    XCTAssertTrue(input.waitForExistence(timeout: 10))
    input.tap()
    input.typeText("Run the tests again")
    app.buttons["mirror-send"].tap()
    let card = app.descendants(matching: .any).matching(identifier: "composer-draft-card").firstMatch
    XCTAssertTrue(card.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["composer-draft-text"].label.contains("review the tests"))
    XCTAssertTrue(app.buttons["mirror-bring-draft"].isEnabled)
    attach("Draft on the Mac")
    app.buttons["mirror-replace-draft"].tap()
    let note = app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch
    XCTAssertTrue(note.waitForExistence(timeout: 5))
    XCTAssertTrue(note.label.contains("stashed"))
    XCTAssertFalse(card.exists)
    attach("Replaced and sent")
  }

  /// A message in flight turns Send into a spinner and adds nothing above the field, so the chat
  /// does not jump for each message.
  @MainActor
  func testMessageInFlightKeepsTheLayout() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude", "--mirror-ui-hold-input"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    XCTAssertTrue(input.waitForExistence(timeout: 10))
    input.tap()
    input.typeText("Run the tests again")
    let send = app.buttons["mirror-send"]
    send.tap()
    expectation(for: NSPredicate(format: "label == %@", "Sending"), evaluatedWith: send)
    waitForExpectations(timeout: 5)
    XCTAssertFalse(send.isEnabled)
    XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch.exists)
    XCTAssertFalse(app.buttons["Check Receipt"].exists)
    attach("Message in flight")
  }

  /// On a wide screen the chat keeps a readable column, and the composer lines up with it.
  @MainActor
  func testChatKeepsAReadableColumnOnIPad() throws {
    try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Wide screens only")
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
    XCTAssertLessThanOrEqual(assistant.frame.width, 721)
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    XCTAssertLessThanOrEqual(input.frame.width, 729)
    // The field leaves room for Send on its right, so check its left edge against the column.
    XCTAssertGreaterThanOrEqual(input.frame.minX, (app.frame.width - 728) / 2)
    attach("Readable chat column")
    XCUIDevice.shared.orientation = .portrait
  }

  /// The recap note that ends the Claude fixture.
  @MainActor
  private func lastChatEntry(_ app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'disable recaps'")).firstMatch
  }

  @MainActor
  func testOMPChatReplay() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "omp"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "The CRLF test now passes."))
    XCTAssertTrue(reply.firstMatch.waitForExistence(timeout: 10))
    XCTAssertTrue(paneTitle(app, contains: "Oh My Pi"))
    XCTAssertTrue(paneTitle(app, contains: "Idle"))
    let steps = app.descendants(matching: .any).matching(identifier: "conversation-steps").firstMatch
    XCTAssertTrue(steps.waitForExistence(timeout: 5))
    steps.tap()
    let calls = app.descendants(matching: .any).matching(identifier: "conversation-tool")
    let failed = calls.matching(NSPredicate(format: "label CONTAINS %@", "swift test")).firstMatch
    XCTAssertTrue(failed.waitForExistence(timeout: 5))
    failed.tap()
    XCTAssertTrue(app.staticTexts["Expected 1 line, got 2."].waitForExistence(timeout: 5))
    attach("OMP failed command")
    app.buttons["Done"].tap()
    let edit = calls.matching(NSPredicate(format: "label CONTAINS %@", "Parser.swift")).element(boundBy: 1)
    XCTAssertTrue(edit.waitForExistence(timeout: 5))
    edit.tap()
    let diff = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "+return stripCR(line)"))
    XCTAssertTrue(diff.firstMatch.waitForExistence(timeout: 5))
    app.buttons["Done"].tap()
    segment(app, "Screen").tap()
    XCTAssertTrue(app.buttons["mirror-scroll-up"].waitForExistence(timeout: 5))
    segment(app, "Chat").tap()
    XCTAssertTrue(reply.firstMatch.waitForExistence(timeout: 5))
    XCTAssertEqual(reply.count, 1)
  }

  @MainActor
  func testCodexConversationFixtureRendersTools() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "codex"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
    XCTAssertTrue(paneTitle(app, contains: "Idle"))
    attach("Codex conversation, latest")
    app.descendants(matching: .any).matching(identifier: "conversation-scroll").firstMatch.swipeDown()
    // Tool calls fold into steps rows; a row opens to one line per call, a line to its details.
    let steps = app.descendants(matching: .any).matching(identifier: "conversation-steps").firstMatch
    XCTAssertTrue(steps.waitForExistence(timeout: 5))
    steps.tap()
    let tool = app.descendants(matching: .any).matching(identifier: "conversation-tool").firstMatch
    XCTAssertTrue(tool.waitForExistence(timeout: 5))
    attach("Codex tool calls unfolded")
    tool.tap()
    XCTAssertTrue(app.staticTexts["Command"].waitForExistence(timeout: 5))
    attach("Codex tool call details")
  }

  @MainActor
  func testModeSwitchRestoresTheScreenReadingPosition() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude", "--mirror-ui-multiple-fixtures"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
    segment(app, "Screen").tap()
    let reading = app.scrollViews["mirror-live-scroll"]
    XCTAssertTrue(reading.waitForExistence(timeout: 10))
    reading.swipeDown()
    let rows = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Live marker "))
    guard
      let anchor = rows.allElementsBoundByIndex.first(where: {
        $0.frame.minY > reading.frame.minY + 20
          && $0.frame.maxY < reading.frame.maxY && $0.isHittable
      })
    else {
      XCTFail("No visible live anchor")
      return
    }
    let label = anchor.label
    let y = anchor.frame.minY
    segment(app, "Chat").tap()
    XCTAssertTrue(assistant.waitForExistence(timeout: 5))
    segment(app, "Screen").tap()
    let restored = app.staticTexts[label]
    expectation(
      for: NSPredicate { _, _ in
        restored.exists && restored.isHittable && abs(restored.frame.minY - y) < 12
      }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
  }

  // MARK: - Hosts and panes

  @MainActor
  func testHostsFlowOpensAPaneFromTheRoster() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-conversation-fixture", "claude"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    // The app opens on the agents of the only Host (docs-ai 089).
    let pane = app.descendants(matching: .any).matching(identifier: "pane-0F1C2D3E-4A5B-6C7D-8E9F-A0B1C2D3E4F5")
      .firstMatch
    XCTAssertTrue(pane.waitForExistence(timeout: 10))
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings-menu").firstMatch.exists)
    attach("Agents of one Host")
    pane.tap()
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "pane-mode").firstMatch.exists)
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(pane.waitForExistence(timeout: 5))
  }

  @MainActor
  func testLaunchSheetKeepsTheRosterUntilDismissal() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture"]
    app.launch()
    let launch = app.buttons["new-agent-pane"]
    XCTAssertTrue(launch.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: launch)
    waitForExpectations(timeout: 10)
    launch.tap()
    let create = app.buttons["create-and-mirror"]
    XCTAssertTrue(create.waitForExistence(timeout: 15))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 15)
    app.buttons["Cancel"].tap()
    XCTAssertFalse(create.waitForExistence(timeout: 2))
    XCTAssertTrue(launch.waitForExistence(timeout: 5))
  }

  @MainActor
  func testStructuredAgentLaunchForm() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-launch-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let create = app.buttons["create-and-mirror"]
    XCTAssertTrue(create.waitForExistence(timeout: 15))
    XCTAssertTrue(app.staticTexts["Uses the Host Profile’s model, permissions and launch settings."].exists)
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 15)
    attach("Structured launch form")
    create.tap()
    XCTAssertTrue(app.staticTexts["created-mirror"].waitForExistence(timeout: 5))
  }

  /// Add Profile from New Session (docs-ai 099): the sheet first asks what the Profile
  /// starts from. After the save the new Profile is the selection, and the typed message is
  /// still there.
  @MainActor
  func testNewProfileFromNewSessionIsSelectedAndKeepsTheMessage() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-launch-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let create = app.buttons["create-and-mirror"]
    XCTAssertTrue(create.waitForExistence(timeout: 15))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 15)
    let prompt = app.descendants(matching: .any).matching(identifier: "launch-prompt").firstMatch
    prompt.tap()
    prompt.typeText("Update the README.")
    app.buttons["launch-prompt-done"].tap()

    app.descendants(matching: .any).matching(identifier: "launch-profile").firstMatch.tap()
    // A menu item is found by its title; menus do not pass identifiers on.
    let newProfile = app.buttons["Add Profile…"]
    XCTAssertTrue(newProfile.waitForExistence(timeout: 5))
    attach("Profile menu with Add Profile and Edit")
    newProfile.tap()

    // The first step: an agent of the Mac, or a Profile to copy. Nothing is saved yet.
    let copy = app.buttons["profile-editor-copy-fixture-profile"]
    XCTAssertTrue(copy.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["profile-editor-choose-claude"].exists)
    XCTAssertFalse(app.buttons["profile-editor-save"].exists)
    attach("Add Profile: choose an agent or a copy")
    copy.tap()

    let save = app.buttons["profile-editor-save"]
    XCTAssertTrue(save.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: save)
    waitForExpectations(timeout: 10)
    let name = app.textFields["profile-editor-name"]
    XCTAssertEqual(name.value as? String, "Codex Copy")
    attach("Add Profile sheet")
    save.tap()

    XCTAssertFalse(save.waitForExistence(timeout: 3))
    let profile = app.descendants(matching: .any).matching(identifier: "launch-profile").firstMatch
    expectation(for: NSPredicate(format: "label CONTAINS 'Codex Copy'"), evaluatedWith: profile)
    waitForExpectations(timeout: 10)
    XCTAssertEqual(prompt.value as? String, "Update the README.")
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 10)
    attach("New Session with the new Profile selected")
  }

  /// Add Project (docs-ai 099 D2): a suggested repository is added from New Session, selected,
  /// and the typed message stays.
  @MainActor
  func testAddProjectFromNewSessionIsSelectedAndKeepsTheMessage() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-launch-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let create = app.buttons["create-and-mirror"]
    XCTAssertTrue(create.waitForExistence(timeout: 15))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 15)
    let prompt = app.descendants(matching: .any).matching(identifier: "launch-prompt").firstMatch
    prompt.tap()
    prompt.typeText("Fix the flaky test.")
    app.buttons["launch-prompt-done"].tap()

    app.descendants(matching: .any).matching(identifier: "launch-project").firstMatch.tap()
    // A menu item is found by its title; menus do not pass identifiers on.
    let addProject = app.buttons["Add Project…"]
    XCTAssertTrue(addProject.waitForExistence(timeout: 5))
    attach("Project menu with Add Project")
    addProject.tap()

    let suggestion = app.buttons["add-project-suggestion-Kingfisher"]
    XCTAssertTrue(suggestion.waitForExistence(timeout: 10))
    attach("Suggested projects")

    // Browse starts at the home folder. The Mac tries a protected folder when it is opened:
    // one that macOS denies stays closed and says why, one that it allows opens.
    app.buttons["add-project-browse"].tap()
    let documents = app.buttons["add-project-protected-Documents"]
    XCTAssertTrue(documents.waitForExistence(timeout: 10))
    XCTAssertTrue(app.textFields["add-project-path"].exists)
    attach("Browse the home folder")
    documents.tap()
    let denied = app.alerts["macOS Does Not Allow This Folder"]
    XCTAssertTrue(denied.waitForExistence(timeout: 10))
    attach("A protected folder that macOS denies")
    // The alert reports its button twice (the button and its label).
    denied.buttons["OK"].firstMatch.tap()
    XCTAssertTrue(app.navigationBars["Home"].waitForExistence(timeout: 5))
    app.buttons["add-project-protected-Desktop"].tap()
    XCTAssertTrue(app.navigationBars["Desktop"].waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["Sketches"].exists)
    attach("A protected folder that macOS allows")
    // The back buttons of the sheet, before "Use Folder".
    app.navigationBars["Desktop"].buttons.element(boundBy: 0).tap()
    app.navigationBars["Home"].buttons.element(boundBy: 0).tap()

    XCTAssertTrue(suggestion.waitForExistence(timeout: 10))
    suggestion.tap()

    let add = app.buttons["add-project-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: add)
    waitForExpectations(timeout: 10)
    XCTAssertTrue(app.staticTexts["/Projects/Kingfisher"].exists)
    attach("Confirm the project")
    add.tap()

    XCTAssertTrue(add.waitForNonExistence(timeout: 10))
    let project = app.descendants(matching: .any).matching(identifier: "launch-project").firstMatch
    expectation(for: NSPredicate(format: "label CONTAINS 'Kingfisher'"), evaluatedWith: project)
    waitForExpectations(timeout: 10)
    XCTAssertEqual(prompt.value as? String, "Fix the flaky test.")
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 10)
    attach("New Session with the new project selected")
  }

  /// Settings (docs-ai 098): the gear menu opens one sheet with Hosts, Notifications and About.
  @MainActor
  func testSettingsMenuOpensHostsNotificationsAndAbout() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let menu = app.descendants(matching: .any).matching(identifier: "settings-menu").firstMatch
    XCTAssertTrue(menu.waitForExistence(timeout: 10))
    menu.tap()
    XCTAssertTrue(app.buttons["Add Host…"].waitForExistence(timeout: 5))
    attach("Settings menu")
    app.buttons["Settings…"].tap()
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "host-127.0.0.1:7880").firstMatch
      .waitForExistence(timeout: 5))
    XCTAssertTrue(app.switches["push-enabled"].exists)
    let privacy = app.descendants(matching: .any).matching(identifier: "settings-privacy").firstMatch
    if !privacy.exists { app.swipeUp() }
    XCTAssertTrue(privacy.waitForExistence(timeout: 5))
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings-terms").firstMatch.exists)
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings-version").firstMatch.exists)
    // The MIT notice ships in the bundle; Settings has no row for it.
    XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "settings-license").firstMatch.exists)
    attach("Settings")
    app.buttons["settings-done"].tap()
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
  }

  /// Settings → Agent Profiles → a Mac (docs-ai 099): the Profiles of the Mac, and one tap
  /// that adds a Profile for an installed agent that has none.
  @MainActor
  func testSettingsListsTheProfilesOfAMacAndAddsOne() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let menu = app.descendants(matching: .any).matching(identifier: "settings-menu").firstMatch
    XCTAssertTrue(menu.waitForExistence(timeout: 10))
    menu.tap()
    app.buttons["Settings…"].tap()
    let link = app.descendants(matching: .any).matching(identifier: "host-profiles").firstMatch
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    attach("Settings with Agent Profiles")
    link.tap()

    let add = app.buttons["host-add-profile"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["Codex"].exists)
    attach("Agent Profiles of a Mac")

    // Cancel in the sheet leaves the Mac as it was.
    add.tap()
    let claude = app.buttons["profile-editor-choose-claude"]
    XCTAssertTrue(claude.waitForExistence(timeout: 10))
    attach("Add Profile: choose an agent")
    app.buttons["profile-editor-cancel"].tap()
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["Claude Code"].exists)

    add.tap()
    XCTAssertTrue(claude.waitForExistence(timeout: 10))
    claude.tap()
    let save = app.buttons["profile-editor-save"]
    XCTAssertTrue(save.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: save)
    waitForExpectations(timeout: 10)
    attach("Add Profile: the new Profile before the save")
    save.tap()

    XCTAssertTrue(app.staticTexts["Claude Code"].waitForExistence(timeout: 10))
    attach("After Add Profile")
  }

  /// After pairing (docs-ai 099): a Mac with no pane and no Agent Profile shows the Profile
  /// step on the empty Agents screen. A failed read stays visible with a retry, and Add
  /// Profile makes the first one.
  @MainActor
  func testANewMacOffersTheFirstProfileOnTheEmptyAgentsScreen() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--mirror-ui-connection-fixture", "--mirror-ui-new-mac-fixture", "--mirror-ui-profiles-fail-first-fixture",
    ]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let retry = app.buttons["missing-profile-retry"]
    XCTAssertTrue(retry.waitForExistence(timeout: 20))
    XCTAssertTrue(app.staticTexts["Failed to list Agent Profiles."].exists)
    attach("First steps after a failed read")
    // The fixture Mac fails its `profiles` reads for the first 8 seconds after launch.
    Thread.sleep(forTimeInterval: 9)
    retry.tap()

    let add = app.buttons["host-add-profile"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["missing-profile-step"].exists)
    attach("First steps on a Mac without a Profile")
    add.tap()
    let claude = app.buttons["profile-editor-choose-claude"]
    XCTAssertTrue(claude.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["profile-editor-choose-codex"].exists)
    claude.tap()
    let save = app.buttons["profile-editor-save"]
    XCTAssertTrue(save.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: save)
    waitForExpectations(timeout: 10)
    save.tap()

    // The Mac has a Profile that can start a session now: the step goes away.
    XCTAssertTrue(add.waitForNonExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["missing-profile-step"].exists)
    attach("After the first Profile")
  }

  /// Settings → Projects → a Mac (docs-ai 099): the projects of the Mac, and the Add Project
  /// sheet of New Session.
  @MainActor
  func testSettingsListsTheProjectsOfAMacAndAddsOne() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let menu = app.descendants(matching: .any).matching(identifier: "settings-menu").firstMatch
    XCTAssertTrue(menu.waitForExistence(timeout: 10))
    menu.tap()
    app.buttons["Settings…"].tap()
    let link = app.descendants(matching: .any).matching(identifier: "host-projects").firstMatch
    XCTAssertTrue(link.waitForExistence(timeout: 10))
    attach("Settings with Projects")
    link.tap()

    let addProject = app.buttons["host-add-project"]
    XCTAssertTrue(addProject.waitForExistence(timeout: 10))
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "host-project-Prowl").firstMatch.exists)
    attach("Projects of a Mac")
    addProject.tap()

    let suggestion = app.buttons["add-project-suggestion-Kingfisher"]
    XCTAssertTrue(suggestion.waitForExistence(timeout: 10))
    suggestion.tap()
    let add = app.buttons["add-project-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: add)
    waitForExpectations(timeout: 10)
    add.tap()

    XCTAssertTrue(
      app.descendants(matching: .any).matching(identifier: "host-project-Kingfisher").firstMatch
        .waitForExistence(timeout: 10))
    attach("After Add Project")

    // A project that the Mac has: nothing is selected from here, so Confirm says that the
    // Mac has it and offers Done.
    addProject.tap()
    openPastedProject(app, path: "/Projects/Prowl")
    let done = app.buttons["add-project-add"]
    XCTAssertTrue(done.waitForExistence(timeout: 10))
    XCTAssertEqual(done.label, "Done")
    XCTAssertTrue(
      app.descendants(matching: .any).matching(identifier: "add-project-already-added").firstMatch.exists)
    attach("A project that the Mac has, from Settings")
    done.tap()
    XCTAssertTrue(done.waitForNonExistence(timeout: 10))
    XCTAssertTrue(addProject.waitForExistence(timeout: 5))
  }

  /// New Session keeps "Select" for a project that the Mac has: the project becomes its
  /// selection (docs-ai 099).
  @MainActor
  func testNewSessionSelectsAProjectThatTheMacHas() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-launch-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let project = app.descendants(matching: .any).matching(identifier: "launch-project").firstMatch
    XCTAssertTrue(project.waitForExistence(timeout: 15))
    project.tap()
    let addProject = app.buttons["Add Project…"]
    XCTAssertTrue(addProject.waitForExistence(timeout: 5))
    addProject.tap()
    openPastedProject(app, path: "/Projects/Prowl")
    let select = app.buttons["add-project-add"]
    XCTAssertTrue(select.waitForExistence(timeout: 10))
    XCTAssertEqual(select.label, "Select")
    XCTAssertFalse(
      app.descendants(matching: .any).matching(identifier: "add-project-already-added").firstMatch.exists)
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: select)
    waitForExpectations(timeout: 10)
    select.tap()
    XCTAssertTrue(select.waitForNonExistence(timeout: 10))
    expectation(for: NSPredicate(format: "label CONTAINS 'Prowl'"), evaluatedWith: project)
    waitForExpectations(timeout: 10)
  }

  /// From the first screen of Add Project: Browse, a typed path, Open.
  @MainActor
  private func openPastedProject(_ app: XCUIApplication, path: String) {
    let browse = app.buttons["add-project-browse"]
    XCTAssertTrue(browse.waitForExistence(timeout: 10))
    browse.tap()
    let field = app.textFields["add-project-path"]
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    field.tap()
    field.typeText(path)
    app.buttons["add-project-open-path"].tap()
  }

  /// After pairing (docs-ai 099): a Mac with no pane and no project shows the project step on
  /// the empty Agents screen, above the Profile step. A pasted path adds the first project.
  @MainActor
  func testANewMacOffersTheFirstProjectOnTheEmptyAgentsScreen() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-new-mac-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let addProject = app.buttons["missing-project-add"]
    XCTAssertTrue(addProject.waitForExistence(timeout: 20))
    XCTAssertTrue(app.staticTexts["missing-project-step"].exists)
    XCTAssertTrue(app.buttons["host-add-profile"].waitForExistence(timeout: 10))
    attach("First steps on a Mac without a project and a Profile")
    addProject.tap()

    // A Mac without a project has no folder to suggest from.
    XCTAssertTrue(
      app.descendants(matching: .any).matching(identifier: "add-project-no-suggestions").firstMatch
        .waitForExistence(timeout: 10))
    openPastedProject(app, path: "/Projects/Kingfisher")
    let add = app.buttons["add-project-add"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: add)
    waitForExpectations(timeout: 10)
    add.tap()

    // The Mac has a project now: the step goes away, and the Profile step stays.
    XCTAssertTrue(addProject.waitForNonExistence(timeout: 10))
    XCTAssertFalse(app.staticTexts["missing-project-step"].exists)
    XCTAssertTrue(app.buttons["host-add-profile"].exists)
    attach("After the first project")
  }

  /// The demo (docs-ai 098): onboarding offers it, it runs the real app on sample panes, and
  /// leaving it returns to onboarding with nothing paired.
  @MainActor
  func testDemoRunsTheAppWithoutAMacAndLeavesNothing() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-onboarding-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let tryDemo = app.buttons["try-demo"]
    XCTAssertTrue(tryDemo.waitForExistence(timeout: 10))
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "prowl-website").firstMatch.exists)
    attach("Onboarding with the demo")
    tryDemo.tap()

    let blocked = app.descendants(matching: .any).matching(identifier: "pane-D0000000-0000-0000-0000-000000000001")
      .firstMatch
    XCTAssertTrue(blocked.waitForExistence(timeout: 10))
    attach("Demo agents")
    blocked.tap()
    let allow = app.descendants(matching: .any).matching(identifier: "prompt-choice-1").firstMatch
    XCTAssertTrue(allow.waitForExistence(timeout: 10))
    attach("Demo permission prompt")
    allow.tap()
    let panel = app.descendants(matching: .any).matching(identifier: "prompt-panel").firstMatch
    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: panel)
    waitForExpectations(timeout: 15)
    XCTAssertTrue(
      app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The flaky failure is fixed."))
        .firstMatch.waitForExistence(timeout: 15))
    attach("Demo agent finished")
    app.navigationBars.buttons.element(boundBy: 0).tap()

    app.descendants(matching: .any).matching(identifier: "settings-menu").firstMatch.tap()
    let exit = app.buttons["demo-exit"]
    XCTAssertTrue(exit.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Add Host…"].exists)
    // The demo's Settings show About only: its Hosts and notifications are not real.
    app.buttons["Settings…"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any).matching(identifier: "settings-privacy").firstMatch.waitForExistence(timeout: 5))
    XCTAssertFalse(app.switches["push-enabled"].exists)
    app.buttons["settings-done"].tap()
    app.descendants(matching: .any).matching(identifier: "settings-menu").firstMatch.tap()
    XCTAssertTrue(exit.waitForExistence(timeout: 5))
    exit.tap()
    XCTAssertTrue(app.buttons["add-host"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["try-demo"].exists)
  }

  /// A new agent session without a first message opens in Chat, not on the terminal, and says
  /// how to start (docs-ai 089 follow-up). The demo Mac runs the real launch path.
  @MainActor
  func testAnAgentStartedWithoutAMessageOpensAnEmptyChat() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-onboarding-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let tryDemo = app.buttons["try-demo"]
    XCTAssertTrue(tryDemo.waitForExistence(timeout: 10))
    tryDemo.tap()

    let newSession = app.buttons["new-agent-pane"]
    XCTAssertTrue(newSession.waitForExistence(timeout: 10))
    newSession.tap()
    let create = app.buttons["create-and-mirror"]
    XCTAssertTrue(create.waitForExistence(timeout: 10))
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: create)
    waitForExpectations(timeout: 10)
    attach("New Session without a message")
    create.tap()

    let start = app.descendants(matching: .any).matching(identifier: "conversation-first-message").firstMatch
    XCTAssertTrue(start.waitForExistence(timeout: 10))
    // The mode button offers the terminal, so Chat is what shows.
    XCTAssertEqual(app.buttons["pane-mode"].label, "Terminal")
    XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "mirror-live-scroll").firstMatch.exists)
    attach("Empty Chat of a new session")

    // The first message goes from Chat, and the conversation replaces the empty state.
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    input.tap()
    input.typeText("Fix the flaky test.")
    let send = app.buttons["mirror-send"]
    expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: send)
    waitForExpectations(timeout: 5)
    send.tap()
    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: start)
    waitForExpectations(timeout: 10)
    XCTAssertTrue(app.staticTexts["Fix the flaky test."].waitForExistence(timeout: 10))
    attach("The first message in Chat")
  }

  /// Wider than tall, onboarding puts the title beside the steps and actions, and nothing is cut.
  @MainActor
  func testOnboardingSitsSideBySideWhenWide() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-onboarding-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    let title = app.staticTexts["onboarding-title"]
    let pair = app.buttons["add-host"]
    XCTAssertTrue(pair.waitForExistence(timeout: 10))
    expectation(for: NSPredicate { _, _ in title.frame.maxX < pair.frame.minX }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
    XCTAssertTrue(pair.isHittable)
    XCTAssertTrue(app.buttons["try-demo"].isHittable)
    attach("Onboarding side by side")
    XCUIDevice.shared.orientation = .portrait
    waitForOrientation(app, wide: false)
    expectation(for: NSPredicate { _, _ in title.frame.maxY < pair.frame.minY }, evaluatedWith: nil)
    waitForExpectations(timeout: 5)
  }

  @MainActor
  func testPairingCodeUsesTwoEditableHalves() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-onboarding-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    let add = app.buttons["add-host"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    add.tap()
    let first = app.textFields["pairing-code-first"]
    let second = app.textFields["pairing-code-second"]
    XCTAssertTrue(first.waitForExistence(timeout: 5))
    first.tap()
    first.typeText("k7mp")
    second.typeText("3x9r")
    XCTAssertEqual(first.value as? String, "K7MP")
    XCTAssertEqual((second.value as? String)?.uppercased(), "3X9R")
    first.tap()
    first.typeText(XCUIKeyboardKey.delete.rawValue + "n")
    XCTAssertEqual((first.value as? String)?.uppercased(), "K7MN")
    first.typeText(XCUIKeyboardKey.delete.rawValue + "q")
    XCTAssertEqual((first.value as? String)?.uppercased(), "K7MQ")
    XCTAssertEqual((second.value as? String)?.uppercased(), "3X9R")
    attach("Two-part pairing code")
    app.buttons["Cancel"].tap()
    XCTAssertTrue(add.waitForExistence(timeout: 5))
  }

  @MainActor
  func testAddHostFormRemainsUsableAcrossRotation() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-onboarding-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    let add = app.buttons["add-host"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    XCTAssertTrue(add.isHittable)
    add.tap()
    let address = app.textFields["host-address"]
    XCTAssertTrue(address.waitForExistence(timeout: 5))
    XCTAssertTrue(address.isHittable)
    attach("Landscape Add Host form")
    XCUIDevice.shared.orientation = .portrait
    waitForOrientation(app, wide: false)
    XCTAssertTrue(address.waitForExistence(timeout: 5))
    XCTAssertTrue(address.isHittable)
    attach("Portrait Add Host form")
    app.buttons["Cancel"].tap()
    XCTAssertTrue(add.waitForExistence(timeout: 5))
  }

  @MainActor
  func testAgentsScreenSummarizesStatesAndFoldsTerminals() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--mirror-ui-connection-fixture", "--mirror-ui-roster-fixture", "--mirror-ui-conversation-fixture", "claude",
    ]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let blocked = app.descendants(matching: .any).matching(identifier: "pane-A1000000-0000-0000-0000-000000000001")
      .firstMatch
    XCTAssertTrue(blocked.waitForExistence(timeout: 10))
    let summary = app.buttons["state-summary-blocked"]
    XCTAssertTrue(summary.exists)
    // VoiceOver reads which agent runs in a row, as the mark shows it.
    XCTAssertTrue(blocked.label.contains("Claude Code"), blocked.label)
    let shell = app.descendants(matching: .any).matching(identifier: "pane-A1000000-0000-0000-0000-000000000005")
      .firstMatch
    XCTAssertFalse(shell.exists)
    attach("Agents grouped like the Mac sidebar")
    app.descendants(matching: .any).matching(identifier: "terminals-toggle").firstMatch.tap()
    XCTAssertTrue(shell.waitForExistence(timeout: 5))
    summary.tap()
    let working = app.descendants(matching: .any).matching(identifier: "pane-A1000000-0000-0000-0000-000000000003")
      .firstMatch
    XCTAssertTrue(working.waitForNonExistence(timeout: 5))
    XCTAssertTrue(blocked.exists)
    attach("Only the blocked agents")
    blocked.tap()
    let assistant = app.descendants(matching: .any).matching(identifier: "conversation-assistant").firstMatch
    XCTAssertTrue(assistant.waitForExistence(timeout: 10))
  }

  /// A blocked agent whose prompt the Host did not read as a menu: Chat offers the terminal
  /// screen, where the key bar answers it.
  @MainActor
  func testBlockedChatWithoutAPromptPanelLeadsToTheTerminalKeys() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-conversation-fixture", "claude", "--mirror-ui-blocked-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let answer = app.buttons["pane-blocked-terminal"]
    XCTAssertTrue(answer.waitForExistence(timeout: 10))
    XCTAssertEqual(app.staticTexts["pane-blocked-text"].label, "Blocked · Waiting for a permission decision")
    attach("Blocked in Chat")
    answer.tap()
    XCTAssertTrue(app.buttons["key-enter"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["pane-blocked-text"].exists)
    XCTAssertFalse(answer.exists)
    attach("Blocked in Terminal")
  }

  @MainActor
  func testOnboardingLeadsToPairing() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-connection-fixture", "--mirror-ui-onboarding-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let add = app.buttons["add-host"]
    XCTAssertTrue(add.waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["Prowl Mirror"].exists)
    attach("Onboarding")
    add.tap()
    XCTAssertTrue(app.buttons["scan-pairing-qr"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testTerminalKeyBarPressesKeysOnTheHost() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let escape = app.buttons["key-esc"]
    XCTAssertTrue(escape.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["key-shift-tab"].exists)
    attach("Terminal key bar")
    escape.tap()
    app.buttons["key-up"].tap()
    let note = app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch
    XCTAssertFalse(note.waitForExistence(timeout: 2) && note.label.contains("typing"))
  }

  /// A refused key shows under the composer, where a refused Stop shows too (089 review S5-R2).
  @MainActor
  func testRefusedKeysExplainWhyInTheComposer() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-refuse-keys"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let escape = app.buttons["key-esc"]
    XCTAssertTrue(escape.waitForExistence(timeout: 10))
    escape.tap()
    let note = app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch
    XCTAssertTrue(note.waitForExistence(timeout: 5))
    XCTAssertEqual(note.label, "Someone is typing in this pane on the Mac.")
  }

  /// A working agent takes a message as typed on the Mac, so Send stays and no note says the
  /// message waits (089 S6).
  @MainActor
  func testAWorkingAgentTakesAMessage() {
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-working-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    XCTAssertTrue(app.buttons["mirror-stop"].waitForExistence(timeout: 10))
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    input.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
    XCTAssertTrue(app.buttons["mirror-dismiss-keyboard"].waitForExistence(timeout: 5))
    input.typeText("Also check the tests")
    let send = app.buttons["mirror-send"]
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    XCTAssertTrue(send.isEnabled)
    XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "composer-note").firstMatch.exists)
    attach("Message to a working agent")
    send.tap()
    // The Host confirmed the message, so the draft is cleared.
    expectation(
      for: NSPredicate(format: "NOT (value CONTAINS %@)", "Also check the tests"), evaluatedWith: input)
    waitForExpectations(timeout: 5)
  }

  /// A phone on its side gives the reader no spare height while composing: Latest waits until
  /// the keyboard is down, then returns to the end.
  @MainActor
  func testTerminalLatestHidesWhileComposingOnALandscapePhone() throws {
    try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Compact height only on iPhone")
    let app = XCUIApplication()
    app.launchArguments = ["--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-scroll-long-fixture"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let reading = app.scrollViews["mirror-live-scroll"]
    let latest = app.buttons["mirror-latest"]
    XCTAssertTrue(reading.waitForExistence(timeout: 10))
    reading.swipeDown(velocity: .fast)
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    XCUIDevice.shared.orientation = .landscapeLeft
    waitForOrientation(app, wide: true)
    let input = app.descendants(matching: .any).matching(identifier: "mirror-message-input").firstMatch
    input.tap()
    let dismiss = app.buttons["mirror-dismiss-keyboard"]
    XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
    XCTAssertFalse(latest.exists)
    attach("Landscape phone composing")
    dismiss.tap()
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    latest.tap()
    expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: latest)
    waitForExpectations(timeout: 5)
    XCUIDevice.shared.orientation = .portrait
  }

  /// A drag at the local end while a remote scroll is on its way must not turn following back
  /// on: the result shows the new screen's top with Latest, and History keeps that position.
  @MainActor
  func testLocalDragDuringRemoteScrollKeepsTheNewTop() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--mirror-ui-fixture", "--mirror-ui-scroll-fixture", "--mirror-ui-scroll-long-fixture",
      "--mirror-ui-scroll-hold-fixture",
    ]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let scrollUp = app.buttons["mirror-scroll-up"]
    let reading = app.scrollViews["mirror-live-scroll"]
    XCTAssertTrue(scrollUp.waitForExistence(timeout: 10))
    scrollUp.tap()
    XCTAssertTrue(
      app.descendants(matching: .any).matching(identifier: "mirror-scroll-progress").firstMatch
        .waitForExistence(timeout: 5))
    reading.swipeUp()
    releaseHeldScrolls()
    let top = app.staticTexts["Remote -1 marker 1"]
    expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: top)
    waitForExpectations(timeout: 8)
    XCTAssertTrue(app.buttons["mirror-latest"].waitForExistence(timeout: 5))
    tapPaneAction(app, "History")
    XCTAssertTrue(app.buttons["Load Earlier 200 Lines"].waitForExistence(timeout: 5))
    tapPaneAction(app, "Live Output")
    XCTAssertTrue(top.waitForExistence(timeout: 5))
    XCTAssertTrue(top.isHittable)
  }

  /// Makes the fixture Host confirm the scrolls that `--mirror-ui-scroll-hold-fixture` holds.
  /// The name matches `MirrorUIFixture.releaseScrollNotification`.
  private func releaseHeldScrolls() {
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(),
      CFNotificationName("com.onevcat.prowl.mirror.ui-fixture.release-scroll" as CFString), nil, nil,
      true)
  }
}
