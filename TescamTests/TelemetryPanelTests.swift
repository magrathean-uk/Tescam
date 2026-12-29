import CoreGraphics
import Foundation
import Testing
import TescamTelemetry
@testable import Tescam

/// The engraved telemetry panel is sized from the canvas and the intended
/// viewing, reserves what its rows need, and draws the same rows on both
/// native rendering paths (#31).
struct TelemetryPanelTests {
  private let sixCamera = CGSize(width: 4344, height: 1876)
  private let fourCamera = CGSize(width: 2896, height: 1876)
  private let single = CGSize(width: 640, height: 480)
  /// Canvases on which six rows at the smallest text pass the panel's share of the height.
  private let small = [CGSize(width: 512, height: 288), CGSize(width: 320, height: 180)]

  private func rows(_ texts: [String]) -> [TelemetryPanelRow] {
    texts.enumerated().map { TelemetryPanelRow(text: $1, emphasized: $0 == 0) }
  }

  /// A stand-in for Core Text: width proportional to length and size.
  private func measure(_ row: TelemetryPanelRow, _ size: CGFloat) -> CGFloat { CGFloat(row.text.count) * size * 0.55 }

  private let detailed = ["2026-01-01  00:00:07", "Speed 54.3 km/h    Pedal 12%", "Brake Off    Gear D    Assist Off",
                          "Steer -12 deg    Heading 271 deg", "GPS 37.12345, -122.12345", "Signal Left    G -0.12/0.03/0.98"]

  @Test func bodyTextKeepsItsSizeOnAPhoneWhateverTheCanvas() {
    for canvas in [fourCamera, sixCamera] {
      let size = TelemetryPanelGeometry.baseBodySize(canvas: canvas, viewing: .phoneLandscape)
      let atPhone = Double(size) * IntendedViewing.phoneLandscape.width / Double(canvas.width)
      #expect(abs(atPhone - IntendedViewing.phoneLandscape.bodyPoints) < 0.2, "\(canvas): \(atPhone) pt")
    }
    // The old fixed 16 px was under 5 pt on a phone for the four-camera canvas.
    #expect(16.0 * 852 / 2896 < 5)
  }

  @Test func smallCanvasesKeepALegibleFloor() {
    #expect(TelemetryPanelGeometry.baseBodySize(canvas: single, viewing: .phoneLandscape) >= TelemetryPanelGeometry.minimumBodySize)
  }

  @Test func panelReservesTheMeasuredWidthNotAFixedOne() {
    let short = TelemetryPanelGeometry.make(canvas: sixCamera, rows: rows(["12:00", "a"]), measure: measure)
    let long = TelemetryPanelGeometry.make(canvas: sixCamera, rows: rows(detailed), measure: measure)
    #expect(short.panel.width < long.panel.width)
    #expect(long.panel.width <= sixCamera.width * TelemetryPanelGeometry.maxWidthFraction + 0.5)
    #expect(long.panel.height < sixCamera.height * TelemetryPanelGeometry.maxHeightFraction + 0.5)
    // Fewer rows reserve less height.
    let three = TelemetryPanelGeometry.make(canvas: sixCamera, rows: rows(Array(detailed.prefix(3))), measure: measure)
    #expect(three.panel.height < long.panel.height)
  }

  @Test func overlongRowsShrinkTextThenStayInsideTheCap() {
    let huge = rows(["2026-01-01  00:00:07  (Stale: nearest sample 12.3 s away, check the file)"] + detailed.dropFirst())
    let geometry = TelemetryPanelGeometry.make(canvas: fourCamera, rows: huge, measure: { r, s in CGFloat(r.text.count) * s * 0.9 })
    #expect(geometry.panel.width <= fourCamera.width * TelemetryPanelGeometry.maxWidthFraction + 0.5)
    #expect(geometry.bodySize >= TelemetryPanelGeometry.minimumBodySize)
    #expect(geometry.bodySize < TelemetryPanelGeometry.baseBodySize(canvas: fourCamera, viewing: .phoneLandscape))
  }

