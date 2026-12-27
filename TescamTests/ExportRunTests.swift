import AVFoundation
import Combine
import Foundation
import Metal
import Testing
@testable import Tescam

/// The render itself: fallbacks, encoder limits, what is written into the movie
/// and what the rest of the app hears of it.
@MainActor
struct ExportRunTests {
  private static let london = TimeZone(identifier: "Europe/London")!

  private func stats(of controller: NativeExportController) async throws -> ExportRenderStats {
    // Published to the main thread just after the render has ended.
    for _ in 0..<100 where controller.lastRenderStats == nil { try await Task.sleep(for: .milliseconds(20)) }
    return try #require(controller.lastRenderStats)
  }

  /// The darkest cell centre of each frame.
  private func darkestCells(of movie: URL, plan: ExportPlan) async throws -> [Int] {
    let asset = AVURLAsset(url: movie)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    #expect(reader.startReading())
    var frames: [Int] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      let base = try #require(CVPixelBufferGetBaseAddress(pixels))
      let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
      let values = plan.boundsByCamera.values.map { cell in
        let row = Int(plan.canvasSize.height - cell.midY)
        return Int(base.load(fromByteOffset: row * rowBytes + Int(cell.midX) * 4, as: UInt8.self))
      }
      frames.append(try #require(values.min()))
    }
    return frames
  }

  // MARK: Fallback

