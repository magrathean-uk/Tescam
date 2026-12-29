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

  @Test func aSmallOffsetAtTheStartShowsTheFirstPictureEarly() {
    var hold = ExportSampleHold()
    #expect(hold.mayShow(pts: 0.2, at: 0))
    #expect(!hold.mayShow(pts: 0.6, at: 0))
    #expect(!hold.mayShow(pts: 0.6, at: 0.5), "a late start stays black until its picture")
    #expect(hold.mayShow(pts: 0.6, at: 0.6))
    // Only the first picture; the next ones wait for their time.
    hold.recordSample(pts: 0.2, duration: 0.03)
    #expect(!hold.mayShow(pts: 0.23, at: 0.1))
    // A trimmed clip counts from where reading began.
    var trimmed = ExportSampleHold()
    trimmed.openedAt = 30
    #expect(trimmed.mayShow(pts: 30.1, at: 30))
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
    let clip = set("a", duration: 10, cameras: [.front: 10, .back: 9.9])
    let gaps = ExportCoverageGap.gaps(in: clip, cameras: [.front, .back], localStart: 0, localEnd: 10, renderStart: 0)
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
        #expect(gaps.count == 1, "\(item.name)")
        #expect(abs((gaps.first?.start ?? -1) - (blackFrom - item.trimStart)) < 1e-9, "\(item.name): start")
        #expect(abs((gaps.first?.end ?? -1) - (item.trimEnd - item.trimStart)) < 1e-9, "\(item.name): end")
      } else {
        #expect(gaps.isEmpty, "\(item.name)")
      }
    }
  }

  @Test func thePlanSaysFromWhichSecondACameraIsBlack() {
    let clip = set("a", duration: 10, cameras: [.front: 9.75, .back: 9, .left: 10, .right: nil], unreadable: [.left])
    #expect(ExportCoverageGap.planned(in: clip, camera: .front) == nil, "held to the end of the set")
    #expect(ExportCoverageGap.planned(in: clip, camera: .right) == nil, "unknown length")
    #expect(ExportCoverageGap.planned(in: clip, camera: .back)?.from == 9.25)
    #expect(ExportCoverageGap.planned(in: clip, camera: .back)?.reason == .ended)
    #expect(ExportCoverageGap.planned(in: clip, camera: .left)?.from == 0)
    #expect(ExportCoverageGap.planned(in: clip, camera: .left)?.reason == .unreadable)
    #expect(ExportCoverageGap.planned(in: clip, camera: .left_pillar)?.reason == .absent)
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
        try await makeVideo(at: url, duration: actual, size: size, fill: 120)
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
  private func tileBrightness(of movie: URL, plan: ExportPlan) throws -> [(time: Double, tiles: [Camera: Int])] {
    let asset = AVURLAsset(url: movie)
    let track = try #require(BlockingLoad.value { try? await asset.loadTracks(withMediaType: .video).first })
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    #expect(reader.startReading())
    var frames: [(time: Double, tiles: [Camera: Int])] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(pixels) else { continue }
      let height = CVPixelBufferGetHeight(pixels)
      let bytesPerRow = CVPixelBufferGetBytesPerRow(pixels)
      var tiles: [Camera: Int] = [:]
      for camera in plan.cameraOrder {
        guard let rect = plan.boundsByCamera[camera] else { continue }
        let x = Int(rect.midX.rounded())
        let y = height - Int(rect.midY.rounded())
        let offset = y * bytesPerRow + x * 4
        let blue = Int(base.load(fromByteOffset: offset, as: UInt8.self))
        let green = Int(base.load(fromByteOffset: offset + 1, as: UInt8.self))
        let red = Int(base.load(fromByteOffset: offset + 2, as: UInt8.self))
        tiles[camera] = (red + green + blue) / 3
      }
      frames.append((CMSampleBufferGetPresentationTimeStamp(sample).seconds, tiles))
    }
    return frames
  }

  private func assertEndpoints(forceCPU: Bool) async throws {
    let fixture = try await EndpointFixture.make()
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = forceCPU
    controller.export(request: fixture.request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)

    let plan = try ExportPlan(request: fixture.request)
    let frames = try tileBrightness(of: fixture.request.outputURL, plan: plan)
    #expect(frames.count > 10)
    #expect((frames.last?.time ?? 0) > 1.9, "duration is preserved")
    let healthy: [Camera] = [.left_repeater, .right_repeater, .left_pillar, .right_pillar]
    for frame in frames {
      // Healthy cameras stay on screen for the whole movie.
      for camera in healthy {
        #expect((frame.tiles[camera] ?? 0) > 60, "\(camera) at \(frame.time)")
      }
      // Both short cameras end at 1.0 s and are held for the 0.25 s end grace.
      if frame.time < 0.85 {
        #expect((frame.tiles[.front] ?? 0) > 60, "front at \(frame.time)")
        #expect((frame.tiles[.back] ?? 0) > 60, "back at \(frame.time)")
      }
      if frame.time > 1.4 {
        #expect((frame.tiles[.front] ?? 255) < 30, "front must be black at \(frame.time)")
        #expect((frame.tiles[.back] ?? 255) < 30, "back must be black at \(frame.time)")
      }
    }
    let log = controller.log
    // The path that was asked for composed every frame.
    #expect(log.contains(forceCPU ? "metal_frames=0 " : "cpu_frames=0 "))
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
    try await makeVideo(at: back, duration: 9, size: size, fill: 120, framesPerSecond: 20)

    for end in [7.70, 7.75, 8.0] {
      let front = recordings.appendingPathComponent("front-\(end).mov")
      try await makeVideo(at: front, duration: end, size: size, fill: 120, framesPerSecond: 20)
      // In the longer set the plan already reports front from 8.25 s on. The movie runs at
      // the 20 fps of the clips and rounds its length up to a whole frame.
      for (setDuration, frameCount) in [(8.125, 23), (9.0, 40)] {
        let name = "end \(end), set \(setDuration)"
        let clip = ClipSet(
          timestamp: "short", date: base, duration: setDuration, files: [.front: front, .back: back],
          cameraDurations: [.front: 8, .back: setDuration], naturalSizes: [.front: size, .back: size]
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
        #expect(controller.log.contains(forceCPU ? "metal_frames=0 " : "cpu_frames=0 "), "\(name)")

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
          if abs(frame.time - blackFrom) > 0.002 { #expect(isBlack == (frame.time > blackFrom), "\(name): frame at \(frame.time)") }
        }

        // What only the render found is in the result and in the log; what was planned is not repeated.
        let foundWhileRendering = end < 8
        #expect(job.missingFootage.count == (foundWhileRendering ? 1 : 0), "\(name)")
        #expect(controller.log.contains("Front camera in clip short ended at 7.") == foundWhileRendering, "\(name)")
        #expect(controller.log.contains("Front camera ended early: black from 0:01.3 to 0:02.0.") == (setDuration == 9), "\(name)")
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
  private func makeLateVideo(at url: URL, offset: Double, end: Double, size: CGSize) throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height)
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    #expect(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for index in 0..<Int(((end - offset) * 10).rounded()) {
      while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
      var created: CVPixelBuffer?
      CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &created)
      let buffer = try #require(created)
      CVPixelBufferLockBaseAddress(buffer, [])
      memset(CVPixelBufferGetBaseAddress(buffer), 120, CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      #expect(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64((offset * 10).rounded()) + Int64(index), timescale: 10)))
    }
    input.markAsFinished()
    let group = DispatchGroup()
    group.enter()
    writer.finishWriting { group.leave() }
    group.wait()
    if let error = writer.error { throw error }
  }

  @Test func aClipThatStartsLateIsReportedAndASmallOffsetIsNot() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let size = CGSize(width: 160, height: 120)
    let front = root.url.appendingPathComponent("front.mov")
    let back = root.url.appendingPathComponent("back.mov")
    try makeLateVideo(at: front, offset: 0.6, end: 2, size: size)
    try makeLateVideo(at: back, offset: 0.2, end: 2, size: size)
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
    _ = await waitForTerminalExport(controller)

    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.missingFootage.count == 1)
    #expect(job.missingFootage.first?.hasPrefix("Front: black from 0:00.0 to 0:00.6") == true)
    let frames = try tileBrightness(of: request.outputURL, plan: try ExportPlan(request: request))
    #expect(frames.allSatisfy { ($0.tiles[.back] ?? 0) > 60 }, "no black flash for an offset within the grace")
    #expect(frames.filter { $0.time < 0.5 }.allSatisfy { ($0.tiles[.front] ?? 255) < 30 })
    #expect(frames.filter { $0.time > 0.7 }.allSatisfy { ($0.tiles[.front] ?? 0) > 60 })
  }
}
