#if os(macOS)
import XCTest

extension XCTestCase {
  /// Use the same trim and codec as the export screenshot in either dock layout.
  @MainActor
  func selectScreenshotRange(in app: XCUIApplication) {
    for (input, time) in [("trim-start-input", "00:00:08"), ("trim-end-input", "00:00:20")] {
      let field = app.textFields[input]
      XCTAssertTrue(field.waitForExistence(timeout: 5) && field.isEnabled)
      field.click()
      field.typeKey("a", modifierFlags: .command)
      field.typeText(time + "\n")
    }
    let controls = app.descendants(matching: .any)
    waitUntil("the screenshot range is selected") {
      shownValue(of: controls["timeline-start"]) == "00:00:08" && shownValue(of: controls["timeline-end"]) == "00:00:20"
    }
  }

  /// Chooses a codec in the control the window has room for, radio buttons or a menu, and
  /// reads the choice back.
  @MainActor
  func chooseCodec(_ codec: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
    let other = codec == "H.264" ? "H.265" : "H.264"
    let menu = app.descendants(matching: .any)["codec-menu"]
    if menu.exists {
      XCTAssertTrue(menu.isEnabled, file: file, line: line)
      menu.click()
      let item = app.menuItems[codec]
      XCTAssertTrue(item.waitForExistence(timeout: 5), "missing in the menu: \(codec)", file: file, line: line)
      XCTAssertTrue(item.isEnabled, file: file, line: line)
      item.click()
    } else {
      let choice = app.radioButtons[codec]
      XCTAssertTrue(choice.waitForExistence(timeout: 5), "missing: \(codec)", file: file, line: line)
      XCTAssertTrue(choice.isEnabled, "disabled: \(codec)", file: file, line: line)
      choice.click()
    }
    waitUntil("\(codec) is chosen", file: file, line: line) {
      menu.exists
        ? shownValue(of: menu) == codec
        : shownValue(of: app.radioButtons[codec]) == "1" && shownValue(of: app.radioButtons[other]) == "0"
    }
  }

  /// Gives the interface up to five seconds to get there.
  @MainActor
  func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isTrue: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !isTrue(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    XCTAssertTrue(isTrue(), what, file: file, line: line)
  }
}

@MainActor
func shownValue(of element: XCUIElement) -> String {
  element.value.map { "\($0)" } ?? "nil"
}
#endif
