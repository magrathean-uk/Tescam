import UIKit
import XCTest

/// The export controls of the iPhone and iPad app, on the sample timeline: they can
/// be reached at each size, and each one changes its own setting and no other.
///
/// The sample is Demo, which has no recording behind it. The app plans no export for
/// it, so what a choice leads to is read from the line under the controls.
/// `script/test_native.sh TescamMobileUITests` runs this on a phone and on a tablet.
@MainActor
final class ExportControlsUITests: XCTestCase {
  private var app: XCUIApplication!

  private let cameras = ["front", "back", "left", "right", "left_pillar", "right_pillar"].map { "camera-\($0)" }
  private let trimFields = ["trim-start-input", "trim-end-input"]

  override func setUp() async throws {
    continueAfterFailure = false
    app = XCUIApplication()
    XCUIDevice.shared.orientation = .portrait
  }

  override func tearDown() async throws {
    XCUIDevice.shared.orientation = .portrait
  }

  // MARK: Tests

  func testCodecStaysAfterASheetAndATurn() {
    launch()
    expectCodec("H.265")

    // Each codec is a change from the one before, H.265 as well.
    for codec in ["H.264", "H.265"] {
      choose(codec, from: "export-codec-picker")
      expectCodec(codec)

      openAndCloseEvents()
      expectCodec(codec)

      turn(to: .landscapeLeft)
      expectCodec(codec)

      turn(to: .portrait)
      expectCodec(codec)
    }
  }

  func testEachExportOptionChangesOnlyItself() {
    launch()
    expectSwitch("engrave-telemetry-toggle", isOn: false)
    expectSwitch("evidence-files-toggle", isOn: false)
    expectNoTelemetryPanelChoices()
    expectNoRouteChoice()

    // The engraved panel brings its own two choices, and nothing for the evidence files.
    flip("engrave-telemetry-toggle", to: true)
    expectChoice("Detailed", in: "telemetry-panel-mode-picker")
    expectChoice("km/h", in: "telemetry-speed-unit-picker")
    expectSwitch("evidence-files-toggle", isOn: false)
    expectNoRouteChoice()

    choose("Minimal", from: "telemetry-panel-mode-picker")
    expectChoice("Minimal", in: "telemetry-panel-mode-picker")
    expectChoice("km/h", in: "telemetry-speed-unit-picker")
    choose("mph", from: "telemetry-speed-unit-picker")
    expectChoice("mph", in: "telemetry-speed-unit-picker")
    expectChoice("Minimal", in: "telemetry-panel-mode-picker")

    // The evidence files offer the route, switched off, and say what it would add.
    flip("evidence-files-toggle", to: true)
    expectSwitch("evidence-telemetry-toggle", isOn: false)
    reach(text(startingWith: "Adds a telemetry CSV and a GPX track"))
    expectSwitch("engrave-telemetry-toggle", isOn: true)

    flip("evidence-telemetry-toggle", to: true)
    expectSwitch("evidence-files-toggle", isOn: true)
    expectSwitch("engrave-telemetry-toggle", isOn: true)

    // Without the panel its choices go; the evidence files keep theirs.
    flip("engrave-telemetry-toggle", to: false)
    expectNoTelemetryPanelChoices()
    expectSwitch("evidence-files-toggle", isOn: true)
    expectSwitch("evidence-telemetry-toggle", isOn: true)

    // The other way round, and the panel comes back as it was chosen.
    flip("engrave-telemetry-toggle", to: true)
    flip("evidence-files-toggle", to: false)
    expectNoRouteChoice()
    expectSwitch("engrave-telemetry-toggle", isOn: true)
    expectChoice("Minimal", in: "telemetry-panel-mode-picker")
    expectChoice("mph", in: "telemetry-speed-unit-picker")

    // None of this touched the codec, and none of it lets Demo export.
    expectCodec("H.265")
    expectDemoExportIsOff()
  }

  func testControlsCanBeReachedUprightAndSideways() {
    launch()
    expectAllControlsInReach()
    turn(to: .landscapeLeft)
    expectAllControlsInReach()
  }

  func testControlsCanBeReachedWithEnlargedText() {
    launch(textSize: "UICTContentSizeCategoryAccessibilityM")

    // At these sizes the button stands under its time, which shows that the size took effect.
    let button = reach(element("set-trim-start-at-playhead"))
    XCTAssertGreaterThan(button.frame.midY, element("trim-start-input").frame.maxY, "the text is not enlarged")

    expectAllControlsInReach()
    if UIDevice.current.userInterfaceIdiom == .pad {
      turn(to: .landscapeLeft)
      expectAllControlsInReach()
    }
  }

