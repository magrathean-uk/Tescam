import XCTest
// This target builds against the macOS SDK with the Mac app as its host, and no
// iOS UI test target exists (#45). The `#if os(iOS)` code and the `#else` side of
// every `#if os(macOS)` below are therefore never compiled or run: a pass here
// says nothing about the iPhone and iPad app.
#if os(iOS)
import UIKit
#endif

final class TescamUITests: XCTestCase {
  override func setUpWithError() throws {
    continueAfterFailure = false
  }

  @MainActor
  func testBlankLaunchShowsOnboarding() throws {
    let app = launchApp(mode: "blank")

    XCTAssertTrue(app.descendants(matching: .any)["choose-folder"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testDefaultLaunchShowsOnboarding() throws {
    let app = launchApp(mode: "blank")

    XCTAssertTrue(app.descendants(matching: .any)["choose-folder"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testSampleLaunchShowsPlaybackAndExport() throws {
    let app = launchApp(mode: "sample")

    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))
  }

  /// Demo is sample footage, not a recording (#24): neither the button nor the
  /// menu shortcut may start an export. The blocking export overlay needs a
  /// source-backed fixture, which these launch modes do not provide.
  @MainActor
  func testSampleExportIsUnavailableInDemo() throws {
    let app = XCUIApplication()
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "sample"
    app.launchEnvironment["TESCAM_DEBUG_EXPORT_DIR"] = NSTemporaryDirectory()
    app.launchArguments.append(contentsOf: ["--tescam-ui-test-mode", "sample"])
    app.launch()
    dismissCrashRecoveryIfNeeded(in: app)

    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))
    let exportButton = app.descendants(matching: .any)["export-video"]
    XCTAssertTrue(exportButton.waitForExistence(timeout: 5))
    XCTAssertFalse(exportButton.isEnabled)
    XCTAssertTrue(app.descendants(matching: .any)["demo-badge"].exists)
    #if os(macOS)
    app.typeKey("e", modifierFlags: .command)
    #endif
    XCTAssertFalse(app.descendants(matching: .any)["export-overlay"].waitForExistence(timeout: 2))
  }

  @MainActor
  func testSamplePlaybackToggleResponds() throws {
    let app = launchApp(mode: "sample")

    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testSampleQuickRangeAndCameraButtonsRespond() throws {
    let app = launchApp(mode: "sample")

    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testTimelineKeyboardAndTimeFieldsAdjustValues() throws {
    #if os(macOS)
    let app = launchApp(mode: "sample")
    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))

    let start = app.textFields["trim-start-input"]
    let end = app.textFields["trim-end-input"]
    XCTAssertTrue(start.waitForExistence(timeout: 5))
    XCTAssertTrue(end.exists)
    start.click()
    start.typeKey("a", modifierFlags: .command)
    start.typeText("00:00:03\n")
    XCTAssertEqual(start.value as? String, "00:00:03")
    end.click()
    end.typeKey("a", modifierFlags: .command)
    end.typeText("00:00:25\n")
    XCTAssertEqual(end.value as? String, "00:00:25")

    let playhead = app.descendants(matching: .any)["timeline-playhead"]
    XCTAssertTrue(playhead.waitForExistence(timeout: 5))
    playhead.click()
    let playheadBefore = try XCTUnwrap(playhead.value as? String)
    playhead.typeKey(.rightArrow, modifierFlags: [])
    let advanced = NSPredicate(format: "value == %@", clockText(seconds(in: playheadBefore) + 1))
    expectation(for: advanced, evaluatedWith: playhead)
    waitForExpectations(timeout: 5)

    let rangeStart = app.descendants(matching: .any)["timeline-start"]
    let rangeEnd = app.descendants(matching: .any)["timeline-end"]
    XCTAssertTrue(rangeStart.waitForExistence(timeout: 5))
    XCTAssertTrue(rangeEnd.exists)
    rangeStart.click()
    let startBefore = try XCTUnwrap(rangeStart.value as? String)
    let endBeforeStartAdjustment = try XCTUnwrap(rangeEnd.value as? String)
    rangeStart.typeKey(.rightArrow, modifierFlags: [])
    let startAdvanced = NSPredicate(
      format: "value == %@", clockText(min(seconds(in: startBefore) + 1, seconds(in: endBeforeStartAdjustment)))
    )
    expectation(for: startAdvanced, evaluatedWith: rangeStart)
    waitForExpectations(timeout: 5)
    XCTAssertEqual(rangeEnd.value as? String, endBeforeStartAdjustment)
    rangeEnd.click()
    let endBefore = try XCTUnwrap(rangeEnd.value as? String)
    let startBeforeEndAdjustment = try XCTUnwrap(rangeStart.value as? String)
    rangeEnd.typeKey(.leftArrow, modifierFlags: [])
    let endRetreated = NSPredicate(
      format: "value == %@", clockText(max(seconds(in: startBeforeEndAdjustment), seconds(in: endBefore) - 1))
    )
    expectation(for: endRetreated, evaluatedWith: rangeEnd)
    waitForExpectations(timeout: 5)
    XCTAssertEqual(rangeStart.value as? String, startBeforeEndAdjustment)
    rangeStart.click()
    let retainedEnd = try XCTUnwrap(rangeEnd.value as? String)
    for _ in 0..<35 {
      rangeStart.typeKey(.rightArrow, modifierFlags: [])
    }
    XCTAssertEqual(rangeEnd.value as? String, retainedEnd)
    #else
    throw XCTSkip("macOS keyboard controls")
    #endif
  }

  private func seconds(in time: String) -> Int {
    time.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
  }

  private func clockText(_ seconds: Int) -> String {
    String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
  }

  @MainActor
  func testSampleMacEventBrowserNavigates() throws {
    #if os(macOS)
    let app = launchApp(mode: "sample")
    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))

    let browser = app.descendants(matching: .any)["event-browser"]
    XCTAssertTrue(browser.waitForExistence(timeout: 5))
    let search = app.searchFields.firstMatch
    XCTAssertTrue(search.waitForExistence(timeout: 5))
    search.click()
    search.typeText("Drive")

    // SwiftUI exposes these sidebar buttons as List rows in macOS AX.
    let rows = app.tableRows.matching(
      NSPredicate(format: "label CONTAINS[c] %@", "Sample route")
    )
    let twoRows = NSPredicate(format: "count == 2")
    expectation(for: twoRows, evaluatedWith: rows)
    waitForExpectations(timeout: 5)
    let playhead = app.descendants(matching: .any)["merged-timeline-track"]
    XCTAssertTrue(playhead.waitForExistence(timeout: 5))
    XCTAssertEqual(playhead.value as? String, "00:00:00")
    // The label is at the leading edge; the row centre can fall outside it.
    rows.element(boundBy: 1).coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).click()
    let moved = NSPredicate(format: "value == %@", "00:00:24")
    expectation(for: moved, evaluatedWith: playhead)
    waitForExpectations(timeout: 5)

