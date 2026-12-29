import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// The iPhone/iPad arrangement is chosen by comparing the fitted picture each
/// arrangement leaves. Aspect ratios are the real plan canvases for 16:9 cameras:
/// four-up 16:9, six-up 8:3 (three across, two down).
struct IOSWorkspaceSizingTests {
  private let four: CGFloat = 16.0 / 9.0
  private let six: CGFloat = 3 * 16.0 / 9.0 / 2
  private let phoneInsets = IOSWorkspaceSizing.Insets(top: 59, leading: 0, bottom: 34, trailing: 0)
  private let landscapeInsets = IOSWorkspaceSizing.Insets(top: 0, leading: 59, bottom: 21, trailing: 59)
  private let padInsets = IOSWorkspaceSizing.Insets(top: 24, leading: 0, bottom: 20, trailing: 0)

  private func decide(_ w: CGFloat, _ h: CGFloat, aspect: CGFloat, insets: IOSWorkspaceSizing.Insets, padding: CGFloat = 16) -> IOSWorkspaceSizing.Decision {
    IOSWorkspaceSizing.decide(window: CGSize(width: w, height: h), safeInsets: insets, canvasAspect: aspect, pagePadding: padding)
  }

  @Test func fitsWithoutCroppingInBothDirections() {
    let wide = IOSWorkspaceSizing.fitted(aspect: 2, in: CGSize(width: 400, height: 400))
    #expect(wide == CGSize(width: 400, height: 200))
    let tall = IOSWorkspaceSizing.fitted(aspect: 2, in: CGSize(width: 400, height: 100))
    #expect(tall == CGSize(width: 200, height: 100))
    #expect(IOSWorkspaceSizing.fitted(aspect: 2, in: CGSize(width: -5, height: 100)) == .zero)
    #expect(IOSWorkspaceSizing.fitted(aspect: 0, in: CGSize(width: 100, height: 100)) == .zero)
  }

  @Test func compactPortraitStacksFourAndSixCameras() {
    #expect(decide(393, 852, aspect: four, insets: phoneInsets).arrangement == .stacked)
    #expect(decide(393, 852, aspect: six, insets: phoneInsets).arrangement == .stacked)
  }

  @Test func shortLandscapePhoneUsesASideColumn() {
    for aspect in [four, six] {
      let decision = decide(852, 393, aspect: aspect, insets: landscapeInsets)
      #expect(decision.arrangement.isSideColumn)
      #expect(decision.sideCanvas.width > 0 && decision.sideCanvas.height > 0)
      // Stacked has no room left once transport, a form peek and Export are kept.
      #expect(decision.stackedCanvas == .zero)
    }
  }

  @Test func portraitIPadStacksSoSixCamerasKeepTheFullWidth() {
    let decision = decide(834, 1194, aspect: six, insets: padInsets, padding: 24)
    #expect(decision.arrangement == .stacked)
    // About 786 pt wide, not the ~470 pt a 340 pt column would leave.
    #expect(abs(decision.stackedCanvas.width - 786) < 0.5)
    #expect(decision.sideCanvas.width < 480)
    #expect(decision.stackedCanvas.width * decision.stackedCanvas.height > decision.sideCanvas.width * decision.sideCanvas.height * 2)
  }

  @Test func landscapeIPadKeepsTheColumnForFourCameras() {
    // 1194 x 834: stacked leaves a 360 pt tall picture, the column a 416 pt one.
    let decision = decide(1194, 834, aspect: four, insets: padInsets, padding: 24)
    #expect(decision.arrangement.isSideColumn)
    #expect(decision.sideCanvas.width * decision.sideCanvas.height > decision.stackedCanvas.width * decision.stackedCanvas.height)
  }

  @Test func theLargerFittedCanvasWinsAcrossIntermediateWidths() {
    for width in stride(from: CGFloat(520), through: 1100, by: 60) {
      for height in [CGFloat(600), 800, 1000, 1200] {
        for aspect in [four, six, 4.0 / 3.0] {
          let d = decide(width, height, aspect: aspect, insets: IOSWorkspaceSizing.Insets(), padding: 24)
          let stacked = d.stackedCanvas.width * d.stackedCanvas.height
          let side = d.sideCanvas.width * d.sideCanvas.height
          if d.arrangement == .stacked {
            #expect(stacked > side)
          } else {
            #expect(side * IOSWorkspaceSizing.stackedAdvantage >= stacked)
          }
        }
      }
    }
  }

