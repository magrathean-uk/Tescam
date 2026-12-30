import Foundation
import AVFoundation
import CoreVideo
import Testing
@testable import Tescam

/// Export camera endpoints (#13): a camera never shows a stale picture beyond
/// the coverage its clip really has, uncovered intervals render black, and the
/// warnings name the camera and interval.
@MainActor
struct ExportCoverageTests {
  // MARK: Sample hold

  @Test func readingClipHoldsLatestSampleIndefinitely() {
    var hold = ExportSampleHold()
    #expect(hold.loss(at: 0) == .notStarted)
    hold.recordSample(pts: 0.0, duration: 0.1)
    #expect(hold.covers(0.0))
    #expect(hold.covers(50))
    #expect(hold.loss(at: 50) == nil)
  }

  @Test func endedClipCoversOnlyTheLastSamplesOwnDuration() {
    var hold = ExportSampleHold()
    hold.recordSample(pts: 0.8, duration: 0.1)
    hold.recordSample(pts: 0.9, duration: 0.1)
    hold.markEnded(failed: false)
    // Last sample ends at 1.0, plus the 0.25 s normal end grace.
    #expect(abs((hold.coverageEnd ?? 0) - 1.25) < 1e-9)
    #expect(hold.covers(1.2))
    #expect(!hold.covers(1.25))
    guard case .ended(let at)? = hold.loss(at: 1.5) else {
      Issue.record("expected an ended loss")
      return
    }
    // The clip ended at 1.0; the hold after it is not part of the clip.
    #expect(abs((at ?? 0) - 1.0) < 1e-9)
  }

  @Test func failedClipReportsFailureNotEnd() {
    var hold = ExportSampleHold()
    hold.recordSample(pts: 2.0, duration: nil)
    hold.recordSample(pts: 2.04, duration: nil)
    hold.markEnded(failed: true)
    // Duration falls back to the spacing of the last two samples.
    #expect(abs((hold.coverageEnd ?? 0) - 2.33) < 1e-9)
    guard case .failed(let at)? = hold.loss(at: 3) else {
      Issue.record("expected a failed loss")
      return
    }
    #expect(abs((at ?? 0) - 2.08) < 1e-9)
  }

  @Test func singleSampleWithoutDurationUsesSlowestAcceptedRate() {
    var hold = ExportSampleHold()
    hold.recordSample(pts: 0, duration: nil)
    hold.markEnded(failed: false)
    #expect(abs((hold.coverageEnd ?? 0) - (1.0 / 12.0 + 0.25)) < 1e-9)
  }

  @Test func endedClipWithNoSamplesCoversNothing() {
    var hold = ExportSampleHold()
    hold.markEnded(failed: false)
    #expect(!hold.covers(0))
    #expect(hold.loss(at: 4) == .ended(at: nil))
  }

