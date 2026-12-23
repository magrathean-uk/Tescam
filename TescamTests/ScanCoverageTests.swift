import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// What the scan leaves out, and what the coverage list then says.
@MainActor
struct ScanCoverageTests {
  private func write(_ names: [String], in folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in names { try Data("clip".utf8).write(to: folder.appendingPathComponent(name)) }
  }

  /// Every clip is readable and lasts 60 s, except the ones whose name holds a key of
  /// `lengths`: they last that long, or cannot be read when the length is nil.
  private nonisolated static func probe(_ lengths: [String: Double?] = [:]) -> @Sendable (URL) -> ClipAssetProbe {
    { url in
      guard let entry = lengths.first(where: { url.path.contains($0.key) }) else {
        return ClipAssetProbe(duration: 60, naturalSize: CGSize(width: 1280, height: 960), frameRate: 36.027)
      }
      guard let length = entry.value else { return .unreadable }
      return ClipAssetProbe(duration: length, naturalSize: CGSize(width: 1280, height: 960), frameRate: 36.027)
    }
  }

  @Test func aFolderThatCannotBeReadIsNamedAndItsTimeIsNotCalledUnrecorded() throws {
    let root = try TemporaryDirectory.make()
    let locked = root.url.appendingPathComponent("locked", isDirectory: true)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
      try? root.remove()
    }
    try write(["2026-05-01_12-00-00-front.mp4", "2026-05-01_12-02-00-front.mp4"], in: root.url)
    try write(["2026-05-01_12-01-00-front.mp4"], in: locked)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

    let index = try ClipIndexer.index(inputURLs: [root.url], probe: Self.probe(), progress: { _ in })
    #expect(index.sets.count == 2)
    #expect(index.notes.unreadableItems.map(\.url.lastPathComponent) == ["locked"])
    #expect(index.notes.unreadableItems.allSatisfy { $0.isFolder })

    let report = CoverageReport.make(
      gapCount: 1, skippedSeconds: 60, incompleteSpanCount: 0, excludedCameraCount: 0, notes: index.notes
    )
    #expect(report.warningLine == "1 folder could not be read: locked · 1 clock jump · 1 min without clips")
  }

  @Test func aFolderInsideAnotherChosenFolderIsCountedOnce() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let inner = root.url.appendingPathComponent("SavedClips", isDirectory: true)
    let name = "2026-05-01_12-00-00-front.mp4"
    try write([name], in: inner)
    let clip = inner.appendingPathComponent(name)
    for inputs in [[root.url, inner], [inner, root.url], [clip, root.url]] {
      for policy in DuplicateClipPolicy.allCases {
        let index = try ClipIndexer.index(
          inputURLs: inputs, duplicatePolicy: policy, probe: Self.probe(), progress: { _ in }
        )
        #expect(index.sets.count == 1)
        #expect(index.duplicateSummary.duplicateFileCount == 0)
        #expect(index.duplicateSummary.duplicateTimestampCount == 0)
      }
    }
  }

  @Test func onlyRealOverlapsAreReportedAsRecordedTwice() {
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    func clip(_ offset: Double, _ length: Double) -> ClipSet {
      ClipSet(timestamp: "\(offset)", date: start.addingTimeInterval(offset), duration: length, files: [:])
    }
    #expect(ClipIndexer.overlapSeconds(in: (0..<60).map { clip(Double($0) * 60, 60.03) }) == 0)
    #expect(abs(ClipIndexer.overlapSeconds(in: [clip(0, 60), clip(40, 60), clip(100, 60)]) - 20) < 0.001)
    // A short clip inside a long one, then one that starts when the long one ends.
    #expect(abs(ClipIndexer.overlapSeconds(in: [clip(0, 100), clip(10, 10), clip(100, 10)]) - 10) < 0.001)
  }

  @Test func damagedAndShortCamerasCountAsIncomplete() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write([
      "2026-05-01_12-00-00-front.mp4", "2026-05-01_12-00-00-back.mp4",
      "2026-05-01_12-01-00-front.mp4", "2026-05-01_12-01-00-back.mp4"
    ], in: root.url)
    let index = try ClipIndexer.index(
      inputURLs: [root.url],
      probe: Self.probe(["12-00-00-back": nil, "12-01-00-back": 20]),
      progress: { _ in }
    )

    let suite = "TescamTests.coverage.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    let state = AppState(sourceStore: store, scanRunner: { _, _, _, finish in finish(.success(index)) })
    state.indexSources([root.url])
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    defer { state.shutdownForTermination() }

    #expect(state.selectionSummary.partialSetCount == 0)
    #expect(state.selectionSummary.unreadableClipCount == 1)
    #expect(state.selectionSummary.endedEarlyCount == 1)
    let report = CoverageReport.make(
      gapCount: 0, incompleteSpanCount: 0, unreadableClipCount: 1, endedEarlyCount: 1, excludedCameraCount: 0
    )
    #expect(report.warningLine == "1 clip could not be read · 1 camera ended early")

    // Within the first 15 seconds of the second minute the short camera is still recording.
    #expect(state.applyTrimEdit(startSeconds: 60, endSeconds: 75))
    #expect(state.selectionSummary.unreadableClipCount == 0)
    #expect(state.selectionSummary.endedEarlyCount == 0)
  }
}
