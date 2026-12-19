import Foundation
import Testing
@testable import Tescam

struct ScanProgressTests {
  @Test func eachPhaseHasItsOwnTitleAndCount() {
    let finding = ScanProgress(phase: .discovering, completed: 1200, total: nil)
    #expect(finding.title == "Looking for clips")
    #expect(finding.detail == "1200 files found")
    #expect(finding.fraction == nil)
    let probing = ScanProgress(phase: .probing, completed: 300, total: 1200)
    #expect(probing.title == "Reading clip details")
    #expect(probing.detail == "300 of 1200 clips")
    #expect(probing.fraction == 0.25)
    #expect(ScanProgress(phase: .matching, completed: 1200, total: 1200).fraction == 1)
    #expect(ScanProgress.starting.detail == "Scanning folders")
  }

  @Test func theCoalescerPassesFirstPhaseChangesAndCompletionsAndRateLimitsTheRest() {
    var coalescer = ScanProgressCoalescer(minimumInterval: 0.1)
    func probe(_ done: Int) -> ScanProgress { ScanProgress(phase: .probing, completed: done, total: 100) }
    func emit(_ progress: ScanProgress, _ now: Double) -> Bool { coalescer.shouldEmit(progress, now: now) }
    #expect(emit(probe(0), 0))               // first
    #expect(!emit(probe(1), 0.01))           // too soon
    #expect(!emit(probe(0), 0.05))           // unchanged
    #expect(emit(probe(2), 0.11))            // interval elapsed
    #expect(!emit(probe(3), 0.12))
    #expect(emit(probe(100), 0.13))          // completion is never held back
    #expect(emit(ScanProgress(phase: .matching, completed: 0, total: 100), 0.14))   // phase change
  }

  @Test func aLargeScanReachesTheScreenAtABoundedRate() {
    var coalescer = ScanProgressCoalescer(minimumInterval: 0.1)
    var emitted = 0
    // 20,000 probes over two seconds.
    for index in 0...20_000 {
      let progress = ScanProgress(phase: .probing, completed: index, total: 20_000)
      if coalescer.shouldEmit(progress, now: Double(index) * 0.0001) { emitted += 1 }
    }
    #expect(emitted >= 15)           // visibly moving
    #expect(emitted <= 25)           // not one repaint per clip
  }

  @Test func theReporterForwardsOnlyWhatTheCoalescerPasses() {
    var now = 0.0
    var received: [ScanProgress] = []
    let reporter = ScanProgressReporter(minimumInterval: 1, clock: { now }, sink: { received.append($0) })
    for step in 0..<10 {
      now = Double(step) * 0.2
      reporter.report(ScanProgress(phase: .probing, completed: step, total: 100))
    }
    #expect(received.count == 2)     // t = 0 and t = 1.0
    #expect(received.first?.completed == 0)
  }

  @Test func theIndexerReportsProbingForEveryClipInOrder() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    for second in 0..<3 {
      let name = String(format: "2024-01-01_10-00-%02d-front.mp4", second)
      try Data().write(to: root.url.appendingPathComponent(name))
    }
    var phases: [ScanProgress] = []
    let lock = NSLock()
    _ = try? ClipIndexer.index(inputURLs: [root.url], phase: { progress in
      lock.lock(); phases.append(progress); lock.unlock()
    }, progress: { _ in })
    lock.lock(); let seen = phases; lock.unlock()
    #expect(!seen.isEmpty)
    #expect(seen.map(\.phase) == seen.map(\.phase).sorted())             // discovery, probing, matching
    let probing = seen.filter { $0.phase == .probing }
    #expect(probing.first?.total == 3)
    #expect(probing.last?.completed == 3)                               // the probe completion is reported
  }
}

struct RestorationReportTests {
  @Test func everythingRestoredIsNotAReport() {
    #expect(RestorationReport.make(restored: ["A", "B"], missing: []) == nil)
    #expect(RestorationReport.make(restored: [], missing: []) == nil)
  }

  @Test func oneOfTwoFoldersNamesTheMissingOne() throws {
    let report = try #require(RestorationReport.make(restored: ["Front drive"], missing: ["Rear drive"]))
    #expect(report.isPartial)
    #expect(report.title == "Reopened 1 of 2 folders")
    #expect(report.message.contains("“Rear drive”"))
    #expect(report.message.contains("only what was reopened"))
    #expect(report.message.contains("try again"))
  }

  @Test func nothingRestoredSaysSoAndOffersRecovery() throws {
    let report = try #require(RestorationReport.make(restored: [], missing: ["A", ""]))
    #expect(!report.isPartial)
    #expect(report.title == "The previous folders are unavailable")
    #expect(report.message.contains("“A”"))
    #expect(report.message.contains("a previous folder"))
    let one = try #require(RestorationReport.make(restored: [], missing: ["A"]))
    #expect(one.title == "The previous folder is unavailable")
    #expect(one.message.contains("was not found"))
  }
}

struct ExportAvailabilityTests {
  @Test func demoCanNeverExport() {
    let demo = ExportAvailability(hasClips: true, isDemo: true, isExporting: false)
    #expect(!demo.canExport)
    #expect(demo.unavailableReason?.contains("Demo") == true)
    #expect(demo.unavailableReason?.contains("Open dashcam recordings") == true)
  }

  @Test func aLoadedRecordingExportsUnlessOneIsRunning() {
    #expect(ExportAvailability(hasClips: true, isDemo: false, isExporting: false).canExport)
    let running = ExportAvailability(hasClips: true, isDemo: false, isExporting: true)
    #expect(!running.canExport)
    #expect(running.unavailableReason != nil)
  }

