import CoreGraphics

/// How the Mac player and its control dock share the detail column.
///
/// The picture takes the camera plan's own shape, fitted into the width of the
/// column and the height the dock leaves after it is measured. One rule, one
/// place: there is no separate reserve for the dock and no second limit inside the
/// preview card. The dock is measured by the layout; when it would squeeze the
/// picture below a usable size its secondary details fold away. What still does not
/// fit scrolls inside the dock, so its last control can always be reached.
nonisolated enum MacPlayerSizing {
  /// The picture keeps at least this height (or its natural height when smaller)
  /// before the dock's secondary details give way.
  static let minimumPlayerHeight: CGFloat = 220
  /// The picture never shrinks below this while the dock stays reachable.
  static let floorPlayerHeight: CGFloat = 120
  /// What a scrolling dock keeps in a column too short even for that picture, for
  /// example under several notices.
  static let minimumDockHeight: CGFloat = 120

  struct Arrangement: Equatable {
    /// Picture size; its origin is `playerOrigin`.
    let player: CGSize
    let playerOrigin: CGPoint
    let dockOrigin: CGPoint
    let dockSize: CGSize

    var playerFrame: CGRect { CGRect(origin: playerOrigin, size: player) }
    var dockFrame: CGRect { CGRect(origin: dockOrigin, size: dockSize) }
  }

  /// The tallest the dock may be while the picture keeps `minimumPlayerHeight`
  /// (or all of its natural height, if that is less).
  static func dockBudget(bounds: CGSize, contentWidth: CGFloat, aspect: CGFloat, spacing: CGFloat) -> CGFloat {
    let naturalHeight = aspect > 0 ? contentWidth / aspect : minimumPlayerHeight
    let wanted = min(naturalHeight, minimumPlayerHeight)
    return max(0, bounds.height - spacing - wanted)
  }

  /// The height the dock gets. `measure` returns the dock's height for the height it is
  /// offered: its own when it fits, all of the offer when it has to scroll.
  static func dockHeight(
    bounds: CGSize, contentWidth: CGFloat, aspect: CGFloat, spacing: CGFloat, measure: (CGFloat) -> CGFloat
  ) -> CGFloat {
    let budget = dockBudget(bounds: bounds, contentWidth: contentWidth, aspect: aspect, spacing: spacing)
    let wanted = measure(budget)
    if wanted < budget { return wanted }
    // The picture gives way down to its floor before the dock scrolls.
    let room = max(0, bounds.height - spacing)
    let naturalHeight = aspect > 0 ? contentWidth / aspect : floorPlayerHeight
    let limit = max(room - min(naturalHeight, floorPlayerHeight), min(room, minimumDockHeight))
    return min(limit, measure(limit))
  }

  /// Places the picture and the measured dock one under the other with no band
  /// between them. The pair is centred in the column, so any slack is outside it.
  static func arrange(
    bounds: CGSize,
    maxContentWidth: CGFloat,
    aspect: CGFloat,
    spacing: CGFloat,
    dockHeight: CGFloat
  ) -> Arrangement {
    let contentWidth = max(0, min(bounds.width, maxContentWidth))
    var availableHeight = max(0, bounds.height - spacing - dockHeight)
    if availableHeight < floorPlayerHeight {
      let floor = min(floorPlayerHeight, bounds.height - spacing - min(dockHeight, minimumDockHeight))
      availableHeight = max(availableHeight, floor)
    }
    let player = IOSWorkspaceSizing.fitted(aspect: aspect, in: CGSize(width: contentWidth, height: availableHeight))
    let groupHeight = player.height + spacing + dockHeight
    let top = max(0, (bounds.height - groupHeight) / 2)
    let left = (bounds.width - contentWidth) / 2
    return Arrangement(
      player: player,
      playerOrigin: CGPoint(x: left + (contentWidth - player.width) / 2, y: top),
      dockOrigin: CGPoint(x: left, y: top + player.height + spacing),
      dockSize: CGSize(width: contentWidth, height: dockHeight)
    )
  }
}

/// Which window frame to open at: the remembered one if enough of it is still on a
/// screen, resized to the window's limits; otherwise the default, centred. Never
/// larger than the visible part of the screen.
nonisolated enum MacWindowGeometry {
  static let defaultSize = CGSize(width: 1440, height: 900)
  /// The smallest window content, also the limit while the window is resized. It
  /// fits beside another window on a laptop screen set to larger text.
  static let minimumSize = CGSize(width: 860, height: 600)
  /// Below this width the event browser gives its column to the footage.
  static let eventBrowserMinimumWidth: CGFloat = 1100
  /// How much of a remembered frame must still be on a screen to be worth using.
  static let minimumVisible = CGSize(width: 200, height: 120)

  static func openingFrame(
    saved: CGRect?,
    screens: [CGRect],
    minimumSize: CGSize = MacWindowGeometry.minimumSize,
    defaultSize: CGSize = MacWindowGeometry.defaultSize
  ) -> CGRect {
    guard let primary = screens.first else {
      return CGRect(origin: .zero, size: defaultSize)
    }
    if let saved, saved.width.isFinite, saved.height.isFinite, saved.minX.isFinite, saved.minY.isFinite,
       let screen = bestScreen(for: saved, in: screens) {
      let width = min(max(saved.width, minimumSize.width), screen.width)
      let height = min(max(saved.height, minimumSize.height), screen.height)
      var frame = CGRect(x: saved.minX, y: saved.maxY - height, width: width, height: height)
      // Keep the title bar (the top edge) reachable and the window inside the screen.
      frame.origin.x = min(max(frame.minX, screen.minX), max(screen.minX, screen.maxX - width))
      frame.origin.y = min(max(frame.minY, screen.minY), max(screen.minY, screen.maxY - height))
      return frame
    }
    let size = CGSize(
      width: min(defaultSize.width, primary.width),
      height: min(defaultSize.height, primary.height)
    )
    return CGRect(
      x: primary.midX - size.width / 2,
      y: primary.midY - size.height / 2,
      width: size.width,
      height: size.height
    )
  }

  /// The screen showing most of `frame`, if the visible part is large enough.
  private static func bestScreen(for frame: CGRect, in screens: [CGRect]) -> CGRect? {
    let best = screens
      .map { (screen: $0, overlap: $0.intersection(frame)) }
      .filter { !$0.overlap.isNull }
      .max { $0.overlap.width * $0.overlap.height < $1.overlap.width * $1.overlap.height }
    guard let best,
          best.overlap.width >= min(minimumVisible.width, frame.width),
          best.overlap.height >= min(minimumVisible.height, frame.height) else { return nil }
    return best.screen
  }
}
