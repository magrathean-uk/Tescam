import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Tescam

/// Orientation, pixel aspect and colour of the native export (#36), through the
/// real `NativeExportController` on both the Metal and the CPU composite path.
///
/// Every `marks-*` clip is stored with the inverse of its rotation, mirror or
/// pixel-aspect metadata, so that applied exactly once it shows the same 480x270
/// picture: red 60x40 top left, green 20x20 top right, blue 30x20 bottom left,
/// white 40x10 bottom right, on grey. The six-camera tests add a 60x60 square in the
/// centre whose colour names the camera. (`script/make_orientation_samples.py` makes
/// the same clips for the CLI and for the numbers in
/// docs/architecture/orientation-colour-measurements.md.) Needs ffmpeg; the tests
/// are disabled without it, and the colour tests also without ffprobe.
@MainActor
struct ExportOrientationColourTests {
  // MARK: ffmpeg fixtures

  private nonisolated static func tool(_ name: String) -> String? {
    ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/"].map { $0 + name }
      .first { FileManager.default.isExecutableFile(atPath: $0) }
  }
  nonisolated static let ffmpegPath = tool("ffmpeg")
  nonisolated static let ffprobePath = tool("ffprobe")
  nonisolated static var haveFFmpeg: Bool { ffmpegPath != nil }
  /// The colour tests also read the range that the stream states.
  nonisolated static var haveFFprobe: Bool { haveFFmpeg && ffprobePath != nil }

  private static let red = [255, 0, 0], lime = [0, 255, 0], blue = [0, 0, 255], white = [255, 255, 255]

  private struct Variant {
    let name: String
    let storedFilter: String
    let displayArgs: [String]
    let shown: CGSize
    /// Colours of the four corners of the picture as shown: top-left, top-right, bottom-left, bottom-right.
    let corners: [[Int]]
  }