  // MARK: Launch and window

  /// Starts on the sample timeline with the settings of a first launch, whatever an
  /// earlier run stored.
  private func launch(textSize: String = "UICTContentSizeCategoryL") {
    app.launchEnvironment["TESCAM_UI_TEST_MODE"] = "sample"
    app.launchArguments = [
      "--tescam-ui-test-mode", "sample",
      "-tescam.exportEvidenceFiles", "NO",
      "-tescam.exportEvidenceTelemetry", "NO",
      "-tescam.telemetryPanelMode", "detailed",
      "-tescam.telemetrySpeedUnit", "kilometersPerHour",
      "-UIPreferredContentSizeCategoryName", textSize,
    ]
    app.launch()
    XCTAssertTrue(element("export-video").waitForExistence(timeout: 20), "the sample timeline did not open")
  }

  /// Turns the device and opens the controls, which a phone held sideways hides
  /// behind the picture.
  private func turn(to orientation: UIDeviceOrientation) {
    XCUIDevice.shared.orientation = orientation
    let isSideways = orientation.isLandscape
    waitUntil("the window turns") {
      let window = app.windows.firstMatch.frame
      return isSideways ? window.width > window.height : window.height > window.width
    }
    if isSideways, UIDevice.current.userInterfaceIdiom == .phone {
      let controls = element("leave-full-screen")
      XCTAssertTrue(controls.waitForExistence(timeout: 5), "missing: leave-full-screen")
      controls.tap()
    }
    waitUntil("the controls show") { !element("full-screen-player").exists && element("toggle-playback").isHittable }
  }

  private func openAndCloseEvents() {
    element("toggle-event-browser").tap()
    let bar = app.navigationBars["Events"]
    XCTAssertTrue(bar.waitForExistence(timeout: 5), "the events did not open")
    bar.buttons["Done"].tap()
    waitUntil("the events close") { !bar.exists && element("toggle-playback").isHittable }
  }

  // MARK: Expectations

  private func expectAllControlsInReach() {
    trimFields.forEach { reach(element($0)) }
    cameras.forEach { reach(element($0)) }
    reach(element("export-codec-picker"))
    flip("engrave-telemetry-toggle", to: true)
    reach(element("telemetry-panel-mode-picker"))
    reach(element("telemetry-speed-unit-picker"))
    flip("evidence-files-toggle", to: true)
    reach(element("evidence-telemetry-toggle"))
    expectDemoExportIsOff()
  }

  /// The line under the controls names the codec that an export would use.
  private func expectCodec(_ codec: String, file: StaticString = #filePath, line: UInt = #line) {
    reach(lastLine, file: file, line: line)
    XCTAssertEqual(lastLine.label, "Grid export · \(codec)", file: file, line: line)
  }

  private func expectDemoExportIsOff(file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(element("export-video").isEnabled, "Demo must not export", file: file, line: line)
    let reason = text(startingWith: "Demo is sample footage, not a recording")
    XCTAssertTrue(reason.isHittable, "nothing says why Export is off", file: file, line: line)
  }

  private func expectSwitch(_ identifier: String, isOn: Bool, file: StaticString = #filePath, line: UInt = #line) {
    let control = reach(element(identifier), file: file, line: line)
    XCTAssertEqual(control.value as? String, isOn ? "1" : "0", identifier, file: file, line: line)
  }

  /// A menu row shows its choice in its own label or value, or in a text beside its title.
  private func expectChoice(_ choice: String, in identifier: String, file: StaticString = #filePath, line: UInt = #line) {
    reach(element(identifier), file: file, line: line)
    let shown = app.cells.containing(.any, identifier: identifier).descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", choice, choice))
    XCTAssertTrue(
      shown.firstMatch.waitForExistence(timeout: 5), "\(identifier) does not show \(choice)", file: file, line: line
    )
  }

  private func expectNoTelemetryPanelChoices(file: StaticString = #filePath, line: UInt = #line) {
    for identifier in ["telemetry-panel-mode-picker", "telemetry-speed-unit-picker"] {
      expectNothing(
        named: identifier, between: element("engrave-telemetry-toggle"), and: element("evidence-files-toggle"),
        file: file, line: line
      )
    }
  }

