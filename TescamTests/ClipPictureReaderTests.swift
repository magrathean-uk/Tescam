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
    try writer.startTestMovie()
    let count = Int((seconds * 10).rounded())
    for index in 0..<count where isThere(Double(index) / 10) {
      var created: CVPixelBuffer?
      CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &created)
      let buffer = try #require(created)
      CVPixelBufferLockBaseAddress(buffer, [])
      let level = Double(index) / 10 < lighterFrom ? MovieCheck.levelBeforeHole : MovieCheck.levelAfterHole
      memset(CVPixelBufferGetBaseAddress(buffer), Int32(level), CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      let time = CMTime(value: CMTimeValue(index), timescale: 10)
      try await writer.appendTestPicture(to: input) { adaptor.append(buffer, withPresentationTime: time) }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(count), timescale: 10))
    try await writer.finishTestMovie()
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
    let next = try #require(trimmed.newest(for: 2.03))
    #expect(abs(next.shownFrom - 2) < 0.01)
  }

  /// The hole ends at 2 s. A reader opened less than the grace before that must not
  /// take the picture after the hole for a small offset at the start of the clip.
  @Test func aReaderOpenedInsideAHoleShowsNoLaterPicture() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("hole.mov")
    try await makeClipWithHole(at: url)

    for seconds in [1.45, 1.7, 1.76, 1.8, 1.9, 1.95, 1.985, 1.995] {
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

  private func assertHoleIsBlackAndReported(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let front = root.url.appendingPathComponent("front.mov")
    let back = root.url.appendingPathComponent("back.mov")
    try await makeClipWithHole(at: front)
    try await TestVideoCopies.write(at: back, duration: 3, size: size, fill: 120)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = ClipSet(
      timestamp: "hole", date: base, duration: 3, files: [.front: front, .back: back],
      cameraDurations: [.front: 3, .back: 3], naturalSizes: [.front: size, .back: size]
    )
    for start in [0.0, 1.8] {
      let request = ExportRequest(
        sets: [clip], outputURL: root.url.appendingPathComponent("out-\(start).mp4"),
        preset: .maxQualityH264, enabledCameras: [.front, .back], trimStartSeconds: start, trimEndSeconds: 3,
        trimStartDate: base.addingTimeInterval(start), trimEndDate: base.addingTimeInterval(3),
        selectedRangeText: "synthetic", partialClipCount: 0
      )
      let controller = NativeExportController.forTests()
      controller.exportFaults.forceCPUComposite = forceCPU
      controller.export(request: request)
      try #require(await waitForTerminalExport(controller))
      let job = try #require(controller.currentJob)
      try #require(job.phase == .completed)
      controller.expectPath(forceCPU: forceCPU)
      #expect(job.missingFootage.count == 1)
      let span = start == 0 ? "0:01.3 to 0:02.0" : "0:00.0 to 0:00.2"
      #expect(job.missingFootage.first?.contains(span) == true)
      let frames = try ExportCoverageTests().tileBrightness(of: request.outputURL, plan: ExportPlan(request: request))
      try #require(frames.count == (start == 0 ? 109 : 44))
      if start == 0 {
        #expect(MovieCheck.problems(in: frames, at: MovieCheck.momentsAroundAHole) == [])
      }
      #expect(frames.allSatisfy { MovieCheck.grey(120).contains($0.tiles[.back] ?? -1) })
      let first = try #require(frames.first?.tiles[.front])
      #expect(start == 0 ? (60..<170).contains(first) : first < 30)
      // Include the last frame before 2 s, where the usual rounding could show the next picture early.
      let inside = frames.filter { start + $0.time > 1.75 && start + $0.time < 2 }
      let after = frames.filter { start + $0.time > 2.04 }
      #expect(inside.count > 1 && after.count > 10)
      #expect(inside.allSatisfy { ($0.tiles[.front] ?? 255) < 30 })
      #expect(after.allSatisfy { ($0.tiles[.front] ?? 0) > 170 })
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func aHoleIsBlackAndReportedByTheGraphicsPath() async throws {
    try await assertHoleIsBlackAndReported(forceCPU: false)
  }

  @Test func aHoleIsBlackAndReportedByTheProcessorPath() async throws {
    try await assertHoleIsBlackAndReported(forceCPU: true)
  }

  /// Twenty-two holes of a quarter second, one in each second. The movie shows the
  /// pictures between them, so neither the result nor the manifest may call them missing.
  @Test func picturesBetweenManyHolesAreNotReportedAsMissing() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let front = root.url.appendingPathComponent("front.mov")
    let output = root.url.appendingPathComponent("out.mp4")
    let holes = 22
    try await makeClip(at: front, seconds: Double(holes) + 1) {
      $0 > Double(holes) - 0.05 || $0 - ($0 + 0.05).rounded(.down) < 0.45
    }
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let length = Double(holes) + 1
    let clip = ClipSet(
      timestamp: "holes", date: base, duration: length, files: [.front: front],
      cameraDurations: [.front: length], naturalSizes: [.front: size]
    )
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = true
    controller.export(request: ExportRequest(
      sets: [clip], outputURL: output, preset: .maxQualityH264, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: length, trimStartDate: base, trimEndDate: base.addingTimeInterval(length),
      selectedRangeText: "synthetic", partialClipCount: 0, evidenceFiles: true, evidenceSourceRoots: [root.url]
    ))
    _ = await waitForTerminalExport(controller)
    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.missingFootage.count == holes)
    #expect(controller.log.components(separatedBy: #""event":"source_lost""#).count - 1 == 20)
    #expect(controller.log.contains("has no picture in 2 more places"))

    let data = try Data(contentsOf: output.appendingPathExtension("manifest.json"))
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let missing = try #require(json["missing_footage"] as? [[String: Any]])
    #expect(missing.count == holes)
    var spans: [Range<Double>] = []
    for (second, span) in missing.enumerated() {
      let start = try #require(span["start_seconds"] as? Double)
      let end = try #require(span["end_seconds"] as? Double)
      #expect(span["reason"] as? String == "hole")
      try #require(start > Double(second) + 0.5 && start < end && end < Double(second) + 1.1)
      spans.append((start - 0.001)..<(end - 0.001))
    }
    let frames = try ExportCoverageTests().tileBrightness(of: output, plan: ExportPlan(request: job.request))
    #expect((frames.last?.time ?? 0) > length - 0.1)
    for frame in frames {
      let brightness = try #require(frame.tiles[.front])
      let reported = spans.contains { $0.contains(frame.time) }
      #expect((brightness < 30) == reported, "Frame at \(frame.time)")
    }
  }

  // MARK: Preview

  /// Where the tile is black, saving the picture must not hand out the one before the gap.
  private func assertSavedPictures(
    of url: URL, duration: Double, frameRate: Double = 10, _ moments: [(seconds: Double, recordedAt: Double?)]
  ) async throws {
    for moment in moments {
      do {
        let saved = try await CameraPicture.read(from: url, at: moment.seconds, frameRate: frameRate, duration: duration)
        let expected = try #require(moment.recordedAt, "a picture of \(saved.seconds) at \(moment.seconds)")
        #expect(abs(saved.seconds - expected) < 0.01, "at \(moment.seconds)")
        #expect(saved.image.width == Int(size.width) && saved.image.height == Int(size.height))
      } catch let problem as CameraPicture.Problem {
        #expect(moment.recordedAt == nil && problem == .noPicture, "\(problem) at \(moment.seconds)")
      }
    }
  }

  @Test func noPictureIsSavedInsideAHole() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("hole.mov")
    try await makeClipWithHole(at: url)
    // The picture of 0.9 s is held for its own length and the grace, to 1.25 s.
    try await assertSavedPictures(of: url, duration: 3, [
      (0.52, 0.5), (0.95, 0.9), (1.15, 0.9), (1.45, nil), (1.6, nil), (1.85, nil), (2.02, 2), (2.95, 2.9)
    ])

    let sparse = root.url.appendingPathComponent("sparse.mov")
    try await makeClip(at: sparse, seconds: 4.1) { [0, 0.1, 2, 4].contains($0) }
    let moments: [(Double, Double?)] = [(0.35, 0.1), (0.75, nil), (2.15, 2), (2.55, nil), (3.65, nil), (4.01, 4)]
    try await assertSavedPictures(of: sparse, duration: 4.1, frameRate: 1, moments)
    let continuous = makeReader(sparse)
    defer { continuous.close() }
    _ = continuous.newest(for: 0)
    for (time, picture) in moments {
      let trimmed = makeReader(sparse)
      defer { trimmed.close() }
      for reader in [continuous, trimmed] {
        _ = reader.newest(for: time)
        #expect(reader.loss(at: time) == (picture == nil ? .hole : nil), "at \(time)")
      }
    }
  }

  @Test func theFirstPictureIsSavedOnlyFromTheMomentItIsShown() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let late = root.url.appendingPathComponent("late.mov")
    try await makeClip(at: late, seconds: 3) { $0 > 0.55 }
    try await assertSavedPictures(of: late, duration: 3, [(0.05, nil), (0.4, nil), (0.62, 0.6), (1.02, 1)])
    // Less than the grace: shown early, and named after its own moment.
    let offset = root.url.appendingPathComponent("offset.mov")
    try await makeClip(at: offset, seconds: 3) { $0 > 0.15 }
    try await assertSavedPictures(of: offset, duration: 3, [(0.02, 0.2), (0.22, 0.2)])
    for (url, moment) in [(late, 0.0), (late, 0.4), (offset, 0), (offset, 0.1)] {
      let reader = makeReader(url)
      defer { reader.close() }
      let picture = reader.newest(for: moment)
      #expect(reader.loss(at: moment) == (url == late ? .notStarted : nil))
      #expect((picture != nil) == (url == offset))
    }
  }

  @Test func aCameraThatEndsEarlySavesItsLastPictureWhileThatIsHeld() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("short.mov")
    try await makeClip(at: url, seconds: 2)
    try await assertSavedPictures(of: url, duration: 2, [(1.95, 1.9), (2.1, 1.9)])
    // Sound that goes on makes the file longer than its pictures.
    // The hold ends 0.25 s after the pictures, not after the sound.
    try await assertSavedPictures(of: url, duration: 2.2, [(2.05, 1.9), (2.15, 1.9), (2.24, 1.9), (2.25, nil), (2.26, nil), (2.4, nil)])
    try await assertSavedPictures(of: url, duration: 2.5, [(2.15, 1.9), (2.4, nil), (2.7, nil)])
  }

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
    try await assertPausedStates(of: url, duration: 3, [(0.95, .live), (1.6, .gap), (2.15, .live)])
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func aPausedViewEndsWithThePicturesNotWithTheSound() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("short.mov")
    try await makeClip(at: url, seconds: 2)
    // The pictures stop at 2 s; the file, with its sound, at 2.2 s. A new cache each
    // time, so that nothing is known of the clip before the first look.
    try await assertPausedStates(of: url, duration: 2.2, [(2.15, .live)])
    try await assertPausedStates(of: url, duration: 2.2, [(2.4, .ended)])
  }

  /// What a view paused at each moment settles on: a picture while it is live, else black.
  private func assertPausedStates(
    of url: URL, duration: Double, _ moments: [(seconds: Double, state: CameraPreviewState)]
  ) async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device))
    for (generation, moment) in moments.enumerated() {
      let snapshot = PlaybackSnapshot(
        loadEpoch: 1, seekGeneration: generation + 1, itemSeconds: moment.seconds, isPlaying: false,
        files: [.front: url], cameraDurations: [.front: duration], cameraFrameRates: [.front: 10]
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
