import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Tescam

/// A picture that says which clip and which frame it is: ten upright bars, black or
/// white, wide enough to survive every codec used here.
nonisolated struct CodedPicture: Hashable, Sendable {
  /// 1...3, so that a black cell is no valid code.
  let clip: Int
  /// 0...255
  let frame: Int

  private static let bars = 10

  init(clip: Int, frame: Int) {
    self.clip = clip
    self.frame = frame
  }

  /// Reads the bars of `cell` (top-left origin) back.
  init(_ picture: MoviePicture, in cell: CGRect) {
    var code = 0
    for bar in 0..<Self.bars {
      let x = Int(cell.minX + cell.width * (CGFloat(bar) + 0.5) / CGFloat(Self.bars))
      if picture.level(x, Int(cell.midY)) > 128 { code |= 1 << bar }
    }
    clip = code >> 8
    frame = code & 255
  }

  static func painter(clip: Int, size: CGSize) -> TestPicturePainter {
    let width = Int(size.width), height = Int(size.height)
    return { frame, pixels, bytesPerRow in
      let code = (clip << 8) | (frame & 255)
      for y in 0..<height {
        let row = pixels.advanced(by: y * bytesPerRow)
        for bar in 0..<bars {
          let left = bar * width / bars, right = (bar + 1) * width / bars
          memset(row.advanced(by: left * 4), (code >> bar) & 1 == 1 ? 225 : 25, (right - left) * 4)
        }
      }
    }
  }
}

/// One decoded picture, rows from the top, four bytes (BGRA) for each pixel.
nonisolated struct MoviePicture: Sendable {
  let width: Int
  let height: Int
  let seconds: Double
  let bgra: [UInt8]

  /// Green, which carries most of the brightness; -1 outside the picture.
  func level(_ x: Int, _ y: Int) -> Int {
    guard x >= 0, y >= 0, x < width, y < height else { return -1 }
    return Int(bgra[(y * width + x) * 4 + 1])
  }
}

@MainActor
enum MovieReader {
  /// Decodes the movie and collects what `read` returns.
  static func pictures<T>(of movie: URL, _ read: (MoviePicture) throws -> T) async throws -> [T] {
    let asset = AVURLAsset(url: movie)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first, "no video track")
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    #expect(reader.startReading())
    var results: [T] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
      results.append(try read(copy(pixels, seconds: seconds)))
    }
    #expect(reader.status == .completed)
    return results
  }

  private static func copy(_ pixels: CVPixelBuffer, seconds: Double) -> MoviePicture {
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
    let stride = CVPixelBufferGetBytesPerRow(pixels)
    var bgra = [UInt8](repeating: 0, count: width * height * 4)
    if let base = CVPixelBufferGetBaseAddress(pixels) {
      bgra.withUnsafeMutableBytes { target in
        for row in 0..<height {
          target.baseAddress!.advanced(by: row * width * 4)
            .copyMemory(from: base.advanced(by: row * stride), byteCount: width * 4)
        }
      }
    }
    return MoviePicture(width: width, height: height, seconds: seconds, bgra: bgra)
  }

  static func seconds(of movie: URL) async throws -> Double {
    try await AVURLAsset(url: movie).load(.duration).seconds
  }
}

extension NativeExportController {
  /// Takes a software encoder as well, which is all that a virtual Mac may have.
  @MainActor static func forTests() -> NativeExportController {
    let controller = NativeExportController()
    controller.exportFaults.allowSoftwareEncoder = true
    return controller
  }

  /// The path that was asked for drew every frame, and there were some.
  @MainActor func expectPath(forceCPU: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    let frames = ComposedFrames(log: log)
    #expect(frames?.areAll(onCPU: forceCPU) == true, "\(String(describing: frames))", sourceLocation: sourceLocation)
  }
}

/// An export driven like the app's own: the timeline selects the clips, the
/// controller renders them.
@MainActor
struct TestExport {
  let request: ExportRequest
  let plan: ExportPlan
  let controller = NativeExportController.forTests()

