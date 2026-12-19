import CoreGraphics
import Foundation
import Metal
import TescamTelemetry

/// Pure camera-fitting maths shared by the live preview (`MetalRenderer`) and
/// the native export (`MetalExportCompositor`, `ExportOverlayDrawing`).
///
/// Everything here works in the caller's own coordinate space and never flips an
/// axis. Metal viewports and the export's `metalBoundsByCamera` have their origin
/// at the upper left; Core Graphics export bounds (`boundsByCamera`) have it at
/// the lower left. `coreGraphicsRect(fromTopLeft:canvasHeight:)` is the one place
/// that converts, and callers name it explicitly at the boundary.
nonisolated enum CameraFitting {
  /// Aspect-fits a `textureWidth` x `textureHeight` image into `cell`, centred.
  /// A degenerate texture or cell returns `cell` unchanged. The result keeps the
  /// cell's origin convention (letterbox insets are added to the cell origin).
  static func aspectFit(cell: CGRect, textureWidth: Int, textureHeight: Int) -> CGRect {
    guard textureWidth > 0, textureHeight > 0, cell.width > 0, cell.height > 0 else {
      return cell
    }
    let sourceAspect = Double(textureWidth) / Double(textureHeight)
    let cellAspect = Double(cell.width) / Double(cell.height)
    if sourceAspect > cellAspect {
      let fittedHeight = Double(cell.width) / sourceAspect
      let yInset = (Double(cell.height) - fittedHeight) / 2
      return CGRect(x: Double(cell.minX), y: Double(cell.minY) + yInset, width: Double(cell.width), height: fittedHeight)
    } else {
      let fittedWidth = Double(cell.height) * sourceAspect
      let xInset = (Double(cell.width) - fittedWidth) / 2
      return CGRect(x: Double(cell.minX) + xInset, y: Double(cell.minY), width: fittedWidth, height: Double(cell.height))
    }
  }

  /// Aspect-fits into a Metal viewport tile, keeping its depth range.
  static func aspectFit(tile: MTLViewport, textureWidth: Int, textureHeight: Int) -> MTLViewport {
    let cell = CGRect(x: tile.originX, y: tile.originY, width: tile.width, height: tile.height)
    let fitted = aspectFit(cell: cell, textureWidth: textureWidth, textureHeight: textureHeight)
    return MTLViewport(
      originX: Double(fitted.minX), originY: Double(fitted.minY),
      width: Double(fitted.width), height: Double(fitted.height),
      znear: tile.znear, zfar: tile.zfar
    )
  }

  /// Converts a top-left-origin cell (Metal) to the lower-left-origin rect Core
  /// Graphics draws into on a canvas `canvasHeight` tall.
  static func coreGraphicsRect(fromTopLeft cell: CGRect, canvasHeight: CGFloat) -> CGRect {
    CGRect(x: cell.minX, y: canvasHeight - cell.maxY, width: cell.width, height: cell.height)
  }

  /// Builds a deduplicated route from a parsed telemetry timeline. Skips frames
  /// inside the same whole second, frames without a usable coordinate and frames
  /// whose coordinate did not move.
  static func routePoints(from timeline: TelemetryTimeline) -> [TelemetryRoutePoint] {
    var points: [TelemetryRoutePoint] = []
    points.reserveCapacity(min(240, timeline.frames.count))
    var lastWholeSecond = -1
    var lastCoordinate: TelemetryCoordinate?
    for frame in timeline.frames {
      let seconds = Int((frame.timestampMs / 1000.0).rounded(.down))
      guard seconds != lastWholeSecond else { continue }
      lastWholeSecond = seconds
      let coordinate = TelemetryCoordinate(
        latitude: frame.sei.latitudeDeg,
        longitude: frame.sei.longitudeDeg
      )
      guard coordinate.isUsable, coordinate != lastCoordinate else { continue }
      lastCoordinate = coordinate
      points.append(
        TelemetryRoutePoint(
          id: points.count,
          seconds: frame.timestampMs / 1000.0,
          coordinate: coordinate,
          speedKmh: Double(frame.sei.vehicleSpeedMps) * 3.6,
          headingDeg: frame.sei.headingDeg
        )
      )
    }
    return points
  }
}

/// Finds the shader library for both app targets. Each compiles
/// MetalShaders.metal into its default library (`vertex_main`, `fragment_main`);
/// the bundled source, when present, is compiled first so a stale default library
/// never wins. Any lookup or compile failure falls back to the default library.
nonisolated enum MetalShaderLibrary {
  static func load(device: MTLDevice) -> MTLLibrary? {
    #if SWIFT_PACKAGE
    let bundle = Bundle.module
    #else
    let bundle = Bundle.main
    #endif
    guard let url = bundle.url(forResource: "MetalShaders", withExtension: "metal"),
          let source = try? String(contentsOf: url, encoding: .utf8),
          let library = try? device.makeLibrary(source: source, options: nil) else {
      return device.makeDefaultLibrary()
    }
    return library
  }
}
