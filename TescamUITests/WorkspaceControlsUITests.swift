#if os(macOS)
import XCTest

/// The export controls people rely on are on screen and can be used.
final class WorkspaceControlsUITests: XCTestCase {
  @MainActor
  func testSampleWorkspaceOffersRangesCodecAndTelemetrySwitch() throws {
    let app = XCUIApplication()
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "sample"
    app.launchArguments.append(contentsOf: ["--tescam-ui-test-mode", "sample"])
    app.launch()

    let elements = app.descendants(matching: .any)
    XCTAssertTrue(elements["loaded-screen"].waitForExistence(timeout: 10))

    let identifiers = [
      "range-whole-timeline", "range-current-minute", "range-last-5m", "range-last-15m",
      "trim-start-input", "trim-end-input", "engrave-telemetry-toggle",
    ]
    for identifier in identifiers {
      let element = elements[identifier]
      XCTAssertTrue(element.waitForExistence(timeout: 5), identifier)
      XCTAssertTrue(element.isEnabled, identifier)
    }
    for codec in ["H.265", "H.264"] {
      let choice = app.radioButtons[codec]
      XCTAssertTrue(choice.waitForExistence(timeout: 5), codec)
      XCTAssertTrue(choice.isEnabled, codec)
    }
  }
}
#endif