  init(
    sets: [ClipSet], cameras: Set<Camera>, from start: Double, to end: Double, preset: ExportPreset = .maxQualityH264,
    output: URL, overlay: ExportOverlayOptions = ExportOverlayOptions(), timeZone: TimeZone = .current,
    evidenceRoots: [URL] = []
  ) throws {
    var store = TimelineStore()
    store.load(sets: sets)
    store.setTrimRange(startSeconds: start, endSeconds: end)
    let intervals = store.selectedIntervals
    request = ExportRequest(
      sets: store.sets(for: intervals), outputURL: output, preset: preset, enabledCameras: cameras,
      overlayOptions: overlay, trimStartSeconds: start, trimEndSeconds: end,
      trimStartDate: store.trimStartDate, trimEndDate: store.trimEndDate, intervals: intervals,
      selectedRangeText: "synthetic", partialClipCount: 0, evidenceFiles: !evidenceRoots.isEmpty,
      evidenceSourceRoots: evidenceRoots, evidenceTimeZone: timeZone
    )
    plan = try ExportPlan(request: request)
  }

  func run() async throws -> ExportJobSnapshot {
    controller.export(request: request)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    return try #require(controller.currentJob)
  }

  /// Every frame was composed the way the test asked for.
  func expectPath(forceCPU: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    controller.expectPath(forceCPU: forceCPU, sourceLocation: sourceLocation)
  }

  /// The camera's cell in the movie, top-left origin.
  func cell(_ camera: Camera) throws -> CGRect {
    let rect = try #require(plan.boundsByCamera[camera])
    return CGRect(x: rect.minX, y: plan.canvasSize.height - rect.maxY, width: rect.width, height: rect.height)
  }
}

/// Which moment of which clip a movie shows, at which rate and for how long.
@MainActor
struct ExportedMovieTests {
  private let size = CGSize(width: 160, height: 120)
  private let base = Date(timeIntervalSince1970: 1_775_650_200)

  private func codedClip(
    _ number: Int, camera: Camera, in folder: URL, seconds: Double, framesPerSecond: Int
  ) async throws -> URL {
    let url = folder.appendingPathComponent("clip-\(number)-\(camera.rawValue).mov")
    try await makeVideo(
      at: url, duration: seconds, size: size, framesPerSecond: framesPerSecond,
      paint: CodedPicture.painter(clip: number, size: size)
    )
    return url
  }

