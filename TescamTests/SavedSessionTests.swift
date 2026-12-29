import Foundation
import Testing
@testable import Tescam

/// iOS may end the app in the background. The range, position and settings come
/// back with the same folder, and with no other.
@MainActor
struct SavedSessionTests {
  private let start = Date(timeIntervalSince1970: 1_700_000_000)
  private let key = "session-under-test"

  private func folder(_ root: URL, _ name: String) throws -> URL {
    let url = root.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data().write(to: url.appendingPathComponent("synthetic.mp4"))
    return url
  }

  private func index(_ folder: URL, clips: [String]) -> ClipIndex {
    let file = folder.appendingPathComponent("synthetic.mp4")
    let sets = clips.map { id in
      ClipSet(timestamp: id, date: start.addingTimeInterval((Double(id) ?? 0) * 60), duration: 60, files: [.front: file, .back: file])
    }
    return ClipIndex(
      sets: sets, minDate: sets[0].date, maxDate: sets[sets.count - 1].endDate, totalDuration: Double(sets.count) * 60,
      camerasFound: [.front, .back], layoutProfile: .mixedUnknown,
      duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0)
    )
  }

  /// A launch of the app that finds `clips` in the remembered folder.
  private func launch(
    _ defaults: UserDefaults, clips: [String], open folder: URL? = nil,
    playback: MultiCamPlaybackController = MultiCamPlaybackController()
  ) async -> AppState {
    let store = SourceStore(
      bookmarkKey: key, userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: []
    )
    let state = AppState(sourceStore: store, scanRunner: { urls, finish in
      finish(.success(self.index(urls[0], clips: clips)))
    }, playback: playback)
    if let folder { state.indexSources([folder]) } else { state.retryRestoration() }
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    return state
  }

  private func withDefaults(_ body: (UserDefaults, URL) async throws -> Void) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let suite = "TescamTests.session.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try await body(defaults, root.url)
  }

  /// The footage from 1:10 to 2:20 marked, the back camera off, H.264.
  private func marked(_ defaults: UserDefaults, _ folder: URL) async {
    let state = await launch(defaults, clips: ["0", "1", "2"], open: folder)
    #expect(state.applyTrimEdit(startSeconds: 70, endSeconds: 140))
    state.toggleExportCamera(.back, isEnabled: false)
    state.exportPreset = .maxQualityH264
    state.exportOverlayOptions.telemetryHUD = true
    state.stepPlayback(by: 90)
    state.leaveForeground()
    state.playback.stop()
  }

  @Test func theSameFolderComesBackAsItWasLeft() async throws {
    try await withDefaults { defaults, root in
      await marked(defaults, try folder(root, "drive"))

      // The car has dropped the oldest minute since: the marks stay on their clips.
      let state = await launch(defaults, clips: ["1", "2", "3"])
      defer { state.playback.stop() }
      #expect(abs(state.trimStartSeconds - 10) < 0.001)
      #expect(abs(state.trimEndSeconds - 80) < 0.001)
      #expect(abs(state.currentSeconds - 30) < 0.001)
      #expect(state.selectedExportCameras == [.front])
      #expect(state.exportPreset == .maxQualityH264)
      #expect(state.exportOverlayOptions.telemetryHUD)
    }
  }

  @Test func leavingDuringPlaybackSavesThePictureOnScreen() async throws {
    // During playback, during a drag, and when a clip has just run out.
    for (start, isSeeking, expected) in [(90.0, false, 90.32), (90, true, 100), (119.9, false, 119.998)] {
      try await withDefaults { defaults, root in
        var now: Double = 100
        let left = await launch(
          defaults, clips: ["0", "1", "2"], open: try folder(root, "drive"),
          playback: MultiCamPlaybackController(timeProvider: { now })
        )
        left.playbackRate = 4
        left.stepPlayback(by: start)
        left.togglePlay()
        now += 0.08                      // just before the next tick
        if isSeeking {
          // The end of this drag starts playback again.
          left.beginSeek()
          left.liveSeek(to: 100)
        }
        left.leaveForeground()
        #expect(!left.playback.isPlaying)
        let shown = 60 + left.playback.snapshot().itemSeconds
        #expect(abs(shown - expected) < 0.001)
        left.playback.stop()

        let state = await launch(defaults, clips: ["0", "1", "2"])
        defer { state.playback.stop() }
        #expect(abs(state.currentSeconds - shown) < 0.001)
        #expect(state.currentIndex == 1)
      }
    }
  }

  @Test func aRangeWhoseClipIsGoneBecomesTheWholeRecording() async throws {
    try await withDefaults { defaults, root in
      await marked(defaults, try folder(root, "drive"))
      let state = await launch(defaults, clips: ["2", "3"])
      defer { state.playback.stop() }
      #expect(state.trimStartSeconds == 0 && state.trimEndSeconds == 120)
      #expect(state.currentSeconds == 0)
    }
  }

  @Test func aFolderChosenByHandStartsAfresh() async throws {
    try await withDefaults { defaults, root in
      await marked(defaults, try folder(root, "drive"))
      let other = await launch(defaults, clips: ["0", "1", "2"], open: try folder(root, "other"))
      #expect(other.trimStartSeconds == 0 && other.trimEndSeconds == 180)
      #expect(other.selectedExportCameras == [.front, .back])
      other.playback.stop()

      let again = await launch(defaults, clips: ["0", "1", "2"])
      defer { again.playback.stop() }
      #expect(again.trimStartSeconds == 0 && again.trimEndSeconds == 180)
      #expect(again.exportPreset == .maxQualityHEVC)
    }
  }
}
