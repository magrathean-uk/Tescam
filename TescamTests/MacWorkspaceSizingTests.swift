import CoreGraphics
import Testing
@testable import Tescam

struct MacWorkspaceSizingTests {
  private let four: CGFloat = 16.0 / 9.0
  private let six: CGFloat = 8.0 / 3.0
  private let spacing: CGFloat = 8

  private func arrange(_ w: CGFloat, _ h: CGFloat, aspect: CGFloat, dock: CGFloat, maxWidth: CGFloat = 4000) -> MacPlayerSizing.Arrangement {
    MacPlayerSizing.arrange(bounds: CGSize(width: w, height: h), maxContentWidth: maxWidth, aspect: aspect, spacing: spacing, dockHeight: dock)
  }

  @Test func pictureAndDockAreAdjacentWithNoReservedBand() {
    for (w, h) in [(CGFloat(860), CGFloat(700)), (1200, 840), (1200, 1400), (2000, 1200)] {
      for aspect in [four, six] {
        let a = arrange(w, h, aspect: aspect, dock: 260)
        let gap = a.dockFrame.minY - a.playerFrame.maxY
        #expect(abs(gap - spacing) < 0.001)
      }
    }
  }

  @Test func tallWindowsDoNotGrowThePictureBeyondItsWidth() {
    let a = arrange(900, 2000, aspect: four, dock: 260)
    #expect(abs(a.player.width - 900) < 0.001)
    #expect(abs(a.player.height - 900 / four) < 0.001)
    // The slack sits outside the pair, split evenly above and below.
    let top = a.playerFrame.minY
    let bottom = 2000 - a.dockFrame.maxY
    #expect(abs(top - bottom) < 0.001)
  }

  @Test func shortWindowsLetTheHeightLeftByTheDockLimitThePicture() {
    let a = arrange(900, 560, aspect: four, dock: 260)
    #expect(abs(a.player.height - (560 - spacing - 260)) < 0.001)
    #expect(abs(a.player.width - a.player.height * four) < 0.001)
    #expect(a.dockFrame.maxY <= 560 + 0.001)
  }

  @Test func theWholePairFitsTheColumnAtTheNamedWindowSizes() {
    // Detail column ~ window minus a 240 pt sidebar and 12 pt padding each side.
    let sizes: [CGSize] = [
      CGSize(width: 836, height: 684),
      CGSize(width: 1176, height: 824),
      CGSize(width: 1176, height: 1600)
    ]
    for size in sizes {
      let w = size.width
      let h = size.height
      for aspect in [four, six] {
        for dock in [CGFloat(150), 260] {
          let a = arrange(w, h, aspect: aspect, dock: dock)
          #expect(a.playerFrame.minX >= 0 && a.playerFrame.maxX <= w + 0.001)
          #expect(a.dockFrame.maxX <= w + 0.001)
          #expect(a.dockFrame.maxY <= h + 0.001)
          #expect(a.playerFrame.minY >= 0)
        }
      }
    }
  }

  @Test func maxContentWidthCentresAndLimitsTheColumn() {
    let a = arrange(2000, 1200, aspect: four, dock: 200, maxWidth: 1000)
    #expect(a.player.width <= 1000.001)
    #expect(abs(a.dockFrame.minX - 500) < 0.001)
    #expect(abs(a.dockSize.width - 1000) < 0.001)
  }

  @Test func theDockBudgetKeepsAUsablePicture() {
    // Natural height 860 / 1.78 = 483 > 220: the picture keeps 220.
    let budget = MacPlayerSizing.dockBudget(bounds: CGSize(width: 860, height: 700), contentWidth: 860, aspect: four, spacing: spacing)
    #expect(abs(budget - (700 - spacing - MacPlayerSizing.minimumPlayerHeight)) < 0.001)
    // A natural picture shorter than the minimum keeps just its own height.
    let wide = MacPlayerSizing.dockBudget(bounds: CGSize(width: 440, height: 700), contentWidth: 440, aspect: six, spacing: spacing)
    #expect(abs(wide - (700 - spacing - 440 / six)) < 0.001)
    #expect(MacPlayerSizing.dockBudget(bounds: CGSize(width: 800, height: 100), contentWidth: 800, aspect: four, spacing: spacing) == 0)
  }

  @Test func theDockStaysReachableWhenItIsTallerThanTheBudget() {
    let a = arrange(900, 400, aspect: four, dock: 380)
    #expect(a.player.height >= 0)
    #expect(a.player.height <= MacPlayerSizing.floorPlayerHeight + 0.001)
    #expect(a.dockFrame.minY >= a.playerFrame.maxY)
  }

  /// A dock with details, one without, and one that scrolls when neither fits.
  private func dock(_ offered: CGFloat, full: CGFloat = 380, compact: CGFloat = 260) -> CGFloat {
    [full, compact].first { $0 <= offered } ?? offered
  }

  private func place(_ width: CGFloat, _ height: CGFloat, aspect: CGFloat) -> MacPlayerSizing.Arrangement {
    let bounds = CGSize(width: width, height: height)
    let dockHeight = MacPlayerSizing.dockHeight(bounds: bounds, contentWidth: width, aspect: aspect, spacing: spacing) { dock($0) }
    return arrange(width, height, aspect: aspect, dock: dockHeight)
  }