  /// Two recordings of 3 s with 7 s between them; the range starts and ends inside them.
  private func assertMoments(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    var sets: [ClipSet] = []
    for number in 1...2 {
      let url = try await codedClip(number, camera: .front, in: root.url, seconds: 3, framesPerSecond: 24)
      sets.append(ClipSet(
        timestamp: "clip-\(number)", date: base.addingTimeInterval(Double(number - 1) * 10), duration: 3,
        files: [.front: url], cameraDurations: [.front: 3], naturalSizes: [.front: size], cameraFrameRates: [.front: 24]
      ))
    }
    let output = root.url.appendingPathComponent("out.mp4")
    let export = try TestExport(sets: sets, cameras: [.front], from: 1.5, to: 4.25, output: output)
    export.controller.exportFaults.forceCPUComposite = forceCPU
    let job = try await export.run()
    #expect(job.phase == .completed)
    export.expectPath(forceCPU: forceCPU)

    let cell = try export.cell(.front)
    let shown = try await MovieReader.pictures(of: output) { (seconds: $0.seconds, code: CodedPicture($0, in: cell)) }
    #expect(shown.count == 66, "2.75 s at 24 frames per second")
    let length = try await MovieReader.seconds(of: output)
    #expect(abs(length - 2.75) <= 0.05)
    for picture in shown {
      let inFirst = picture.seconds < 1.5 - 0.001
      let clipSeconds = inFirst ? 1.5 + picture.seconds : picture.seconds - 1.5
      #expect(picture.code.clip == (inFirst ? 1 : 2), "clip at \(picture.seconds)")
      let expected = Int((clipSeconds * 24 + 0.01).rounded(.down))
      #expect(abs(picture.code.frame - expected) <= 1, "frame \(picture.code.frame), not \(expected), at \(picture.seconds)")
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func theMovieShowsTheSelectedMomentsOfBothClipsWithMetal() async throws {
    try await assertMoments(forceCPU: false)
  }

  @Test func theMovieShowsTheSelectedMomentsOfBothClipsOnTheCPU() async throws {
    try await assertMoments(forceCPU: true)
  }

  /// With the rate known from the scan, and read from the file when it is not.
  @Test(arguments: [true, false])
  func aClipIsExportedAtItsOwnFrameRate(rateFromScan: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = try await codedClip(1, camera: .front, in: root.url, seconds: 2, framesPerSecond: 24)
    let set = ClipSet(
      timestamp: "a", date: base, duration: 2, files: [.front: url], cameraDurations: [.front: 2],
      naturalSizes: [.front: size], cameraFrameRates: rateFromScan ? [.front: 24] : [:]
    )
    let output = root.url.appendingPathComponent("out.mp4")
    let export = try TestExport(sets: [set], cameras: [.front], from: 0, to: 2, output: output)
    #expect(try await export.run().phase == .completed)

    let cell = try export.cell(.front)
    let shown = try await MovieReader.pictures(of: output) { (seconds: $0.seconds, frame: CodedPicture($0, in: cell).frame) }
    #expect(shown.map(\.frame) == Array(0..<48), "every source frame once, none twice")
    for (index, picture) in shown.enumerated() {
      #expect(abs(picture.seconds - Double(index) / 24) < 0.003, "time of frame \(index)")
    }
    let length = try await MovieReader.seconds(of: output)
    #expect(abs(length - 2) <= 0.05)
  }

  @Test(arguments: [true, false])
  func mixedFrameRatesFollowTheFastestCameraAndDropNothing(rateFromScan: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let front = try await codedClip(1, camera: .front, in: root.url, seconds: 2, framesPerSecond: 24)
    let back = try await codedClip(2, camera: .back, in: root.url, seconds: 2, framesPerSecond: 30)
    let set = ClipSet(
      timestamp: "a", date: base, duration: 2, files: [.front: front, .back: back], cameraDurations: [.front: 2, .back: 2],
      naturalSizes: [.front: size, .back: size], cameraFrameRates: rateFromScan ? [.front: 24, .back: 30] : [:]
    )
    let output = root.url.appendingPathComponent("out.mp4")
    let export = try TestExport(sets: [set], cameras: [.front, .back], from: 0, to: 2, output: output)
    #expect(try await export.run().phase == .completed)

    let frontCell = try export.cell(.front), backCell = try export.cell(.back)
    let shown = try await MovieReader.pictures(of: output) {
      (seconds: $0.seconds, front: CodedPicture($0, in: frontCell), back: CodedPicture($0, in: backCell))
    }
    #expect(shown.map(\.back) == (0..<60).map { CodedPicture(clip: 2, frame: $0) })
    let slower = shown.map(\.front.frame)
    #expect(slower == slower.sorted())
    #expect(Set(slower) == Set(0..<48), "the slower camera repeats frames and loses none")
    #expect(shown.allSatisfy { $0.front.clip == 1 })
    // Neither camera runs behind or ahead of the movie's clock.
    #expect(MovieCheck.timingProblems(shown.map { ($0.seconds, $0.front.frame) }, sourceRate: 24) == [])
    #expect(MovieCheck.timingProblems(shown.map { ($0.seconds, $0.back.frame) }, sourceRate: 30) == [])
    let length = try await MovieReader.seconds(of: output)
    #expect(abs(length - 2) <= 0.05)
  }
}