  @Test func tallWindowsStackAndWideShortOnesDoNot() {
    #expect(decide(700, 1100, aspect: six, insets: IOSWorkspaceSizing.Insets(), padding: 24).arrangement == .stacked)
    #expect(decide(1100, 620, aspect: four, insets: IOSWorkspaceSizing.Insets(), padding: 24).arrangement.isSideColumn)
  }

  @Test func columnWidthStaysWithinItsBounds() {
    #expect(IOSWorkspaceSizing.controlColumnWidth(usableWidth: 500) == 340)
    #expect(IOSWorkspaceSizing.controlColumnWidth(usableWidth: 1000) == 340)
    #expect(IOSWorkspaceSizing.controlColumnWidth(usableWidth: 1194) > 400)
    #expect(IOSWorkspaceSizing.controlColumnWidth(usableWidth: 2000) == 440)
  }

  @Test func neverReturnsACanvasLargerThanTheSpaceItWasGiven() {
    for (w, h) in [(CGFloat(320), CGFloat(568)), (393, 852), (852, 393), (834, 1194), (1366, 1024)] {
      for aspect in [four, six] {
        let d = decide(w, h, aspect: aspect, insets: IOSWorkspaceSizing.Insets(), padding: 16)
        #expect(d.stackedCanvas.width <= w && d.stackedCanvas.height <= h)
        #expect(d.sideCanvas.width <= w && d.sideCanvas.height <= h)
      }
    }
  }

  @Test func theKeyboardDoesNotChangeTheArrangement() {
    // Six cameras of the 2896 x 1876 shape on the smallest phone, and four 4:3
    // cameras on a current one: above a keyboard neither has room for a stacked picture.
    let sixWide: CGFloat = 3 * 2896.0 / 1876.0 / 2
    let small = { (bottom: CGFloat) in
      self.decide(375, 667, aspect: sixWide, insets: IOSWorkspaceSizing.Insets(top: 20, bottom: bottom))
    }
    #expect(small(0).arrangement == .stacked)
    #expect(small(260).arrangement == .stacked)
    let current = { (bottom: CGFloat) in
      self.decide(402, 874, aspect: 4.0 / 3.0, insets: IOSWorkspaceSizing.Insets(top: 62, bottom: bottom))
    }
    #expect(current(34).arrangement == .stacked)
    #expect(current(335) == current(34))
  }

  // MARK: Event sidebar

  @Test func eventsNeverTakeTheRoomOfThePictureOnAnIPadInLandscape() {
    let sixWide: CGFloat = 3 * 2896.0 / 1876.0 / 2
    for (width, height) in [(CGFloat(1210), CGFloat(834)), (1133, 744), (1376, 1032)] {
      for aspect in [sixWide, four, 4.0 / 3.0] {
        #expect(!decide(width, height, aspect: aspect, insets: padInsets, padding: 24).fitsEventSidebar)
      }
    }
  }

  @Test func aWideWindowHasRoomForTheEventSidebar() {
    let decision = decide(1600, 800, aspect: six, insets: padInsets, padding: 24)
    #expect(decision.arrangement.isSideColumn)
    #expect(decision.fitsEventSidebar)
  }

  // MARK: Aspect from the real camera plan

  private func plan(_ detected: Set<Camera>, sizes: [Camera: CGSize] = [:]) -> CameraLayoutPlan {
    CameraLayoutPlan.build(requestedProfile: .auto, detectedCameras: detected, enabledCameras: detected, naturalSizes: sizes)
  }

  @Test func fourAndSixCameraPlansGiveTheirOwnAspect() {
    let size = CGSize(width: 1280, height: 720)
    let fourSizes = Dictionary(uniqueKeysWithValues: Camera.hw3ClassicOrder.map { ($0, size) })
    let sixSizes = Dictionary(uniqueKeysWithValues: Camera.hw4SixCamOrder.map { ($0, size) })
    let fourAspect = IOSWorkspaceSizing.canvasAspect(plan: plan(Set(Camera.hw3ClassicOrder), sizes: fourSizes), expanded: nil, naturalSizes: fourSizes)
    let sixAspect = IOSWorkspaceSizing.canvasAspect(plan: plan(Set(Camera.hw4SixCamOrder), sizes: sixSizes), expanded: nil, naturalSizes: sixSizes)
    #expect(abs(fourAspect - 16.0 / 9.0) < 0.001)
    #expect(abs(sixAspect - 8.0 / 3.0) < 0.001)
  }

