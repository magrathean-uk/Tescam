import AVFoundation
import CoreVideo
import Foundation
import Testing
@testable import Tescam

/// What is chosen on screen (range, cameras, codec, options) is what the export gets.
@MainActor
struct ExportRequestTests {
  private let zone = TimeZone(identifier: "Asia/Kolkata")!
  /// 2026-07-01 12:00:00 in `zone`.
  private let start = Date(timeIntervalSince1970: 1_782_887_400)
  private let size = CGSize(width: 160, height: 120)

  private func clipSet(_ folder: URL, minute: Int, duration: Double, cameras: [Camera]) -> ClipSet {
    let name = "2026-07-01_12-0\(minute)-00"
    return ClipSet(
      timestamp: name, date: start.addingTimeInterval(Double(minute) * 60), duration: duration,
      files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, folder.appendingPathComponent("\(name)-\($0.rawValue).mov")) }),
      cameraDurations: Dictionary(uniqueKeysWithValues: cameras.map { ($0, duration) }),
      naturalSizes: Dictionary(uniqueKeysWithValues: cameras.map { ($0, size) })
    )
  }

  /// The app with `sets` open, as after a scan of `folder` in `zone`.
  private func openedState(_ folder: URL, sets: [ClipSet], defaults: UserDefaults) async throws -> AppState {
    let first = try #require(sets.first)
    let last = try #require(sets.last)
    let index = ClipIndex(
      sets: sets, minDate: first.date, maxDate: last.date.addingTimeInterval(last.duration),
      totalDuration: sets.reduce(0) { $0 + $1.duration }, camerasFound: Set(sets.flatMap { $0.files.keys }),
      layoutProfile: .hw3FourCam,
      duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0),
      timeZone: zone
    )
    let store = SourceStore(
      userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
      startSecurityScopedAccess: { _ in true }, stopSecurityScopedAccess: { _ in }
    )
    let state = AppState(sourceStore: store, scanRunner: { _, finish in finish(.success(index)) })
    state.indexSources([folder])
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    try #require(state.clipSets.count == sets.count)
    return state
  }

  /// The request with evidence files switched on. The two switches are remembered
  /// between launches, so they are put back before anything else runs.
  private func evidenceRequest(of state: AppState) throws -> ExportRequest {
    let files = state.evidenceFilesEnabled
    let telemetry = state.evidenceTelemetryEnabled
    defer {
      state.evidenceFilesEnabled = files
      state.evidenceTelemetryEnabled = telemetry
    }
    state.evidenceFilesEnabled = true
    state.evidenceTelemetryEnabled = true
    return try #require(state.prepareExport())
  }

  @Test func theRequestHoldsWhatIsChosenOnScreen() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let suite = "TescamTests.request.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let recorded: [Camera] = [.front, .back, .left_repeater, .right_repeater]
    // The second minute has no left camera; the third lies outside the range.
    let sets = [
      clipSet(root.url, minute: 0, duration: 2, cameras: recorded),
      clipSet(root.url, minute: 1, duration: 2, cameras: [.front, .back, .right_repeater]),
      clipSet(root.url, minute: 2, duration: 2, cameras: recorded),
    ]
    for url in sets.flatMap({ $0.files.values }) { try Data("clip".utf8).write(to: url) }

    let state = try await openedState(root.url, sets: sets, defaults: defaults)
    defer { state.shutdownForTermination() }
    #expect(state.applyTrimEdit(startSeconds: 1, endSeconds: 3))
    state.toggleExportCamera(.back, isEnabled: false)
    state.exportPreset = .maxQualityH264
    let previous = state.exportOverlayOptions
    defer { state.exportOverlayOptions = previous }
    state.exportOverlayOptions = ExportOverlayOptions(telemetryHUD: true, telemetryHUDMode: .minimal, speedUnit: .milesPerHour)
    #expect(state.exportPlanKey.preset == .maxQualityH264)

    let request = try evidenceRequest(of: state)
    state.exporter.releaseSourceAccess(for: request)
    #expect(request.sets.map(\.id) == ["2026-07-01_12-00-00", "2026-07-01_12-01-00"])
    #expect(request.intervals == [
      SelectedClipInterval(clipID: "2026-07-01_12-00-00", localStart: 1, localEnd: 2, timelineStart: 1),
      SelectedClipInterval(clipID: "2026-07-01_12-01-00", localStart: 0, localEnd: 1, timelineStart: 2),
    ])
    #expect(request.trimStartSeconds == 1)
    #expect(request.trimEndSeconds == 3)
    #expect(request.trimStartDate == start.addingTimeInterval(1))
    #expect(request.trimEndDate == start.addingTimeInterval(61))
    #expect(request.selectedRangeText == "2026-07-01 12:00:01  ->  2026-07-01 12:01:01")
    #expect(request.outputURL.lastPathComponent == "tescam_2026-07-01_12-00-01_to_2026-07-01_12-01-01_evidence_h264.mp4")
    #expect(request.enabledCameras == [.front, .left_repeater, .right_repeater])
    #expect(request.partialClipCount == 1)
    #expect(request.preset == .maxQualityH264)
    #expect(request.overlayOptions == state.exportOverlayOptions)
    #expect(request.evidenceFiles)
    #expect(request.evidenceTelemetry)
    #expect(request.evidenceSourceRoots == state.sourceURLs)
    #expect(request.evidenceSourceRoots.map(\.lastPathComponent) == [root.url.lastPathComponent])
    #expect(request.evidenceTimeZone == zone)
    // The clips outside the range are protected from being replaced as well.
    #expect(request.protectedRecordings == Set(sets.flatMap { $0.files.values }))
  }

  /// Another source can be opened behind the save panel. The recordings of both are
  /// protected, also those outside the range, and an unchanged source counts once.
  @Test func theRecordingsOfBothSourcesAreProtected() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let suite = "TescamTests.request.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let sources = try ["first", "second"].map { name in
      let folder = root.url.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let sets = [0, 1].map { clipSet(folder, minute: $0, duration: 2, cameras: [.front, .back]) }
      for url in sets.flatMap({ $0.files.values }) { try Data("clip".utf8).write(to: url) }
      return sets
    }
    let state = try await openedState(root.url.appendingPathComponent("first"), sets: sources[0], defaults: defaults)
    defer { state.shutdownForTermination() }
    #expect(state.applyTrimEdit(startSeconds: 0, endSeconds: 1))

    func isRefused(_ recording: URL, opening sets: [ClipSet]) throws -> Bool {
      let request = try #require(state.prepareExport())
      #expect(request.protectedRecordings.count == 4)
      let shown = state.clipSets
      defer { state.clipSets = shown }
      state.clipSets = sets
      state.startPreparedExport(request, at: recording, inFolder: false)
      #expect(state.exporter.currentJob?.request.protectedRecordings.count == (sets == shown ? 4 : 8))
      let blocked = try #require(state.exporter.currentJob)
      #expect(blocked.request.protectedRecordings.contains(recording))
      return blocked.isBlocked && ExportDestinationCheck.recordingConflict(for: blocked.request) != nil
    }
    let outside = try #require(sources[0][1].files[.front])
    let other = try #require(sources[1][1].files[.back])
    #expect(try isRefused(outside, opening: sources[0]))
    #expect(try isRefused(outside, opening: sources[1]))
    #expect(try isRefused(other, opening: sources[1]))
    for url in sources.joined().flatMap({ $0.files.values }) {
      #expect(try Data(contentsOf: url) == Data("clip".utf8))
    }
  }

  @Test func theMovieAndItsManifestFollowTheChoices() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let suite = "TescamTests.request.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let recorded: [Camera] = [.front, .back, .left_repeater, .right_repeater]
    let sets = [0, 1].map { clipSet(recordings, minute: $0, duration: 1, cameras: recorded) }
    // The first minute is dark grey, the second light grey.
    for (set, fill) in zip(sets, [UInt8(110), 210]) {
      for url in set.files.values { try await TestVideoCopies.write(at: url, duration: 1, size: size, fill: fill) }
    }

    let state = try await openedState(recordings, sets: sets, defaults: defaults)
    defer { state.shutdownForTermination() }
    #expect(state.applyTrimEdit(startSeconds: 0.5, endSeconds: 1.5))
    state.toggleExportCamera(.back, isEnabled: false)
    state.exportPreset = .maxQualityH264
    state.exporter.exportFaults.allowSoftwareEncoder = true
    let request = try evidenceRequest(of: state)
    let output = root.url.appendingPathComponent("movie.mp4")
    state.startPreparedExport(request, at: output, inFolder: false)
    #expect(await waitForTerminalExport(state.exporter, timeout: 90))
    #expect(state.exporter.currentJob?.phase == .completed)

    let frames = try await tileBrightness(of: output, plan: ExportPlan(request: request))
    let first = try #require(frames.first)
    let last = try #require(frames.last)
    #expect(last.time > 0.85 && last.time < 1.05, "half a second of each minute")
    for camera in [Camera.front, .left_repeater, .right_repeater] {
      let dark = try #require(first.tiles[camera])
      let light = try #require(last.tiles[camera])
      #expect(dark > 60 && light > dark + 40, "\(camera): \(dark), then \(light)")
    }
    for frame in frames {
      #expect((frame.tiles[.back] ?? 255) < 30, "the camera switched off stays black at \(frame.time)")
    }

    let data = try Data(contentsOf: EvidenceExporter.manifestURL(for: output))
    let manifest = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(manifest["cameras_in_movie"] as? [String] == ["front", "left_repeater", "right_repeater"])
    #expect(manifest["cameras_switched_off"] as? [String] == ["back"])
    #expect((manifest["source_clips"] as? [[String: Any]])?.count == 6)
    let basis = try #require(manifest["time_basis"] as? [String: Any])
    #expect(basis["utc_offset_at_range_start"] as? String == "+05:30")
    let range = try #require(manifest["range"] as? [String: Any])
    #expect(range["start_local"] as? String == "2026-07-01T12:00:00.500+05:30")
  }

  /// Brightness at the centre of each camera's tile, per exported frame.
  private func tileBrightness(of movie: URL, plan: ExportPlan) async throws -> [(time: Double, tiles: [Camera: Int])] {
    let asset = AVURLAsset(url: movie)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try #require(tracks.first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    try #require(reader.startReading())
    var frames: [(time: Double, tiles: [Camera: Int])] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      let base = try #require(CVPixelBufferGetBaseAddress(pixels))
      var tiles: [Camera: Int] = [:]
      for camera in plan.cameraOrder {
        guard let rect = plan.boundsByCamera[camera] else { continue }
        let row = CVPixelBufferGetHeight(pixels) - Int(rect.midY.rounded())
        let offset = row * CVPixelBufferGetBytesPerRow(pixels) + Int(rect.midX.rounded()) * 4
        tiles[camera] = (0..<3).reduce(0) { $0 + Int(base.load(fromByteOffset: offset + $1, as: UInt8.self)) } / 3
      }
      frames.append((CMSampleBufferGetPresentationTimeStamp(sample).seconds, tiles))
    }
    return frames
  }
}