  @Test func aSmallOffsetAtTheStartShowsTheFirstPictureEarly() throws {
    struct Start: Decodable {
      let first, trim: Double
      let black: Bool
    }
    struct Spacing: Decodable {
      let name: String
      let pictures: [Double]
      let end: Double
      let black: [[Double]]
    }
    struct Reordered: Decodable {
      let declared, last, usual, end: Double
      /// Set where the cursor's time differs from the clip's: `last` is the mapped one.
      let media_last, media_start, clip_start: Double?
    }
    struct Fixture: Decodable {
      let starts: [Start]
      let spacing: [Spacing]
      let reordered: [Reordered]
    }
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("fixtures/domain/picture_coverage.json")
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    var hold = ExportSampleHold()
    for item in fixture.starts {
      #expect(hold.mayShow(pts: item.first, at: item.trim) == !item.black)
    }
    // Only the first picture can be shown early to fill a small offset.
    hold.recordSample(pts: 0.2, duration: 0.03)
    #expect(!hold.mayShow(pts: 0.23, at: 0.1))
    for item in fixture.reordered {
      var last = item.last
      if let media = item.media_last, let origin = item.media_start, let start = item.clip_start {
        let length = item.declared - start
        let edit = ClipLengthRule.Edit(
          isEmpty: false, mediaStart: origin, mediaSeconds: length, clipStart: start, clipSeconds: length
        )
        let empty = ClipLengthRule.Edit(isEmpty: true, mediaStart: 0, mediaSeconds: 0, clipStart: 0, clipSeconds: start)
        let retimed = ClipLengthRule.Edit(
          isEmpty: false, mediaStart: origin, mediaSeconds: length * 2, clipStart: start, clipSeconds: length
        )
        last = ClipLengthRule.clipTime(ofMedia: media, edits: start > 0 ? [empty, edit] : [edit]) ?? -1
        #expect(abs(last - item.last) < 0.000001)
        let invalid: [[ClipLengthRule.Edit]] = [[], [empty], [edit, edit], [edit, empty], [retimed]]
        for unusable in invalid {
          #expect(ClipLengthRule.clipTime(ofMedia: media, edits: unusable) == nil)
        }
      }
      let end = ClipLengthRule.endIncludingLastPicture(declared: item.declared, last: last, usual: item.usual)
      #expect(abs(end - item.end) < 0.000001)
    }
    for item in fixture.spacing {
      var samples = ExportSampleHold()
      let steps = zip(item.pictures, item.pictures.dropFirst()).map { $1 - $0 }
      samples.usualInterval = ExportSampleHold.pictureLength(steps: steps)
      var black: [[Double]] = []
      for (index, pts) in item.pictures.enumerated() {
        let last = index == item.pictures.count - 1
        let next = last ? item.end : item.pictures[index + 1]
        samples.recordSample(pts: pts, duration: next - pts)
        if last { samples.markEnded(failed: false) } else { samples.nextPTS = next }
        if let start = samples.coverageEnd, start < next {
          #expect(samples.covers(start - 0.001) && !samples.covers(start))
          black.append([(start * 1000).rounded() / 1000, next])
        }
      }
      #expect(black == item.black, "\(item.name)")
    }
  }

  @Test func theLogGivesTheEndOfTheClipAndThePlaceInTheMovie() {
    func message(_ loss: ExportSourceLoss) -> String {
      ExportSourceLossRecord(
        camera: .front, setTimestamp: "a", loss: loss, expectedEnd: 60, clipSeconds: 30, start: 65.25, end: 120
      ).message
    }
    #expect(message(.ended(at: 5)) == "Front camera in clip a ended at 5.0s of 60.0s; black in the video from 1:05.3 to 2:00.0.")
    #expect(message(.ended(at: nil)).contains("had already ended before 30.0s of 60.0s"))
  }

  // MARK: Black stretches found while rendering

  private func lost(
    frame: Int, camera: Camera = .front, _ loss: ExportSourceLoss = .hole
  ) -> ExportSourceLossRecord {
    ExportSourceLossRecord(
      camera: camera, setTimestamp: "a", loss: loss, expectedEnd: 60, clipSeconds: Double(frame) / 25,
      start: Double(frame) / 25, end: Double(frame + 1) / 25
    )
  }

  /// One lost picture in every second: the ones between them are fine and must never
  /// be called missing, however many there are.
  @Test(arguments: [19, 20, 21, 200])
  func separateLossesStaySeparate(count: Int) {
    var losses: [ExportSourceLossRecord] = []
    for second in 0..<count { losses.note(lost(frame: second * 25)) }
    #expect(losses == (0..<count).map { lost(frame: $0 * 25) })
    #expect((losses.unloggedMessage == nil) == (count <= 20))
  }

  /// A movie that was stopped lists only what is in it.
  @Test func aMovieCutShortKeepsTheStretchesBeforeItsEnd() {
    var losses: [ExportSourceLossRecord] = []
    for second in 0..<45 { losses.note(lost(frame: second * 25)) }
    #expect(losses.unloggedMessage?.contains("25 more") == true)
    #expect(losses.unloggedMessage?.contains("1.0s") == true)
    let kept = losses.within(movieSeconds: 22.02)
    #expect(kept.map(\.start) == (0...22).map { Double($0) })
    #expect(kept.last?.end == 22.02)
    #expect(kept.dropLast() == losses.prefix(22))
    #expect(kept.unloggedMessage?.contains("in 3 more places") == true)
    #expect(losses.within(movieSeconds: 22).count == 22)
  }

