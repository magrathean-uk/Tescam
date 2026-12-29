#if os(macOS)
import AppKit
import XCTest

/// The export controls people rely on are on screen and can be used, in a window with
/// room for all of them and in the smallest one, where some move behind a button or
/// into a menu. The window is given a size, because the app reopens at the last one.
final class WorkspaceControlsUITests: XCTestCase {
  override func setUpWithError() throws {
    continueAfterFailure = false
  }

  @MainActor
  func testAWideWindowShowsEveryControlAtOnce() throws {
    let app = try launchSample(window: CGSize(width: 1300, height: 820))

    XCTAssertFalse(app.descendants(matching: .any)["dock-details"].exists, "the details have room beside the timeline")
    try checkRangesAndTrim(in: app)

    XCTAssertFalse(app.descendants(matching: .any)["codec-menu"].exists)
    for (codec, other) in [("H.264", "H.265"), ("H.265", "H.264")] {
      use(app.radioButtons[codec])
      waitUntil("\(codec) is chosen") { text(app.radioButtons[codec]) == "1" && text(app.radioButtons[other]) == "0" }
    }
    checkSwitches(in: app)
    checkDemoCannotExport(in: app)
  }

  @MainActor
  func testTheSmallestWindowWithTheEventBrowserFoldsTheDetailsAndTheCodec() throws {
    let app = try launchSample(window: CGSize(width: 860, height: 600))
    // The browser closes by itself in a window this narrow, and can be opened again.
    app.typeKey("s", modifierFlags: [.command, .control])
    XCTAssertTrue(app.descendants(matching: .any)["event-browser"].waitForExistence(timeout: 5))

    XCTAssertTrue(app.descendants(matching: .any)["dock-details"].waitForExistence(timeout: 5), "the details are folded")
    try checkRangesAndTrim(in: app)

    XCTAssertFalse(app.radioButtons["H.264"].exists)
    let menu = app.descendants(matching: .any)["codec-menu"]
    for codec in ["H.264", "H.265"] {
      use(menu)
      use(app.menuItems[codec])
      waitUntil("\(codec) is chosen") { text(menu) == codec }
    }
    checkSwitches(in: app)
    checkDemoCannotExport(in: app)
  }

  // MARK: Checks

  /// Every range button selects all of the 30-second sample again. Where the details
  /// are folded, they are opened and closed for each.
  @MainActor
  private func checkRangesAndTrim(in app: XCUIApplication) throws {
    let elements = app.descendants(matching: .any)
    for identifier in ["trim-start-input", "trim-end-input"] {
      XCTAssertTrue(elements[identifier].waitForExistence(timeout: 5), identifier)
      XCTAssertTrue(elements[identifier].isEnabled, identifier)
    }
    let start = elements["timeline-start"], end = elements["timeline-end"]
    waitUntil("the whole sample is selected") { text(start) == "00:00:00" && text(end) == "00:00:30" }
    use(elements["step-forward-5"])
    for identifier in ["range-whole-timeline", "range-current-minute", "range-last-5m", "range-last-15m"] {
      use(elements["set-trim-start-at-playhead"])
      waitUntil("the range starts at the playhead") { text(start) == "00:00:05" }

      let details = elements["dock-details"]
      let isFolded = details.exists
      if isFolded {
        use(details)
        XCTAssertTrue(app.popovers.firstMatch.waitForExistence(timeout: 5))
      }
      use(elements[identifier])
      if isFolded {
        app.typeKey(.escape, modifierFlags: [])
        waitUntil("the details are closed") { !app.popovers.firstMatch.exists }
      }
      waitUntil("\(identifier) selects the whole sample") { text(start) == "00:00:00" && text(end) == "00:00:30" }
    }
  }

  /// Each switch changes alone. All are left as they were, because the app remembers them.
  @MainActor
  private func checkSwitches(in app: XCUIApplication) {
    let elements = app.descendants(matching: .any)
    let telemetry = elements["engrave-telemetry-toggle"], evidence = elements["evidence-files-toggle"]
    let route = elements["evidence-telemetry-toggle"]
    for element in [telemetry, evidence] { XCTAssertTrue(element.waitForExistence(timeout: 5), "missing: \(element)") }
    let telemetryBefore = text(telemetry), evidenceBefore = text(evidence), routeBefore = route.exists

    use(telemetry)
    waitUntil("the telemetry switch changes") { text(telemetry) != telemetryBefore }
    XCTAssertEqual(text(evidence), evidenceBefore)
    use(evidence)
    waitUntil("the evidence switch changes") { text(evidence) != evidenceBefore }
    XCTAssertNotEqual(text(telemetry), telemetryBefore)
    // The route option belongs to the evidence files and shows only with them.
    waitUntil("the route option follows the evidence files") { route.exists != routeBefore }

    use(evidence)
    waitUntil("the evidence switch is back") { text(evidence) == evidenceBefore && route.exists == routeBefore }
    use(telemetry)
    waitUntil("the telemetry switch is back") { text(telemetry) == telemetryBefore }
  }

  @MainActor
  private func checkDemoCannotExport(in app: XCUIApplication) {
    let export = app.descendants(matching: .any)["export-video"]
    XCTAssertTrue(export.waitForExistence(timeout: 5))
    XCTAssertFalse(export.isEnabled, "the Demo has nothing to export")
  }

  // MARK: Steps

  /// The sample recording in a window of `size`, at the top left of the main screen.
  @MainActor
  private func launchSample(window size: CGSize) throws -> XCUIApplication {
    let screen = try XCTUnwrap(NSScreen.main)
    let visible = screen.visibleFrame
    try XCTSkipIf(
      visible.width < size.width || visible.height < size.height,
      "The screen has no room for a window of \(Int(size.width)) x \(Int(size.height)) points."
    )
    // The form in which AppKit saves a frame: the window, then the screen it was on.
    let numbers = [visible.minX, visible.maxY - size.height, size.width, size.height]
      + [visible.minX, visible.minY, visible.width, visible.height]
    let app = XCUIApplication()
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "sample"
    app.launchArguments = [
      "--tescam-ui-test-mode", "sample",
      "-NSWindow Frame Tescam.MainWindow", numbers.map { String(Int($0)) }.joined(separator: " ") + " ",
    ]
    app.launch()
    let recovery = app.buttons["action-button--999"]
    if recovery.waitForExistence(timeout: 1) { recovery.click() }

    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 10))
    let frame = app.windows.firstMatch.frame
    XCTAssertEqual(frame.width, size.width, accuracy: 2, "the window has the size this test is about")
    XCTAssertEqual(frame.height, size.height, accuracy: 2)
    return app
  }

  @MainActor
  private func use(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(element.waitForExistence(timeout: 5), "missing: \(element)", file: file, line: line)
    XCTAssertTrue(element.isEnabled, "disabled: \(element)", file: file, line: line)
    element.click()
  }

  /// Gives the interface up to five seconds to get there.
  @MainActor
  private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isTrue: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !isTrue(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertTrue(isTrue(), what, file: file, line: line)
  }

  @MainActor
  private func text(_ element: XCUIElement) -> String {
    element.value.map { "\($0)" } ?? "nil"
  }
}
#endif