  @Test func aRedrawnFrameShowsEveryCameraAndTheExtraDecodersAreReleased() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.failGPUFrames = [20]
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.gpuFailureFrames == 1 && stats.cpuFrames == 1)
    #expect(stats.peakRetainedImages == ExportMemoryTests.Fixture.cameras.count)
    #expect(stats.openCPUDecoders == 0)
    let frames = try await darkestCells(of: fixture.outputURL, plan: try ExportPlan(request: fixture.request))
    #expect(frames.count > 60)
    #expect(frames.allSatisfy { $0 > 60 }, "darkest cells: \(frames)")
  }

  @Test func aCameraThatCannotBeRedrawnEndsTheExportInsteadOfTurningBlack() async throws {
    guard MTLCreateSystemDefaultDevice() != nil else { return }
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.failGPUFrames = [20]
    controller.exportFaults.failCPUDecode = [.front]
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed)
    #expect(job.failureReason?.contains("Front camera could not be drawn") == true)
    let saved = try #require(job.savedDuration)
    #expect(saved > 0 && saved < 1, "the frames before the failure are kept: \(saved)")
  }

  // MARK: Encoder and metadata

  private func h264Request(_ fixture: ExportMemoryTests.Fixture) -> ExportRequest {
    let request = fixture.request
    return ExportRequest(
      sets: request.sets, outputURL: fixture.root.url.appendingPathComponent("out.mp4"),
      preset: .maxQualityH264, enabledCameras: request.enabledCameras, trimStartSeconds: 0,
      trimEndSeconds: request.trimEndSeconds, trimStartDate: request.trimStartDate, trimEndDate: request.trimEndDate,
      selectedRangeText: "synthetic", partialClipCount: 0, evidenceTimeZone: Self.london
    )
  }

  @Test func anH264MovieCanBeReadBackAndSaysWhenItWasFilmed() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let request = h264Request(fixture)
    let canvas = try ExportPlan(request: request).canvasSize
    guard VideoEncoderCheck.takes(.maxQualityH264, canvas) else { return }
    let controller = NativeExportController.forTests()
    controller.export(request: request)
    #expect(await waitForTerminalExport(controller))
    #expect(controller.currentJob?.phase == .completed)

    let asset = AVURLAsset(url: request.outputURL)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    #expect(try await track.load(.naturalSize) == canvas)
    let format = try #require(try await track.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264)
    let seconds = try await asset.load(.duration).seconds
    #expect(abs(seconds - 1) < 0.1)
    let dates = AVMetadataItem.metadataItems(
      from: try await asset.load(.commonMetadata), filteredByIdentifier: .commonIdentifierCreationDate
    )
    let date = try #require(dates.first)
    #expect(try await date.load(.stringValue) == "2026-04-08T13:10:00+01:00")
  }

  @Test func aSizeThatTheEncoderRefusesIsScaledDownAndSaidSo() throws {
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let cameras: [Camera] = [.front, .back, .left_repeater, .right_repeater]
    let size = CGSize(width: 2896, height: 1876)
    let set = ClipSet(
      timestamp: "a", date: start, duration: 10,
      files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) }),
      naturalSizes: Dictionary(uniqueKeysWithValues: cameras.map { ($0, size) })
    )
    let request = ExportRequest(
      sets: [set], outputURL: URL(fileURLWithPath: "/tmp/out.mp4"), preset: .maxQualityH264,
      enabledCameras: Set(cameras), trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: start,
      trimEndDate: start.addingTimeInterval(10), selectedRangeText: "range", partialClipCount: 0
    )
    let full = try ExportPlan(request: request, encoderAccepts: { _, _ in true })
    #expect(full.canvasSize == CGSize(width: 5792, height: 3752))
    #expect(full.scaledDownText(codecLabel: "H.264") == nil)

    let limited = try ExportPlan(request: request, encoderAccepts: { $1.width <= 4096 })
    #expect(limited.canvasSize.width == 4096)
    #expect(limited.fullCanvasSize == full.canvasSize)
    #expect(limited.scaledDownText(codecLabel: "H.264")?.contains("Choose H.265") == true)
  }

  @Test func anH265SizeThatTheEncoderRefusesIsScaledDownWithoutAdvisingH265() throws {
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let cameras: [Camera] = [.front, .back, .left_repeater, .right_repeater]
    let size = CGSize(width: 2896, height: 1876)
    let set = ClipSet(
      timestamp: "a", date: start, duration: 10,
      files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) }),
      naturalSizes: Dictionary(uniqueKeysWithValues: cameras.map { ($0, size) })
    )
    let request = ExportRequest(
      sets: [set], outputURL: URL(fileURLWithPath: "/tmp/out.mp4"), preset: .maxQualityHEVC,
      enabledCameras: Set(cameras), trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: start,
      trimEndDate: start.addingTimeInterval(10), selectedRangeText: "range", partialClipCount: 0
    )
    let encoder = VideoEncoderAnswers { _, width, _ in width <= 4096 }

    let limited = try ExportPlan(request: request, encoderAccepts: { encoder.accepts($0, $1) })
    #expect(limited.canvasSize.width == 4096)
    #expect(limited.fullCanvasSize == CGSize(width: 5792, height: 3752))
    let text = try #require(limited.scaledDownText(codecLabel: "H.265"))
    #expect(text.contains("the H.265 encoder of this device takes no larger picture."))
    #expect(!text.contains("Choose H.265"))
  }

  @Test func theEncoderIsAskedOncePerCodecAndSize() {
    let asked = LockedBox<[String]>([])
    let encoder = VideoEncoderAnswers { preset, width, height in
      asked.update { $0.append("\(preset.rawValue) \(width)x\(height)") }
      return preset == .maxQualityH264
    }
    let large = CGSize(width: 8190, height: 3536)
    for _ in 0..<2 {
      #expect(encoder.accepts(.maxQualityH264, large))
      // Not even the small picture is taken, so the refusal says nothing.
      #expect(encoder.accepts(.maxQualityHEVC, large))
    }
    #expect(asked.value == [
      "maxQualityH264 8190x3536", "maxQualityHEVC 8190x3536", "maxQualityHEVC 1280x720"
    ])
  }

  @Test func aSizeThatEveryDeviceEncodesIsNotAskedAbout() {
    let encoder = VideoEncoderAnswers { _, _, _ in false }
    #expect(encoder.accepts(.maxQualityHEVC, CGSize(width: 2560, height: 1920)))
    #expect(encoder.accepts(.maxQualityH264, CGSize(width: 4096, height: 2304)))
    let picky = VideoEncoderAnswers { _, width, _ in width <= 4096 }
    #expect(!picky.accepts(.maxQualityH264, CGSize(width: 8190, height: 3536)))
    #expect(picky.accepts(.maxQualityH264, CGSize(width: 4096, height: 4096)))
  }

  /// A blocked encoder never answers. The plan goes on without it, and asks once.
  @Test func anEncoderThatDoesNotAnswerHoldsNothingUp() async throws {
    let asked = LockedBox(0)
    let release = DispatchSemaphore(value: 0)
    let encoder = VideoEncoderAnswers(patience: 0.05) { _, _, _ in
      asked.update { $0 += 1 }
      release.wait()
      release.signal()
      return false
    }
    let size = CGSize(width: 8190, height: 3536)
    #expect(encoder.accepts(.maxQualityHEVC, size))
    #expect(encoder.accepts(.maxQualityHEVC, size))
    #expect(asked.value <= 1)

    // Its late no counts for the next plan.
    release.signal()
    let deadline = Date().addingTimeInterval(20)
    while encoder.takes(.maxQualityHEVC, size), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!encoder.takes(.maxQualityHEVC, size))
    #expect(asked.value == 1)
  }

  // MARK: Source files

  @Test func aClipThatKeepsItsPicturesInAnotherFileIsUnreadable() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let pictures = root.url.appendingPathComponent("pictures.mov")
    try await makeVideo(at: pictures, duration: 1, size: CGSize(width: 160, height: 120), fill: 120)
    let clip = root.url.appendingPathComponent("2026-07-01_12-00-00-front.mov")
    try AVMovie(url: pictures).writeHeader(to: clip, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
    let track = try #require(try await AVURLAsset(url: clip).loadTracks(withMediaType: .video).first)
    #expect(try await track.load(.isSelfContained) == false)

    let index = try ClipIndexer.index(inputURLs: [clip], timeZone: Self.london)
    #expect(index.sets.first?.unreadableCameras == [.front])
  }

  // MARK: The engraved clock

  @Test func theEngravedClockTellsTheTwoPassesOfTheAutumnHourApart() throws {
    let start = try #require(ISO8601DateFormatter().date(from: "2026-10-25T00:59:50Z"))
    let clock = EngravedClock(timeZone: Self.london)
    #expect(clock.text(start) == "2026-10-25  01:59:50 +01:00")
    #expect(clock.text(start.addingTimeInterval(20)) == "2026-10-25  01:00:10 +00:00")
    #expect(clock.text(start) == "2026-10-25  01:59:50 +01:00")
  }

  // MARK: Leaving the app

  @Test func leavingTheAppKeepsAPartialMovieAndSaysWhy() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    // The decoders and the GPU can fail before the stop is noticed.
    controller.exportTestHook = { stage in
      guard stage == "afterFirstFrame" else { return }
      DispatchQueue.main.sync { controller.stopForBackground() }
      throw NSError(domain: "TescamTests", code: 9, userInfo: [NSLocalizedDescriptionKey: "not permitted in the background"])
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled && job.savedDuration != nil)
    let detail = job.presentation(placement: .temporaryStorage, transfer: nil).detail
    #expect(detail.contains("stopped because you left Tescam"))
    #expect(!detail.contains("not permitted"))

    controller.stopForBackground()
    #expect(controller.currentJob?.presentation == job.presentation, "nothing runs, so nothing changes")
  }

  // MARK: Log

  @Test func theLogNamesFilesButNoFolders() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    #expect(controller.log.contains("Done: out.mp4"))
    #expect(!controller.log.contains(fixture.root.url.lastPathComponent))
  }

  // MARK: What the rest of the app hears

  private func running(_ progress: Double) -> ExportJobSnapshot {
    let base = Date(timeIntervalSince1970: 100)
    let output = URL(fileURLWithPath: "/tmp/never.mp4")
    let request = ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: base, trimEndDate: base.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0
    )
    return ExportJobSnapshot(
      id: request.id, request: request, phase: .renderingParts, progress: progress, phaseLabel: "Rendering timeline",
      startedAt: base, finishedAt: nil, outputURL: output, logFileURL: output, failureReason: nil, completedParts: 0, totalParts: 1, completedDuration: 4,
      totalDuration: 10, isTerminal: false, canRevealOutput: false
    )
  }

  @Test func progressDoesNotRedrawTheWorkspaceButStartAndEndDo() {
    let state = AppState()
    var changes = 0
    let observer = state.objectWillChange.sink { _ in changes += 1 }
    defer { observer.cancel() }

    var job = running(0.1)
    state.exporter.currentJob = job
    #expect(changes == 1)
    for step in 2...9 {
      job.progress = Double(step) / 10
      state.exporter.currentJob = job
    }
    #expect(changes == 1)

    let before = state.exportPlanKey
    job.isTerminal = true
    state.exporter.currentJob = job
    #expect(changes > 1)
    #expect(state.exportPlanKey != before, "the movie took up space, so the plan is worked out again")
  }

  /// Nothing about the settings changes when space is freed in another app.
  @Test func comingBackToTheAppWorksThePlanOutAgain() {
    let state = AppState()
    let before = state.exportPlanKey
    state.recheckExportPlan()
    #expect(state.exportPlanKey != before)
    #expect(state.currentExportPlan == nil)
  }

  // MARK: Quit

  @Test func theOverdueQuestionSaysWhatIsLost() {
    #expect(ExportQuitPrompt.overdue(movieIsComplete: false).message.contains("the partial video is not saved"))
    #expect(ExportQuitPrompt.overdue(movieIsComplete: true).message.contains("The video is complete"))
  }
}