  @Test func framesInARowAreOneStretchForEachCause() {
    var losses: [ExportSourceLossRecord] = []
    for frame in 0..<3 { losses.note(lost(frame: frame, .notConverted)) }
    // `at` moves with the reader; the cause is still the same.
    for frame in 3..<6 { losses.note(lost(frame: frame, .failed(at: Double(frame)))) }
    losses.note(lost(frame: 6, .hole))
    losses.note(lost(frame: 6, .notConverted)) // A redraw of this frame must not count twice.
    losses.note(lost(frame: 8, .hole))
    #expect(losses.map(\.loss.reason) == ["not_converted", "failed", "hole", "hole"])
    #expect(losses.map(\.start) == [0, 0.12, 0.24, 0.32])
    #expect(losses.map(\.end) == [0.12, 0.24, 0.28, 0.36])
  }

  @Test func camerasThatShareAFileKeepTheirOwnStretches() {
    var losses: [ExportSourceLossRecord] = []
    for frame in 0..<3 {
      losses.note(lost(frame: frame))
      losses.note(lost(frame: frame, camera: .back))
    }
    #expect(losses.map(\.camera) == [.front, .back])
    #expect(losses.map(\.end) == [0.12, 0.12])
  }

  // MARK: Planned gaps

  private func set(
    _ stamp: String,
    duration: Double,
    cameras: [Camera: Double?],
    unreadable: Set<Camera> = []
  ) -> ClipSet {
    var files: [Camera: URL] = [:]
    var durations: [Camera: Double] = [:]
    for (camera, length) in cameras {
      files[camera] = URL(fileURLWithPath: "/tmp/\(stamp)-\(camera.rawValue).mov")
      if let length { durations[camera] = length }
    }
    return ClipSet(
      timestamp: stamp,
      date: Date(timeIntervalSince1970: 1_775_650_200),
      duration: duration,
      files: files,
      cameraDurations: durations,
      unreadableCameras: unreadable
    )
  }

  @Test func healthyCamerasProduceNoGaps() {
    let clip = set("a", duration: 10, cameras: [.front: 10, .back: 9.9, .right: nil])
    let gaps = ExportCoverageGap.gaps(in: clip, cameras: [.front, .back, .right], localStart: 0, localEnd: 10, renderStart: 0)
    #expect(gaps.isEmpty)
  }

  @Test func shortCameraGapRunsFromItsEndToTheClipEnd() {
    let clip = set("a", duration: 10, cameras: [.front: 10, .back: 6])
    let gaps = ExportCoverageGap.gaps(in: clip, cameras: [.front, .back], localStart: 0, localEnd: 10, renderStart: 100)
    #expect(gaps == [ExportCoverageGap(camera: .back, start: 106.25, end: 110, reason: .ended)])
    #expect(gaps[0].message == "Back camera ended early: black from 1:46.3 to 1:50.0.")
  }

  @Test func sharedEndGraceFixtureMatchesTheCLI() throws {
    struct Case: Decodable {
      let name: String
      let setDuration: Double
      let cameraDuration: Double
      let trimStart: Double
      let trimEnd: Double
      let blackFrom: Double?
      enum CodingKeys: String, CodingKey {
        case name
        case setDuration = "set_duration"
        case cameraDuration = "camera_duration"
        case trimStart = "trim_start"
        case trimEnd = "trim_end"
        case blackFrom = "black_from"
      }
    }
    struct Fixture: Decodable {
      let graceSeconds: Double
      let cases: [Case]
      enum CodingKeys: String, CodingKey {
        case graceSeconds = "grace_seconds"
        case cases
      }
    }
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("fixtures/domain/end_grace.json")
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    #expect(fixture.graceSeconds == ExportSampleHold.normalEndGrace)
    for item in fixture.cases {
      let clip = set("a", duration: item.setDuration, cameras: [.back: item.cameraDuration])
      let gaps = ExportCoverageGap.gaps(
        in: clip, cameras: [.back], localStart: item.trimStart, localEnd: item.trimEnd, renderStart: 0
      )
      if let blackFrom = item.blackFrom {
        let preview = CameraPreviewState.resolve(
          hasFile: true, isUnreadable: false, seconds: blackFrom, duration: item.setDuration, streamEnd: item.cameraDuration
        )
        #expect(preview == .ended, "\(item.name): preview")
        #expect(gaps.count == 1, "\(item.name)")
        #expect(abs((gaps.first?.start ?? -1) - (blackFrom - item.trimStart)) < 1e-9, "\(item.name): start")
        #expect(abs((gaps.first?.end ?? -1) - (item.trimEnd - item.trimStart)) < 1e-9, "\(item.name): end")
      } else {
        #expect(gaps.isEmpty, "\(item.name)")
      }
    }
  }

