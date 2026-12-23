import Testing
import Foundation
import CoreGraphics
import Metal
import TescamTelemetry
@testable import Tescam

struct CameraFittingTests {
  /// Asymmetric cells like a 4-camera (2x2) and a 6-camera (3x2) canvas, with
  /// uneven offsets so any swapped axis or origin shows up.
  private let fourCells: [CGRect] = [
    CGRect(x: 0, y: 0, width: 1280, height: 720),
    CGRect(x: 1280, y: 0, width: 640, height: 720),
    CGRect(x: 0, y: 720, width: 1280, height: 360),
    CGRect(x: 1280, y: 720, width: 640, height: 360)
  ]
  private let sixCells: [CGRect] = [
    CGRect(x: 0, y: 0, width: 960, height: 540),
    CGRect(x: 960, y: 0, width: 480, height: 540),
    CGRect(x: 1440, y: 0, width: 480, height: 540),
    CGRect(x: 0, y: 540, width: 640, height: 300),
    CGRect(x: 640, y: 540, width: 640, height: 300),
    CGRect(x: 1280, y: 540, width: 640, height: 300)
  ]
  private let textures = [(1280, 960), (1448, 938), (640, 1080), (1920, 1080), (10, 10)]

  @Test func aspectFitLetterboxesWideSourceVertically() {
    let fitted = CameraFitting.aspectFit(cell: CGRect(x: 100, y: 50, width: 400, height: 400), textureWidth: 1600, textureHeight: 900)
    #expect(fitted == CGRect(x: 100, y: 137.5, width: 400, height: 225))
  }

  @Test func aspectFitPillarboxesTallSourceHorizontally() {
    let fitted = CameraFitting.aspectFit(cell: CGRect(x: 100, y: 50, width: 400, height: 400), textureWidth: 900, textureHeight: 1600)
    #expect(fitted == CGRect(x: 187.5, y: 50, width: 225, height: 400))
  }

  @Test func aspectFitReturnsDegenerateInputsUnchanged() {
    let cell = CGRect(x: 7, y: 9, width: 300, height: 200)
    #expect(CameraFitting.aspectFit(cell: cell, textureWidth: 0, textureHeight: 10) == cell)
    #expect(CameraFitting.aspectFit(cell: cell, textureWidth: 10, textureHeight: 0) == cell)
    let empty = CGRect(x: 7, y: 9, width: 0, height: 200)
    #expect(CameraFitting.aspectFit(cell: empty, textureWidth: 10, textureHeight: 10) == empty)
  }

  @Test func theFittedPictureKeepsItsShapeInsideItsCell() {
    for cell in fourCells + sixCells {
      for (w, h) in textures {
        let fitted = CameraFitting.aspectFit(cell: cell, textureWidth: w, textureHeight: h)
        #expect(cell.insetBy(dx: -1e-9, dy: -1e-9).contains(fitted))
        #expect(abs(fitted.width / fitted.height - CGFloat(w) / CGFloat(h)) < 1e-6)
        #expect(abs(fitted.midX - cell.midX) < 1e-6 && abs(fitted.midY - cell.midY) < 1e-6)
      }
    }
  }

  @Test func aspectFitKeepsTheTilesDepthRange() {
    let tile = MTLViewport(originX: 1, originY: 2, width: 300, height: 100, znear: 0.25, zfar: 0.75)
    let fitted = CameraFitting.aspectFit(tile: tile, textureWidth: 100, textureHeight: 100)
    #expect(fitted.znear == 0.25 && fitted.zfar == 0.75)
    #expect(fitted.width == 100 && fitted.originX == 101)
  }

  @Test func coreGraphicsConversionFlipsOnlyTheVerticalOrigin() {
    let canvasHeight: CGFloat = 1080
    for cell in fourCells {
      let cg = CameraFitting.coreGraphicsRect(fromTopLeft: cell, canvasHeight: canvasHeight)
      #expect(cg.minX == cell.minX && cg.width == cell.width && cg.height == cell.height)
      #expect(cg.minY == canvasHeight - cell.maxY)
      // Converting twice returns the Metal rect.
      #expect(CameraFitting.coreGraphicsRect(fromTopLeft: cg, canvasHeight: canvasHeight) == cell)
    }
    // Top-left cell lands at the top of a lower-left-origin canvas.
    let top = CameraFitting.coreGraphicsRect(fromTopLeft: fourCells[0], canvasHeight: canvasHeight)
    #expect(top.minY == 360)
  }

  // MARK: Route sampling

  private func frame(_ ms: Double, lat: Double, lon: Double, speed: Float = 0, heading: Double = 0) -> TelemetryFrame {
    var sei = SeiMetadata()
    sei.latitudeDeg = lat
    sei.longitudeDeg = lon
    sei.vehicleSpeedMps = speed
    sei.headingDeg = heading
    return TelemetryFrame(timestampMs: ms, sei: sei)
  }

  @Test func routeSamplingDropsDuplicatesMissingCoordinatesAndSameSecondFrames() {
    let timeline = TelemetryTimeline(frames: [
      frame(0, lat: 0, lon: 0),              // missing coordinate: dropped, second 0 consumed
      frame(500, lat: 51.5, lon: -0.1),      // same whole second as the first: dropped
      frame(1000, lat: 51.5, lon: -0.1, speed: 10, heading: 90), // first usable point
      frame(2000, lat: 51.5, lon: -0.1),     // same coordinate: dropped
      frame(3000, lat: 0, lon: 0),           // missing again: dropped
      frame(4000, lat: 51.5, lon: -0.1),     // same as last kept: dropped
      frame(5000, lat: 51.6, lon: -0.2, speed: 20)
    ])
    let route = CameraFitting.routePoints(from: timeline)
    #expect(route.count == 2)
    #expect(route[0].id == 0 && route[0].seconds == 1.0)
    #expect(route[0].coordinate == TelemetryCoordinate(latitude: 51.5, longitude: -0.1))
    #expect(abs(route[0].speedKmh - 36) < 1e-4)
    #expect(route[0].headingDeg == 90)
    #expect(route[1].id == 1 && route[1].seconds == 5.0)
  }

  @Test func routeSamplingTreatsWholeSecondBoundariesAsClipBoundaries() {
    let timeline = TelemetryTimeline(frames: [
      frame(999, lat: 10, lon: 10),    // second 0
      frame(1000, lat: 11, lon: 11),   // second 1 starts exactly at 1000 ms
      frame(1999.9, lat: 12, lon: 12), // still second 1: dropped
      frame(2000, lat: 12, lon: 12)    // second 2
    ])
    let route = CameraFitting.routePoints(from: timeline)
    #expect(route.map(\.seconds) == [0.999, 1.0, 2.0])
    #expect(route.map(\.id) == [0, 1, 2])
  }

  @Test func routeSamplingOfEmptyOrUnusableTimelinesIsEmpty() {
    #expect(CameraFitting.routePoints(from: TelemetryTimeline(frames: [])).isEmpty)
    let none = TelemetryTimeline(frames: [frame(0, lat: 0, lon: 0), frame(2000, lat: 0, lon: 0)])
    #expect(CameraFitting.routePoints(from: none).isEmpty)
  }

  // MARK: Shader library

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func sharedShaderLibraryResolvesBothEntryPoints() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    guard let library = MetalShaderLibrary.load(device: device) else {
      Issue.record("neither the bundled source nor the default library resolved")
      return
    }
    #expect(library.makeFunction(name: "vertex_main") != nil)
    #expect(library.makeFunction(name: "fragment_main") != nil)
  }
}
