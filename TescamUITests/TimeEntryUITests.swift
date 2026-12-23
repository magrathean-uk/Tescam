#if os(macOS)
import XCTest

/// Typing a time and checking it right away, the usual way to trim.
final class TimeEntryUITests: XCTestCase {
  @MainActor
  func testSpacePlaysAfterATimeIsConfirmedWithReturn() throws {
    let app = XCUIApplication()
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "sample"
    app.launchArguments.append(contentsOf: ["--tescam-ui-test-mode", "sample"])
    app.launch()

    let start = app.textFields["trim-start-input"]
    XCTAssertTrue(start.waitForExistence(timeout: 10))
    start.click()
    start.typeKey("a", modifierFlags: .command)
    start.typeText("0:03\n")
    expectation(for: NSPredicate(format: "value == %@", "00:00:03"), evaluatedWith: start)
    waitForExpectations(timeout: 5)

    app.typeKey(" ", modifierFlags: [])
    let playback = app.descendants(matching: .any)["toggle-playback"]
    expectation(for: NSPredicate(format: "value == %@", "playing"), evaluatedWith: playback)
    waitForExpectations(timeout: 5)
    XCTAssertEqual(start.value as? String, "00:00:03")
  }
}
#endif
