import AVFoundation
import CoreVideo
import Foundation
import Metal
import MetalKit
import Testing
@testable import Tescam

/// What a clip shows at a moment is decided once, for both exports and the preview:
/// where it has no picture, all of them are black instead of showing an old one.
@MainActor
struct ClipPictureReaderTests {
  private let size = CGSize(width: 160, height: 120)

  /// A clip with ten pictures a second, as far as `isThere` wants them. They are
  /// grey, and lighter from `lighterFrom` on.
  private func makeClip(
    at url: URL, seconds: Double, indexFirst: Bool = false, lighterFrom: Double = .infinity,
    where isThere: (Double) -> Bool = { _ in true }
  ) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    writer.shouldOptimizeForNetworkUse = indexFirst
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    #expect(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let count = Int((seconds * 10).rounded())
    for index in 0..<count where isThere(Double(index) / 10) {
      while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
      var created: CVPixelBuffer?
      CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &created)
      let buffer = try #require(created)
      CVPixelBufferLockBaseAddress(buffer, [])
      memset(CVPixelBufferGetBaseAddress(buffer), Double(index) / 10 < lighterFrom ? 120 : 220, CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      #expect(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(count), timescale: 10))
    await writer.finishWriting()
    if let error = writer.error { throw error }
  }

  /// Three seconds long, with no pictures from 1 s to 2 s. Those after the hole are lighter.
  private func makeClipWithHole(at url: URL) async throws {
    try await makeClip(at: url, seconds: 3, lighterFrom: 1.5) { $0 < 0.95 || $0 > 1.95 }
  }

  private func makeReader(_ url: URL) -> ClipPictureReader {
    ClipPictureReader(url: url, settings: ClipPictureReader.pixelSettings, leadIn: 0.5)
  }

  // MARK: The shared reader

  @Test func aSampleBeforeAHoleLastsAsLongAsOthersWhateverItStates() {
    var hold = ExportSampleHold()
    hold.recordSample(pts: 0, duration: 0.1)
    hold.recordSample(pts: 0.1, duration: 2.9)
    hold.nextPTS = 3
    #expect(hold.loss(at: 0.4) == nil)
    #expect(hold.loss(at: 0.5) == .hole)
    // A picture that comes a little later than usual is no hole.
    hold.nextPTS = 0.4
    #expect(hold.loss(at: 0.39) == nil)
  }

  @Test func aHoleIsALossUntilThePicturesGoOn() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("hole.mov")
    try await makeClipWithHole(at: url)

