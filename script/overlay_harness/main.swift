import Foundation
import CoreGraphics
import CoreText
import ImageIO
import AppKit
import UniformTypeIdentifiers

// #31 harness (never shipped). Compiled together with Tescam/TelemetryPanel.swift.
//   overlay_harness render <output folder>   synthetic four/six-camera canvases, bright and dark, with the panel
//                                            engraved, at full size and at phone viewing size (852 pt wide x 3 scale)
//   overlay_harness cost                     drawing cost: the old panel (fixed pixels, framesetter per row, AppKit
//                                            symbols) against the new panel
setvbuf(stdout, nil, _IOLBF, 0)

func makeContext(_ w: Int, _ h: Int) -> CGContext {
  CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
}

/// Synthetic composition: cells of a road-like gradient with 1 px lane lines and a coloured label block, never footage.
func scene(columns: Int, cell: CGSize, bright: Bool) -> CGContext {
  let w = Int(cell.width) * columns, h = Int(cell.height) * 2
  let c = makeContext(w, h)
  for i in 0..<(columns * 2) {
    let col = i % columns, row = i / columns
    let r = CGRect(x: CGFloat(col) * cell.width, y: CGFloat(1 - row) * cell.height, width: cell.width, height: cell.height)
    let base: CGFloat = bright ? 0.92 : 0.06
    c.setFillColor(CGColor(red: base, green: base, blue: base * 0.95, alpha: 1)); c.fill(r)
    c.setFillColor(CGColor(red: bright ? 0.75 : 0.25, green: bright ? 0.85 : 0.3, blue: 1, alpha: 1))
    c.fill(CGRect(x: r.minX, y: r.midY, width: r.width, height: r.height / 2))
    c.setFillColor(CGColor(red: bright ? 1 : 0.35, green: bright ? 1 : 0.35, blue: bright ? 1 : 0.35, alpha: 1))
    for k in 0..<12 { c.fill(CGRect(x: r.minX + r.width * (0.3 + 0.03 * CGFloat(k)), y: r.minY, width: 2, height: r.height / 2)) }
  }
  return c
}

func write(_ ctx: CGContext, to url: URL, scaledTo width: Int? = nil) {
  var image = ctx.makeImage()!
  if let width, width < image.width {
    let h = Int((Double(image.height) * Double(width) / Double(image.width)).rounded())
    let d = makeContext(width, h); d.interpolationQuality = .high
    d.draw(image, in: CGRect(x: 0, y: 0, width: width, height: h)); image = d.makeImage()!
  }
  let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, image, nil); CGImageDestinationFinalize(dest)
}

let stamp = "2026-01-01  00:00:07"
let detailed: [TelemetryPanelRow] = [
  .init(text: stamp, emphasized: true),
  .init(text: "Speed 54.3 km/h    Pedal 12%", emphasized: false),
  .init(text: "Brake Off    Gear D    Assist Self-driving", emphasized: false),
  .init(text: "Steer -12 deg    Heading 271 deg", emphasized: false),
  .init(text: "GPS 37.12345, -122.12345", emphasized: false),
  .init(text: "Signal Left    G -0.12/0.03/0.98", emphasized: false),
]
let longValues: [TelemetryPanelRow] = [
  .init(text: stamp + "  (Stale: nearest sample 12.3 s away)", emphasized: true),
  .init(text: "Speed 1234.5 mph    Pedal 100%", emphasized: false),
  .init(text: "Brake Off    Gear D    Assist Autosteer (restricted)", emphasized: false),
  .init(text: "Steer -540 deg    Heading 359 deg", emphasized: false),
  .init(text: "GPS -37.12345678, -122.123456789", emphasized: false),
  .init(text: "Signal Hazard    G -12.34/-12.34/-12.34", emphasized: false),
]
let missing: [TelemetryPanelRow] = [
  .init(text: stamp, emphasized: true),
  .init(text: "No vehicle telemetry", emphasized: false),
  .init(text: "Speed, pedal, GPS and assist data unavailable for this clip", emphasized: false),
]
let minimal: [TelemetryPanelRow] = [
  .init(text: stamp, emphasized: true),
  .init(text: "Speed 54.3 km/h   Gear D", emphasized: false),
  .init(text: "Assist Self-driving   Brake Off", emphasized: false),
]
let cases: [(String, [TelemetryPanelRow])] = [("detailed", detailed), ("long", longValues), ("missing", missing), ("minimal", minimal)]
let canvases: [(String, Int, CGSize)] = [("4cam", 2, CGSize(width: 1448, height: 938)), ("6cam", 3, CGSize(width: 1448, height: 938))]