  private func expectNoRouteChoice(file: StaticString = #filePath, line: UInt = #line) {
    expectNothing(
      named: "evidence-telemetry-toggle", between: element("evidence-files-toggle"), and: lastLine,
      file: file, line: line
    )
  }

  /// A row that is scrolled away does not exist either. Its neighbours are on screen
  /// together, so a row between them would be too.
  private func expectNothing(
    named identifier: String, between upper: XCUIElement, and lower: XCUIElement, file: StaticString, line: UInt
  ) {
    reach(upper, file: file, line: line)
    reach(lower, file: file, line: line)
    XCTAssertTrue(upper.isHittable, "the rows around \(identifier) do not show together", file: file, line: line)
    XCTAssertFalse(element(identifier).exists, "\(identifier) is offered", file: file, line: line)
  }

  // MARK: Controls

  private func flip(_ identifier: String, to isOn: Bool, file: StaticString = #filePath, line: UInt = #line) {
    let control = reach(element(identifier), file: file, line: line)
    let value = isOn ? "1" : "0"
    guard control.value as? String != value else { return }
    // Only the switch at the end of the row reacts, not the middle of the row.
    control.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -28, dy: 0)).tap()
    waitUntil("\(identifier) changes", file: file, line: line) { control.value as? String == value }
  }

  private func choose(_ choice: String, from identifier: String, file: StaticString = #filePath, line: UInt = #line) {
    reach(element(identifier), file: file, line: line).tap()
    let item = app.buttons[choice].firstMatch
    XCTAssertTrue(item.waitForExistence(timeout: 5), "\(identifier) does not offer \(choice)", file: file, line: line)
    item.tap()
    waitUntil("the menu closes", file: file, line: line) { element("toggle-playback").isHittable }
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func text(startingWith start: String) -> XCUIElement {
    app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
  }

  /// What the export will be, below the last control.
  private var lastLine: XCUIElement { text(startingWith: "Grid export") }

  // MARK: Scrolling

  /// The controls scroll between the bars that hold the player and Export.
  private var openArea: CGRect {
    let controls = app.collectionViews.firstMatch.frame
    let top = element("toggle-playback").frame.maxY
    let bottom = element("export-video").frame.minY
    return CGRect(x: controls.minX, y: top, width: controls.width, height: max(0, bottom - top))
  }

  /// Scrolls until all of the element is in the open area and it takes a tap there. An
  /// element that is cut off at a side, or taller than the area, is out of reach.
  @discardableResult
  private func reach(_ target: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
    let area = openArea
    XCTAssertGreaterThan(area.height, 44, "the bars leave no room for the controls", file: file, line: line)

    let furthest = area.height * 0.6
    var towardsEnd = true
    for _ in 0..<40 {
      if isInReach(target, in: area) { return target }
      if target.exists {
        scroll(by: min(max(target.frame.midY - area.midY, -furthest), furthest), in: area)
      } else {
        // Rows far outside the area do not exist yet: look below first, then above.
        if isInReach(lastLine, in: area) { towardsEnd = false }
        scroll(by: towardsEnd ? furthest : -furthest, in: area)
      }
    }
    XCTFail("out of reach: \(target)", file: file, line: line)
    return target
  }

  private func isInReach(_ target: XCUIElement, in area: CGRect) -> Bool {
    target.exists && area.insetBy(dx: -1, dy: -1).contains(target.frame) && target.isHittable
  }

  /// Drags beside the rows, where no slider, trim handle or button takes the touch, and
  /// stops before letting go, so the controls do not run on.
  private func scroll(by distance: CGFloat, in area: CGRect) {
    let corner = app.coordinate(withNormalizedOffset: .zero)
    let x = area.minX + 8 - app.frame.minX
    let middle = area.midY - app.frame.minY
    corner.withOffset(CGVector(dx: x, dy: middle + distance / 2)).press(
      forDuration: 0.05,
      thenDragTo: corner.withOffset(CGVector(dx: x, dy: middle - distance / 2)),
      withVelocity: .default,
      thenHoldForDuration: 0.1
    )
  }

  private func waitUntil(
    _ what: String, file: StaticString = #filePath, line: UInt = #line, isMet: () -> Bool
  ) {
    let deadline = Date(timeIntervalSinceNow: 10)
    while !isMet() {
      guard Date() < deadline else { return XCTFail("waited in vain until \(what)", file: file, line: line) }
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    }
  }
}