  private static let upright = [red, lime, blue, white]
  private static let variants: [String: Variant] = {
    let landscape = CGSize(width: 480, height: 270)
    let portrait = CGSize(width: 270, height: 480)
    let list = [
      Variant(name: "upright", storedFilter: "null", displayArgs: [], shown: landscape, corners: upright),
      Variant(name: "rot90", storedFilter: "transpose=1", displayArgs: ["-display_rotation:v:0", "90"], shown: landscape, corners: upright),
      Variant(name: "rot180", storedFilter: "hflip,vflip", displayArgs: ["-display_rotation:v:0", "180"], shown: landscape, corners: upright),
      Variant(name: "rot270", storedFilter: "transpose=2", displayArgs: ["-display_rotation:v:0", "270"], shown: landscape, corners: upright),
      Variant(name: "mirror", storedFilter: "hflip", displayArgs: ["-display_hflip:v:0"], shown: landscape, corners: upright),
      Variant(name: "rot90-mirror", storedFilter: "hflip,transpose=1", displayArgs: ["-display_rotation:v:0", "90", "-display_hflip:v:0"], shown: landscape, corners: upright),
      // Stored 240x270, sample aspect ratio 2:1: shows as 480x270.
      Variant(name: "anamorphic", storedFilter: "scale=240:270,setsar=2", displayArgs: [], shown: landscape, corners: upright),
      // The stored upright picture turned a quarter: top-left of the shown picture is the stored top-right, and so on.
      Variant(name: "portrait-rot90", storedFilter: "null", displayArgs: ["-display_rotation:v:0", "90"], shown: portrait, corners: [lime, white, red, blue]),
      Variant(name: "portrait-rot270", storedFilter: "null", displayArgs: ["-display_rotation:v:0", "270"], shown: portrait, corners: [blue, red, white, lime]),
    ]
    return Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0) })
  }()

  private nonisolated static let marksSource = "color=c=0x808080:s=480x270:r=30:d=2,"
    + "drawbox=x=0:y=0:w=60:h=40:color=0xff0000:t=fill,drawbox=x=460:y=0:w=20:h=20:color=0x00ff00:t=fill,"
    + "drawbox=x=0:y=250:w=30:h=20:color=0x0000ff:t=fill,drawbox=x=440:y=260:w=40:h=10:color=0xffffff:t=fill"

  /// One colour for each camera, each more than twice the tolerance away from the others.
  private static let markers: [Camera: [Int]] = [
    .front: [255, 255, 0], .back: [0, 255, 255], .left: [255, 0, 255],
    .right: [255, 128, 0], .left_pillar: [0, 128, 255], .right_pillar: [128, 0, 255],
  ]

  private nonisolated static let patchLevels = [0, 16, 32, 64, 128, 192, 219, 235, 255]
  private nonisolated static let patchColours = [
    [255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 0], [0, 255, 255],
    [255, 0, 255], [200, 40, 40], [224, 172, 105], [40, 120, 200],
  ]

  private nonisolated static func ffmpeg(_ args: [String]) throws {
    guard let path = ffmpegPath else { throw NSError(domain: "TescamTests", code: 10, userInfo: [NSLocalizedDescriptionKey: "ffmpeg not found"]) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = ["-v", "error", "-y", "-nostdin"] + args
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw NSError(domain: "TescamTests", code: 11, userInfo: [NSLocalizedDescriptionKey: "ffmpeg failed: \(args.joined(separator: " "))"])
    }
  }

  private nonisolated static func tagFlags(matrix: String?, fullRange: Bool) -> [String] {
    var flags = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-bf", "0", "-pix_fmt", "yuv420p"]
    if let matrix {
      let primaries = matrix == "bt709" ? "bt709" : "smpte170m"
      flags += ["-colorspace", matrix, "-color_primaries", primaries, "-color_trc", primaries, "-color_range", fullRange ? "pc" : "tv"]
    }
    return flags
  }

  private nonisolated static func makeMarksClip(_ variant: Variant, marker: [Int]? = nil, in dir: URL) throws -> URL {
    let stored = dir.appendingPathComponent("_stored-\(variant.name).mp4")
    let final = dir.appendingPathComponent("marks-\(variant.name).mp4")
    let vf = "\(variant.storedFilter),scale=out_color_matrix=bt709:out_range=tv,format=yuv420p"
    let square = marker.map { ",drawbox=x=210:y=105:w=60:h=60:color=0x\(String(format: "%02x%02x%02x", $0[0], $0[1], $0[2])):t=fill" }
    try ffmpeg(["-f", "lavfi", "-i", marksSource + (square ?? ""), "-vf", vf] + tagFlags(matrix: "bt709", fullRange: false) + [stored.path])
    try ffmpeg(variant.displayArgs + ["-i", stored.path, "-c", "copy", final.path])
    try? FileManager.default.removeItem(at: stored)
    return final
  }

  private nonisolated static func makePatchClip(named name: String, matrix: String?, fullRange: Bool, in dir: URL) throws -> URL {
    let url = dir.appendingPathComponent("patch-\(name).mp4")
    var source = "color=c=black:s=160x180:r=30:d=2"
    for (index, level) in patchLevels.enumerated() {
      let hex = String(format: "%02x%02x%02x", level, level, level)
      let c = patchColours[index]
      source += ",drawbox=x=0:y=\(index * 20):w=80:h=20:color=0x\(hex):t=fill"
      source += ",drawbox=x=80:y=\(index * 20):w=80:h=20:color=0x\(String(format: "%02x%02x%02x", c[0], c[1], c[2])):t=fill"
    }
    let vf = "format=rgb24,scale=out_color_matrix=\(matrix ?? "bt709"):out_range=\(fullRange ? "pc" : "tv"),format=yuv420p"
    try ffmpeg(["-f", "lavfi", "-i", source, "-vf", vf] + tagFlags(matrix: matrix, fullRange: fullRange) + [url.path])
    return url
  }

  /// The range the stream states, and its brightness as it is stored, row by row: FFmpeg
  /// hands out the picture as it was coded, where AVFoundation could convert it.
  private nonisolated static func storedLuma(of movie: URL, in dir: URL) throws -> (range: String?, width: Int, luma: [UInt8]) {
    let probe = Process(), answer = Pipe()
    probe.executableURL = URL(fileURLWithPath: try #require(ffprobePath))
    probe.arguments = [
      "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,pix_fmt,color_range",
      "-of", "default=noprint_wrappers=1", movie.path,
    ]
    probe.standardOutput = answer
    try probe.run()
    let text = String(decoding: answer.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    probe.waitUntilExit()
    var fields: [String: String] = [:]
    for line in text.split(separator: "\n") {
      let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
      if parts.count == 2 { fields[parts[0]] = parts[1] }
    }
    let width = try #require(fields["width"].flatMap { Int($0) }), height = try #require(fields["height"].flatMap { Int($0) })
    // FFmpeg's older name for a full-range picture is the second one.
    try #require(["yuv420p", "yuvj420p"].contains(fields["pix_fmt"]), "8-bit 4:2:0")
    let raw = dir.appendingPathComponent(movie.deletingPathExtension().lastPathComponent + ".yuv")
    try ffmpeg(["-ss", "0.5", "-i", movie.path, "-frames:v", "1", "-f", "rawvideo", raw.path])
    let luma = [UInt8](try Data(contentsOf: raw).prefix(width * height))
    try #require(luma.count == width * height)
    return (fields["color_range"], width, luma)
  }

  /// The stored brightness of the grey patches of a patch picture at `origin`.
  private nonisolated static func greyLuma(_ stored: (range: String?, width: Int, luma: [UInt8]), at origin: CGPoint) -> [Int] {
    patchLevels.indices.map { index in
      Int(stored.luma[(Int(origin.y) + index * 20 + 10) * stored.width + Int(origin.x) + 40])
    }
  }

  // MARK: Driving an export and reading it back

  private struct Frame {
    let width: Int
    let height: Int
    let bgra: [UInt8]
    func rgb(_ x: Int, _ y: Int) -> [Int] {
      guard x >= 0, y >= 0, x < width, y < height else { return [-1, -1, -1] }
      let o = (y * width + x) * 4
      return [Int(bgra[o + 2]), Int(bgra[o + 1]), Int(bgra[o])]
    }
  }

  private func firstFrame(of movie: URL) throws -> Frame {
    let asset = AVURLAsset(url: movie)
    let track = try #require(BlockingLoad.value { try? await asset.loadTracks(withMediaType: .video).first })
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)])
    reader.add(output)
    #expect(reader.startReading())
    var frame: Frame?
    var index = 0
    while let sample = output.copyNextSampleBuffer() {
      index += 1
      guard index == 5, let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
      let stride = CVPixelBufferGetBytesPerRow(pixels)
      guard let base = CVPixelBufferGetBaseAddress(pixels) else { continue }
      var copy = [UInt8](repeating: 0, count: width * height * 4)
      for row in 0..<height {
        copy.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: row * width * 4).copyMemory(from: base.advanced(by: row * stride), byteCount: width * 4) }
      }
      frame = Frame(width: width, height: height, bgra: copy)
      break
    }
    return try #require(frame, "the export has at least five frames")
  }

  private func formatDescriptionKeys(of movie: URL) async throws -> (primaries: String?, transfer: String?, matrix: String?) {
    let asset = AVURLAsset(url: movie)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let descriptions = try await track.load(.formatDescriptions)
    let description = try #require(descriptions.first)
    func key(_ name: CFString) -> String? { CMFormatDescriptionGetExtension(description, extensionKey: name) as? String }
    return (key(kCMFormatDescriptionExtension_ColorPrimaries), key(kCMFormatDescriptionExtension_TransferFunction), key(kCMFormatDescriptionExtension_YCbCrMatrix))
  }

  private func export(
    files: [Camera: URL], shown: [Camera: CGSize], to output: URL, forceCPU: Bool
  ) async throws -> (plan: ExportPlan, controller: NativeExportController) {
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = ClipSet(
      timestamp: "synthetic_0", date: base, duration: 2, files: files,
      cameraDurations: files.mapValues { _ in 2 }, naturalSizes: shown
    )
    let request = ExportRequest(
      sets: [clip], outputURL: output, preset: .maxQualityH264,
      enabledCameras: Set(files.keys), trimStartSeconds: 0, trimEndSeconds: 1,
      trimStartDate: base, trimEndDate: base.addingTimeInterval(1),
      selectedRangeText: "synthetic", partialClipCount: 0
    )
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = forceCPU
    controller.export(request: request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)
    return (try ExportPlan(request: request), controller)
  }

  /// Cell of `camera` in the exported frame, top-left origin.
  private func cell(_ plan: ExportPlan, _ camera: Camera) throws -> CGRect {
    let rect = try #require(plan.boundsByCamera[camera])
    return CGRect(x: rect.minX, y: plan.canvasSize.height - rect.maxY, width: rect.width, height: rect.height)
  }

  private func fit(_ cell: CGRect, _ size: CGSize) -> CGRect {
    let scale = min(cell.width / size.width, cell.height / size.height)
    let w = size.width * scale, h = size.height * scale
    return CGRect(x: cell.minX + (cell.width - w) / 2, y: cell.minY + (cell.height - h) / 2, width: w, height: h)
  }

  private func near(_ a: [Int], _ b: [Int], _ tolerance: Int) -> Bool {
    zip(a, b).allSatisfy { abs($0 - $1) <= tolerance }
  }

  /// The colour at a pixel, counted from the top left.
  private typealias Pixels = (_ x: Int, _ y: Int) -> [Int]

  /// Length of the run of pixels near `colour` starting at (x, y) and stepping by (dx, dy).
  private func run(_ rgb: Pixels, from x: Int, _ y: Int, step dx: Int, _ dy: Int, colour: [Int]) -> Int {
    var length = 0
    var px = x, py = y
    while near(rgb(px, py), colour, 60), length < 2000 {
      length += 1
      px += dx; py += dy
    }
    return length
  }

  /// What is wrong with a six-camera picture. `assignments` are in the order of the
  /// contract, row by row, so the expected cells do not come from the exporter's plan.
  private func pictureProblems(cell size: CGSize, _ assignments: [(Camera, String)], in rgb: Pixels) throws -> [String] {
    var problems: [String] = []
    for (place, (camera, name)) in assignments.enumerated() {
      let variant = try #require(Self.variants[name])
      let tile = CGRect(origin: CGPoint(x: CGFloat(place % 3) * size.width, y: CGFloat(place / 3) * size.height), size: size)
      let picture = fit(tile, variant.shown)
      let marker = try #require(Self.markers[camera])
      let centre = rgb(Int(picture.midX), Int(picture.midY))
      if !near(centre, marker, 60) { problems.append("\(camera) \(name) marker: \(centre) vs \(marker)") }
      let inset = 3
      let points = [
        (Int(picture.minX) + inset, Int(picture.minY) + inset),
        (Int(picture.maxX) - inset - 1, Int(picture.minY) + inset),
        (Int(picture.minX) + inset, Int(picture.maxY) - inset - 1),
        (Int(picture.maxX) - inset - 1, Int(picture.maxY) - inset - 1),
      ]
      for (index, point) in points.enumerated() {
        let got = rgb(point.0, point.1)
        if !near(got, variant.corners[index], 60) {
          problems.append("\(camera) \(name) corner \(index): \(got) vs \(variant.corners[index])")
        }
      }
      // Proportions: the picture keeps its aspect, so the shown size equals the fitted rect.
      if variant.shown.width > variant.shown.height {
        let scale = picture.width / 480
        let across = run(rgb, from: Int(picture.minX) + 1, Int(picture.minY) + 10, step: 1, 0, colour: Self.red)
        let down = run(rgb, from: Int(picture.minX) + 10, Int(picture.minY) + 1, step: 0, 1, colour: Self.red)
        if abs(Double(across) - 60 * scale) > 4 { problems.append("\(camera) \(name) red width \(across)") }
        if abs(Double(down) - 40 * scale) > 4 { problems.append("\(camera) \(name) red height \(down)") }
      } else {
        // Portrait picture in a wider cell: the pillar boxes stay black and the picture is as wide as the fit says.
        let midY = Int(picture.midY)
        var extent = 0
        for x in Int(tile.minX)..<Int(tile.maxX) where rgb(x, midY).reduce(0, +) > 120 { extent += 1 }
        if abs(Double(extent) - picture.width) > 4 { problems.append("\(camera) \(name) picture width \(extent) vs \(picture.width)") }
      }
    }
    return problems
  }

  private func assertCells(
    _ assignments: [(Camera, String)], forceCPU: Bool, sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    var files: [Camera: URL] = [:]
    var shown: [Camera: CGSize] = [:]
    for (camera, name) in assignments {
      let variant = try #require(Self.variants[name])
      files[camera] = try Self.makeMarksClip(variant, marker: try #require(Self.markers[camera]), in: dir.url)
      shown[camera] = variant.shown
    }
    let output = dir.url.appendingPathComponent("out.mp4")
    let (plan, controller) = try await export(files: files, shown: shown, to: output, forceCPU: forceCPU)
    controller.expectPath(forceCPU: forceCPU, sourceLocation: sourceLocation)
    let frame = try firstFrame(of: output)
    #expect(CGSize(width: frame.width, height: frame.height) == plan.canvasSize, sourceLocation: sourceLocation)
    let tile = CGSize(width: frame.width / 3, height: frame.height / 2)
    let problems = try pictureProblems(cell: tile, assignments, in: frame.rgb)
    #expect(problems == [], sourceLocation: sourceLocation)
  }

  // MARK: Orientation

  private static let sixUpright: [(Camera, String)] = [
    (.front, "rot90"), (.back, "rot180"), (.left, "mirror"),
    (.right, "rot90-mirror"), (.left_pillar, "anamorphic"), (.right_pillar, "rot270"),
  ]
  private static let sixMixed: [(Camera, String)] = [
    (.front, "portrait-rot90"), (.back, "portrait-rot270"), (.left, "upright"),
    (.right, "rot90"), (.left_pillar, "anamorphic"), (.right_pillar, "rot90-mirror"),
  ]

  @Test(.enabled(if: ExportOrientationColourTests.haveFFmpeg), .enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func metalExportShowsRotatedMirroredAndAnamorphicClipsUpright() async throws {
    try await assertCells(Self.sixUpright, forceCPU: false)
  }

  @Test(.enabled(if: ExportOrientationColourTests.haveFFmpeg))
  func cpuExportShowsRotatedMirroredAndAnamorphicClipsUpright() async throws {
    try await assertCells(Self.sixUpright, forceCPU: true)
  }

  @Test(.enabled(if: ExportOrientationColourTests.haveFFmpeg), .enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func metalExportFitsPortraitAndLandscapePicturesIntoOneGrid() async throws {
    try await assertCells(Self.sixMixed, forceCPU: false)
  }

  @Test(.enabled(if: ExportOrientationColourTests.haveFFmpeg))
  func cpuExportFitsPortraitAndLandscapePicturesIntoOneGrid() async throws {
    try await assertCells(Self.sixMixed, forceCPU: true)
  }

  // MARK: The checks themselves

  /// The shown picture as it was before the transform of `variant` was applied to it.
  private func beforeTransform(_ variant: Variant, size: CGSize, _ shown: @escaping Pixels) -> Pixels {
    let right = Int(size.width) - 1, bottom = Int(size.height) - 1
    switch variant.name {
    case "rot90", "portrait-rot90": return { shown(right - $1, $0) }
    case "rot270", "portrait-rot270": return { shown($1, bottom - $0) }
    case "rot180": return { shown(right - $0, bottom - $1) }
    case "mirror": return { shown(right - $0, $1) }
    case "rot90-mirror": return { shown(right - $1, bottom - $0) }
    case "anamorphic": return { shown($0 / 2, $1) }
    default: return shown
    }
  }

  /// A cell with the picture of `camera`: as `variant` shows it, or with its transform
  /// applied once more.
  private func drawnCell(_ camera: Camera, _ name: String, twice: Bool = false, size: CGSize) throws -> Pixels {
    let marker = try #require(Self.markers[camera]), variant = try #require(Self.variants[name])
    var shown = variant.shown
    var picture: Pixels = { x, y in
      if x < 60, y < 40 { return Self.red }
      if x >= 460, y < 20 { return Self.lime }
      if x < 30, y >= 250 { return Self.blue }
      if x >= 440, y >= 260 { return Self.white }
      return (210..<270).contains(x) && (105..<165).contains(y) ? marker : [128, 128, 128]
    }
    if name.hasPrefix("portrait") { picture = beforeTransform(variant, size: CGSize(width: 480, height: 270), picture) }
    if twice {
      picture = beforeTransform(variant, size: shown, picture)
      if name.contains("rot90") || name.contains("rot270") { shown = CGSize(width: shown.height, height: shown.width) }
      if name == "anamorphic" { shown.width *= 2 }
    }
    let place = fit(CGRect(origin: .zero, size: size), shown)
    let scale = shown.width / place.width
    return { x, y in
      guard place.contains(CGPoint(x: x, y: y)) else { return [0, 0, 0] }
      return picture(Int((CGFloat(x) - place.minX) * scale), Int((CGFloat(y) - place.minY) * scale))
    }
  }

  @Test func swappedCamerasAndTransformsAppliedTwiceAreNoticed() throws {
    for (assignments, size) in [(Self.sixUpright, CGSize(width: 480, height: 270)), (Self.sixMixed, CGSize(width: 480, height: 480))] {
      func problems(_ cells: [Pixels]) throws -> [String] {
        try pictureProblems(cell: size, assignments) { x, y in
          let column = x / Int(size.width), row = y / Int(size.height)
          return cells[row * 3 + column](x % Int(size.width), y % Int(size.height))
        }
      }
      let cells = try assignments.map { try drawnCell($0.0, $0.1, size: size) }
      #expect(try problems(cells) == [])
      for (first, (camera, name)) in assignments.enumerated() {
        for second in (first + 1)..<6 {
          var swapped = cells
          swapped.swapAt(first, second)
          #expect(try problems(swapped).count >= 2, "\(camera) and \(assignments[second].0) swapped")
        }
        guard name != "upright" else { continue }
        var turned = cells
        turned[first] = try drawnCell(camera, name, twice: true, size: size)
        #expect(try !problems(turned).isEmpty, "\(name) applied twice")
      }
    }
  }

  /// Both files are tagged correctly, and a player shows the same colours for both.
  @Test(.enabled(if: ExportOrientationColourTests.haveFFprobe))
  func aFullRangeMovieIsNoticed() throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let limited = try Self.storedLuma(of: Self.makePatchClip(named: "tv", matrix: "bt709", fullRange: false, in: dir.url), in: dir.url)
    let full = try Self.storedLuma(of: Self.makePatchClip(named: "pc", matrix: "bt709", fullRange: true, in: dir.url), in: dir.url)
    func problems(range: String?, _ stored: (range: String?, width: Int, luma: [UInt8])) -> [String] {
      MovieCheck.rangeProblems(range: range, luma: Self.greyLuma(stored, at: .zero), levels: Self.patchLevels)
    }
    #expect(problems(range: limited.range, limited) == [])
    // The tag and the stored values each give a full-range file away.
    #expect(full.range == "pc")
    #expect(problems(range: full.range, limited).count == 1)
    #expect(problems(range: "tv", full).contains("grey 0 is stored as 0, not 16"))
    #expect(problems(range: "tv", full).contains("grey 255 is stored as 255, not 235"))
  }

  // MARK: Decoder output (shared by preview playback and both export decoders)

  @Test func pixelAspectScaleIsIdentityForSquarePixelsAndStretchesAnamorphicClips() {
    #expect(PreviewOrientation.pixelAspectScale(stored: CGSize(width: 480, height: 270), natural: CGSize(width: 480, height: 270)).isIdentity)
    // Within half a pixel counts as square (odd sizes are not resampled for nothing).
    #expect(PreviewOrientation.pixelAspectScale(stored: CGSize(width: 480, height: 270), natural: CGSize(width: 480.4, height: 270)).isIdentity)
    let stretch = PreviewOrientation.pixelAspectScale(stored: CGSize(width: 240, height: 270), natural: CGSize(width: 480, height: 270))
    #expect(stretch.a == 2 && stretch.d == 1)
    #expect(PreviewOrientation.pixelAspectScale(stored: .zero, natural: CGSize(width: 480, height: 270)).isIdentity)
  }

  @Test(.enabled(if: ExportOrientationColourTests.haveFFmpeg))
  func readerOutputIsUprightAndSquareForEveryVariant() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    for name in Self.variants.keys.sorted() {
      let variant = try #require(Self.variants[name])
      let url = try Self.makeMarksClip(variant, in: dir.url)
      let asset = AVURLAsset(url: url)
      let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
      let reader = try AVAssetReader(asset: asset)
      let output = PreviewOrientation.makeReaderOutput(
        track: track, settings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
      ).output
      reader.add(output)
      #expect(reader.startReading())
      let sample = try #require(output.copyNextSampleBuffer(), "\(name) has a frame")
      let pixels = try #require(CMSampleBufferGetImageBuffer(sample))
      #expect(CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)) == variant.shown, "\(name) size")
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
      let stride = CVPixelBufferGetBytesPerRow(pixels)
      let base = try #require(CVPixelBufferGetBaseAddress(pixels))
      func rgb(_ x: Int, _ y: Int) -> [Int] {
        let p = base.advanced(by: y * stride + x * 4).assumingMemoryBound(to: UInt8.self)
        return [Int(p[2]), Int(p[1]), Int(p[0])]
      }
      let got = [rgb(3, 3), rgb(width - 4, 3), rgb(3, height - 4), rgb(width - 4, height - 4)]
      for corner in 0..<4 {
        #expect(near(got[corner], variant.corners[corner], 40), "\(name) corner \(corner): \(got[corner]) vs \(variant.corners[corner])")
      }
    }
  }

  // MARK: Colour

  /// What the export promises (docs/architecture/domain-contract.md, "Orientation and colour"):
  /// limited-range BT.709 SDR, fully tagged; every source converts to it from its own tags and
  /// untagged sources are taken as BT.709. Values are read back as BGRA, within rounding of the
  /// 4:2:0 conversion, and the greys also as they are stored.
  private func assertColour(forceCPU: Bool) async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let sources: [(Camera, String, String?, Bool)] = [
      (.front, "709-tv", "bt709", false), (.back, "601-tv", "smpte170m", false),
      (.left, "709-pc", "bt709", true), (.right, "untagged", nil, false),
    ]
    var files: [Camera: URL] = [:]
    var shown: [Camera: CGSize] = [:]
    for (camera, name, matrix, full) in sources {
      files[camera] = try Self.makePatchClip(named: name, matrix: matrix, fullRange: full, in: dir.url)
      shown[camera] = CGSize(width: 160, height: 180)
    }
    let output = dir.url.appendingPathComponent("out.mp4")
    let (plan, controller) = try await export(files: files, shown: shown, to: output, forceCPU: forceCPU)
    controller.expectPath(forceCPU: forceCPU)

    let keys = try await formatDescriptionKeys(of: output)
    #expect(keys.primaries == kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
    #expect(keys.transfer == kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
    #expect(keys.matrix == kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)

    let frame = try firstFrame(of: output)
    let stored = try Self.storedLuma(of: output, in: dir.url)
    for (camera, name, _, _) in sources {
      let cellRect = try cell(plan, camera)
      let luma = Self.greyLuma(stored, at: cellRect.origin)
      #expect(MovieCheck.rangeProblems(range: stored.range, luma: luma, levels: Self.patchLevels) == [], "\(camera) \(name)")
      for (index, level) in Self.patchLevels.enumerated() {
        let y = Int(cellRect.minY) + index * 20 + 10
        let grey = frame.rgb(Int(cellRect.minX) + 40, y)
        #expect(near(grey, [level, level, level], 6), "\(camera) \(name) grey \(level): \(grey)")
        let colour = frame.rgb(Int(cellRect.minX) + 120, y)
        #expect(near(colour, Self.patchColours[index], 8), "\(camera) \(name) colour \(Self.patchColours[index]): \(colour)")
      }
    }
  }

  @Test(.enabled(if: ExportOrientationColourTests.haveFFprobe), .enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func metalExportConvertsEverySourceMatrixAndRangeToTaggedRec709() async throws {
    try await assertColour(forceCPU: false)
  }

  @Test(.enabled(if: ExportOrientationColourTests.haveFFprobe))
  func cpuExportConvertsEverySourceMatrixAndRangeToTaggedRec709() async throws {
    try await assertColour(forceCPU: true)
  }
}