    let reader = makeReader(url)
    defer { reader.close() }
    #expect(reader.newest(for: 0) != nil)
    let moments: [(Double, ExportSourceLoss?)] = [(0.9, nil), (1.2, nil), (1.3, .hole), (1.9, .hole), (2.0, nil)]
    for (seconds, loss) in moments {
      _ = reader.newest(for: seconds)
      #expect(reader.loss(at: seconds) == loss, "at \(seconds)")
    }
    // An export that starts inside the hole says the same.
    let trimmed = makeReader(url)
    defer { trimmed.close() }
    _ = trimmed.newest(for: 1.6)
    #expect(trimmed.loss(at: 1.6) == .hole)
    let next = try #require(trimmed.newest(for: 2.05))
    #expect(abs(next.shownFrom - 2) < 0.01)
  }

  /// The hole ends at 2 s. A reader opened less than the grace before that must not
  /// take the picture after the hole for a small offset at the start of the clip.
  @Test(arguments: [1.45, 1.7, 1.76, 1.8, 1.9, 1.95])
  func aReaderOpenedInsideAHoleShowsNoLaterPicture(seconds: Double) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("hole.mov")
    try await makeClipWithHole(at: url)

    let continuous = makeReader(url)
    defer { continuous.close() }
    _ = continuous.newest(for: 0)
    let kept = continuous.newest(for: seconds)
    #expect(abs((kept?.shownFrom ?? 0) - 0.9) < 0.01)
    #expect(continuous.loss(at: seconds) == .hole)

    // A fresh reader may meet the picture before the hole, never the one after it.
    let fresh = makeReader(url)
    defer { fresh.close() }
    let early = fresh.newest(for: seconds)
    let read = fresh.hold.lastPTS
    #expect((read ?? 0) < 1.5, "read \(read ?? -1), shown from \(early?.shownFrom ?? -1)")
    #expect(fresh.loss(at: seconds) == .hole)
    for reader in [continuous, fresh] {
      let next = try #require(reader.newest(for: 2.05))
      #expect(abs(next.shownFrom - 2) < 0.01)
      #expect(reader.loss(at: 2.05) == nil)
    }
  }

  /// The offset that is allowed counts from the start of the clip.
  @Test func onlyASmallOffsetAtTheStartOfTheClipIsFilled() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let cases: [(offset: Double, moment: Double, loss: ExportSourceLoss?)] = [
      (0.2, 0, nil), (0.2, 0.1, nil), (0.6, 0, .notStarted), (0.6, 0.4, .notStarted)
    ]
    for (offset, moment, loss) in cases {
      let url = root.url.appendingPathComponent("late-\(offset)-\(moment).mov")
      try await makeClip(at: url, seconds: 2) { $0 > offset - 0.05 }
      let reader = makeReader(url)
      defer { reader.close() }
      let picture = reader.newest(for: moment)
      #expect(reader.loss(at: moment) == loss, "offset \(offset), opened at \(moment)")
      #expect((picture != nil) == (loss == nil), "offset \(offset), opened at \(moment)")
    }
  }

  @Test func aFileThatCannotBeOpenedIsNotTriedForEveryPicture() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("late.mov")
    let reader = makeReader(url)
    #expect(reader.newest(for: 0) == nil)
    #expect(reader.loss(at: 0) == .unreadable)
    try await makeClip(at: url, seconds: 1)
    #expect(reader.newest(for: 0.1) == nil)
    #expect(reader.loss(at: 0.1) == .unreadable)
  }

  @Test func aCutClipAndAShortOneRunOut() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let short = root.url.appendingPathComponent("short.mov")
    try await makeClip(at: short, seconds: 1)
    let shortReader = makeReader(short)
    defer { shortReader.close() }
    _ = shortReader.newest(for: 1.2)
    #expect(shortReader.loss(at: 1.2) == nil)
    guard case .ended(let end?)? = shortReader.loss(at: 1.3) else { Issue.record("expected the end of the clip"); return }
    #expect(abs(end - 1) < 0.01)

    let cut = root.url.appendingPathComponent("cut.mov")
    try await makeClip(at: cut, seconds: 4, indexFirst: true)
    let whole = try Data(contentsOf: cut)
    let pictures = try #require(whole.range(of: Data("mdat".utf8))).upperBound
    try whole.prefix(pictures + (whole.count - pictures) / 4).write(to: cut)
    let cutReader = makeReader(cut)
    defer { cutReader.close() }
    _ = cutReader.newest(for: 3.9)
    #expect(cutReader.loss(at: 3.9) != nil)
  }

  @Test func aJumpBackFindsTheEarlierPicture() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("clip.mov")
    try await makeClip(at: url, seconds: 3)
    let reader = makeReader(url)
    defer { reader.close() }
    for seconds in [2.55, 0.85, 1.05] {
      let picture = try #require(reader.newest(for: seconds))
      #expect(abs(picture.shownFrom - (seconds - 0.05)) < 0.01, "at \(seconds)")
      #expect(picture.pixels != nil)
    }
  }

  // MARK: Export

  private func assertHoleIsReported(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let front = root.url.appendingPathComponent("front.mov")
    let back = root.url.appendingPathComponent("back.mov")
    try await makeClipWithHole(at: front)
    try await makeClip(at: back, seconds: 3)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = ClipSet(
      timestamp: "hole", date: base, duration: 3, files: [.front: front, .back: back],
      cameraDurations: [.front: 3, .back: 3], naturalSizes: [.front: size, .back: size]
    )
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = forceCPU
    controller.export(request: ExportRequest(
      sets: [clip], outputURL: root.url.appendingPathComponent("out.mp4"),
      preset: .maxQualityH264, enabledCameras: [.front, .back], trimStartSeconds: 0, trimEndSeconds: 3,
      trimStartDate: base, trimEndDate: base.addingTimeInterval(3), selectedRangeText: "synthetic", partialClipCount: 0
    ))
    _ = await waitForTerminalExport(controller)
    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.missingFootage == ["Front: black from 0:01.3 to 0:02.0, its recording has a gap."])
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func aHoleIsBlackAndReportedByTheGraphicsPath() async throws {
    try await assertHoleIsReported(forceCPU: false)
  }

  @Test func aHoleIsBlackAndReportedByTheProcessorPath() async throws {
    try await assertHoleIsReported(forceCPU: true)
  }

  /// Exports a clip with a hole from `start` and gives each picture's time in the clip
  /// and the brightness of the camera's tile.
  private func exportHole(from start: Double, forceCPU: Bool) async throws -> (frames: [(time: Double, tile: Int)], missing: [String]) {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let front = root.url.appendingPathComponent("front.mov")
    try await makeClipWithHole(at: front)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = ClipSet(
      timestamp: "hole", date: base, duration: 3, files: [.front: front],
      cameraDurations: [.front: 3], naturalSizes: [.front: size]
    )
    let request = ExportRequest(
      sets: [clip], outputURL: root.url.appendingPathComponent("out.mp4"),
      preset: .maxQualityH264, enabledCameras: [.front], trimStartSeconds: start, trimEndSeconds: 3,
      trimStartDate: base.addingTimeInterval(start), trimEndDate: base.addingTimeInterval(3),
      selectedRangeText: "synthetic", partialClipCount: 0
    )
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = forceCPU
    controller.export(request: request)
    _ = await waitForTerminalExport(controller)
    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(controller.log.contains(forceCPU ? "metal_frames=0 " : "cpu_frames=0 "))
    var frames: [(time: Double, tile: Int)] = []
    for frame in try ExportCoverageTests().tileBrightness(of: request.outputURL, plan: ExportPlan(request: request)) {
      frames.append((time: start + frame.time, tile: try #require(frame.tiles[.front])))
    }
    return (frames, job.missingFootage)
  }

  /// A movie that starts inside the hole is black until the pictures go on, as the
  /// same moments are in a movie that plays through it.
  private func assertATrimInsideAHoleStartsBlack(forceCPU: Bool) async throws {
    let whole = try await exportHole(from: 0, forceCPU: forceCPU)
    let trimmed = try await exportHole(from: 1.8, forceCPU: forceCPU)
    #expect(whole.frames.first.map { (60..<170).contains($0.tile) } == true)
    #expect(whole.missing == ["Front: black from 0:01.3 to 0:02.0, its recording has a gap."])
    #expect(trimmed.missing == ["Front: black from 0:00.0 to 0:00.2, its recording has a gap."])
    for (name, frames) in [("whole", whole.frames), ("trimmed", trimmed.frames)] {
      let inside = frames.filter { $0.time > 1.75 && $0.time < 1.96 }
      let after = frames.filter { $0.time > 2.04 }
      #expect(inside.count > 1 && after.count > 10)
      #expect(inside.allSatisfy { $0.tile < 30 }, "\(name) \(inside)")
      #expect(after.allSatisfy { $0.tile > 170 }, "\(name) \(after)")
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func aTrimInsideAHoleStartsBlackOnTheGraphicsPath() async throws {
    try await assertATrimInsideAHoleStartsBlack(forceCPU: false)
  }

  @Test func aTrimInsideAHoleStartsBlackOnTheProcessorPath() async throws {
    try await assertATrimInsideAHoleStartsBlack(forceCPU: true)
  }

  // MARK: Preview

  private func makeDecoder() throws -> SequentialCameraDecoder {
    let device = try #require(MTLCreateSystemDefaultDevice())
    var textureCache: CVMetalTextureCache?
    CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    return SequentialCameraDecoder(textureCache: try #require(textureCache))
  }

  /// Asks for the frame at `seconds` as the draw does, until `isDone`.
  private func poll(
    _ decoder: SequentialCameraDecoder, _ url: URL, at seconds: Double, until isDone: (PreviewFrame?) -> Bool
  ) async throws -> PreviewFrame? {
    var frame: PreviewFrame?
    for _ in 0..<300 {
      frame = decoder.requestFrame(url: url, at: seconds, interval: 0.1, onReady: {})
      if isDone(frame) { return frame }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    return frame
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func playbackLetsGoOfThePictureBeforeAHole() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("hole.mov")
    try await makeClipWithHole(at: url)
    let decoder = try makeDecoder()
    defer { decoder.tearDown() }
    decoder.reposition(url: url, at: 0)
    _ = try await poll(decoder, url, at: 1.0) { _ in decoder.hole(for: url) != nil }
    let hole = try #require(decoder.hole(for: url))
    #expect(abs(hole.lowerBound - 1.25) < 0.01 && abs(hole.upperBound - 2) < 0.01, "\(hole)")
    #expect(decoder.requestFrame(url: url, at: 1.2, interval: 0.1, onReady: {}) != nil)
    #expect(decoder.requestFrame(url: url, at: 1.5, interval: 0.1, onReady: {}) == nil)
    let next = try await poll(decoder, url, at: 2.05) { $0 != nil }
    #expect(abs((next?.sampleTime ?? 0) - 2) < 0.01)
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func playbackReportsAFileThatCannotBeOpened() async throws {
    let url = URL(fileURLWithPath: "/nonexistent/front.mov")
    let decoder = try makeDecoder()
    defer { decoder.tearDown() }
    decoder.reposition(url: url, at: 2)
    _ = try await poll(decoder, url, at: 2) { _ in decoder.tail(for: url) != nil }
    #expect(decoder.tail(for: url) == .failed(at: 2))
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func aPausedViewInsideAHoleIsBlackAndSaysSo() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("hole.mov")
    try await makeClipWithHole(at: url)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device))
    let moments: [(seconds: Double, state: CameraPreviewState)] = [(0.95, .live), (1.6, .gap), (2.15, .live)]
    for (generation, moment) in moments.enumerated() {
      let snapshot = PlaybackSnapshot(
        loadEpoch: 1, seekGeneration: generation + 1, itemSeconds: moment.seconds, isPlaying: false,
        files: [.front: url], cameraDurations: [.front: 3], cameraFrameRates: [.front: 10]
      )
      var frame: PreviewFrame?
      var state = CameraPreviewState.live
      // While a drag is going on the last picture may stay, so wait until it has ended.
      let restAt = Date().addingTimeInterval(PreviewFrameCache.scrubHoldWindow + 0.05)
      for _ in 0..<300 {
        frame = cache.frame(for: .front, snapshot: snapshot, onReady: {})
        state = cache.previewState(for: .front, snapshot: snapshot)
        if Date() > restAt, frame != nil || state != .live { break }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      #expect(state == moment.state, "at \(moment.seconds)")
      #expect((frame != nil) == (moment.state == .live), "at \(moment.seconds)")
    }
  }
}