  @Test func cameraSlightlyShortIsHeldAndOneSecondShortIsBlackAfterTheGrace() {
    var hold = ExportSampleHold()
    // 0.05 s short of a 10 s clip: last sample ends at 9.95.
    hold.recordSample(pts: 9.9, duration: 0.05)
    hold.markEnded(failed: false)
    #expect(hold.loss(at: 9.99) == nil)
    var short = ExportSampleHold()
    // 1.0 s short: last sample ends at 9.0, black from 9.25.
    short.recordSample(pts: 8.95, duration: 0.05)
    short.markEnded(failed: false)
    #expect(short.loss(at: 9.2) == nil)
    #expect(short.loss(at: 9.25) != nil)
  }

  @Test func gapIsClippedToTheTrimmedWindow() {
    let clip = set("a", duration: 10, cameras: [.front: 10, .back: 6])
    // Only local 7..<9 is exported, starting at render time 0: all of it is black.
    let inside = ExportCoverageGap.gaps(in: clip, cameras: [.back], localStart: 7, localEnd: 9, renderStart: 0)
    #expect(inside == [ExportCoverageGap(camera: .back, start: 0, end: 2, reason: .ended)])
    // Local 2..<5 is entirely before the camera ends: no gap.
    let before = ExportCoverageGap.gaps(in: clip, cameras: [.back], localStart: 2, localEnd: 5, renderStart: 0)
    #expect(before.isEmpty)
    // Local 4..<9 straddles the end at 6.
    let straddle = ExportCoverageGap.gaps(in: clip, cameras: [.back], localStart: 4, localEnd: 9, renderStart: 10)
    #expect(straddle == [ExportCoverageGap(camera: .back, start: 12.25, end: 15, reason: .ended)])
  }

  @Test func absentAndUnreadableCamerasAreBlackForTheWholeSegment() {
    let clip = set("a", duration: 10, cameras: [.front: 10, .left: 10], unreadable: [.left])
    let gaps = ExportCoverageGap.gaps(in: clip, cameras: [.front, .back, .left], localStart: 0, localEnd: 10, renderStart: 0)
    #expect(gaps.map(\.camera) == [.back, .left])
    #expect(gaps.map(\.reason) == [.absent, .unreadable])
    #expect(gaps.allSatisfy { $0.start == 0 && $0.end == 10 })
  }

