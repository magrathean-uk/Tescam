import Foundation
import Testing
@testable import Tescam

/// #16: the compressed timeline hides unrecorded clock time, so each join is
/// derived from covered source intervals and reported with the skipped duration
/// and the adjacent times; recorded duration and clock span stay distinct.
struct ClockJumpTests {
  private static func date(_ iso: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: iso)!
  }

  private let base = ClockJumpTests.date("2026-06-01T10:00:00Z")
  private let utc = TimeZone(secondsFromGMT: 0)!

  private func clip(_ id: String, at offset: Double, length: Double, from origin: Date? = nil) -> ClipSet {
    ClipSet(timestamp: id, date: (origin ?? base).addingTimeInterval(offset), duration: length, files: [:])
  }

  private var demoSets: [ClipSet] {
    [clip("a", at: 0, length: 10), clip("b", at: 60, length: 10), clip("c", at: 120, length: 10)]
  }

  @Test func demoClipsShowThirtyRecordedOneThirtyClockSpanAndTwoFiftySecondJumps() {
    let coverage = ClockCoverage(sets: demoSets)

    #expect(coverage.recordedSeconds == 30)
    #expect(coverage.clockSpanSeconds == 130)
    #expect(coverage.jumps.count == 2)
    #expect(coverage.jumps.map(\.skippedSeconds) == [50, 50])
    #expect(coverage.jumps.map(\.timelineSeconds) == [10, 20])
    #expect(coverage.jumps[0].lastCoveredDate == base.addingTimeInterval(10))
    #expect(coverage.jumps[0].nextStartDate == base.addingTimeInterval(60))
    #expect(coverage.jumps[1].lastCoveredDate == base.addingTimeInterval(70))
    #expect(coverage.jumps[1].nextStartDate == base.addingTimeInterval(120))
    #expect(coverage.skippedSeconds == 100)
  }

  @Test func coverageLineDistinguishesRecordedFromClockSpan() {
    let line = ClockText.coverageLine(ClockCoverage(sets: demoSets))
    #expect(line == "30 s recorded · 2 min 10 s clock span · 2 clock jumps (1 min 40 s skipped)")
  }

  @Test func jumpLabelNamesSkippedTimeAndAdjacentTimes() {
    let jump = ClockCoverage(sets: demoSets).jumps[0]
    #expect(ClockText.jumpLabel(jump, timeZone: utc) == "Skips 50 s: 10:00:10 → 10:01:00")
  }

  @Test func overlapsAndAdjacentClipsProduceNoJumps() {
    let overlapping = [clip("a", at: 0, length: 60), clip("b", at: 40, length: 60)]
    let adjacent = [clip("a", at: 0, length: 10), clip("b", at: 10, length: 10), clip("c", at: 20, length: 10)]

    #expect(ClockCoverage(sets: overlapping).jumps.isEmpty)
    #expect(ClockCoverage(sets: adjacent).jumps.isEmpty)
    #expect(ClockCoverage(sets: adjacent).clockSpanSeconds == 30)
    #expect(ClockText.coverageLine(ClockCoverage(sets: adjacent)) == "30 s recorded")
  }

  @Test func aClipInsideALongerOnesCoverageDoesNotInventAJump() {
    // B sits inside A. The only real skip is A's end (100) to C's start (120);
    // comparing C with its neighbour B (ends at 20) would invent an 100 s one.
    let sets = [clip("a", at: 0, length: 100), clip("b", at: 10, length: 10), clip("c", at: 120, length: 10)]
    let coverage = ClockCoverage(sets: sets)

    #expect(coverage.jumps.count == 1)
    #expect(coverage.jumps[0].skippedSeconds == 20)
    #expect(coverage.jumps[0].lastCoveredDate == base.addingTimeInterval(100))
  }

  @Test func unsortedInputGivesTheSameJumps() {
    let sets = [demoSets[2], demoSets[0], demoSets[1]]
    #expect(ClockCoverage(sets: sets) == ClockCoverage(sets: demoSets))
  }

  @Test func healthSummaryCountsJumpsNotNeighbourDifferences() {
    let overlapping = [clip("a", at: 0, length: 100), clip("b", at: 10, length: 10), clip("c", at: 100, length: 10)]
    let summary = TelemetryProcessor.buildHealthSummary(from: overlapping, layoutProfile: .hw4SixCam)
    #expect(summary.gapCount == 0)

    let demo = TelemetryProcessor.buildHealthSummary(from: demoSets, layoutProfile: .hw4SixCam)
    #expect(demo.gapCount == 2)
    #expect(demo.recordedSeconds == 30)
    #expect(demo.clockSpanSeconds == 130)
  }

  @Test func jumpsInsideASelectionExcludeTheEdges() {
    var store = TimelineStore()
    store.load(sets: demoSets)
    func jumps(_ start: Double, _ end: Double) -> [ClockJump] {
      ClockJump.all(in: ResolvedClipInterval.resolve(store.selectedIntervals(startSeconds: start, endSeconds: end), sets: demoSets))
    }
    #expect(jumps(0, 30) == store.clockCoverage.jumps)
    #expect(jumps(0, 10).isEmpty)   // ends at the join
    #expect(jumps(10, 20).isEmpty)  // starts at one, ends at the next
    #expect(jumps(5, 15) == [store.clockCoverage.jumps[0]])
  }

  @Test func timelineStoreExposesTheJumpsForTheDemoClips() {
    var store = TimelineStore()
    store.load(sets: demoSets)
    #expect(store.totalDuration == 30)
    #expect(store.clockCoverage.jumps.count == 2)
  }

  @Test @MainActor func demoTimelineReportsThroughAppState() {
    let state = AppState()
    state.loadDemoTimeline()
    // The demo starts at "now", so allow for Date's sub-microsecond rounding.
    #expect(abs(state.clockCoverage.recordedSeconds - 30) < 0.001)
    #expect(abs(state.clockCoverage.clockSpanSeconds - 130) < 0.001)
    #expect(state.clockCoverage.jumps.count == 2)
    #expect(state.clockCoverage.jumps.allSatisfy { abs($0.skippedSeconds - 50) < 0.001 })
    #expect(state.clockCoverageLine.contains("30 s recorded"))
    #expect(state.clockCoverageLine.contains("2 min 10 s clock span"))
  }

  // MARK: Midnight and clock changes

  @Test func selectionOverMidnightShowsDatesAndElapsedFootage() {
    let midnight = Self.date("2026-12-23T23:59:50Z")
    let sets = [
      clip("a", at: 0, length: 10, from: midnight),
      clip("b", at: 70, length: 10, from: midnight)
    ]
    let coverage = ClockCoverage(sets: sets)
    let line = ClockText.selectionLine(
      start: midnight,
      end: midnight.addingTimeInterval(80),
      footageSeconds: 20,
      jumpsInside: coverage.jumps,
      timeZone: utc
    )
    #expect(line == "2026-12-23 23:59:50 → 2026-12-24 00:01:10 · 20 s of footage · 1 clock jump (1 min skipped)")
  }

  @Test func midnightIsDecidedInTheIndexedZoneNotTheDeviceZone() {
    // 21:30Z to 22:30Z crosses midnight in UTC+2 (23:30 to 00:30), not in UTC.
    let start = Self.date("2026-12-23T21:30:00Z")
    let end = Self.date("2026-12-23T22:30:00Z")
    let plusTwo = TimeZone(secondsFromGMT: 2 * 3600)!
    #expect(!ClockText.spansDays(start, end, timeZone: utc))
    #expect(ClockText.spansDays(start, end, timeZone: plusTwo))
  }

  @Test func clockChangeIsNamedAndTheFootageLengthStaysTheElapsedTime() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    // 01:59:50 EST, ten seconds before the spring-forward change.
    let before = Self.date("2026-03-08T06:59:50Z")
    let sets = [clip("a", at: 0, length: 10, from: before), clip("b", at: 10, length: 10, from: before)]
    let coverage = ClockCoverage(sets: sets)
    #expect(coverage.jumps.isEmpty)   // adjacent in real time, though the wall clock jumps an hour

    let line = ClockText.selectionLine(
      start: before, end: before.addingTimeInterval(20), footageSeconds: 20, jumpsInside: [], timeZone: zone
    )
    #expect(line == "2026-03-08 01:59:50 → 2026-03-08 03:00:10 · 20 s of footage · clock change -05:00 → -04:00")
  }

  /// The footage was indexed in a zone that is not the one of this computer.
  @Test @MainActor func everyClockInTheAppUsesTheIndexedZone() async throws {
    let start = Self.date("2026-04-08T12:30:00Z")
    let zone = zoneUnlikeThisComputers(at: start)
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("synthetic.mp4")
    try Data("clip".utf8).write(to: clip)
    let set = ClipSet(timestamp: "a", date: start, duration: 60, files: [.front: clip])
    let index = ClipIndex(
      sets: [set], minDate: start, maxDate: set.endDate, totalDuration: 60, camerasFound: [.front], layoutProfile: .mixedUnknown,
      duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0),
      timeZone: zone
    )
    let suite = "TescamTests.zone.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    let state = AppState(sourceStore: store, scanRunner: { _, _, _, finish in finish(.success(index)) })
    defer { state.shutdownForTermination() }
    state.indexSources([root.url])
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

    #expect(state.indexTimeZone == zone)
    func clock(_ date: Date, _ zone: TimeZone) -> String {
      TelemetryClock.formatter("yyyy-MM-dd HH:mm:ss", timeZone: zone).string(from: date)
    }
    #expect(clock(start, zone) != clock(start, .current))
    // Over the preview, for the range and in the export, which engraves with this zone.
    #expect(state.overlayText == clock(start, zone))
    #expect(state.selectedRangeDescription == "\(clock(start, zone))  ->  \(clock(set.endDate, zone))")
    let request = try #require(state.prepareExport(previewOnly: false))
    state.exporter.releaseSourceAccess(for: request)
    #expect(try ExportPlan(request: request).evidenceTimeZone == zone)
  }

  @Test func coverageReportExplainsJumpsAsClockTimeNotRecorded() {
    let report = CoverageReport.make(gapCount: 2, skippedSeconds: 100, incompleteSpanCount: 0, excludedCameraCount: 0)
    #expect(report.warningLine == "2 clock jumps · 1 min 40 s not recorded")
  }

  @Test func durationWording() {
    #expect(ClockText.duration(0) == "0 s")
    #expect(ClockText.duration(59.6) == "1 min")
    #expect(ClockText.duration(130) == "2 min 10 s")
    #expect(ClockText.duration(3600) == "1 h")
    #expect(ClockText.duration(3900) == "1 h 05 min")
  }
}