  @Test func nothingLoadedPointsToOpeningRecordings() {
    let none = ExportAvailability(hasClips: false, isDemo: false, isExporting: false)
    #expect(!none.canExport)
    #expect(none.unavailableReason == "Open dashcam recordings to export.")
  }
}

@MainActor
struct SourceRestorationAndReplacementTests {
  private func folder(_ root: URL, _ name: String) throws -> URL {
    let url = root.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data().write(to: url.appendingPathComponent("synthetic.mp4"))
    return url
  }

  private func index(_ url: URL, date: TimeInterval) -> ClipIndex {
    let start = Date(timeIntervalSince1970: date)
    let set = ClipSet(timestamp: url.lastPathComponent, date: start, duration: 60, files: [.front: url.appendingPathComponent("synthetic.mp4")])
    return ClipIndex(sets: [set], minDate: start, maxDate: set.endDate, totalDuration: 60,
                     camerasFound: [.front], layoutProfile: .mixedUnknown,
                     duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapMinuteCount: 0))
  }

  private func settle() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
  }

  private final class Runs {
    var urls: [[URL]] = []
    var completions: [(Result<ClipIndex, Error>) -> Void] = []
  }

  private func makeState(_ runs: Runs, defaults: UserDefaults, key: String) -> (AppState, SourceStore) {
    let store = SourceStore(bookmarkKey: key, userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    let state = AppState(sourceStore: store, scanRunner: { urls, _, _, finish in
      runs.urls.append(urls); runs.completions.append(finish)
    })
    return (state, store)
  }

  @Test func restoringOneOfTwoFoldersReportsTheMissingOneAndKeepsItRemembered() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let kept = try folder(root.url, "front-drive")
    let gone = try folder(root.url, "rear-drive")
    let suite = "TescamTests.restore.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = "restore-under-test"
    SourceStore(bookmarkKey: key, userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
      .rememberBookmarks(for: [kept, gone])
    let blobBefore = defaults.array(forKey: key) as? [Data] ?? []
    try FileManager.default.removeItem(at: gone)

    let runs = Runs()
    let (state, _) = makeState(runs, defaults: defaults, key: key)
    state.retryRestoration()
    #expect(runs.urls.count == 1)
    #expect(runs.urls[0].map(\.lastPathComponent) == ["front-drive"])
    #expect(state.restorationReport?.missingNames == ["rear-drive"])
    #expect(state.restorationReport?.isPartial == true)

    runs.completions[0](.success(index(kept, date: 100)))
    await settle()
    defer { state.playback.stop() }
    #expect(!state.clipSets.isEmpty)
    #expect(state.restorationReport != nil)                           // stays until recovered or replaced
    #expect((defaults.array(forKey: key) as? [Data]) == blobBefore)   // the missing folder is still remembered

    // Choosing a new source remains possible and replaces the remembered list and the report.
    let other = try folder(root.url, "new-drive")
    state.indexSources([other])
    runs.completions[1](.success(index(other, date: 200)))
    await settle()
    #expect(state.restorationReport == nil)
    #expect((defaults.array(forKey: key) as? [Data])?.count == 1)
  }

  @Test func whenNothingReopensTheReportStaysOnTheStartScreen() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let gone = try folder(root.url, "ejected")
    let suite = "TescamTests.restore.none.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = "restore-none-under-test"
    SourceStore(bookmarkKey: key, userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
      .rememberBookmarks(for: [gone])
    try FileManager.default.removeItem(at: gone)

    let runs = Runs()
    let (state, _) = makeState(runs, defaults: defaults, key: key)
    state.retryRestoration()
    #expect(runs.urls.isEmpty)
    #expect(state.clipSets.isEmpty)
    #expect(state.restorationReport?.isPartial == false)
    #expect(state.restorationReport?.missingNames == ["ejected"])
    state.dismissRestorationReport()
    #expect(state.restorationReport == nil)
  }

  @Test func aFailedReplacementKeepsTheWorkingTimelineAndAnotherChoiceStaysOpen() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let first = try folder(root.url, "first")
    let second = try folder(root.url, "second")
    let suite = "TescamTests.replace.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let runs = Runs()
    let (state, _) = makeState(runs, defaults: defaults, key: "replace-under-test")
    defer { state.playback.stop() }

    state.indexSources([first])
    runs.completions[0](.success(index(first, date: 100)))
    await settle()
    let working = state.clipSets.map(\.id)
    #expect(!working.isEmpty)

    state.indexSources([second])
    #expect(state.isIndexing)
    #expect(state.clipSets.map(\.id) == working)       // untouched while the new scan runs
    runs.completions[1](.failure(ClipIndexError.noClipsFound))
    await settle()
    #expect(state.clipSets.map(\.id) == working)
    #expect(state.rootURL == first.standardizedFileURL || state.rootURL?.lastPathComponent == "first")
    #expect(state.showError)
    #expect(state.errorMessage.contains("current timeline is unchanged"))
    #expect(!state.isIndexing)
    #expect(state.scanProgress == nil)
    #expect(state.sourceMenuState.canChooseSource)
  }

  @Test func demoNeverStartsAnExportThroughAnyEntryPoint() {
    let state = AppState()
    state.loadDemoTimeline()
    defer { state.playback.stop() }
    #expect(state.isDemo)
    #expect(!state.canExport)
    state.exportRange()
    state.queueExportRange()
    state.exportPreviewSample()
    #expect(!state.exporter.isExporting)
    #expect(state.exporter.currentJob == nil)
    #expect(state.exportAvailability.unavailableReason?.contains("Demo") == true)
  }
}