  @Test func gapsOfBackToBackSegmentsMerge() {
    let merged = ExportCoverageGap.merged([
      ExportCoverageGap(camera: .back, start: 0, end: 10, reason: .absent),
      ExportCoverageGap(camera: .back, start: 10, end: 20, reason: .absent),
      ExportCoverageGap(camera: .back, start: 30, end: 40, reason: .absent),
      ExportCoverageGap(camera: .front, start: 5, end: 6, reason: .ended)
    ])
    #expect(merged == [
      ExportCoverageGap(camera: .back, start: 0, end: 20, reason: .absent),
      ExportCoverageGap(camera: .front, start: 5, end: 6, reason: .ended),
      ExportCoverageGap(camera: .back, start: 30, end: 40, reason: .absent)
    ])
  }

  @Test func preflightNamesTheCameraAndIntervalOfAShortCamera() throws {
    let clip = set("a", duration: 10, cameras: [.front: 10, .back: 6, .left: 10, .right: 10, .left_pillar: 10, .right_pillar: 10])
    let base = clip.date
    let request = ExportRequest(
      sets: [clip],
      outputURL: URL(fileURLWithPath: "/tmp/never-written.mp4"),
      preset: .maxQualityH264,
      enabledCameras: Set(clip.files.keys),
      trimStartSeconds: 0,
      trimEndSeconds: 10,
      trimStartDate: base,
      trimEndDate: base.addingTimeInterval(10),
      selectedRangeText: "synthetic",
      partialClipCount: 0
    )
    let plan = try ExportPlan(request: request)
    let summary = ExportPreflight().summary(for: plan)
    #expect(summary.warnings.contains { $0.message == "Back camera ended early: black from 0:06.3 to 0:10.0." })
  }

  // MARK: Driven exports

  /// Six cameras, 2 s each. Back is honestly 1 s long. Front's index claims 2 s
  /// but the file holds only 1 s (a truncated recording).
  private struct EndpointFixture {
    let root: TemporaryDirectory
    let request: ExportRequest

    static func make() async throws -> EndpointFixture {
      let root = try TemporaryDirectory.make()
      let size = CGSize(width: 160, height: 120)
      let base = Date(timeIntervalSince1970: 1_775_650_200)
      var files: [Camera: URL] = [:]
      var durations: [Camera: Double] = [:]
      for camera in Camera.hw4SixCamOrder {
        let url = root.url.appendingPathComponent("clip-\(camera.rawValue).mov")
        let actual: Double = (camera == .front || camera == .back) ? 1 : 2
        try await TestVideoCopies.write(at: url, duration: actual, size: size, fill: 120)
        files[camera] = url
        durations[camera] = camera == .back ? 1 : 2
      }
      let clip = ClipSet(
        timestamp: "synthetic_0",
        date: base,
        duration: 2,
        files: files,
        cameraDurations: durations,
        naturalSizes: Dictionary(uniqueKeysWithValues: Camera.hw4SixCamOrder.map { ($0, size) })
      )
      let request = ExportRequest(
        sets: [clip],
        outputURL: root.url.appendingPathComponent("out.mp4"),
        preset: .maxQualityH264,
        enabledCameras: Set(Camera.hw4SixCamOrder),
        trimStartSeconds: 0,
        trimEndSeconds: 2,
        trimStartDate: base,
        trimEndDate: base.addingTimeInterval(2),
        selectedRangeText: "synthetic",
        partialClipCount: 0
      )
      return EndpointFixture(root: root, request: request)
    }
  }

  /// Brightness at the centre of each camera's tile, per exported frame.
  func tileBrightness(of movie: URL, plan: ExportPlan) throws -> [MovieCheck.Tiles] {
    let asset = AVURLAsset(url: movie)
    let track = try #require(BlockingLoad.value { try? await asset.loadTracks(withMediaType: .video).first })
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    #expect(reader.startReading())
    var frames: [MovieCheck.Tiles] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(pixels) else { continue }
      let height = CVPixelBufferGetHeight(pixels)
      let width = CVPixelBufferGetWidth(pixels)
      let bytesPerRow = CVPixelBufferGetBytesPerRow(pixels)
      var tiles: [Camera: Int] = [:]
      for camera in plan.cameraOrder {
        guard let rect = plan.boundsByCamera[camera] else { continue }
        let x = Int(rect.midX.rounded())
        let y = height - Int(rect.midY.rounded())
        try #require((0..<width).contains(x) && (0..<height).contains(y))
        let offset = y * bytesPerRow + x * 4
        let blue = Int(base.load(fromByteOffset: offset, as: UInt8.self))
        let green = Int(base.load(fromByteOffset: offset + 1, as: UInt8.self))
        let red = Int(base.load(fromByteOffset: offset + 2, as: UInt8.self))
        tiles[camera] = (red + green + blue) / 3
      }
      frames.append((CMSampleBufferGetPresentationTimeStamp(sample).seconds, tiles))
    }
    #expect(reader.status == .completed)
    return frames
  }

  private func assertEndpoints(forceCPU: Bool) async throws {
    let fixture = try await EndpointFixture.make()
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = forceCPU
    controller.export(request: fixture.request)
    try #require(await waitForTerminalExport(controller))
    #expect(controller.currentJob?.phase == .completed)

    let plan = try ExportPlan(request: fixture.request)
    let frames = try tileBrightness(of: fixture.request.outputURL, plan: plan)
    #expect(frames.count == 73)
    #expect((frames.last?.time ?? 0) > 1.9, "duration is preserved")
    let healthy: [Camera] = [.left_repeater, .right_repeater, .left_pillar, .right_pillar]
    for frame in frames {
      // Healthy cameras stay on screen for the whole movie.
      for camera in healthy {
        #expect((frame.tiles[camera] ?? 0) > 60, "\(camera) at \(frame.time)")
      }
      // Both short cameras end at 1.0 s and are held for the 0.25 s end grace.
      if frame.time <= 1.2 {
        #expect((frame.tiles[.front] ?? 0) > 60, "front at \(frame.time)")
        #expect((frame.tiles[.back] ?? 0) > 60, "back at \(frame.time)")
      }
      if frame.time >= 1.3 {
        #expect((frame.tiles[.front] ?? 255) < 30, "front must be black at \(frame.time)")
        #expect((frame.tiles[.back] ?? 255) < 30, "back must be black at \(frame.time)")
      }
    }
    // Pictures were read before, during and after the grace.
    let grey = MovieCheck.grey(120)
    let whole = Dictionary(uniqueKeysWithValues: healthy.map { ($0, grey) })
    #expect(MovieCheck.problems(in: frames, at: [
      (0.5, whole.merging([.front: grey, .back: grey]) { $1 }),
      (1.2, whole.merging([.front: grey, .back: grey]) { $1 }),
      (1.6, whole.merging([.front: MovieCheck.black, .back: MovieCheck.black]) { $1 }),
      (1.95, whole.merging([.front: MovieCheck.black, .back: MovieCheck.black]) { $1 })
    ]) == [])
    controller.expectPath(forceCPU: forceCPU)
    let log = controller.log
    // The log names the cameras whose coverage was lost.
    #expect(log.contains("Back camera ended early: black from 0:01.3 to 0:02.0."))
    #expect(log.contains("Front camera in clip synthetic_0 ended at 1.0s of 2.0s; black in the video from 0:01.3 to 0:02.0."))
    // Front was not in the plan, so the result says it; Back was, and is not repeated.
    let job = try #require(controller.currentJob)
    #expect(job.missingFootage == ["Front: black from 0:01.3 to 0:02.0, its recording ended early."])
    #expect(job.presentation.title == "Exported with Missing Footage")
    #expect(job.presentation.detail.contains(job.missingFootage[0]))
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func metalExportBlacksOutShortAndTruncatedCameras() async throws {
    try await assertEndpoints(forceCPU: false)
  }

  @Test func cpuExportBlacksOutShortAndTruncatedCameras() async throws {
    try await assertEndpoints(forceCPU: true)
  }

  /// The index gives front 8 s, but its pictures can end a little earlier. The result, the
  /// log and the evidence manifest must name every black frame, also when the missing part
  /// is no longer than the grace.
  private func assertEveryBlackFrameIsReported(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let size = CGSize(width: 160, height: 120)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let trimStart = 7.0
    let back = recordings.appendingPathComponent("back.mov")
    try await TestVideoCopies.write(at: back, duration: 9, size: size, fill: 120, framesPerSecond: 20)

    for end in [7.70, 7.75, 8.0] {
      let front = recordings.appendingPathComponent("front-\(end).mov")
      try await TestVideoCopies.write(at: front, duration: end, size: size, fill: 120, framesPerSecond: 20)
      // In the longer set the plan already reports front from 8.25 s on. The movie runs at
      // the 20 fps of the clips and rounds its length up to a whole frame.
      for (setDuration, frameCount) in [(8.125, 23), (9.0, 40)] {
        let name = "end \(end), set \(setDuration)"
        let clip = ClipSet(
          timestamp: "short", date: base, duration: setDuration, files: [.front: front, .back: back],
          cameraDurations: [.front: 8, .back: setDuration], naturalSizes: [.front: size, .back: size],
          cameraFrameRates: [.front: 20, .back: 20]
        )
        let request = ExportRequest(
          sets: [clip], outputURL: root.url.appendingPathComponent("out-\(end)-\(setDuration).mp4"),
          preset: .maxQualityH264, enabledCameras: [.front, .back],
          trimStartSeconds: trimStart, trimEndSeconds: setDuration,
          trimStartDate: base.addingTimeInterval(trimStart), trimEndDate: base.addingTimeInterval(setDuration),
          selectedRangeText: "synthetic", partialClipCount: 0,
          evidenceFiles: true, evidenceSourceRoots: [recordings]
        )
        let controller = NativeExportController.forTests()
        controller.exportFaults.forceCPUComposite = forceCPU
        controller.export(request: request)
        _ = await waitForTerminalExport(controller, timeout: 90)
        let job = try #require(controller.currentJob)
        #expect(job.phase == .completed, "\(name)")
        controller.expectPath(forceCPU: forceCPU)

        let manifestURL = EvidenceExporter.manifestURL(for: request.outputURL)
        let manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        let missing = try #require(manifest["missing_footage"] as? [[String: Any]])
        #expect(missing.allSatisfy { $0["camera"] as? String == "front" && $0["reason"] as? String == "ended" }, "\(name)")
        let reported = try missing.map { gap in
          (start: try #require(gap["start_seconds"] as? Double), end: try #require(gap["end_seconds"] as? Double))
        }

        let frames = try tileBrightness(of: request.outputURL, plan: try ExportPlan(request: request))
        #expect(frames.count == frameCount, "\(name)")
        #expect(frames.allSatisfy { ($0.tiles[.back] ?? 0) > 60 }, "\(name)")
        let blackFrom = end + ExportSampleHold.normalEndGrace - trimStart
        for frame in frames {
          let isBlack = (frame.tiles[.front] ?? 255) < 30
          let isReported = reported.contains { frame.time >= $0.start - 0.002 && frame.time < $0.end - 0.002 }
          #expect(isBlack == isReported, "\(name): frame at \(frame.time)")
          #expect(isBlack == (frame.time >= blackFrom - 0.000001), "\(name): frame at \(frame.time)")
        }

        // What only the render found is in the result and in the log; what was planned is not repeated.
        let foundWhileRendering = end < 8
        #expect(job.missingFootage.count == (foundWhileRendering ? 1 : 0), "\(name)")
        #expect(controller.log.contains("short ended at 7.") == foundWhileRendering, "\(name)")
        #expect(controller.log.contains("0:01.3 to 0:02.0") == (setDuration == 9), "\(name)")
      }
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func metalExportReportsEveryBlackFrameOfASlightlyShortCamera() async throws {
    try await assertEveryBlackFrameIsReported(forceCPU: false)
  }

  @Test func cpuExportReportsEveryBlackFrameOfASlightlyShortCamera() async throws {
    try await assertEveryBlackFrameIsReported(forceCPU: true)
  }

  /// Both clips are whole. The scan could not read one of them, as when it ran out
  /// of time, and the file can be read again when the export starts.
  private func assertScanMarkDecides(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let size = CGSize(width: 160, height: 120)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    var files: [Camera: URL] = [:]
    for camera in [Camera.front, .back] {
      let url = recordings.appendingPathComponent("clip-\(camera.rawValue).mov")
      try await TestVideoCopies.write(at: url, duration: 1, size: size, fill: camera == .front ? 110 : 190,
                                      framesPerSecond: 20)
      files[camera] = url
    }

    for marked in [true, false] {
      let clip = ClipSet(
        timestamp: "synthetic_0", date: base, duration: 1, files: files,
        cameraDurations: [.front: 1, .back: 1], naturalSizes: [.front: size, .back: size],
        cameraFrameRates: [.front: 20, .back: 20], unreadableCameras: marked ? [.back] : []
      )
      let request = ExportRequest(
        sets: [clip], outputURL: root.url.appendingPathComponent("marked-\(marked).mp4"), preset: .maxQualityH264,
        enabledCameras: [.front, .back], trimStartSeconds: 0, trimEndSeconds: 1,
        trimStartDate: base, trimEndDate: base.addingTimeInterval(1),
        selectedRangeText: "synthetic", partialClipCount: 0,
        evidenceFiles: true, evidenceSourceRoots: [recordings]
      )
      let controller = NativeExportController.forTests()
      controller.exportFaults.forceCPUComposite = forceCPU
      controller.export(request: request)
      #expect(await waitForTerminalExport(controller, timeout: 90))
      #expect(controller.currentJob?.phase == .completed)
      controller.expectPath(forceCPU: forceCPU)

      let frames = try tileBrightness(of: request.outputURL, plan: try ExportPlan(request: request))
      #expect(frames.count == 20)
      for frame in frames {
        #expect((80...140).contains(frame.tiles[.front] ?? 0), "front at \(frame.time), marked: \(marked)")
        if marked {
          #expect((frame.tiles[.back] ?? 255) < 30, "back must be black at \(frame.time)")
        } else {
          #expect((160...220).contains(frame.tiles[.back] ?? 0), "back at \(frame.time)")
        }
      }

      // The clip stays among the sources either way; only its picture is missing.
      let data = try Data(contentsOf: EvidenceExporter.manifestURL(for: request.outputURL))
      let manifest = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      let sources = try #require(manifest["source_clips"] as? [[String: Any]])
      #expect(sources.compactMap { $0["camera"] as? String } == ["back", "front"])
      #expect(manifest["cameras_in_movie"] as? [String] == (marked ? ["front"] : ["back", "front"]))
      let missing = try #require(manifest["missing_footage"] as? [[String: Any]])
      #expect(missing.compactMap { $0["camera"] as? String } == (marked ? ["back"] : []))
      #expect(missing.compactMap { $0["reason"] as? String } == (marked ? ["unreadable"] : []))
      #expect(controller.log.contains("Warning: clip-back.mov") == marked)
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func metalExportKeepsAClipBlackThatTheScanCouldNotRead() async throws {
    try await assertScanMarkDecides(forceCPU: false)
  }

  @Test func cpuExportKeepsAClipBlackThatTheScanCouldNotRead() async throws {
    try await assertScanMarkDecides(forceCPU: true)
  }

  @Test func aLastSampleIsNotHeldForTheLongTimeItStates() {
    var hold = ExportSampleHold()
    hold.recordSample(pts: 0, duration: 0.1)
    hold.recordSample(pts: 0.1, duration: 5)
    hold.markEnded(failed: false)
    #expect(hold.covers(0.4))
    #expect(!hold.covers(0.6))
    #expect(hold.loss(at: 0.6) == .ended(at: 0.2))
  }

  /// A clip whose first picture comes `offset` seconds after its start.
  private func makeLateVideo(at url: URL, offset: Double, end: Double, size: CGSize) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    try writer.startTestMovie()
    for index in 0..<Int(((end - offset) * 10).rounded()) {
      var created: CVPixelBuffer?
      CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &created)
      let buffer = try #require(created)
      CVPixelBufferLockBaseAddress(buffer, [])
      memset(CVPixelBufferGetBaseAddress(buffer), 120, CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      let time = CMTime(value: Int64((offset * 10).rounded()) + Int64(index), timescale: 10)
      try await writer.appendTestPicture(to: input) { adaptor.append(buffer, withPresentationTime: time) }
    }
    input.markAsFinished()
    try await writer.finishTestMovie()
  }

  @Test func aClipThatStartsLateIsReportedAndASmallOffsetIsNot() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let size = CGSize(width: 160, height: 120)
    let front = root.url.appendingPathComponent("front.mov")
    let back = root.url.appendingPathComponent("back.mov")
    try await makeLateVideo(at: front, offset: 0.6, end: 2, size: size)
    try await makeLateVideo(at: back, offset: 0.2, end: 2, size: size)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = ClipSet(
      timestamp: "late", date: base, duration: 2, files: [.front: front, .back: back],
      cameraDurations: [.front: 2, .back: 2], naturalSizes: [.front: size, .back: size]
    )
    let request = ExportRequest(
      sets: [clip], outputURL: root.url.appendingPathComponent("out.mp4"),
      preset: .maxQualityH264, enabledCameras: [.front, .back], trimStartSeconds: 0, trimEndSeconds: 2,
      trimStartDate: base, trimEndDate: base.addingTimeInterval(2), selectedRangeText: "synthetic", partialClipCount: 0
    )
    let controller = NativeExportController.forTests()
    controller.export(request: request)
    try #require(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.missingFootage.count == 1)
    #expect(job.missingFootage.first?.hasPrefix("Front: black from 0:00.0 to 0:00.6") == true)
    let frames = try tileBrightness(of: request.outputURL, plan: try ExportPlan(request: request))
    #expect(frames.count == 73)
    let grey = MovieCheck.grey(120)
    #expect(MovieCheck.problems(in: frames, at: [
      (0, [.front: MovieCheck.black, .back: grey]),
      (0.5, [.front: MovieCheck.black, .back: grey]),
      (0.7, [.front: grey, .back: grey]),
      (1.9, [.front: grey, .back: grey])
    ]) == [])
    #expect(frames.allSatisfy { ($0.tiles[.back] ?? 0) > 60 }, "no black flash for an offset within the grace")
    #expect(frames.filter { $0.time < 0.5 }.allSatisfy { ($0.tiles[.front] ?? 255) < 30 })
    #expect(frames.filter { $0.time > 0.7 }.allSatisfy { ($0.tiles[.front] ?? 0) > 60 })
  }
}
