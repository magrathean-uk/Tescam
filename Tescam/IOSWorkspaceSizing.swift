import CoreGraphics

/// Chooses how the iPhone/iPad workspace is arranged, from the area the footage
/// can actually fill rather than from size class or orientation.
///
/// Two arrangements compete:
/// - stacked: the picture across the top, transport under it, the grouped
///   controls scrolling below with Export in a bottom bar;
/// - side column: the picture beside a narrow column that holds all controls.
///
/// Each is scored by the fitted canvas it leaves (the camera plan's own aspect
/// ratio, fitted without cropping) after the controls it must keep are reserved.
/// Pure geometry: no view state, no platform types.
nonisolated enum IOSWorkspaceSizing {
  enum Arrangement: Equatable {
    case stacked
    case sideColumn(controlWidth: CGFloat)

    var isSideColumn: Bool {
      if case .sideColumn = self { return true }
      return false
    }
  }

  struct Insets: Equatable {
    var top: CGFloat = 0
    var leading: CGFloat = 0
    var bottom: CGFloat = 0
    var trailing: CGFloat = 0
  }

  struct Decision: Equatable {
    let arrangement: Arrangement
    /// Fitted canvas each arrangement would give, for tests and diagnostics.
    let stackedCanvas: CGSize
    let sideCanvas: CGSize
    /// The event list may stand beside the picture without making it too small.
    let fitsEventSidebar: Bool

    var canvas: CGSize { arrangement == .stacked ? stackedCanvas : sideCanvas }
  }

  // Controls that stay next to the picture. Native controls set their own size;
  // these are the heights they occupy, kept in one place.
  /// Play/pause row (extra-large circular button plus its vertical padding).
  static let transportHeight: CGFloat = 72
  /// Export button bar (large prominent button, the 44 pt plan line and padding).
  static let exportBarHeight: CGFloat = 102
  /// One-line recording clock between the picture and the transport.
  static let captionHeight: CGFloat = 24
  /// Form height the stacked arrangement keeps for its scrolling controls
  /// (the timeline and a first row or two of the export range).
  static let minimumFormHeight: CGFloat = 240
  /// Inline navigation bar the stacked arrangement shows; the side column hides it.
  static let navigationBarHeight: CGFloat = 44
  /// Vertical padding above the picture (stacked) or around it (side column).
  static let pictureInset: CGFloat = 8
  /// Stacked must beat the side column by this factor to be chosen: when the gain
  /// is marginal the side column keeps every control on screen without scrolling.
  static let stackedAdvantage: CGFloat = 1.15
  /// Width of the event sidebar beside the picture.
  static let eventSidebarWidth: CGFloat = 280
  /// The picture keeps at least this width beside the event sidebar; below it the
  /// events open in a sheet, which leaves the picture alone.
  static let minimumPictureWidthBesideSidebar: CGFloat = 700
  /// The tallest inset the home indicator takes. A taller bottom inset is the keyboard.
  static let homeIndicatorInset: CGFloat = 34

  /// How much of the bottom safe area is the keyboard.
  static func keyboardOverlap(bottomInset: CGFloat) -> CGFloat {
    max(0, bottomInset - homeIndicatorInset)
  }

  /// The largest size of the given aspect ratio (width / height) that fits inside
  /// `available` without cropping. Empty when there is no room or no aspect.
  static func fitted(aspect: CGFloat, in available: CGSize) -> CGSize {
    guard aspect > 0, aspect.isFinite, available.width > 0, available.height > 0 else { return .zero }
    let widthLimited = CGSize(width: available.width, height: available.width / aspect)
    if widthLimited.height <= available.height { return widthLimited }
    return CGSize(width: available.height * aspect, height: available.height)
  }

  /// Width of the control column in the side arrangement: as narrow as the
  /// controls allow, wider only when the window is.
  static func controlColumnWidth(usableWidth: CGFloat) -> CGFloat {
    min(max(340, usableWidth * 0.34), 440)
  }

  /// Picture size in the stacked arrangement inside `usable` (the area below any
  /// navigation bar and clear of the home indicator).
  static func stackedCanvas(aspect: CGFloat, usable: CGSize, pagePadding: CGFloat) -> CGSize {
    let reserved = pictureInset + captionHeight + transportHeight + minimumFormHeight + exportBarHeight
    return fitted(
      aspect: aspect,
      in: CGSize(width: usable.width - pagePadding * 2, height: usable.height - reserved)
    )
  }

  /// Picture size in the side-column arrangement inside `usable`.
  static func sideCanvas(aspect: CGFloat, usable: CGSize, pagePadding: CGFloat, sidebarWidth: CGFloat = 0) -> CGSize {
    let column = controlColumnWidth(usableWidth: usable.width)
    return fitted(
      aspect: aspect,
      in: CGSize(
        width: usable.width - column - sidebarWidth - pagePadding * 2,
        height: usable.height - pictureInset * 2
      )
    )
  }

  /// - Parameters:
  ///   - window: the whole window including safe areas, independent of whether the
  ///     navigation bar is showing (so the choice cannot flip when the bar hides).
  ///   - safeInsets: the window's own safe-area insets (status bar, home indicator,
  ///     landscape sensor housing), without the navigation bar. The bottom one may
  ///     include the keyboard, which is left out of the decision: the workspace must
  ///     not change shape under a time that is being typed.
  ///   - canvasAspect: width / height of the camera plan's canvas. Expanding one
  ///     camera does not change it, so the arrangement stays.
  static func decide(
    window: CGSize,
    safeInsets: Insets,
    canvasAspect: CGFloat,
    pagePadding: CGFloat
  ) -> Decision {
    let width = window.width - safeInsets.leading - safeInsets.trailing
    let height = window.height - safeInsets.top - safeInsets.bottom + keyboardOverlap(bottomInset: safeInsets.bottom)
    let stacked = stackedCanvas(
      aspect: canvasAspect,
      usable: CGSize(width: width, height: height - navigationBarHeight),
      pagePadding: pagePadding
    )
    let side = sideCanvas(
      aspect: canvasAspect,
      usable: CGSize(width: width, height: height),
      pagePadding: pagePadding
    )
    let besideSidebar = sideCanvas(
      aspect: canvasAspect,
      usable: CGSize(width: width, height: height),
      pagePadding: pagePadding,
      sidebarWidth: eventSidebarWidth
    )
    let stackedWins = area(stacked) > area(side) * stackedAdvantage
    return Decision(
      arrangement: stackedWins ? .stacked : .sideColumn(controlWidth: controlColumnWidth(usableWidth: width)),
      stackedCanvas: stacked,
      sideCanvas: side,
      fitsEventSidebar: !stackedWins
        && besideSidebar.width >= minimumPictureWidthBesideSidebar
        && area(stacked) <= area(besideSidebar) * stackedAdvantage
    )
  }

  /// Width / height of what the preview draws: the plan's canvas, or the one
  /// expanded camera's own frame. Falls back to the plan canvas for a camera
  /// without a known size.
  static func canvasAspect(plan: CameraLayoutPlan, expanded: Camera?, naturalSizes: [Camera: CGSize]) -> CGFloat {
    if let expanded, let size = naturalSizes[expanded], size.width > 0, size.height > 0 {
      return size.width / size.height
    }
    guard plan.canvasSize.width > 0, plan.canvasSize.height > 0 else { return 16.0 / 9.0 }
    return plan.canvasSize.width / plan.canvasSize.height
  }

  private static func area(_ size: CGSize) -> CGFloat { size.width * size.height }
}

extension AppState {
  /// Width / height of what the player draws, from the real camera plan (or the
  /// one expanded camera). Sizes the picture on every platform.
  var previewCanvasAspect: CGFloat { canvasAspect(expanded: inspectedCamera) }

  /// Width / height of the whole camera grid, whichever camera is expanded. The
  /// iPhone/iPad arrangement is chosen from this.
  var gridCanvasAspect: CGFloat { canvasAspect(expanded: nil) }

  private func canvasAspect(expanded: Camera?) -> CGFloat {
    let cameras = Set(gridPreviewCameras)
    let plan = CameraLayoutPlan.build(
      requestedProfile: layoutRequest,
      detectedCameras: cameras,
      enabledCameras: cameras,
      naturalSizes: currentPreviewNaturalSizes
    )
    return IOSWorkspaceSizing.canvasAspect(
      plan: plan,
      expanded: expanded,
      naturalSizes: currentPreviewNaturalSizes
    )
  }
}
