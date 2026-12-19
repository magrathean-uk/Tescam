import Foundation
import CoreGraphics
import CoreText

/// One line of the engraved telemetry panel.
nonisolated struct TelemetryPanelRow: Equatable {
  let text: String
  let emphasized: Bool
}

/// How the finished movie is expected to be watched. The panel is sized so its
/// body text is `bodyPoints` tall when the whole canvas is shown
/// `width` points wide, which makes the same engraving legible on a phone
/// whether the canvas holds one camera or six.
nonisolated struct IntendedViewing: Equatable {
  /// Width in points of the movie on screen.
  var width: Double
  /// Smallest comfortable body text at that width.
  var bodyPoints: Double

  /// A phone held in landscape, movie full screen (about 852 pt wide). A phone
  /// in portrait shows a six-camera movie at about 390 pt, where no panel that
  /// leaves the cameras visible is legible; that is not the target.
  static let phoneLandscape = IntendedViewing(width: 852, bodyPoints: 10)
}

/// Geometry of the engraved telemetry panel, in canvas pixels with the origin
/// at the bottom left (the pixel-buffer context is y-up). Pure: text width is
/// supplied by a measuring closure, so layout is testable without Core Text.
nonisolated struct TelemetryPanelGeometry: Equatable {
  /// Canvas pixels per text point-size unit used for the rows.
  let bodySize: CGFloat
  let titleSize: CGFloat
  let padding: CGFloat
  let margin: CGFloat
  let rowStep: CGFloat
  let panel: CGRect
  /// Width available to text inside the panel.
  let textWidth: CGFloat
  /// Baseline of each row, bottom-left origin, first row at the top.
  let baselines: [CGFloat]

  /// Floor for text on small canvases, in canvas pixels.
  static let minimumBodySize: CGFloat = 12
  static let maxWidthFraction: CGFloat = 0.45
  static let maxHeightFraction: CGFloat = 0.36

  /// Sizes that depend on the canvas and viewing only.
  static func baseBodySize(canvas: CGSize, viewing: IntendedViewing) -> CGFloat {
    guard canvas.width > 0, viewing.width > 0 else { return minimumBodySize }
    let wanted = CGFloat(viewing.bodyPoints * Double(canvas.width) / viewing.width)
    return max(minimumBodySize, wanted.rounded())
  }

  /// Distance from the canvas edge. Fixed by the canvas and viewing, not by
  /// the text size, so the corner stays put when text shrinks to fit.
  static func margin(canvas: CGSize, viewing: IntendedViewing) -> CGFloat {
    (baseBodySize(canvas: canvas, viewing: viewing) * 1.6).rounded()
  }

  /// Panel for `rows`. `measure(row, size)` is the text's width at that size.
  /// Reserves the measured width and the rows' height; if that would pass
  /// 45 % of the canvas width or 36 % of its height, text shrinks (not below
  /// the floor) and anything still too wide is truncated at draw time.
  static func make(
    canvas: CGSize,
    rows: [TelemetryPanelRow],
    viewing: IntendedViewing = .phoneLandscape,
    measure: (TelemetryPanelRow, CGFloat) -> CGFloat
  ) -> TelemetryPanelGeometry {
    var body = baseBodySize(canvas: canvas, viewing: viewing)
    let baseMargin = margin(canvas: canvas, viewing: viewing)
    let maxWidth = canvas.width * maxWidthFraction
    let maxHeight = canvas.height * maxHeightFraction

    func build(_ size: CGFloat) -> (TelemetryPanelGeometry, fitsWidth: Bool, fitsHeight: Bool) {
      let title = (size * 1.19).rounded()
      let padding = (size * 0.75).rounded()
      let margin = baseMargin
      let step = (size * 1.5).rounded()
      let widest = rows.map { measure($0, $0.emphasized ? title : size) }.max() ?? 0
      let height = padding * 2 + step * CGFloat(max(1, rows.count)) - (step - title)
      let desiredWidth = widest + padding * 2
      let width = min(max(desiredWidth, padding * 2 + size * 8), maxWidth)
      let panel = CGRect(
        x: margin,
        y: max(margin, canvas.height - margin - height),
        width: width,
        height: height
      )
      // First baseline sits one title height below the padded top edge.
      let top = panel.maxY - padding
      let baselines = rows.indices.map { index in top - title * 0.82 - CGFloat(index) * step }
      let geometry = TelemetryPanelGeometry(
        bodySize: size, titleSize: title, padding: padding, margin: margin, rowStep: step,
        panel: panel, textWidth: width - padding * 2, baselines: baselines
      )
      return (geometry, desiredWidth <= maxWidth + 0.5, height <= maxHeight + 0.5)
    }

    var result = build(body)
    // Shrink in whole pixels until the panel fits its share of the canvas.
    while (!result.fitsWidth || !result.fitsHeight) && body > minimumBodySize {
      body = max(minimumBodySize, body - max(1, (body * 0.05).rounded()))
      result = build(body)
    }
    return result.0
  }

  /// The most a panel for `rowCount` rows can take, anchored where the real
  /// panel is anchored (top left). The UI can show this region before
  /// engraving; the drawn panel always lies inside it and shares its corner.
  static func indicativeBounds(canvas: CGSize, rowCount: Int, viewing: IntendedViewing = .phoneLandscape) -> CGRect {
    let size = baseBodySize(canvas: canvas, viewing: viewing)
    let title = (size * 1.19).rounded()
    let padding = (size * 0.75).rounded()
    let step = (size * 1.5).rounded()
    let margin = margin(canvas: canvas, viewing: viewing)
    let height = min(padding * 2 + step * CGFloat(max(1, rowCount)) - (step - title), canvas.height * maxHeightFraction)
    return CGRect(
      x: margin, y: max(margin, canvas.height - margin - height),
      width: canvas.width * maxWidthFraction, height: height
    )
  }
}