/// Displayed-size planning, pinned by the fixture shared with the CLI
/// (`fixtures/domain/presentation_size.json`).
struct PresentationSizeTests {
  private struct Fixture: Decodable {
    struct Case: Decodable {
      let name: String
      let stored: [Double]
      let rotation: Double?
      let sar: String?
      let shown: [Double]
    }
    let cases: [Case]
  }

  @Test func sharedFixtureMatchesTheNativeDisplayedSize() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("fixtures/domain/presentation_size.json")
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    #expect(fixture.cases.count >= 8)
    for item in fixture.cases {
      // AVFoundation's natural size already has the sample aspect ratio applied.
      var natural = CGSize(width: item.stored[0], height: item.stored[1])
      let parts = (item.sar ?? "1:1").split(separator: ":").compactMap { Double($0) }
      if parts.count == 2, parts[0] > 0, parts[1] > 0 {
        let ratio = parts[0] / parts[1]
        if ratio > 1 { natural.width = (natural.width * ratio).rounded() }
        if ratio < 1 { natural.height = (natural.height / ratio).rounded() }
      }
      let transform = CGAffineTransform(rotationAngle: -(item.rotation ?? 0) * .pi / 180)
      let shown = PreviewOrientation.presentationSize(natural: natural, transform: transform)
      #expect(shown == CGSize(width: item.shown[0], height: item.shown[1]), "\(item.name)")
    }
  }
}

