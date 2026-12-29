import Combine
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
    let now = LockedBox(0.0)
    let received = LockedBox<[ScanProgress]>([])
    let reporter = ScanProgressReporter(
      minimumInterval: 1, clock: { now.value }, sink: { progress in received.update { $0.append(progress) } }
    )
    for step in 0..<10 {
      now.update { $0 = Double(step) * 0.2 }
      reporter.report(ScanProgress(phase: .probing, completed: step, total: 100))
    }
    #expect(received.value.count == 2)     // t = 0 and t = 1.0
    #expect(received.value.first?.completed == 0)
  }

  @Test func aReportThatWasOvertakenIsDropped() {
    let now = LockedBox(0.0)
    let received = LockedBox<[Int]>([])
    let reporter = ScanProgressReporter(
      minimumInterval: 0.1, clock: { now.value }, sink: { progress in received.update { $0.append(progress.completed) } }
    )
    for (step, done) in [0, 1, 3, 2].enumerated() {
      now.update { $0 = Double(step) }
      reporter.report(ScanProgress(phase: .probing, completed: done, total: 3))
    }
    #expect(received.value == [0, 1, 3])
    now.update { $0 = 9 }
    reporter.report(ScanProgress(phase: .matching, completed: 0, total: 3))
    now.update { $0 = 10 }
    reporter.report(ScanProgress(phase: .probing, completed: 3, total: 3))
    #expect(received.value == [0, 1, 3, 0])
  }

  /// The worker that delivers 1 is held up while others report 2 and the last clip.
  @Test func aSlowDeliveryIsNotOvertakenAndHoldsUpNobody() {
    let received = LockedBox<[Int]>([])
    let isDelivering = DispatchSemaphore(value: 0)
    let mayGoOn = DispatchSemaphore(value: 0)
    let reporter = ScanProgressReporter(minimumInterval: 0, sink: { progress in
      if progress.completed == 1 {
        isDelivering.signal()
        _ = mayGoOn.wait(timeout: .now() + 10)
      }
      received.update { $0.append(progress.completed) }
    })
    func report(_ done: Int) { reporter.report(ScanProgress(phase: .probing, completed: done, total: 3)) }
    let worker = DispatchGroup()
    DispatchQueue.global().async(group: worker) {
      reporter.report(ScanProgress(phase: .probing, completed: 1, total: 3))
    }
    #expect(isDelivering.wait(timeout: .now() + 10) == .success)
    report(2)
    report(3)
    #expect(received.value == [])      // both came back although 1 is still under way
    mayGoOn.signal()
    #expect(worker.wait(timeout: .now() + 10) == .success)
    #expect(received.value == [1, 2, 3])
  }

  @Test func nothingIsDeliveredAfterACancellation() {
    let isCancelled = LockedBox(false)
    let received = LockedBox<[Int]>([])
    let reporter = LockedBox<ScanProgressReporter?>(nil)
    reporter.update {
      $0 = ScanProgressReporter(minimumInterval: 0, isCancelled: { isCancelled.value }, sink: { progress in
        received.update { $0.append(progress.completed) }
        // The next report is already waiting when the scan is cancelled.
        reporter.value?.report(ScanProgress(phase: .probing, completed: 2, total: 3))
        isCancelled.update { $0 = true }
      })
    }
    reporter.value?.report(ScanProgress(phase: .probing, completed: 1, total: 3))
    reporter.value?.report(ScanProgress(phase: .probing, completed: 3, total: 3))
    #expect(received.value == [1])
    reporter.update { $0 = nil }
  }

  @Test func aScanWithCachedClipsReportsThemAndGivesTheSameIndex() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let folder = root.url.appendingPathComponent("drive", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for second in 0..<12 {
      let name = String(format: "2024-01-01_10-00-%02d-front.mp4", second)
      try Data("clip".utf8).write(to: folder.appendingPathComponent(name))
    }
    let cache = ClipDetailsCache(fileURL: root.url.appendingPathComponent("details.json"))
    let probed = LockedBox(0)

    func scan() throws -> (index: ClipIndex, counts: [Int]) {
      let counts = LockedBox<[Int]>([])
      let index = try ClipIndexer.index(inputURLs: [folder], phase: { progress in
        if progress.phase == .probing { counts.update { $0.append(progress.completed) } }
      }, clipDetails: cache, probe: { url in
        probed.update { $0 += 1 }
        // One worker is slower than the others.
        if url.lastPathComponent.contains("10-00-05") { Thread.sleep(forTimeInterval: 0.2) }
        return ClipAssetProbe(duration: 12, naturalSize: CGSize(width: 1448, height: 938), frameRate: 36)
      })
      return (index, counts.value)
    }

    let clean = try scan()
    #expect(probed.value == 12)
    let cached = try scan()
    #expect(probed.value == 12)
    for counts in [clean.counts, cached.counts] {
      #expect(counts == counts.sorted())
      #expect(counts.first == 0)
      #expect(counts.last == 12)
      #expect(counts.filter { $0 == 12 }.count == 1)
    }
    #expect(cached.index.sets.map(\.id) == clean.index.sets.map(\.id))
    #expect(cached.index.sets.map(\.files) == clean.index.sets.map(\.files))
    #expect(cached.index.sets.map(\.cameraDurations) == clean.index.sets.map(\.cameraDurations))
    #expect(cached.index.notes == clean.index.notes)
  }

  @Test func theIndexerReportsProbingForEveryClipInOrder() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    for second in 0..<3 {
      let name = String(format: "2024-01-01_10-00-%02d-front.mp4", second)
      try Data().write(to: root.url.appendingPathComponent(name))
    }
    let phases = LockedBox<[ScanProgress]>([])
    _ = try? ClipIndexer.index(inputURLs: [root.url], phase: { progress in
      phases.update { $0.append(progress) }
    })
    let seen = phases.value
    #expect(!seen.isEmpty)
    #expect(seen.map(\.phase) == seen.map(\.phase).sorted())             // discovery, probing, matching
    let probing = seen.filter { $0.phase == .probing }
    #expect(probing.first?.total == 3)
    #expect(probing.last?.completed == 3)                               // the probe completion is reported
  }

  @Test func aCancelledScanStopsBeforeItMatchesClips() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    for second in 0..<3 {
      let name = String(format: "2024-01-01_10-00-%02d-front.mp4", second)
      try Data().write(to: root.url.appendingPathComponent(name))
    }
    let scan = SourceScan()
    let phases = LockedBox<[ScanPhase]>([])
    #expect(throws: CancellationError.self) {
      _ = try ClipIndexer.index(inputURLs: [root.url], phase: { progress in
        phases.update { $0.append(progress.phase) }
        if progress.phase == .probing { scan.cancel() }
      }, isCancelled: { scan.isCancelled })
    }
    #expect(phases.value == [.probing])
  }
}

