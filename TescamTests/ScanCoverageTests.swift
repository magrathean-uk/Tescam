import AVFoundation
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

    let index = try ClipIndexer.index(inputURLs: [root.url], probe: Self.probe())
    #expect(index.sets.count == 2)
    #expect(index.notes.unreadableItems.map(\.url.lastPathComponent) == ["locked"])
    #expect(index.notes.unreadableItems.allSatisfy { $0.isFolder })

    let report = CoverageReport.make(
      gapCount: 1, skippedSeconds: 60, incompleteSpanCount: 0, excludedCameraCount: 0, notes: index.notes
    )
    #expect(report.warningLine == "1 folder could not be read: locked · 1 clock jump · 1 min without clips")
  }

  /// The error of a scan that opens nothing, or nil when it opens something.
  private func failure(of source: URL) -> SourceFailure? {
    do {
      _ = try ClipIndexer.index(inputURLs: [source], probe: Self.probe())
      return nil
    } catch {
      return SourceFailure(error)
    }
  }

  @Test func aSourceWithoutUsableClipsSaysWhetherSomethingCouldNotBeRead() throws {
    let root = try TemporaryDirectory.make()
    let source = root.url.appendingPathComponent("drive", isDirectory: true)
    let locked = source.appendingPathComponent("locked", isDirectory: true)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
      try? root.remove()
    }
    try write(["notes.txt"], in: source)
    #expect(failure(of: source) == .noRecordings)

    try write(["2026-05-01_12-01-00-front.mp4"], in: locked)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
    guard case .noReadableRecordings(let unreadable) = failure(of: source) else {
      Issue.record("a folder that could not be read was not reported")
      return
    }
    #expect(unreadable.map(\.url.lastPathComponent) == ["locked"])
    #expect(unreadable.allSatisfy { $0.isFolder })

    // With encrypted clips the message is about those, and still says that others may exist.
    let encrypted = source.appendingPathComponent("EncryptedClips", isDirectory: true)
    try write(["2026-05-01_12-02-00-front.mp4"], in: encrypted)
    #expect(failure(of: source) == .onlyEncryptedClips(count: 1, isPartial: true))
    #expect(failure(of: encrypted) == .onlyEncryptedClips(count: 1, isPartial: false))
  }

  @Test func aNameIsAClipARejectedOneOrNoRecording() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clips = ["2026-05-01_12-00-00-front.mp4", "2026-05-01_12-00-00-LEFT_Repeater.MOV"]
    let rejected = [
      "2026-13-01_12-00-00-front.mp4",     // no such month
      "2026-05-01_12-01-00-cabin.mp4",     // a camera this app does not know
      "2026-05-01_12-01-00-Front-Bumper.Mp4"
    ]
    let others = ["holiday.mp4", "2026-05-01_12-02-00.mp4", "2026-05-01_12-02-00-front.mp4.part", "2026-05-01_12-02-00-frönt.mp4"]
    try write(clips + rejected + others, in: root.url)
    // A second copy of the first clip.
    try write([clips[0]], in: root.url.appendingPathComponent("copy", isDirectory: true))

    let index = try ClipIndexer.index(inputURLs: [root.url], probe: Self.probe())
    #expect(index.sets.map(\.timestamp) == ["2026-05-01_12-00-00"])
    #expect(index.sets.first?.files.mapValues(\.lastPathComponent) == [.front: clips[0], .left_repeater: clips[1]])
    #expect(index.camerasFound == [.front, .left_repeater])
    #expect(index.notes.rejectedNameCount == rejected.count)
    #expect(index.duplicateSummary.duplicateFileCount == 1)
    // The names an export must not take include the rejected ones.
    #expect((clips + rejected).allSatisfy(ClipIndexer.isRecordingName))
    #expect(!others.contains(where: ClipIndexer.isRecordingName))
  }

  @Test func aFolderInsideAnotherChosenFolderIsCountedOnce() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let inner = root.url.appendingPathComponent("SavedClips", isDirectory: true)
    let name = "2026-05-01_12-00-00-front.mp4"
    try write([name], in: inner)
    let clip = inner.appendingPathComponent(name)
    for inputs in [[root.url, inner], [inner, root.url], [clip, root.url]] {
      let index = try ClipIndexer.index(inputURLs: inputs, probe: Self.probe())
      #expect(index.sets.count == 1)
      #expect(index.duplicateSummary.duplicateFileCount == 0)
      #expect(index.duplicateSummary.duplicateTimestampCount == 0)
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

  @Test func aDeclaredLengthAboveTenMinutesIsNotBelieved() {
    let size = CGSize(width: 1920, height: 1080)
    func probe(_ seconds: Double, size: CGSize?) -> ClipAssetProbe {
      ClipLengthRule.probe(declaredSeconds: seconds, naturalSize: size, frameRate: 30)
    }
    #expect(ClipLengthRule.maxClipSeconds == 600)
    // Sound that goes on after the pictures does not make a clip damaged.
    func withSound(_ pictures: Double) -> ClipAssetProbe {
      ClipLengthRule.probe(declaredSeconds: 700, videoSeconds: pictures, naturalSize: size, frameRate: 30)
    }
    #expect(withSound(60).hasUsableLength && withSound(60).duration == 60)
    #expect(!withSound(700).hasUsableLength && withSound(700).duration == 60)
    let longest = probe(600, size: size)
    #expect(longest.hasUsableLength)
    #expect(longest.duration == 600)
    #expect(longest.frameRate == 30)
    for seconds in [600.001, 10_800] {
      let tooLong = probe(seconds, size: size)
      // Only the length: the pictures are shown, and their size and rate count.
      #expect(tooLong.isReadable && !tooLong.isLengthKnown && !tooLong.hasUsableLength)
      #expect(tooLong.duration == 60)
      #expect(tooLong.naturalSize == size)
      #expect(tooLong.frameRate == 30)
      // Also without a video track the declared length is not taken over.
      #expect(probe(seconds, size: nil).duration == 60)
    }
    #expect(probe(.nan, size: size).duration == 60)
    #expect(!probe(.nan, size: size).isReadable)
    #expect(probe(20, size: nil).duration == 20)
    #expect(!probe(20, size: nil).isReadable)
  }

  /// A real movie of two pictures that declares three hours, alone in its set, so
  /// that no readable camera can hide its length.
  @Test func aClipThatDeclaresThreeHoursDoesNotStretchTheTimeline() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("2026-05-01_12-00-00-front.mov")
    try writeMovie(at: clip, lastingSeconds: 10_800)

    let index = try await Task.detached { [source = root.url] in
      try ClipIndexer.index(inputURLs: [source])
    }.value
    let set = try #require(index.sets.first)
    #expect(set.unreadableCameras.isEmpty, "its pictures are still shown")
    #expect(set.naturalSizes[.front] == CGSize(width: 160, height: 120))
    #expect(set.duration == 60 && set.cameraDurations[.front] == 60)
    #expect(index.totalDuration == 60)
  }

  /// A small movie whose last picture stays until `lastingSeconds`.
  private func writeMovie(at url: URL, lastingSeconds: Int64) throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    try #require(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for second in 0..<2 {
      while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
      var created: CVPixelBuffer?
      CVPixelBufferCreate(kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, nil, &created)
      let buffer = try #require(created)
      CVPixelBufferLockBaseAddress(buffer, [])
      memset(CVPixelBufferGetBaseAddress(buffer), 120, CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      try #require(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(second), timescale: 1)))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: lastingSeconds, timescale: 1))
    let group = DispatchGroup()
    group.enter()
    writer.finishWriting { group.leave() }
    group.wait()
    try #require(writer.status == .completed)
  }

  @Test func theLargerOfTwoEquallyLongCopiesIsUsed() {
    func copy(_ path: String, _ duration: Double, readable: Bool = true) -> (url: URL, probe: ClipAssetProbe) {
      let probe = ClipAssetProbe(
        duration: duration, naturalSize: CGSize(width: 1280, height: 960), frameRate: 36.027, isReadable: readable
      )
      return (URL(fileURLWithPath: path), probe)
    }
    var asked: [String] = []
    func chosen(_ copies: [(url: URL, probe: ClipAssetProbe)], sizes: [String: Int]) -> Int {
      asked = []
      return ClipCopyRule.preferredIndex(of: copies) { url in
        asked.append(url.path)
        return sizes[url.path] ?? 0
      }
    }
    #expect(chosen([copy("/a", 60), copy("/b", 59.98)], sizes: ["/a": 100, "/b": 200]) == 1)
    #expect(chosen([copy("/b", 60), copy("/a", 60)], sizes: ["/a": 100, "/b": 100]) == 1)
    // A size that cannot be read counts as 0.
    #expect(chosen([copy("/a", 60), copy("/b", 60)], sizes: ["/b": 1]) == 1)
    #expect(chosen([copy("/a", 60, readable: false), copy("/b", 60, readable: false)], sizes: ["/b": 1]) == 1)
    // Readability and length come first, and one candidate needs no size.
    #expect(chosen([copy("/a", 60, readable: false), copy("/b", 60)], sizes: ["/a": 200]) == 1)
    #expect(asked.isEmpty)
    #expect(chosen([copy("/a", 20), copy("/b", 60)], sizes: ["/a": 200]) == 1)
    #expect(asked.isEmpty)
  }

  @Test func theSizeOfACopyIsReadFromItsFile() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let name = "2026-05-01_12-00-00-front.mp4"
    try write([name], in: root.url.appendingPathComponent("a"))
    try write([name], in: root.url.appendingPathComponent("b"))
    try Data("a longer copy".utf8).write(to: root.url.appendingPathComponent("b/\(name)"))
    let index = try ClipIndexer.index(inputURLs: [root.url], probe: Self.probe())
    #expect(index.sets.first?.files[.front]?.deletingLastPathComponent().lastPathComponent == "b")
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
      probe: Self.probe(["12-00-00-back": nil, "12-01-00-back": 20])
    )

    let suite = "TescamTests.coverage.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    let state = AppState(sourceStore: store, scanRunner: { _, finish in finish(.success(index)) })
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
