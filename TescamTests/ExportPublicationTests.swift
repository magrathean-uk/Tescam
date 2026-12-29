import Combine
import Foundation
import Testing
@testable import Tescam

/// Where a finished or stopped export ends up, and what it holds on to until then.
@MainActor
struct ExportPublicationTests {
  private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
  }

  private let old = Data("old".utf8)

  private func request(output: URL, clip: URL? = nil, roots: [URL] = [], replaces: Bool = false) -> ExportRequest {
    let base = Date(timeIntervalSince1970: 1_775_650_200)
    var request = ExportRequest(
      sets: [ClipSet(timestamp: "sample", date: base, duration: 1, files: clip.map { [.front: $0] } ?? [:])],
      outputURL: output, preset: .maxQualityH264, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 1, trimStartDate: base, trimEndDate: base.addingTimeInterval(1),
      selectedRangeText: "sample", partialClipCount: 0, evidenceSourceRoots: roots
    )
    request.replacesExistingFile = replaces
    return request
  }

  private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  // MARK: Replace

  @Test func agreedReplacementPutsTheNewMovieInPlaceOfTheOldFile() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("movie.mp4")
    try old.write(to: output)
    let atPublish = LockedBox<Data?>(nil)
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "beforePublish" { atPublish.update { $0 = try? Data(contentsOf: output) } }
    }
    controller.export(request: request(output: output, replaces: true))
    #expect(await waitForTerminalExport(controller))

    #expect(controller.currentJob?.phase == .completed)
    #expect(atPublish.value == old, "the old file stays until the whole movie is finished")
    #expect(try Data(contentsOf: output) != old)
    #expect(try names(in: root.url) == ["movie.mp4"])
  }

  @Test func occupiedDestinationWithoutAgreementStopsBeforeRendering() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("movie.mp4")
    try old.write(to: output)
    let writerStarted = LockedBox(false)
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "afterWriter" { writerStarted.update { $0 = true } }
    }
    controller.export(request: request(output: output))
    #expect(await waitForTerminalExport(controller))

    #expect(controller.currentJob?.phase == .failed)
    #expect(controller.currentJob?.failureReason?.contains("already exists") == true)
    #expect(!writerStarted.value)
    #expect(try Data(contentsOf: output) == old)
    #expect(try names(in: root.url) == ["movie.mp4"])
  }

  @Test func aSourceRecordingIsNeverReplacedUnderWhateverPath() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("clip.mov")
    try old.write(to: clip)
    let link = root.url.appendingPathComponent("other-name.mov")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: clip)
    let controller = NativeExportController.forTests()

    controller.export(request: request(output: link, clip: clip, replaces: true))
    #expect(controller.currentJob?.isBlocked == true)

    // A recording of the loaded source that lies outside the exported range.
    var outside = request(output: clip, replaces: true)
    outside.protectedRecordings = [clip]
    controller.export(request: outside)
    #expect(controller.currentJob?.isBlocked == true)
    #expect(try Data(contentsOf: clip) == old)
  }

  /// A scan keeps one copy of a duplicate, so the loaded clips do not name every recording.
  @Test func recordingsThatAreNotLoadedAreNotReplacedEither() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let source = root.url.appendingPathComponent("source", isDirectory: true)
    let event = source.appendingPathComponent("SavedClips/2026-01-01_12-05-00", isDirectory: true)
    try FileManager.default.createDirectory(at: event, withIntermediateDirectories: true)
    let duplicate = root.url.appendingPathComponent("2026-01-01_12-00-00-front.mp4")
    let eventMovie = event.appendingPathComponent("event.mp4")
    for file in [duplicate, eventMovie] {
      try old.write(to: file)
      let controller = NativeExportController.forTests()
      controller.export(request: request(output: file, roots: [source], replaces: true))
      #expect(controller.currentJob?.isBlocked == true, "\(file.lastPathComponent)")
      #expect(try Data(contentsOf: file) == old)
    }

    let ordinary = root.url.appendingPathComponent("movie.mp4")
    try old.write(to: ordinary)
    #expect(ExportDestinationCheck.recordingConflict(for: request(output: ordinary, roots: [source], replaces: true)) == nil)
  }

  @Test func aStoppedExportNeverReplacesTheOldFile() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("movie.mp4")
    try old.write(to: output)
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "afterFirstFrame" { DispatchQueue.main.sync { controller.cancelExport() } }
    }
    controller.export(request: request(output: output, replaces: true))
    #expect(await waitForTerminalExport(controller))

    #expect(controller.currentJob?.phase == .cancelled)
    #expect(try Data(contentsOf: output) == old)
    let partial = try #require(controller.currentJob?.savedOutputURLs.first?.lastPathComponent)
    #expect(partial.hasPrefix("movie_partial_"))
    #expect(try names(in: root.url) == ["movie.mp4", partial])
  }

  // MARK: Keep the movie

  @Test func aFileThatArrivesDuringTheRenderDoesNotCostTheMovie() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("movie.mp4")
    let late = old
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "beforePublish" { try late.write(to: output) }
    }
    controller.export(request: request(output: output))
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed)
    #expect(job.failureReason?.contains("movie-2.mp4") == true)
    #expect(job.savedOutputURLs.map(\.lastPathComponent) == ["movie-2.mp4"])
    #expect(try Data(contentsOf: output) == old)
  }

  @Test func cleanupKeepsAFinishedMovieThatCouldNotBePublished() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let staging = try NativeMovieStaging(
      destination: root.url.appendingPathComponent("movie.mp4"), exclusiveRename: { _, _ in EPERM }
    )
    try Data("movie".utf8).write(to: staging.movieURL)
    #expect(throws: (any Error).self) { try staging.publish() }
    #expect(throws: (any Error).self) { try staging.publishUnderFreeName() }
    staging.cleanup()
    #expect(try Data(contentsOf: staging.movieURL) == Data("movie".utf8))
  }

  // MARK: Drives without exclusive rename

  @Test func driveWithoutExclusiveRenameStillPublishesWithoutReplacing() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("movie.mp4")
    for code in [ENOTSUP, EINVAL] {
      let staging = try NativeMovieStaging(destination: output, exclusiveRename: { _, _ in code })
      try Data("movie".utf8).write(to: staging.movieURL)
      try old.write(to: output)
      #expect(throws: (any Error).self) { try staging.publish() }
      #expect(try Data(contentsOf: output) == old)

      try FileManager.default.removeItem(at: output)
      try staging.publish()
      staging.cleanup()
      #expect(try Data(contentsOf: output) == Data("movie".utf8))
      #expect(try names(in: root.url) == ["movie.mp4"])
    }
  }

  @Test func aFailedMoveLeavesNoEmptyReservation() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let code = ExclusiveMove.move(
      from: root.url.appendingPathComponent("missing.mov"),
      to: root.url.appendingPathComponent("movie.mp4"),
      rename: { _, _ in ENOTSUP }
    )
    #expect(code == ENOENT)
    #expect(try names(in: root.url).isEmpty)
  }

  // MARK: Source access

  @Test func runningAndRefusedExportsReturnExactlyTheAccessTheyTook() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let refused = root.url.appendingPathComponent("refused", isDirectory: true)
    let active = Box<[URL]>([])
    let controller = NativeExportController(
      beginSourceAccess: { urls in
        let started = urls.filter { $0 != refused }
        active.value += started
        return started
      },
      endSourceAccess: { urls in
        for url in urls {
          if let index = active.value.firstIndex(of: url) {
            active.value.remove(at: index)
          } else {
            Issue.record("released access that was not held")
          }
        }
      }
    )
    controller.exportFaults.allowSoftwareEncoder = true
    let roots = [root.url, refused]
    let running = request(output: root.url.appendingPathComponent("one.mp4"), roots: roots)
    controller.export(request: running)
    // The save panel of a second export holds access before that export is refused.
    let second = request(output: root.url.appendingPathComponent("two.mp4"), roots: roots)
    controller.holdSourceAccess(for: second)
    #expect(active.value == [root.url, root.url])
    controller.export(request: second)
    #expect(active.value == [root.url])
    controller.export(request: running)
    #expect(active.value == [root.url], "the running export keeps its access")

    controller.cancelExport()
    #expect(await waitForTerminalExport(controller))
    #expect(active.value.isEmpty)

    controller.export(request: request(output: root.url.appendingPathComponent("three.mp4"), roots: roots))
    #expect(await waitForTerminalExport(controller))
    #expect(controller.currentJob?.phase == .completed)
    #expect(active.value.isEmpty)
  }

  private func index(_ folder: URL, date seconds: TimeInterval) -> ClipIndex {
    let date = Date(timeIntervalSince1970: seconds)
    let size = CGSize(width: 160, height: 120)
    return ClipIndex(
      sets: [ClipSet(
        timestamp: folder.lastPathComponent, date: date, duration: 1,
        files: [.front: folder.appendingPathComponent("synthetic.mp4")],
        cameraDurations: [.front: 1], naturalSizes: [.front: size]
      )],
      minDate: date, maxDate: date.addingTimeInterval(1), totalDuration: 1, camerasFound: [.front],
      layoutProfile: .mixedUnknown,
      duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0)
    )
  }

  private func settle() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
  }

  @Test func aScanThatFinishesBehindTheSavePanelChangesNeitherTheExportNorItsAccess() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let a = root.url.appendingPathComponent("a", isDirectory: true)
    let b = root.url.appendingPathComponent("b", isDirectory: true)
    for folder in [a, b] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("clip".utf8).write(to: folder.appendingPathComponent("synthetic.mp4"))
    }
    let suite = "TescamTests.publication.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let active = Box<[String: Int]>([:])
    let store = SourceStore(
      userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
      startSecurityScopedAccess: { active.value[$0.lastPathComponent, default: 0] += 1; return true },
      stopSecurityScopedAccess: { active.value[$0.lastPathComponent, default: 0] -= 1 }
    )
    let completions = Box<[(Result<ClipIndex, Error>) -> Void]>([])
    let state = AppState(sourceStore: store, scanRunner: { _, finish in completions.value.append(finish) })
    state.indexSources([a])
    completions.value[0](.success(index(a, date: 100)))
    await settle()
    state.exportPreset = .maxQualityH264
    state.exporter.exportFaults.allowSoftwareEncoder = true

    // One panel is cancelled, the other confirmed after the new source is loaded.
    let cancelled = try #require(state.prepareExport())
    let prepared = try #require(state.prepareExport())
    #expect(active.value["a"] == 3)
    state.exporter.releaseSourceAccess(for: cancelled)
    state.indexSources([b])
    completions.value[1](.success(index(b, date: 200)))
    await settle()
    #expect(state.clipSets.map(\.timestamp) == ["b"])
    #expect(active.value["a"] == 1, "the export still holds its own source")

    let output = root.url.appendingPathComponent("movie.mp4")
    state.startPreparedExport(prepared, at: output, inFolder: false)
    #expect(state.exporter.currentJob?.request.sets.map(\.timestamp) == ["a"])
    #expect(state.exporter.currentJob?.request.trimStartDate == Date(timeIntervalSince1970: 100))
    #expect(state.exporter.currentJob?.outputURL == output)
    #expect(await waitForTerminalExport(state.exporter))
    #expect(active.value["a"] == 0)
    #expect(active.value["b"] == 1)
    state.shutdownForTermination()
  }

  /// The app over the sources a and b, each loaded with `load`. Beside its clip each
  /// folder holds `other.mp4`, which was not indexed and does not look like a recording,
  /// so only the protection of the whole folder covers it.
  private struct TwoSources {
    let root: TemporaryDirectory
    let folders: [URL]
    let others: [URL]
    let suite: String
    let state: AppState
    let completions: Box<[(Result<ClipIndex, Error>) -> Void]>
  }

  private func twoSources() async throws -> TwoSources {
    let root = try TemporaryDirectory.make()
    let folders = ["a", "b"].map { root.url.appendingPathComponent($0, isDirectory: true) }
    let others = folders.map { $0.appendingPathComponent("SavedClips/other.mp4") }
    for (folder, other) in zip(folders, others) {
      try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
      try await makeVideo(
        at: folder.appendingPathComponent("synthetic.mp4"), duration: 1, size: CGSize(width: 160, height: 120), fill: 110
      )
      try old.write(to: other)
    }
    let suite = "TescamTests.publication.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let store = SourceStore(
      userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
      startSecurityScopedAccess: { _ in true }, stopSecurityScopedAccess: { _ in }
    )
    let completions = Box<[(Result<ClipIndex, Error>) -> Void]>([])
    let state = AppState(sourceStore: store, scanRunner: { _, finish in completions.value.append(finish) })
    state.exporter.exportFaults.allowSoftwareEncoder = true
    return TwoSources(root: root, folders: folders, others: others, suite: suite, state: state, completions: completions)
  }

  private func load(_ number: Int, in app: TwoSources) async throws {
    let folder = app.folders[number]
    app.state.indexSources([folder])
    let finish = try #require(app.completions.value.last)
    finish(.success(index(folder, date: 100 * Double(number + 1))))
    await settle()
    try #require(app.state.clipSets.map(\.timestamp) == [folder.lastPathComponent])
    app.state.exportPreset = .maxQualityH264
  }

  private func close(_ app: TwoSources) {
    app.state.shutdownForTermination()
    UserDefaults.standard.removePersistentDomain(forName: app.suite)
    try? app.root.remove()
  }

  @Test func aSourceLoadedBehindTheSavePanelIsProtectedAsAWhole() async throws {
    let app = try await twoSources()
    defer { close(app) }
    let state = app.state
    try await load(0, in: app)
    // Three panels are open while the scan of the second source finishes.
    let prepared = try (0..<3).map { _ in try #require(state.prepareExport()) }
    let describedRoots = prepared[0].evidenceSourceRoots
    #expect(describedRoots.map(\.lastPathComponent) == ["a"])
    try await load(1, in: app)

    for (request, other) in zip(prepared, app.others) {
      state.startPreparedExport(request, at: other, inFolder: false)
      #expect(state.exporter.currentJob?.isBlocked == true, "\(other.path)")
      // Without the protection an export runs here: let it end before the next one.
      #expect(await waitForTerminalExport(state.exporter))
      #expect(try Data(contentsOf: other) == old)
    }

    // An ordinary file is still replaced, and the export describes its own source.
    let movie = app.root.url.appendingPathComponent("movie.mp4")
    try old.write(to: movie)
    state.startPreparedExport(prepared[2], at: movie, inFolder: false)
    #expect(await waitForTerminalExport(state.exporter))
    let job = try #require(state.exporter.currentJob)
    #expect(job.phase == .completed)
    #expect(job.request.sets.map(\.timestamp) == ["a"])
    #expect(job.request.evidenceSourceRoots == describedRoots)
    #expect(try Data(contentsOf: movie) != old)
  }

  /// A partial movie is renamed, and a failed export repeated, with the request made
  /// before; the source may be another one by then.
  @Test func aSourceLoadedAfterAnExportIsProtectedFromItsNewNameAndItsRetry() async throws {
    let app = try await twoSources()
    defer { close(app) }
    let state = app.state
    try await load(0, in: app)
    let movie = app.root.url.appendingPathComponent("movie.mp4")
    state.startPreparedExport(try #require(state.prepareExport()), at: movie, inFolder: false)
    #expect(await waitForTerminalExport(state.exporter))
    let saved = try #require(state.exporter.currentJob)
    #expect(saved.phase == .completed)

    // The file to replace lies in a folder that is not loaded yet.
    state.exporter.exportFaults.driveFullAfterFrames = 5
    state.startPreparedExport(try #require(state.prepareExport()), at: app.others[1], inFolder: false)
    #expect(await waitForTerminalExport(state.exporter))
    let failed = try #require(state.exporter.currentJob)
    #expect(failed.canRetry)
    state.exporter.exportFaults.driveFullAfterFrames = nil

    try await load(1, in: app)
    state.exporter.retry(failed)
    #expect(state.exporter.currentJob?.isBlocked == true)
    #expect(await waitForTerminalExport(state.exporter))
    for other in app.others {
      #expect(throws: (any Error).self, "\(other.path)") { try state.exporter.movePartial(saved, to: other) }
      #expect(try Data(contentsOf: other) == old)
    }

    let renamed = app.root.url.appendingPathComponent("renamed.mp4")
    try old.write(to: renamed)
    try state.exporter.movePartial(saved, to: renamed)
    #expect(!FileManager.default.fileExists(atPath: movie.path))
    #expect(try Data(contentsOf: renamed) != old)
  }

  // MARK: Logs

  @Test func theInAppLogChangesOnlyOnTheMainThread() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let log = DebugLogSink()
    let changedElsewhere = AtomicFlag()
    let observer = log.$events.sink { _ in
      if !Thread.isMainThread { changedElsewhere.value = true }
    }
    defer { observer.cancel() }
    let controller = NativeExportController.forTests()
    controller.debugLog = log
    controller.export(request: request(output: root.url.appendingPathComponent("movie.mp4")))
    #expect(await waitForTerminalExport(controller))
    #expect(log.events.contains { $0.message.hasPrefix("layout cameras=") })
    #expect(!changedElsewhere.value)
  }
}
