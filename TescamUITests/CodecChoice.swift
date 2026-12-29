#if os(macOS)
import XCTest

extension XCTestCase {
  /// Chooses a codec in the control the window has room for, radio buttons or a menu, and
  /// reads the choice back.
  @MainActor
  func chooseCodec(_ codec: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
    let other = codec == "H.264" ? "H.265" : "H.264"
    let menu = app.descendants(matching: .any)["codec-menu"]
    if menu.exists {
      menu.click()
      let item = app.menuItems[codec]
      XCTAssertTrue(item.waitForExistence(timeout: 5), "missing in the menu: \(codec)", file: file, line: line)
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