  @Test func aPartialPlanKeepsTheFullCanvasShape() {
    // Only front and back recorded: the layout still has its four (or six) cells,
    // so the picture keeps the same shape and missing cells stay black.
    let size = CGSize(width: 1280, height: 720)
    let sizes = [Camera.front: size, .back: size]
    let partial = IOSWorkspaceSizing.canvasAspect(plan: plan([.front, .back], sizes: sizes), expanded: nil, naturalSizes: sizes)
    #expect(abs(partial - 16.0 / 9.0) < 0.001)
    // One HW4 side camera tips the plan into six-up even when the rest are missing.
    let mixed = IOSWorkspaceSizing.canvasAspect(plan: plan([.front, .left], sizes: sizes), expanded: nil, naturalSizes: sizes)
    #expect(abs(mixed - 8.0 / 3.0) < 0.001)
  }

  /// Six cameras, all 4:3 except the ones named here.
  private func sixSizes(_ others: [Camera: CGSize] = [:]) -> [Camera: CGSize] {
    let usual = Dictionary(uniqueKeysWithValues: Camera.hw4SixCamOrder.map { ($0, CGSize(width: 1280, height: 960)) })
    return usual.merging(others) { $1 }
  }

  @Test func anExpandedCameraUsesItsOwnFrame() {
    let six = Set(Camera.hw4SixCamOrder)
    func aspect(_ expanded: Camera?, planned: [Camera: CGSize], known: [Camera: CGSize]) -> CGFloat {
      IOSWorkspaceSizing.canvasAspect(plan: plan(six, sizes: planned), expanded: expanded, naturalSizes: known)
    }
    // Three 4:3 cells across and two down make a 2:1 grid, so no camera has its shape.
    let sizes = sixSizes()
    #expect(abs(aspect(nil, planned: sizes, known: sizes) - 2) < 0.001)
    #expect(abs(aspect(.front, planned: sizes, known: sizes) - 4.0 / 3.0) < 0.001)
    // A camera with no known size falls back to the plan.
    #expect(abs(aspect(.back, planned: sizes, known: [:]) - 2) < 0.001)

    // A portrait camera makes every cell 1280 x 1280 and still shows in its own shape.
    let withPortrait = sixSizes([.back: CGSize(width: 720, height: 1280)])
    #expect(abs(aspect(nil, planned: withPortrait, known: withPortrait) - 1.5) < 0.001)
    #expect(abs(aspect(.back, planned: withPortrait, known: withPortrait) - 9.0 / 16.0) < 0.001)
  }

  /// The Mac and the mobile app size the picture from these two values.
  @Test @MainActor func expandingACameraReshapesThePictureAndLeavesTheGridAspect() {
    let sizes = sixSizes([.back: CGSize(width: 720, height: 1280)])
    let state = AppState()
    state.clipSets = [ClipSet(
      timestamp: "set", date: Date(timeIntervalSince1970: 1_700_000_000), duration: 60,
      files: sizes.reduce(into: [:]) { $0[$1.key] = URL(fileURLWithPath: "/tmp/tescam-aspect-\($1.key.rawValue).mp4") },
      naturalSizes: sizes
    )]
    state.camerasDetected = Camera.hw4SixCamOrder
    state.rebuildTimelineForTesting()

    let expected: [(camera: Camera?, aspect: CGFloat)] = [(nil, 1.5), (.front, 4.0 / 3.0), (.back, 9.0 / 16.0), (nil, 1.5)]
    for (camera, aspect) in expected {
      if let camera { state.inspectCamera(camera) } else { state.showAllCameras() }
      #expect(abs(state.previewCanvasAspect - aspect) < 0.001)
      #expect(abs(state.gridCanvasAspect - 1.5) < 0.001)
    }
  }
}
