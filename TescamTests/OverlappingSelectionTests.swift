import Foundation
import AVFoundation
import CoreVideo
import Testing
@testable import Tescam

/// Selections carry clip identities and local in/out (#15), so recordings that
/// overlap in wall-clock time stay distinct from selection through rendering
/// and evidence.
@MainActor
struct OverlappingSelectionTests {
  private let anchor = Date(timeIntervalSince1970: 1_775_650_200)

  /// A: 60 s at t0. B: 60 s starting 40 s later, so the two overlap by 20 s.
  private func overlappingSets() -> [ClipSet] {
    [
      ClipSet(timestamp: "a", date: anchor, duration: 60, files: [:]),
      ClipSet(timestamp: "b", date: anchor.addingTimeInterval(40), duration: 60, files: [:])
    ]
  }

  private func loadedStore(_ sets: [ClipSet], start: Double, end: Double) -> TimelineStore {
    var store = TimelineStore()
    store.load(sets: sets)
    store.setTrimRange(startSeconds: start, endSeconds: end)
    return store
  }

  // MARK: Selection

  @Test func tenSecondsInTheSecondOverlappingClipSelectOnlyThatClip() {
    // Displayed order is A (0..60) then B (60..120).
    let store = loadedStore(overlappingSets(), start: 60, end: 70)
    #expect(store.selectedIntervals == [
      SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 10, timelineStart: 60)
    ])
    #expect(store.selectedSetsForExport.map(\.id) == ["b"])
    #expect(store.trimStartDate == anchor.addingTimeInterval(40))
    #expect(store.trimEndDate == anchor.addingTimeInterval(50))
  }

  @Test func selectionCrossingTheOverlapKeepsEachPassageOnceInDisplayedOrder() {
    let store = loadedStore(overlappingSets(), start: 50, end: 70)
    #expect(store.selectedIntervals == [
      SelectedClipInterval(clipID: "a", localStart: 50, localEnd: 60, timelineStart: 50),
      SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 10, timelineStart: 60)
    ])
    #expect(SelectedClipInterval.totalDuration(store.selectedIntervals) == 20)
    #expect(store.selectedSetsForExport.map(\.id) == ["a", "b"])
    // Clock bounds come from the intervals: the earliest recorded start (B's
    // first second, 40 s after A began) and the latest recorded end (A's end).
    #expect(store.trimStartDate == anchor.addingTimeInterval(40))
    #expect(store.trimEndDate == anchor.addingTimeInterval(60))
  }

  @Test func boundariesDoNotPullInNeighbouringClips() {
    let sets = overlappingSets()
    let endsAtBoundary = loadedStore(sets, start: 20, end: 60)
    #expect(endsAtBoundary.selectedSetsForExport.map(\.id) == ["a"])
    #expect(endsAtBoundary.trimEndDate == anchor.addingTimeInterval(60))
    let startsAtBoundary = loadedStore(sets, start: 60, end: 120)
    #expect(startsAtBoundary.selectedSetsForExport.map(\.id) == ["b"])
    #expect(startsAtBoundary.trimStartDate == anchor.addingTimeInterval(40))
    #expect(startsAtBoundary.trimEndDate == anchor.addingTimeInterval(100))
  }

  @Test func gapsBetweenRecordingsAreNotSelected() {
    let sets = [
      ClipSet(timestamp: "a", date: anchor, duration: 50, files: [:]),
      ClipSet(timestamp: "b", date: anchor.addingTimeInterval(80), duration: 60, files: [:])
    ]
    let store = loadedStore(sets, start: 40, end: 70)
    #expect(store.selectedIntervals == [
      SelectedClipInterval(clipID: "a", localStart: 40, localEnd: 50, timelineStart: 40),
      SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 20, timelineStart: 50)
    ])
    #expect(store.trimStartDate == anchor.addingTimeInterval(40))
    #expect(store.trimEndDate == anchor.addingTimeInterval(100))
  }

  @Test func duplicateKeepAllClipsStayDistinctByIdentity() {
    let sets = [
      ClipSet(id: "x", timestamp: "x", date: anchor, duration: 30, files: [:]),
      ClipSet(id: "x__dup2", timestamp: "x", date: anchor, duration: 30, files: [:])
    ]
    let store = loadedStore(sets, start: 30, end: 40)
    #expect(store.selectedSetsForExport.map(\.id) == ["x__dup2"])
    #expect(store.selectedIntervals.first?.localStart == 0)
    #expect(store.selectedIntervals.first?.localEnd == 10)
  }

  @Test func fullRangeSelectsEveryClipInOrder() {
    var store = loadedStore(overlappingSets(), start: 10, end: 20)
    let first = ClipSet(timestamp: "a", date: anchor, duration: 60, files: [:])
    for offset in [40.0, 60, 600] {
      let second = ClipSet(timestamp: "b", date: anchor.addingTimeInterval(offset), duration: 60, files: [:])
      store.load(sets: [second, first])
      #expect(store.selectedSetsForExport.map(\.id) == ["a", "b"])
      #expect(store.trimStartSeconds == 0 && store.trimEndSeconds == 120)
      #expect(store.trimStartDate == anchor && store.trimEndDate == anchor.addingTimeInterval(offset + 60))
      #expect(SelectedClipInterval.totalDuration(store.selectedIntervals) == 120)
      store.setTrimRange(startSeconds: 10, endSeconds: 20)
    }
    let repeated = ClipSet(timestamp: "a", date: anchor, duration: 30, files: [:])
    store.load(sets: [first, repeated])
    #expect(store.selectedIntervals.map(\.localEnd) == [60, 30])
    #expect(store.selectedSetsForExport == [first, first])
    store.load(sets: [])
    #expect(store.selectedIntervals.isEmpty && store.trimEndSeconds == 0)
  }

  @Test func resolvingDropsUnknownClipsAndClampsToTheClip() {
    let sets = overlappingSets()
    let resolved = ResolvedClipInterval.resolve([
      SelectedClipInterval(clipID: "missing", localStart: 0, localEnd: 5),
      SelectedClipInterval(clipID: "a", localStart: -3, localEnd: 90),
      SelectedClipInterval(clipID: "b", localStart: 5, localEnd: 5)
    ], sets: sets)
    #expect(resolved.count == 1)
    #expect(resolved[0].localStart == 0)
    #expect(resolved[0].localEnd == 60)
  }

  @Test func datesOnlyRequestsStillDeriveIntervalsLikeBefore() {
    let sets = [
      ClipSet(timestamp: "a", date: anchor, duration: 60, files: [:]),
      ClipSet(timestamp: "b", date: anchor.addingTimeInterval(60), duration: 60, files: [:])
    ]
    let derived = SelectedClipInterval.derived(
      from: sets, trimStartDate: anchor.addingTimeInterval(50), trimEndDate: anchor.addingTimeInterval(70)
    )
    #expect(derived == [
      SelectedClipInterval(clipID: "a", localStart: 50, localEnd: 60),
      SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 10)
    ])
  }

  // MARK: Request and plan

  private func request(for store: TimelineStore, sets: [ClipSet]) -> ExportRequest {
    let intervals = store.selectedIntervals
    let selected = store.sets(for: intervals)
    return ExportRequest(
      sets: selected,
      outputURL: URL(fileURLWithPath: "/tmp/never-written.mp4"),
      preset: .maxQualityH264,
      enabledCameras: [.front],
      trimStartSeconds: store.trimStartSeconds,
      trimEndSeconds: store.trimEndSeconds,
      trimStartDate: store.trimStartDate,
      trimEndDate: store.trimEndDate,
      intervals: intervals,
      selectedRangeText: "synthetic",
      partialClipCount: 0
    )
  }

  @Test func selectionDurationAndPlanAgreeForOverlappingClips() throws {
    let sets = overlappingSets().map { set -> ClipSet in
      var copy = set
      copy.files = [.front: URL(fileURLWithPath: "/tmp/\(set.id).mov")]
      copy.naturalSizes = [.front: CGSize(width: 160, height: 120)]
      return copy
    }
    let inSecond = try ExportPlan(request: request(for: loadedStore(sets, start: 60, end: 70), sets: sets))
    #expect(abs(inSecond.renderDuration - 10) < 1e-9)
    #expect(abs(inSecond.totalDuration - 10) < 1e-9)
    #expect(inSecond.resolvedIntervals.map(\.set.id) == ["b"])

    let crossing = try ExportPlan(request: request(for: loadedStore(sets, start: 50, end: 70), sets: sets))
    #expect(abs(crossing.renderDuration - 20) < 1e-9)
    #expect(abs(crossing.totalDuration - 20) < 1e-9)
    #expect(crossing.resolvedIntervals.map(\.set.id) == ["a", "b"])
    #expect(crossing.resolvedIntervals.map(\.localStart) == [50, 0])
  }

  @Test func evidenceInputCarriesTheSameIntervals() throws {
    let sets = overlappingSets().map { set -> ClipSet in
      var copy = set
      copy.files = [.front: URL(fileURLWithPath: "/tmp/\(set.id).mov")]
      copy.naturalSizes = [.front: CGSize(width: 160, height: 120)]
      return copy
    }
    let plan = try ExportPlan(request: request(for: loadedStore(sets, start: 50, end: 70), sets: sets))
    let input = plan.evidenceInput
    #expect(input.intervals.map(\.clipID) == ["a", "b"])
    #expect(input.sets.map(\.id) == ["a", "b"])
    // Earliest recorded start (B at +40) to latest recorded end (A at +60).
    #expect(input.trimStartDate == anchor.addingTimeInterval(40))
    #expect(input.trimEndDate == anchor.addingTimeInterval(60))
  }

  // MARK: Driven export

  /// Brightness at the centre of the front camera's tile in every output frame.
  /// The canvas centre is not the tile centre: the layout can reserve cells for
  /// cameras this export does not have.
  private func centreBrightnessPerFrame(of movie: URL, tile: CGRect) throws -> [Int] {
    let asset = AVURLAsset(url: movie)
    let track = try #require(BlockingLoad.value { try? await asset.loadTracks(withMediaType: .video).first })
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    #expect(reader.startReading())
    var values: [Int] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
      CVPixelBufferLockBaseAddress(pixels, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(pixels) else { continue }
      // Tile bounds use Core Graphics coordinates (origin at the lower left).
      let x = Int(tile.midX.rounded())
      let y = CVPixelBufferGetHeight(pixels) - Int(tile.midY.rounded())
      let offset = y * CVPixelBufferGetBytesPerRow(pixels) + x * 4
      let blue = Int(base.load(fromByteOffset: offset, as: UInt8.self))
      let green = Int(base.load(fromByteOffset: offset + 1, as: UInt8.self))
      let red = Int(base.load(fromByteOffset: offset + 2, as: UInt8.self))
      values.append((red + green + blue) / 3)
    }
    return values
  }

  /// A: 4 s, dark, at t0. B: 4 s, bright, starting 2 s later (2 s overlap).
  private func exportSelection(start: Double, end: Double) async throws -> (frames: [Int], log: String) {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let size = CGSize(width: 160, height: 120)
    var sets: [ClipSet] = []
    for (id, offset, fill) in [("a", 0.0, UInt8(40)), ("b", 2.0, UInt8(210))] {
      let url = root.url.appendingPathComponent("\(id)-front.mov")
      try await TestVideoCopies.write(at: url, duration: 4, size: size, fill: fill)
      sets.append(ClipSet(
        timestamp: id, date: anchor.addingTimeInterval(offset), duration: 4,
        files: [.front: url], cameraDurations: [.front: 4], naturalSizes: [.front: size]
      ))
    }
    let store = loadedStore(sets, start: start, end: end)
    let intervals = store.selectedIntervals
    let request = ExportRequest(
      sets: store.sets(for: intervals),
      outputURL: root.url.appendingPathComponent("out.mp4"),
      preset: .maxQualityH264,
      enabledCameras: [.front],
      trimStartSeconds: start,
      trimEndSeconds: end,
      trimStartDate: store.trimStartDate,
      trimEndDate: store.trimEndDate,
      intervals: intervals,
      selectedRangeText: "synthetic",
      partialClipCount: 0
    )
    let controller = NativeExportController.forTests()
    controller.export(request: request)
    _ = await waitForTerminalExport(controller)
    #expect(controller.currentJob?.phase == .completed)
    let plan = try ExportPlan(request: request)
    let tile = try #require(plan.boundsByCamera[.front])
    return (try centreBrightnessPerFrame(of: request.outputURL, tile: tile), controller.log)
  }

  @Test func exportOfPassageInSecondOverlappingClipShowsOnlyThatPassage() async throws {
    // Displayed order: A 0..4, B 4..8. One second at the start of B.
    let result = try await exportSelection(start: 4, end: 5)
    let fps = ExportFrameRate.defaultFPS
    #expect(abs(Double(result.frames.count) - fps) <= 1, "one second within one frame")
    #expect(result.frames.allSatisfy { $0 > 150 }, "every frame comes from the bright clip B, none from A")
  }

  @Test func exportCrossingTheOverlapRendersEachPassageOnceInOrder() async throws {
    // A's last second, then B's first second: dark then bright, nothing repeated.
    let result = try await exportSelection(start: 3, end: 5)
    let fps = ExportFrameRate.defaultFPS
    #expect(abs(Double(result.frames.count) - 2 * fps) <= 1.5)
    let split = result.frames.firstIndex { $0 > 150 } ?? result.frames.count
    #expect(abs(Double(split) - fps) <= 1.5, "dark second then bright second")
    #expect(result.frames[..<split].allSatisfy { $0 < 100 })
    #expect(result.frames[split...].allSatisfy { $0 > 150 })
  }
}