  @Test func panelStaysInsideTheCanvasAtTheTopLeft() {
    for canvas in [single, fourCamera, sixCamera] {
      let g = TelemetryPanelGeometry.make(canvas: canvas, rows: rows(detailed), measure: measure)
      #expect(CGRect(origin: .zero, size: canvas).contains(g.panel), "\(canvas)")
      #expect(g.panel.minX > 0 && g.panel.maxY < canvas.height, "\(canvas)")
      // Rows are inside the panel, first at the top, each below the previous.
      #expect(g.baselines.count == detailed.count)
      #expect(g.baselines.first! < g.panel.maxY && g.baselines.last! > g.panel.minY, "\(canvas)")
      #expect(zip(g.baselines, g.baselines.dropFirst()).allSatisfy { $0 > $1 })
    }
  }

  @Test func indicatedPlacementContainsTheDrawnPanelAndSharesItsCorner() {
    for canvas in small + [single, fourCamera, sixCamera] {
      for texts in [detailed, Array(detailed.prefix(3)), ["x"]] {
        let drawn = TelemetryPanelGeometry.make(canvas: canvas, rows: rows(texts), measure: measure)
        let indicated = TelemetryPanelGeometry.indicativeBounds(canvas: canvas, rowCount: texts.count)
        #expect(indicated.insetBy(dx: -0.5, dy: -0.5).contains(drawn.panel), "\(canvas) \(texts.count) rows")
        #expect(indicated.minX == drawn.panel.minX)
        #expect(abs(indicated.maxY - drawn.panel.maxY) < 1)
      }
    }
  }

  // MARK: Rows

  private func model(speedMps: Float = 15) -> TelemetryReading {
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = speedMps
    sei.latitudeDeg = 51.5
    sei.longitudeDeg = -0.12
    let timeline = TelemetryTimeline(frames: [TelemetryFrame(timestampMs: 0, sei: sei, isTimeEstimated: false)])
    return TelemetryReading.resolve(timeline: timeline, source: nil, localSeconds: 0)
  }

  @Test func everyRowNamesItsValueSoNoIconColumnIsNeeded() {
    let detailedRows = TelemetryPanelRow.rows(reading: model(), timestampText: "T", mode: .detailed, speedUnit: .kilometersPerHour)
    #expect(detailedRows.count == 6)
    #expect(detailedRows[0] == TelemetryPanelRow(text: "T", emphasized: true))
    #expect(detailedRows.dropFirst().allSatisfy { !$0.emphasized })
    for (row, label) in zip(detailedRows.dropFirst(), ["Speed", "Brake", "Steer", "GPS", "Signal"]) {
      #expect(row.text.hasPrefix(label), "\(row.text)")
    }
    let minimalRows = TelemetryPanelRow.rows(reading: model(), timestampText: "T", mode: .minimal, speedUnit: .milesPerHour)
    #expect(minimalRows.count == 3)
    #expect(minimalRows[1].text.hasPrefix("Speed ") && minimalRows[1].text.contains("mph"))
    #expect(minimalRows[2].text.hasPrefix("Assist "))
  }

  @Test func missingTelemetryStillShowsTheClockAndWhy() {
    let reading = TelemetryReading.unavailable(source: nil, requestedSeconds: 0)
    let result = TelemetryPanelRow.rows(reading: reading, timestampText: "T", mode: .detailed, speedUnit: .kilometersPerHour)
    #expect(result.count == 3)
    #expect(result[0].text == "T")
    #expect(result[1].text == "No vehicle telemetry")
  }

  @Test func staleValuesAreFlaggedOnTheClockRow() {
    var sei = SeiMetadata(); sei.vehicleSpeedMps = 5
    let timeline = TelemetryTimeline(frames: [TelemetryFrame(timestampMs: 0, sei: sei, isTimeEstimated: false), TelemetryFrame(timestampMs: 30_000, sei: sei, isTimeEstimated: false)])
    let stale = TelemetryReading.resolve(timeline: timeline, source: nil, localSeconds: 15)
    let result = TelemetryPanelRow.rows(reading: stale, timestampText: "T", mode: .minimal, speedUnit: .kilometersPerHour)
    #expect(result[0].text.hasPrefix("T  (Stale"))
  }