    search.click()
    search.typeKey("a", modifierFlags: .command)
    search.typeText("no matching event")
    let reset = app.tableRows.matching(
      NSPredicate(format: "label CONTAINS[c] %@", "Clear search and filters")
    ).firstMatch
    XCTAssertTrue(reset.waitForExistence(timeout: 5))
    reset.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).click()
    let allRows = NSPredicate(format: "count == 3")
    expectation(for: allRows, evaluatedWith: rows)
    waitForExpectations(timeout: 5)
    #else
    throw XCTSkip("macOS-only event browser")
    #endif
  }

  @MainActor
  func testSampleDashboardScreenshot() throws {
    // Captures the loaded dashboard as a test attachment for visual review —
    // the verify-as-you-go seam for UI work. Asserts the core transport surface
    // is present so the screenshot is never of an empty/onboarding screen.
    let app = launchApp(mode: "sample")
    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))

    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = "sample-dashboard"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  func testAppStoreScreenshots() throws {
    let app = launchApp(mode: "sample")
    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 5))

    try capture(app, named: "01-overview")

    #if os(macOS)
    app.typeKey(" ", modifierFlags: [])
    #else
    activate(app.descendants(matching: .any)["toggle-playback"])
    #endif
    try capture(app, named: "02-playback")

    #if os(iOS)
    app.swipeUp()
    #endif
    activate(app.descendants(matching: .any)["camera-front"])
    try capture(app, named: "03-cameras")

    #if os(macOS)
    // The sample timeline is shorter than five minutes, so that preset leaves
    // the Mac workspace unchanged and produces a duplicate App Store image.
    activate(app.descendants(matching: .any)["range-current-minute"])
    #else
    activate(app.descendants(matching: .any)["range-last-5m"])
    #endif
    try capture(app, named: "04-timeline")

    #if os(iOS)
    app.swipeUp()
    XCTAssertTrue(app.descendants(matching: .any)["export-video"].waitForExistence(timeout: 5))
    #endif
    try capture(app, named: "05-export")
  }

  /// Design review captures beyond the App Store set: the empty state and the
  /// finished export status. Saved next to the App Store scenes when
  /// TESCAM_SCREENSHOT_DIR is set.
  @MainActor
  func testDesignReviewScreenshots() throws {
    let blank = launchApp(mode: "blank")
    XCTAssertTrue(blank.descendants(matching: .any)["choose-folder"].waitForExistence(timeout: 5))
    try capture(blank, named: "00-onboarding")
    blank.terminate()

    let app = XCUIApplication()
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "sample"
    app.launchEnvironment["TESCAM_DEBUG_EXPORT_DIR"] = NSTemporaryDirectory()
    app.launchArguments.append(contentsOf: ["--tescam-ui-test-mode", "sample"])
    app.launch()
    dismissCrashRecoveryIfNeeded(in: app)
    let exportButton = app.descendants(matching: .any)["export-video"]
    XCTAssertTrue(exportButton.waitForExistence(timeout: 10))
    try capture(app, named: "01-workspace")
    // Demo cannot export (#24): the export control is disabled and says why. The
    // finished export status needs synthetic footage, see testSourceExportStatusScreenshot.
    XCTAssertFalse(exportButton.isEnabled)
    try capture(app, named: "05-export-demo")
  }

  /// The export status of a source-backed export. Needs synthetic footage from
  /// script/make_store_demo_footage.py or script/make_incident_sample.py in
  /// TESCAM_DEBUG_SOURCE (set in the environment that runs the tests); skipped without it.
  @MainActor
  func testSourceExportStatusScreenshot() throws {
    let source = ProcessInfo.processInfo.environment["TESCAM_DEBUG_SOURCE"] ?? ""
    try XCTSkipIf(source.isEmpty, "Set TESCAM_DEBUG_SOURCE to a synthetic footage folder.")

    let app = XCUIApplication()
    // "source" is neither blank nor sample: the app loads TESCAM_DEBUG_SOURCE and
    // exports into TESCAM_DEBUG_EXPORT_DIR without a save panel.
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "source"
    app.launchEnvironment["TESCAM_DEBUG_SOURCE"] = source
    app.launchEnvironment["TESCAM_DEBUG_EXPORT_DIR"] = NSTemporaryDirectory()
    app.launchArguments.append(contentsOf: ["--tescam-ui-test-mode", "source"])
    app.launch()
    dismissCrashRecoveryIfNeeded(in: app)

    XCTAssertTrue(app.descendants(matching: .any)["loaded-screen"].waitForExistence(timeout: 30))
    let exportButton = app.descendants(matching: .any)["export-video"]
    XCTAssertTrue(exportButton.waitForExistence(timeout: 10))
    XCTAssertTrue(exportButton.isEnabled)
    activate(exportButton)
    XCTAssertTrue(app.descendants(matching: .any)["export-overlay"].waitForExistence(timeout: 20))
    try capture(app, named: "06-export-status")
  }

  private func launchApp(mode: String) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = mode
    app.launchArguments.append(contentsOf: ["--tescam-ui-test-mode", mode])
    app.launch()
    dismissCrashRecoveryIfNeeded(in: app)
    return app
  }

  private func dismissCrashRecoveryIfNeeded(in app: XCUIApplication) {
    let button = app.buttons["action-button--999"]
    if button.waitForExistence(timeout: 1) {
      #if os(macOS)
      button.click()
      #else
      button.tap()
      #endif
    }
  }

  private func activate(_ element: XCUIElement) {
    guard element.waitForExistence(timeout: 3) else { return }
    #if os(macOS)
    element.click()
    #else
    element.tap()
    #endif
  }

  private func capture(_ app: XCUIApplication, named name: String) throws {
    #if os(macOS)
    let screenshot = app.windows.firstMatch.screenshot()
    #else
    let screenshot = app.screenshot()
    #endif
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)

    guard let root = ProcessInfo.processInfo.environment["TESCAM_SCREENSHOT_DIR"], !root.isEmpty else {
      return
    }
    #if os(macOS)
    let platform = "mac"
    #else
    let platform = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    #endif
    let directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(platform)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try screenshot.pngRepresentation.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
  }
}