/// Export never minifies a source (#37): tiles are sized from the largest source, so the
/// native compositor draws at scale 1 or larger. Only a canvas above the encoder's limit
/// is scaled down as a whole.
struct ExportTileScaleTests {
  private func clip(_ sizes: [Camera: CGSize]) -> ClipSet {
    ClipSet(
      timestamp: "t", date: Date(timeIntervalSince1970: 0), duration: 2,
      files: Dictionary(uniqueKeysWithValues: sizes.keys.map { ($0, URL(fileURLWithPath: "/x/\($0.rawValue).mp4")) }),
      naturalSizes: sizes
    )
  }

  private func plan(_ sizes: [Camera: CGSize]) throws -> ExportPlan {
    let base = Date(timeIntervalSince1970: 0)
    return try ExportPlan(request: ExportRequest(
      sets: [clip(sizes)], outputURL: URL(fileURLWithPath: "/tmp/never-written.mp4"),
      preset: .maxQualityHEVC, enabledCameras: Set(sizes.keys), trimStartSeconds: 0, trimEndSeconds: 1,
      trimStartDate: base, trimEndDate: base.addingTimeInterval(1), selectedRangeText: "synthetic", partialClipCount: 0
    ))
  }

  @Test func everyCellIsAtLeastAsLargeAsEverySourceItShows() throws {
    let mixed: [Camera: CGSize] = [
      .front: CGSize(width: 1448, height: 938), .back: CGSize(width: 1280, height: 960),
      .left: CGSize(width: 1920, height: 1440), .right: CGSize(width: 960, height: 720),
      .left_pillar: CGSize(width: 1280, height: 960), .right_pillar: CGSize(width: 640, height: 480),
    ]
    let layout = try plan(mixed)
    #expect(max(layout.canvasSize.width, layout.canvasSize.height) < 8192)
    for (camera, size) in mixed {
      let cell = try #require(layout.boundsByCamera[camera])
      let fit = min(cell.width / size.width, cell.height / size.height)
      #expect(fit >= 1.0 - 1e-9, "\(camera) drawn at scale \(fit)")
    }
  }

  @Test func fourCameraGridNeverMinifiesEither() throws {
    let sizes: [Camera: CGSize] = [
      .front: CGSize(width: 1448, height: 938), .back: CGSize(width: 1280, height: 960),
      .left_repeater: CGSize(width: 1280, height: 960), .right_repeater: CGSize(width: 1280, height: 960),
    ]
    let layout = try plan(sizes)
    for (camera, size) in sizes {
      let cell = try #require(layout.boundsByCamera[camera])
      #expect(min(cell.width / size.width, cell.height / size.height) >= 1.0 - 1e-9, "\(camera)")
    }
  }
}