struct ClipDetailsCacheTests {
  private let probe = ClipAssetProbe(
    duration: 12, naturalSize: CGSize(width: 1448, height: 938), frameRate: 36
  )

  private func clip(in folder: URL, _ second: Int = 0) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(String(format: "2024-01-01_10-00-%02d-front.mp4", second))
    try Data("clip".utf8).write(to: url)
    return url
  }

  @Test func aSecondScanTakesTheDetailsOfAnUnchangedClipFromTheLastOne() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = root.url.appendingPathComponent("caches/details.json")
    let folder = root.url.standardizedFileURL.appendingPathComponent("drive", isDirectory: true)
    let url = try clip(in: folder).standardizedFileURL
    let first = ClipDetailsCache(fileURL: file)
    first.keep(probe, for: try #require(ClipDetailsCache.Key(url)))
    first.save()
    let written = try String(contentsOf: file, encoding: .utf8)
    #expect(!written.contains("2024-01-01"))
    #expect(!written.contains("drive"))

    // The file itself cannot be read as a movie, so its length can only come from the cache.
    let index = try ClipIndexer.index(inputURLs: [folder], clipDetails: ClipDetailsCache(fileURL: file))
    #expect(index.sets.first?.cameraDurations == [.front: 12])
    #expect(index.sets.first?.naturalSizes == [.front: CGSize(width: 1448, height: 938)])
    #expect(index.sets.first?.unreadableCameras == [])

    try Data("a longer clip".utf8).write(to: url)
    let changed = try ClipIndexer.index(inputURLs: [folder], clipDetails: ClipDetailsCache(fileURL: file))
    #expect(changed.sets.first?.unreadableCameras == [.front])
  }

  @Test func unreadableClipsAndClipsThatNoScanAskedForAreNotKept() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = root.url.appendingPathComponent("details.json")
    let old = try clip(in: root.url.appendingPathComponent("drive"))
    let new = try clip(in: root.url.appendingPathComponent("drive 2"))
    let damaged = try clip(in: root.url.appendingPathComponent("drive 2"), 1)
    let cache = ClipDetailsCache(fileURL: file)
    for url in [old, new] { cache.keep(probe, for: try #require(ClipDetailsCache.Key(url))) }
    var unreadable = probe
    unreadable.isReadable = false
    cache.keep(unreadable, for: try #require(ClipDetailsCache.Key(damaged)))
    #expect(cache.probe(for: damaged) == nil)
    cache.save()

    let nextLaunch = ClipDetailsCache(fileURL: file)
    #expect(nextLaunch.probe(for: new) != nil)
    nextLaunch.keepOnlyUsed()
    #expect(nextLaunch.probe(for: old) == nil)
    #expect(nextLaunch.probe(for: new) != nil)
  }

  @Test func theFileHoldsNoMoreThanItsLimit() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = root.url.appendingPathComponent("details.json")
    let clips = try (0..<3).map { try clip(in: root.url, $0) }
    let cache = ClipDetailsCache(fileURL: file, entryLimit: 2)
    for url in clips { cache.keep(probe, for: try #require(ClipDetailsCache.Key(url))) }
    cache.save()
    let reread = ClipDetailsCache(fileURL: file)
    #expect(clips.filter { reread.probe(for: $0) != nil }.count == 2)
  }
}

struct SourceFailureTests {
  @Test func aFolderWithoutRecordingsIsNotCalledAConnectionProblem() {
    let wrongFolder = SourceFailure(ClipIndexError.noClipsFound).message(names: ["Holiday"])
    #expect(wrongFolder.contains("“Holiday”"))
    #expect(wrongFolder.contains("RecentClips"))
    #expect(wrongFolder.contains("standalone dash cams"))
    #expect(!wrongFolder.contains("connected"))
    let gone = SourceFailure(SourceFailure.disappeared).message(names: ["Drive"])
    #expect(gone.contains("“Drive” is no longer available"))
    #expect(gone.contains("connected"))
  }

  @Test func whatCouldNotBeReadIsNamedInsteadOfAdvisingAnotherFolder() {
    func item(_ name: String, isFolder: Bool) -> UnreadableSourceItem {
      UnreadableSourceItem(url: URL(fileURLWithPath: "/Volumes/Drive/\(name)"), isFolder: isFolder, reason: "No permission")
    }
    func message(_ items: [UnreadableSourceItem]) -> String {
      SourceFailure(ClipIndexError.noReadableClips(unreadable: items)).message(names: ["Drive"])
    }
    let one = message([item("SavedClips", isFolder: true)])
    #expect(one.contains("“Drive”"))
    #expect(one.contains("1 folder could not be read: SavedClips."))
    #expect(one.contains("permission to open this item"))
    #expect(!one.contains("RecentClips"))
    #expect(!one.contains("standalone dash cams"))
    let several = message([
      item("SavedClips", isFolder: true), item("a.mp4", isFolder: false), item("b.mp4", isFolder: false), item("c.mp4", isFolder: false)
    ])
    #expect(several.contains("1 folder could not be read: SavedClips and 3 files could not be read: a.mp4, b.mp4 and 1 more."))
    #expect(several.contains("permission to open these items"))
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

  @Test func aRestoredFolderThatCouldNotBeReadNamesWhatIsLocked() {
    let locked = ["RecentClips", "SavedClips", "SentryClips"].map {
      UnreadableSourceItem(url: URL(fileURLWithPath: "/Volumes/Drive/\($0)"), isFolder: true, reason: "No permission")
    }
    var report = RestorationReport(restoredNames: [], missingNames: [], unloadedNames: ["Drive"])
    let general = "“Drive” was found, but no recordings could be loaded."
    let advice = "Check the drive and try again, or choose a folder."
    #expect(report.message == "\(general) \(advice)")
    report.unreadableItems = locked
    #expect(report.message == "\(general) 3 folders could not be read: RecentClips, SavedClips and 1 more. \(advice)")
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
                     duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0))
  }

  private func settle() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
  }

  private final class Runs {
    var urls: [[URL]] = []
    var completions: [(Result<ClipIndex, Error>) -> Void] = []
  }

  /// Names of folders whose drive is unplugged.
  private final class Unplugged {
    var names: Set<String> = []
  }

  private func makeState(
    _ runs: Runs, defaults: UserDefaults, key: String, unplugged: Unplugged = Unplugged()
  ) -> (AppState, SourceStore) {
    let store = SourceStore(
      bookmarkKey: key, userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
      fileExists: { path in
        !unplugged.names.contains((path as NSString).lastPathComponent) && FileManager.default.fileExists(atPath: path)
      }
    )
    let state = AppState(sourceStore: store, scanRunner: { urls, finish in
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

    runs.completions[0](.success(index(kept, date: 100)))
    await settle()
    defer { state.playback.stop() }
    #expect(!state.clipSets.isEmpty)
    #expect(state.restorationReport?.missingNames == ["rear-drive"])  // stays until recovered or replaced
    #expect(state.restorationReport?.isPartial == true)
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
    #expect(state.scanStatus.progress == nil)
    #expect(state.sourceMenuState.canChooseSource)
  }

  /// Two folders and a state that has them remembered; nothing is open yet.
  private struct TwoDrives {
    let root: TemporaryDirectory
    let front: URL
    let rear: URL
    let defaults: UserDefaults
    let suite: String
    let key = "two-drives-under-test"

    var remembered: [Data]? { defaults.array(forKey: key) as? [Data] }

    func remove() {
      try? root.remove()
      defaults.removePersistentDomain(forName: suite)
    }
  }

  private func twoRememberedDrives() throws -> TwoDrives {
    let root = try TemporaryDirectory.make()
    let suite = "TescamTests.drives.\(UUID().uuidString)"
    let drives = TwoDrives(
      root: root, front: try folder(root.url, "front-drive"), rear: try folder(root.url, "rear-drive"),
      defaults: try #require(UserDefaults(suiteName: suite)), suite: suite
    )
    SourceStore(bookmarkKey: drives.key, userDefaults: drives.defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
      .rememberBookmarks(for: [drives.front, drives.rear])
    return drives
  }

  @Test func reloadNamesAnUnpluggedFolderAndOpensItAgainOnceItIsBack() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let runs = Runs()
    let unplugged = Unplugged()
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key, unplugged: unplugged)
    defer { state.playback.stop() }
    state.indexSources([drives.front, drives.rear])
    runs.completions[0](.success(index(drives.front, date: 100)))
    await settle()
    let remembered = drives.remembered
    #expect(state.restorationReport == nil)

    unplugged.names = ["rear-drive"]
    state.reloadSources()
    #expect(runs.urls[1].map(\.lastPathComponent) == ["front-drive"])
    runs.completions[1](.success(index(drives.front, date: 100)))
    await settle()
    #expect(state.restorationReport?.missingNames == ["rear-drive"])
    #expect(drives.remembered == remembered)

    // Also after the notice was dismissed, the folder is looked for again.
    state.dismissRestorationReport()
    unplugged.names = []
    state.reloadSources()
    #expect(runs.urls[2].map(\.lastPathComponent) == ["front-drive", "rear-drive"])
    runs.completions[2](.success(index(drives.front, date: 100)))
    await settle()
    #expect(state.sourceURLs.count == 2)
    #expect(state.restorationReport == nil)
    #expect(drives.remembered == remembered)
  }

  @Test func reloadAfterAPartialRestoreKeepsTheNoticeAndTheMissingFolder() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let remembered = drives.remembered
    let runs = Runs()
    let unplugged = Unplugged()
    unplugged.names = ["rear-drive"]
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key, unplugged: unplugged)
    defer { state.playback.stop() }
    state.restoreLastSourcesAtLaunch()
    runs.completions[0](.success(index(drives.front, date: 100)))
    await settle()

    state.reloadSources()
    runs.completions[1](.success(index(drives.front, date: 100)))
    await settle()
    #expect(state.restorationReport?.title == "Reopened 1 of 2 folders")
    #expect(drives.remembered == remembered)
  }

  @Test func tryAgainLeavesTheSessionAloneUntilAFolderIsBack() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let runs = Runs()
    let unplugged = Unplugged()
    unplugged.names = ["rear-drive"]
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key, unplugged: unplugged)
    defer { state.playback.stop() }
    state.restoreLastSourcesAtLaunch()
    runs.completions[0](.success(index(drives.front, date: 100)))
    await settle()
    state.applyTrimEdit(startSeconds: 10, endSeconds: 20)

    state.retryRestoration()
    #expect(runs.urls.count == 1)
    #expect(!state.isIndexing)
    #expect(state.trimStartSeconds == 10)
    #expect(state.restorationReport?.missingNames == ["rear-drive"])

    unplugged.names = []
    state.retryRestoration()
    #expect(runs.urls.count == 2)
    #expect(runs.urls.last?.map(\.lastPathComponent) == ["front-drive", "rear-drive"])
  }

  @Test func aFailedRestoreSaysWhatWasFoundAndNeverClaimsThatItReopened() async throws {
    for missing in [[], ["rear-drive"]] as [Set<String>] {
      let drives = try twoRememberedDrives()
      defer { drives.remove() }
      let runs = Runs()
      let unplugged = Unplugged()
      unplugged.names = missing
      let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key, unplugged: unplugged)
      state.restoreLastSourcesAtLaunch()
      runs.completions[0](.failure(ClipIndexError.noClipsFound))
      await settle()
      let report = try #require(state.restorationReport)
      #expect(state.clipSets.isEmpty)
      #expect(!state.showError)
      #expect(report.unloadedNames.contains("front-drive"))
      #expect(report.missingNames == Array(missing))
      #expect(!report.isPartial)
      #expect(report.title == "The previous folders could not be loaded")
      #expect(!report.message.contains("only what was reopened"))
    }
  }

  @Test func foldersThatStoppedTheAppAreOfferedInsteadOfOpened() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let runs = Runs()
    let (crashed, _) = makeState(runs, defaults: drives.defaults, key: drives.key)
    crashed.restoreLastSourcesAtLaunch()
    #expect(runs.urls.count == 1)

    // The next launch finds the opening unfinished.
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key)
    defer { state.playback.stop() }
    state.restoreLastSourcesAtLaunch()
    #expect(runs.urls.count == 1)
    #expect(state.restorationReport?.cause == .stoppedWhileOpening)
    #expect(state.restorationReport?.missingNames == ["front-drive", "rear-drive"])
    state.shutdownForTermination()
    #expect(makeState(runs, defaults: drives.defaults, key: drives.key).1.stoppedWhileOpening)

    // Trying again and giving up opens nothing, so the folders still do not count as safe.
    state.retryRestoration()
    state.cancelScan()
    #expect(makeState(runs, defaults: drives.defaults, key: drives.key).1.stoppedWhileOpening)

    // Opened by hand, the first clip and its telemetry are read and the folders count as safe.
    state.retryRestoration()
    runs.completions[2](.success(index(drives.front, date: 100)))
    var isUnfinished = true
    for _ in 0..<100 where isUnfinished {
      try await Task.sleep(for: .milliseconds(100))
      isUnfinished = makeState(runs, defaults: drives.defaults, key: drives.key).1.stoppedWhileOpening
    }
    #expect(!isUnfinished)
    #expect(state.restorationReport == nil)
  }

  @Test func anAppThatEndsInTheBackgroundDidNotStopWhileOpening() throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let runs = Runs()
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key)
    state.restoreLastSourcesAtLaunch()
    state.sceneMoved(toBackground: true)
    #expect(!makeState(runs, defaults: drives.defaults, key: drives.key).1.stoppedWhileOpening)
    state.sceneMoved(toBackground: false)
    #expect(makeState(runs, defaults: drives.defaults, key: drives.key).1.stoppedWhileOpening)
    state.cancelScan()
  }

  @Test func aCancelledOrReplacedScanReachesNobody() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let runs = Runs()
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key)
    defer { state.playback.stop() }
    state.indexSources([drives.front])
    let first = try #require(state.activeScan)
    state.indexSources([drives.rear])
    let second = try #require(state.activeScan)
    #expect(first.isCancelled)
    #expect(!second.isCancelled)
    second.send(ScanProgress(phase: .probing, completed: 1, total: 10))
    first.send(ScanProgress(phase: .probing, completed: 9, total: 10))
    await settle()
    #expect(state.scanStatus.progress?.completed == 1)

    state.cancelScan()
    #expect(second.isCancelled)
    #expect(!state.isIndexing)
    #expect(state.scanStatus.progress == nil)
    runs.completions[1](.success(index(drives.rear, date: 100)))
    await settle()
    #expect(state.clipSets.isEmpty)
    #expect(!state.showError)
  }

  @Test func scanProgressDoesNotRedrawTheWorkspace() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let (state, _) = makeState(Runs(), defaults: drives.defaults, key: drives.key)
    state.indexSources([drives.front])
    var changes = 0
    let observer = state.objectWillChange.sink { _ in changes += 1 }
    defer { observer.cancel() }
    let progress = ScanProgress(phase: .probing, completed: 5, total: 10)
    state.activeScan?.send(progress)
    await settle()
    #expect(state.scanStatus.progress == progress)
    #expect(changes == 0)
  }

  @Test func anUnusableDropLeavesTheRunningScanAlone() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let document = drives.root.url.appendingPathComponent("letter.pdf")
    try Data("text".utf8).write(to: document)
    let runs = Runs()
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key)
    defer { state.playback.stop() }
    state.indexSources([drives.front])
    let selection = try #require(state.reserveSourceSelection())
    state.ingestDroppedURLs([document], selection: selection)
    #expect(runs.urls.count == 1)
    #expect(state.showError)
    #expect(state.errorMessage.contains("“letter.pdf”"))
    #expect(state.isIndexing)
    runs.completions[0](.success(index(drives.front, date: 100)))
    await settle()
    #expect(state.sourceURLs.map(\.lastPathComponent) == ["front-drive"])
  }

  @Test func itemsThatDidNotArriveAreNamedBesideTheTimeline() async throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let runs = Runs()
    let (state, _) = makeState(runs, defaults: drives.defaults, key: drives.key)
    defer { state.playback.stop() }
    let selection = try #require(state.reserveSourceSelection())
    let gone = drives.root.url.appendingPathComponent("gone", isDirectory: true)
    state.ingestDroppedURLs([drives.front, gone], selection: selection, unavailableNames: ["", "third"])
    runs.completions[0](.success(index(drives.front, date: 100)))
    await settle()
    let report = try #require(state.restorationReport)
    #expect(report.title == "Opened 1 of 4 items")
    #expect(report.message.hasPrefix("An item, “third”, “gone” could not be opened."))
    #expect(!report.canTryAgain)
    #expect(drives.remembered?.count == 1)
  }

  @Test func anOutdatedBookmarkIsRenewedAndAMissingFolderKeepsItsOwn() throws {
    let drives = try twoRememberedDrives()
    defer { drives.remove() }
    let outdated = Data("outdated".utf8)
    let unplugged = Data("unplugged".utf8)
    drives.defaults.set([outdated, unplugged], forKey: drives.key)
    let store = SourceStore(
      bookmarkKey: drives.key, userDefaults: drives.defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
      resolveBookmark: { bookmark in
        bookmark == outdated ? (drives.front, true) : (drives.root.url.appendingPathComponent("ejected"), false)
      }
    )
    let restoration = store.restoreBookmarks()
    #expect(restoration.urls == [drives.front])
    #expect(restoration.missingNames == ["ejected"])
    #expect(restoration.failedRefreshCount == 0)
    let saved = try #require(drives.remembered)
    #expect(saved.count == 2)
    #expect(saved[1] == unplugged)

    // The renewed entry leads to the folder without any help.
    drives.defaults.set([saved[0]], forKey: drives.key)
    let plain = SourceStore(bookmarkKey: drives.key, userDefaults: drives.defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    #expect(plain.restoreBookmarks().urls.map(\.lastPathComponent) == ["front-drive"])
  }

  @Test func demoNeverStartsAnExportThroughAnyEntryPoint() {
    let state = AppState()
    state.loadDemoTimeline()
    defer { state.playback.stop() }
    #expect(state.isDemo)
    #expect(!state.canExport)
    state.exportRange()
    #expect(!state.exporter.isExporting)
    #expect(state.exporter.currentJob == nil)
    #expect(state.exportAvailability.unavailableReason?.contains("Demo") == true)
  }
}
