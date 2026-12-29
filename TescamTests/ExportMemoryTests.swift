import Foundation
import AVFoundation
import CoreVideo
import Testing
@testable import Tescam

/// Export lifetime, failure-path and memory-bound behaviour (#14, #35).
@MainActor
struct ExportMemoryTests {
  // MARK: Pure helpers

  @Test func gpuCompletionAcceptsOnlyCompletedBuffers() {
    #expect(ExportGPUCompletion.failure(status: .completed, error: nil) == nil)
    #expect(ExportGPUCompletion.failure(status: .error, error: nil) != nil)
    #expect(ExportGPUCompletion.failure(status: .committed, error: nil) != nil)
    #expect(ExportGPUCompletion.failure(status: .scheduled, error: nil) != nil)
    #expect(ExportGPUCompletion.failure(status: .notEnqueued, error: nil) != nil)
  }

  @Test func gpuCompletionReportsErrorEvenWhenStatusLooksCompleted() {
    let error = NSError(domain: "MTLCommandBufferErrorDomain", code: 1, userInfo: [NSLocalizedDescriptionKey: "device removed"])
    #expect(ExportGPUCompletion.failure(status: .completed, error: error) == "device removed")
  }

  @Test func memoryPolicyKeepsPoolSmallAndBounded() {
    #expect(ExportMemoryPolicy.poolMinimumBuffers >= 2)
    #expect(ExportMemoryPolicy.poolMinimumBuffers <= ExportMemoryPolicy.poolMaximumBuffers)
    // Even a canvas that fills both sides keeps the buffers the pool holds on to.
    #expect(ExportMemoryPolicy.poolAllocationThreshold(width: 8192, height: 8192) == ExportMemoryPolicy.poolMinimumBuffers)
  }

  @Test func thePoolCapFollowsTheBytesOfTheCanvas() {
    for (width, height, expected) in [(8190, 3536, 5), (5760, 2160, 12), (4344, 1876, 12), (2560, 1920, 12)] {
      let cap = FramePoolCap(width: width, height: height)
      #expect(cap.buffers == expected, "\(width)x\(height)")
      #expect(cap.buffers * width * height * 4 <= 600 * 1024 * 1024, "\(width)x\(height)")
    }
  }

  @Test func thePoolCapGrowsByOneForEachSecondOfWaitingUpToTwelve() {
    var cap = FramePoolCap(buffers: 10)
    var wait = FrameBufferWait()
    func grows() -> Bool { cap.grow(after: wait) }
    cap.startWait()
    wait.record(0.6)
    #expect(grows() == false)
    wait.record(0.6)
    #expect(grows() == true)
    #expect(cap.buffers == 11)
    // The same wait has to last another second for the next step.
    #expect(grows() == false)

    // A new buffer is waited for from the start, and the cap stays.
    cap.startWait()
    wait = FrameBufferWait()
    wait.record(0.6)
    #expect(grows() == false)
    wait.record(0.6)
    #expect(grows() == true)
    wait.record(1)
    #expect(grows() == false)
    #expect(cap.buffers == 12 && cap.growth == 2)
  }