  @Test func indicatedPlacementContainsWhatIsDrawnOnSmallCanvasesInEveryState() {
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = 15
    let far = TelemetryTimeline(frames: [TelemetryFrame(timestampMs: 0, sei: sei, isTimeEstimated: false), TelemetryFrame(timestampMs: 30_000, sei: sei, isTimeEstimated: false)])
    let stale = TelemetryReading.resolve(timeline: far, source: nil, localSeconds: 15)
    #expect(stale.status == .stale)
    let readings = [("current", model()), ("stale", stale), ("missing", .unavailable(source: nil, requestedSeconds: 0))]

    for canvas in small {
      for mode in [ExportTelemetryHUDMode.detailed, .minimal] {
        let indicated = TelemetryPanelGeometry.indicativeBounds(canvas: canvas, rowCount: mode.indicativeRowCount)
        #expect(CGRect(origin: .zero, size: canvas).contains(indicated), "\(canvas) \(mode)")
        for (name, reading) in readings {
          let texts = TelemetryPanelRow.rows(reading: reading, timestampText: "2026-01-01  00:00:07", mode: mode, speedUnit: .kilometersPerHour)
          let drawn = TelemetryPanelRenderer().draw(rows: texts, canvas: canvas, in: context(canvas)).panel
          #expect(indicated.insetBy(dx: -0.5, dy: -0.5).contains(drawn), "\(canvas) \(mode) \(name): \(drawn) in \(indicated)")
          #expect(indicated.minX == drawn.minX && abs(indicated.maxY - drawn.maxY) < 1, "\(canvas) \(mode) \(name)")
          // With every row there the text is at its floor, so the height is not only enough but exact.
          if texts.count == mode.indicativeRowCount { #expect(indicated.height == drawn.height, "\(canvas) \(mode) \(name)") }
        }
      }
    }
  }

  // MARK: Drawing

  private func context(_ size: CGSize) -> CGContext {
    CGContext(
      data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
  }

  private func bytes(_ ctx: CGContext) -> [UInt8] {
    Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: ctx.bytesPerRow * ctx.height))
  }

  @Test func drawingChangesOnlyPixelsInsideThePanel() {
    let canvas = CGSize(width: 1448, height: 938)
    let ctx = context(canvas)
    ctx.setFillColor(CGColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1))
    ctx.fill(CGRect(origin: .zero, size: canvas))
    let before = bytes(ctx)
    let g = TelemetryPanelRenderer().draw(rows: rows(detailed), canvas: canvas, in: ctx)
    let after = bytes(ctx)
    let stride = ctx.bytesPerRow
    var changedOutside = 0, changedInside = 0
    // Core Graphics is y-up, memory row 0 is the top of the image.
    let top = Int(canvas.height - g.panel.maxY) - 2, bottom = Int(canvas.height - g.panel.minY) + 2
    let left = Int(g.panel.minX) - 2, right = Int(g.panel.maxX) + 2
    for y in 0..<Int(canvas.height) {
      for x in 0..<Int(canvas.width) where before[y * stride + x * 4 + 1] != after[y * stride + x * 4 + 1] {
        if y >= top && y <= bottom && x >= left && x <= right { changedInside += 1 } else { changedOutside += 1 }
      }
    }
    #expect(changedInside > 1000)
    #expect(changedOutside == 0, "the camera composition outside the panel stays untouched")
  }

  @Test func textStaysLegibleOnBrightAndDarkScenes() {
    for value in [CGFloat(0.95), 0.03] {
      let canvas = CGSize(width: 1448, height: 938)
      let ctx = context(canvas)
      ctx.setFillColor(CGColor(red: value, green: value, blue: value, alpha: 1))
      ctx.fill(CGRect(origin: .zero, size: canvas))
      let g = TelemetryPanelRenderer().draw(rows: rows(detailed), canvas: canvas, in: ctx)
      let data = bytes(ctx)
      let stride = ctx.bytesPerRow
      var lightest = 0, darkest = 255
      for y in Int(canvas.height - g.panel.maxY) + 3..<Int(canvas.height - g.panel.minY) - 3 {
        for x in Int(g.panel.minX) + 3..<Int(g.panel.maxX) - 3 {
          let v = Int(data[y * stride + x * 4 + 1]); lightest = max(lightest, v); darkest = min(darkest, v)
        }
      }
      #expect(lightest >= 200, "text is near white (\(lightest))")
      #expect(lightest - darkest >= 110, "contrast against the panel on a \(value) scene: \(lightest - darkest)")
    }
  }
}