/// Draws the panel with Core Text, which is safe on the export's background
/// queue on both macOS and iOS (AppKit and UIKit drawing are not). No symbols:
/// every row carries its own label, so there is no icon gutter to leave empty
/// and the two platforms draw identical rows.
///
/// Fonts are cached per size. Laid-out lines are not: most rows change on
/// nearly every frame, and keeping them saved about 4 % of the drawing time in
/// `script/measure_overlay.sh cost`, which is not worth the state.
nonisolated final class TelemetryPanelRenderer: @unchecked Sendable {
  private let lock = NSLock()
  private var fonts: [CGFloat: CTFont] = [:]

  private static let background = CGColor(red: 0, green: 0, blue: 0, alpha: 0.68)
  private static let outline = CGColor(red: 1, green: 1, blue: 1, alpha: 0.22)
  private static let titleColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.97)
  private static let bodyColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.90)

  init() {}

  private func font(size: CGFloat) -> CTFont {
    if let cached = fonts[size] { return cached }
    let created = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
    fonts[size] = created
    return created
  }

  private func line(for row: TelemetryPanelRow, size: CGFloat) -> CTLine {
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font(size: size),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): row.emphasized ? Self.titleColor : Self.bodyColor
    ]
    return CTLineCreateWithAttributedString(NSAttributedString(string: row.text, attributes: attributes))
  }

  /// Draws the panel and returns where it went.
  @discardableResult
  func draw(
    rows: [TelemetryPanelRow],
    canvas: CGSize,
    in context: CGContext,
    viewing: IntendedViewing = .phoneLandscape
  ) -> TelemetryPanelGeometry {
    lock.lock()
    defer { lock.unlock() }
    let geometry = TelemetryPanelGeometry.make(canvas: canvas, rows: rows, viewing: viewing) { row, size in
      CGFloat(CTLineGetTypographicBounds(self.line(for: row, size: size), nil, nil, nil))
    }
    // Measuring built a line per row and size tried; the final size is built once more here.
    context.saveGState()
    context.setFillColor(Self.background)
    context.fill(geometry.panel)
    context.setStrokeColor(Self.outline)
    context.stroke(geometry.panel, width: max(1, (geometry.bodySize / 16).rounded()))
    context.textMatrix = .identity
    context.clip(to: geometry.panel)
    for (index, row) in rows.enumerated() {
      let size = row.emphasized ? geometry.titleSize : geometry.bodySize
      var drawn = line(for: row, size: size)
      if CGFloat(CTLineGetTypographicBounds(drawn, nil, nil, nil)) > geometry.textWidth,
         let token = truncationToken(size: size, emphasized: row.emphasized),
         let shortened = CTLineCreateTruncatedLine(drawn, Double(geometry.textWidth), .end, token) {
        drawn = shortened
      }
      context.textPosition = CGPoint(x: geometry.panel.minX + geometry.padding, y: geometry.baselines[index])
      CTLineDraw(drawn, context)
    }
    context.restoreGState()
    return geometry
  }

  private func truncationToken(size: CGFloat, emphasized: Bool) -> CTLine? {
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font(size: size),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): emphasized ? Self.titleColor : Self.bodyColor
    ]
    return CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
  }
}