  @Test func pixelBufferPoolRefusesToGrowPastThreshold() throws {
    let pool = try makePool(minimum: ExportMemoryPolicy.poolMinimumBuffers)
    let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: 4] as CFDictionary
    var held: [CVPixelBuffer] = []
    var lastStatus = kCVReturnSuccess
    for _ in 0..<6 {
      var buffer: CVPixelBuffer?
      lastStatus = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &buffer)
      if let buffer { held.append(buffer) } else { break }
    }
    #expect(held.count == 4)
    #expect(lastStatus == kCVReturnWouldExceedAllocationThreshold)
    held.removeFirst()
    var again: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &again)
    #expect(status == kCVReturnSuccess)
    #expect(again != nil)
  }

  @Test func exportRenderStatsSummaryNamesEveryCounter() {
    var stats = ExportRenderStats()
    stats.gpuFailureFrames = 2
    stats.unreadableSources.insert(URL(fileURLWithPath: "/tmp/a.mov"))
    let line = stats.summary
    #expect(line.contains("gpu_failure_frames=2"))
    #expect(line.contains("unreadable_sources=1"))
    #expect(line.hasSuffix("\n"))
  }

  // MARK: Driven exports

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func gpuFailureFramesAreRedrawnOnCPUAndExportCompletes() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.failGPUFrames = [0, 1]
    controller.export(request: fixture.request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.gpuFailureFrames == 2)
    #expect(stats.cpuFrames == 2)
    #expect(stats.metalFrames > 0)
    #expect(fixture.outputSize > 0)
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func gpuFailureWithoutCPUFallbackFailsExportAndLeavesNoOutput() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.failGPUFrames = [0]
    controller.exportFaults.failCPUFallback = true
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed)
    #expect(job.failureReason == "GPU composite failed (injected GPU failure) and the CPU fallback was unavailable.")
    let stats = try await stats(of: controller)
    #expect(stats.gpuFailureFrames == 1)
    #expect(stats.metalFrames == 0 && stats.cpuFrames == 0)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
  }

  /// With one buffer the second frame cannot be had while the first is pending, so
  /// that render only finishes because the cap grows. With two it depends on how
  /// many frames the encoder holds. One second at the default rate of 36.027 frames
  /// per second is 37 frames, whatever the renderer counted.
  @Test(arguments: [1, 2])
  func aPoolThatStartsTooSmallGrowsAndTheMovieHasEveryFrame(start: Int) async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.initialPoolCap = start
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.poolCap == start + stats.poolGrowth)
    #expect(stats.poolCap <= ExportMemoryPolicy.poolMaximumBuffers)
    if start == 1 { #expect(stats.poolGrowth > 0) }
    #expect(stats.summary.contains("pool_growth=\(stats.poolGrowth) pool_cap=\(stats.poolCap)"))
    let logged = controller.log.components(separatedBy: "Frame buffers: none came back").count - 1
    #expect(logged == stats.poolGrowth)

    // Also requires that the movie can be read to its end.
    let times = try await MovieReader.pictures(of: fixture.outputURL) { $0.seconds }
    #expect(times.count == 37)
    #expect(stats.metalFrames + stats.cpuFrames == 37)
    for (index, seconds) in times.enumerated() {
      #expect(abs(seconds - Double(index) / 36.027) < 0.003, "time of frame \(index): \(seconds)")
    }
    let length = try await MovieReader.seconds(of: fixture.outputURL)
    #expect(abs(length - 1) <= 0.05)
  }

  @Test func cancelDuringRenderDrainsPendingGPUWorkAndCleansUp() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "afterFirstFrame" { Task { @MainActor in controller.cancelExport() } }
    }
    controller.export(request: fixture.request)
    _ = await waitForTerminalExport(controller)
    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(job.phase != .completed)
    // The render scope has exited (its defer drained any pending GPU frame
    // before publishing the stats).
    _ = try await stats(of: controller)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
    // A cancel after frames were written may publish a partial movie (policy:
    // issue #28). Whatever is on disk must be reported as a partial result.
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    if let partial = leftovers.first(where: { $0.contains("partial") }) {
      #expect(job.canRevealOutput)
      #expect(job.savedOutputURLs.map(\.lastPathComponent) == [partial])
      #expect(job.failureReason?.contains("partial video was saved") == true)
    } else {
      #expect(!job.canRevealOutput)
      #expect(job.failureReason?.contains("No partial video was saved") == true)
    }
  }

  @Test func cpuOnlyCompositionCompletesAndCountsFrames() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = true
    controller.export(request: fixture.request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.metalFrames == 0)
    #expect(stats.cpuFrames > 0)
  }

  /// Reading several cameras at once can stall the video decoder on clips with
  /// irregular timing.
  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func camerasAreDecodedOneAtATime() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.export(request: fixture.request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.metalFrames > 0)
    #expect(stats.peakConcurrentDecodes == 1)
  }

  /// Four clip sets, each with six clips and telemetry of its own. Only what the
  /// current set needs may be held.
  @Test func imagesDecodersAndTelemetryStayBoundedAcrossManyClips() async throws {
    let fixture = try await Fixture.make(sets: 4, seconds: 1, telemetry: true)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = true
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.peakRetainedImages == Fixture.cameras.count)
    #expect(stats.peakOpenCPUDecoders == Fixture.cameras.count)
    #expect(stats.telemetryProblems.isEmpty)
    #expect(stats.telemetrySourcesRead == 4)
    #expect(stats.peakCachedTelemetrySources == 1)
  }

  /// All six cameras end a second before their set does. The decoders are released
  /// then, and the next set, which has the same files, opens them again.
  @Test func decodersAreReleasedWhereEveryCameraIsBlackAndOpenedAgainLater() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let size = CGSize(width: 160, height: 120)
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    func clip(_ index: Int) -> Int { 1 + index % 3 }
    var files: [Camera: URL] = [:]
    for (index, camera) in Fixture.cameras.enumerated() {
      let url = root.url.appendingPathComponent("\(camera.rawValue).mov")
      try await makeVideo(at: url, duration: 1, size: size, paint: CodedPicture.painter(clip: clip(index), size: size))
      files[camera] = url
    }
    let sets = (0..<2).map { number in
      ClipSet(
        timestamp: "synthetic_\(number)", date: base.addingTimeInterval(Double(number) * 60), duration: 2, files: files,
        cameraDurations: files.mapValues { _ in 1 }, naturalSizes: files.mapValues { _ in size }
      )
    }
    let output = root.url.appendingPathComponent("out.mp4")
    let export = try TestExport(sets: sets, cameras: Set(Fixture.cameras), from: 0, to: 4, output: output)
    export.controller.exportFaults.forceCPUComposite = true
    #expect(try await export.run().phase == .completed)
    export.expectPath(forceCPU: true)

    let stats = try await stats(of: export.controller)
    #expect(stats.peakOpenCPUDecoders == Fixture.cameras.count)
    #expect(stats.openCPUDecoders == 0, "the movie ends with black pictures")

    let cells = try Fixture.cameras.map { try export.cell($0) }
    let shown = try await MovieReader.pictures(of: output) { picture in
      (seconds: picture.seconds, codes: cells.map { CodedPicture(picture, in: $0) })
    }
    #expect(shown.count == 145, "4 s at 36.027 frames per second")
    for picture in shown {
      // The last frame of the first set is at 1.998 s, the first of the second at 2.026 s.
      let local = picture.seconds < 2.01 ? picture.seconds : picture.seconds - 2
      for (index, code) in picture.codes.enumerated() {
        if local < 0.95 {
          #expect(code.clip == clip(index), "camera \(index) at \(picture.seconds)")
          #expect(abs(code.frame - Int(local * 10 + 0.02)) <= 1, "camera \(index) at \(picture.seconds): \(code.frame)")
        } else if local > 1.3 {
          #expect(code == CodedPicture(clip: 0, frame: 0), "camera \(index) is black at \(picture.seconds)")
        }
      }
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func unreadableSourceKeepsGridOnGPUAndIsReportedOnce() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1, corrupt: [.left_repeater])
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.export(request: fixture.request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)
    let stats = try await stats(of: controller)
    #expect(stats.unreadableSources.count == 1)
    #expect(stats.decodeFallbackFrames == 0)
    #expect(stats.metalFrames > 0 && stats.cpuFrames == 0)
    let job = try #require(controller.currentJob)
    let name = Camera.left_repeater.displayName
    #expect(job.missingFootage == ["\(name): black from 0:00.0 to 0:01.0, its recording could not be read."])
    #expect(job.presentation.title == "Exported with Missing Footage")
    #expect(job.presentation.detail.contains(job.missingFootage[0]))
  }

  /// The movie keeps its length and place even if every picture is black, but the
  /// result never calls it complete.
  @Test func anExportWithoutAnyReadablePictureNamesEveryCamera() async throws {
    let fixture = try await Fixture.make(sets: 1, seconds: 1, corrupt: Set(Fixture.cameras))
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.missingFootage.count == Fixture.cameras.count)
    for camera in Fixture.cameras {
      #expect(job.missingFootage.contains("\(camera.displayName): black from 0:00.0 to 0:01.0, its recording could not be read."))
    }
    #expect(job.presentation.title == "Exported with Missing Footage")
  }

  // MARK: Helpers

  private func stats(of controller: NativeExportController) async throws -> ExportRenderStats {
    // The stats are published to the main actor just after the render scope exits.
    for _ in 0..<100 {
      if let stats = controller.lastRenderStats { return stats }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw NSError(domain: "ExportMemoryTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "no render stats"])
  }

  private func makePool(minimum: Int) throws -> CVPixelBufferPool {
    var pool: CVPixelBufferPool?
    let status = CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      [kCVPixelBufferPoolMinimumBufferCountKey as String: minimum] as CFDictionary,
      [
        kCVPixelBufferWidthKey as String: 64,
        kCVPixelBufferHeightKey as String: 48,
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
      ] as CFDictionary,
      &pool
    )
    #expect(status == kCVReturnSuccess)
    return try #require(pool)
  }

  struct Fixture {
    /// The six-up layout renders exactly these cameras. Other camera names would
    /// never be requested, so a corrupt one could not be observed.
    static let cameras: [Camera] = Camera.hw4SixCamOrder
    let root: TemporaryDirectory
    let outputURL: URL
    let request: ExportRequest

    var outputSize: Int {
      (try? outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    /// Synthetic six-camera footage, one clip set per minute. With `telemetry` the
    /// front clip of each set carries readings of its own.
    @MainActor
    static func make(
      sets count: Int, seconds: Double, corrupt: Set<Camera> = [], telemetry: Bool = false
    ) async throws -> Fixture {
      let root = try TemporaryDirectory.make()
      let size = CGSize(width: 160, height: 120)
      let base = Date(timeIntervalSince1970: 1_775_650_200)
      var sets: [ClipSet] = []
      for index in 0..<count {
        let date = base.addingTimeInterval(Double(index) * 60)
        let stamp = "synthetic_\(index)"
        var files: [Camera: URL] = [:]
        for camera in cameras {
          let url = root.url.appendingPathComponent("\(stamp)-\(camera.rawValue).mov")
          if corrupt.contains(camera) {
            try Data("not a movie".utf8).write(to: url)
          } else if telemetry, camera == .front {
            let folder = root.url.appendingPathComponent("telemetry_\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            var recorder = EngravedTelemetryTests()
            recorder.firstSpeed = Float(10 + index)
            try await recorder.makeRecording(at: url, in: folder)
          } else {
            try await makeVideo(at: url, duration: seconds, size: size, fill: 120)
          }
          files[camera] = url
        }
        sets.append(ClipSet(
          timestamp: stamp,
          date: date,
          duration: seconds,
          files: files,
          cameraDurations: Dictionary(uniqueKeysWithValues: cameras.map { ($0, seconds) }),
          naturalSizes: Dictionary(uniqueKeysWithValues: cameras.map { ($0, size) })
        ))
      }
      let outputURL = root.url.appendingPathComponent("out.mp4")
      let end = base.addingTimeInterval(Double(count - 1) * 60 + seconds)
      let request = ExportRequest(
        sets: sets,
        outputURL: outputURL,
        preset: .maxQualityH264,
        enabledCameras: Set(cameras),
        overlayOptions: ExportOverlayOptions(telemetryHUD: telemetry),
        trimStartSeconds: 0,
        trimEndSeconds: end.timeIntervalSince(base),
        trimStartDate: base,
        trimEndDate: end,
        selectedRangeText: "synthetic",
        partialClipCount: 0
      )
      return Fixture(root: root, outputURL: outputURL, request: request)
    }
  }
}