  @Test func theBottomOfTheDockStaysInTheColumnAtEveryHeight() {
    // Down to what several notices leave in the smallest window, in both grid shapes
    // and for one expanded camera (as wide as four cameras, or narrower).
    for aspect in [four, six, 4.0 / 3.0] {
      for width in [CGFloat(560), 836, 1176] {
        for height in stride(from: CGFloat(60), through: 900, by: 10) {
          let a = place(width, height, aspect: aspect)
          #expect(a.dockFrame.maxY <= height + 0.001, "\(width) x \(height)")
          #expect(a.playerFrame.minY >= 0)
          #expect(a.dockFrame.minY >= a.playerFrame.maxY)
          #expect(a.dockSize.height >= min(MacPlayerSizing.minimumDockHeight, height - spacing) - 0.001)
        }
      }
    }
  }

  @Test func detailsFoldThenThePictureGivesWayThenTheDockScrolls() {
    let full = place(900, 380 + 8 + 221, aspect: four)
    #expect(full.dockSize.height == 380)
    let folded = place(900, 380 + 8 + 219, aspect: four)
    #expect(folded.dockSize.height == 260)
    let squeezed = place(900, 260 + 8 + 120, aspect: four)
    #expect(squeezed.dockSize.height == 260)
    #expect(abs(squeezed.player.height - 120) < 0.001)
    let scrolling = place(900, 260 + 8 + 119, aspect: four)
    #expect(scrolling.dockSize.height == 259)
    #expect(abs(scrolling.player.height - 120) < 0.001)
    let tiny = place(900, 154, aspect: four)
    #expect(tiny.dockSize.height == MacPlayerSizing.minimumDockHeight)
    #expect(abs(tiny.player.height - 26) < 0.001)
  }

  // MARK: Window geometry

  private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1055)
  private let second = CGRect(x: 1728, y: 0, width: 1920, height: 1055)

  @Test func firstLaunchCentresTheDefaultSize() {
    let f = MacWindowGeometry.openingFrame(saved: nil, screens: [screen])
    #expect(f.size == MacWindowGeometry.defaultSize)
    #expect(abs(f.midX - screen.midX) < 0.5 && abs(f.midY - screen.midY) < 0.5)
  }

  @Test func theWindowNeverOpensLargerThanTheVisibleScreen() {
    let laptop = CGRect(x: 0, y: 0, width: 1280, height: 780)
    let f = MacWindowGeometry.openingFrame(saved: nil, screens: [laptop])
    #expect(f.width == 1280 && f.height == 780)
    // Larger text and a Dock leave less height than the window once insisted on.
    let enlarged = CGRect(x: 0, y: 80, width: 1024, height: 580)
    for saved in [nil, CGRect(x: 0, y: 0, width: 1440, height: 900)] {
      #expect(enlarged.contains(MacWindowGeometry.openingFrame(saved: saved, screens: [enlarged])))
    }
  }

  @Test func theWindowFitsHalfOfAnOrdinaryScreen() {
    let half = CGRect(x: 864, y: 90, width: 864, height: 930)
    #expect(MacWindowGeometry.openingFrame(saved: half, screens: [screen]) == half)
  }

  @Test func aRememberedFrameOnAScreenIsKept() {
    let saved = CGRect(x: 100, y: 80, width: 1300, height: 820)
    #expect(MacWindowGeometry.openingFrame(saved: saved, screens: [screen]) == saved)
  }

  @Test func aFrameOnADisconnectedDisplayFallsBackToTheDefault() {
    let saved = CGRect(x: 4000, y: 100, width: 1300, height: 820)
    let f = MacWindowGeometry.openingFrame(saved: saved, screens: [screen])
    #expect(f.size == MacWindowGeometry.defaultSize)
    #expect(screen.contains(f))
  }

  @Test func aFrameOnTheSecondDisplayStaysThere() {
    let saved = CGRect(x: 1900, y: 60, width: 1400, height: 900)
    #expect(MacWindowGeometry.openingFrame(saved: saved, screens: [screen, second]) == saved)
  }

  @Test func aFrameHangingOffTheEdgeIsPulledBackOn() {
    let saved = CGRect(x: 1400, y: -300, width: 1440, height: 900)
    let f = MacWindowGeometry.openingFrame(saved: saved, screens: [screen])
    #expect(screen.contains(f))
    #expect(f.size == saved.size)
  }

  @Test func aTooSmallRememberedFrameGrowsToTheMinimum() {
    let saved = CGRect(x: 100, y: 100, width: 600, height: 400)
    let f = MacWindowGeometry.openingFrame(saved: saved, screens: [screen])
    #expect(f.width == MacWindowGeometry.minimumSize.width)
    #expect(f.height == MacWindowGeometry.minimumSize.height)
  }

  @Test func garbageFramesAreIgnored() {
    let saved = CGRect(x: CGFloat.nan, y: 0, width: 1300, height: 800)
    let f = MacWindowGeometry.openingFrame(saved: saved, screens: [screen])
    #expect(f.size == MacWindowGeometry.defaultSize)
  }
}
