import AppKit
import SwiftUI
import Testing
@testable import Tescam

struct ThemeColourTests {
  /// The system may ask a colour for its light or dark value on a rendering thread.
  @Test @MainActor func aColourResolvesAwayFromTheMainThread() async {
    let colour = NSColor(Color(magraLight: 0x038008, dark: 0x038008))
    let green = await withCheckedContinuation { done in
      DispatchQueue.global().async { done.resume(returning: colour.usingColorSpace(.sRGB)?.greenComponent) }
    }
    #expect(abs((green ?? 0) - 128.0 / 255) < 0.001)
  }
}