if CommandLine.arguments[1] == "render" {
  let out = URL(fileURLWithPath: CommandLine.arguments[2])
  try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
  let renderer = TelemetryPanelRenderer()
  print("canvas   scene   rows      body px  panel (w x h)   %canvas w/h   text at 852pt (pt)  truncated rows")
  for (name, columns, cell) in canvases {
    for bright in [true, false] {
      for (caseName, rows) in cases {
        let ctx = scene(columns: columns, cell: cell, bright: bright)
        let canvas = CGSize(width: ctx.width, height: ctx.height)
        let g = renderer.draw(rows: rows, canvas: canvas, in: ctx)
        let tag = "\(name)-\(bright ? "bright" : "dark")-\(caseName)"
        write(ctx, to: out.appendingPathComponent("\(tag)-full.png"))
        write(ctx, to: out.appendingPathComponent("\(tag)-phone.png"), scaledTo: 852 * 2)
        let scale = 852.0 / Double(ctx.width)
        let truncated = rows.filter { r in
          let size = r.emphasized ? g.titleSize : g.bodySize
          let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
          let line = CTLineCreateWithAttributedString(NSAttributedString(string: r.text, attributes: [.font: font]))
          return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) > g.textWidth + 0.5
        }.count
        print(String(format: "%@ %@ %@ %@ %5.0f  %4.0f x %-4.0f   %4.1f%% / %4.1f%%   %4.1f              %d",
                     name as NSString, (bright ? "bright" : "dark ") as NSString, caseName.padding(toLength: 8, withPad: " ", startingAt: 0) as NSString, "" as NSString,
                     g.bodySize, g.panel.width, g.panel.height, 100 * g.panel.width / canvas.width, 100 * g.panel.height / canvas.height,
                     Double(g.bodySize) * scale, truncated))
      }
    }
  }
  // Placement agreement: indicative bounds against the drawn panel
  for (name, columns, cell) in canvases {
    let canvas = CGSize(width: Int(cell.width) * columns, height: Int(cell.height) * 2)
    let ind = TelemetryPanelGeometry.indicativeBounds(canvas: canvas, rowCount: detailed.count)
    let g = TelemetryPanelGeometry.make(canvas: canvas, rows: detailed) { r, s in CGFloat(r.text.count) * s * 0.55 }
    print("\(name) indicative \(ind) drawn \(g.panel) inside=\(ind.insetBy(dx: -0.5, dy: -0.5).contains(g.panel)) topLeftSame=\(ind.minX == g.panel.minX && abs(ind.maxY - g.panel.maxY) < 1)")
  }
} else {
  // Cost: 1 full canvas frame of overlay drawing, wall time, median of many frames; text changes like a real export
  // (clock changes once a second, speed/pedal/steer/heading/G every frame, GPS every 4th frame).
  func rowsFor(frame: Int) -> [TelemetryPanelRow] {
    let sec = frame / 30
    return [
      .init(text: "2026-01-01  00:00:\(String(format: "%02d", sec % 60))", emphasized: true),
      .init(text: "Speed \(String(format: "%.1f", 40 + Double(frame % 97) / 10)) km/h    Pedal \(frame % 40)%", emphasized: false),
      .init(text: "Brake Off    Gear D    Assist Self-driving", emphasized: false),
      .init(text: "Steer \(frame % 30) deg    Heading \(271 + frame % 5) deg", emphasized: false),
      .init(text: "GPS 37.\(12345 + frame / 4), -122.12345", emphasized: false),
      .init(text: "Signal Off    G \(String(format: "%.2f", Double(frame % 20) / 100))/0.03/0.98", emphasized: false),
    ]
  }
  // The old drawing, copied from NativeExportController before this change.
  func oldText(_ text: String, in rect: CGRect, context: CGContext, size: CGFloat, color: CGColor) {
    context.saveGState(); context.textMatrix = .identity
    let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
    let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    let framesetter = CTFramesetterCreateWithAttributedString(attributed)
    let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), CGPath(rect: rect, transform: nil), nil)
    CTFrameDraw(frame, context); context.restoreGState()
  }
  func oldSymbol(_ name: String, in rect: CGRect, context: CGContext, color: CGColor) {
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
    image.isTemplate = true
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    (NSColor(cgColor: color) ?? .white).set(); image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.88)
    NSGraphicsContext.restoreGraphicsState()
  }
  let symbols = ["calendar", "speedometer", "pedal.brake", "steeringwheel", "location", "arrow.triangle.turn.up.right.diamond"]
  func oldPanel(frame: Int, ctx: CGContext, canvas: CGSize, withSymbols: Bool) {
    let rows = rowsFor(frame: frame)
    let h: CGFloat = 208
    let panel = CGRect(x: 26, y: max(26, canvas.height - 26 - h), width: min(680, canvas.width * 0.42), height: h)
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.58)); ctx.fill(panel)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16)); ctx.stroke(panel, width: 1)
    for (i, row) in rows.enumerated() {
      let y = panel.maxY - 40 - CGFloat(i * 29)
      if withSymbols { oldSymbol(symbols[i], in: CGRect(x: panel.minX + 18, y: y + 2, width: 18, height: 18), context: ctx, color: .white) }
      oldText(row.text, in: CGRect(x: panel.minX + 44, y: y, width: panel.width - 62, height: 24), context: ctx, size: row.emphasized ? 19 : 16, color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.8))
    }
  }
  func bench(_ label: String, canvas: CGSize, frames: Int = 600, _ body: (Int, CGContext) -> Void) {
    let ctx = makeContext(Int(canvas.width), Int(canvas.height))
    for f in 0..<60 { body(f, ctx) }
    var times: [Double] = []
    for f in 0..<frames {
      let t0 = DispatchTime.now().uptimeNanoseconds
      body(60 + f, ctx)
      times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    }
    times.sort()
    print(String(format: "%-46@ median %.3f ms  p95 %.3f ms  total %.0f ms/%d frames", label as NSString, times[times.count / 2], times[times.count * 95 / 100], times.reduce(0, +), frames))
  }
  for (name, columns, cell) in canvases {
    let canvas = CGSize(width: Int(cell.width) * columns, height: Int(cell.height) * 2)
    print("-- \(name) canvas \(Int(canvas.width))x\(Int(canvas.height))")
    bench("old panel, text only (iOS-equivalent)", canvas: canvas) { f, c in oldPanel(frame: f, ctx: c, canvas: canvas, withSymbols: false) }
    bench("old panel, with AppKit symbols (Mac)", canvas: canvas) { f, c in oldPanel(frame: f, ctx: c, canvas: canvas, withSymbols: true) }
    let renderer = TelemetryPanelRenderer()
    bench("new panel (fonts cached per size)", canvas: canvas) { f, c in renderer.draw(rows: rowsFor(frame: f), canvas: canvas, in: c) }
  }
}
