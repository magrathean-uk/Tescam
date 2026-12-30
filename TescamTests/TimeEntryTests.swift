import Foundation
import Testing
@testable import Tescam

/// The In and Out fields: what is typed is what is exported, as a position from the
/// start or as a recorded clock time.
@MainActor
@Suite(.serialized)
struct TimeEntryTests {
  private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar
  }()

  private func clock(day: Int = 10, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute, second: second))!
  }

  private func loaded(_ clips: [(start: Date, seconds: Double)]) -> AppState {
    let state = AppState()
    state.clipSets = clips.enumerated().map { index, clip in
      ClipSet(
        timestamp: "clip-\(index)", date: clip.start, duration: clip.seconds,
        files: [.front: URL(fileURLWithPath: "/tmp/tescam-time-entry-\(index)-front.mp4")]
      )
    }
    state.camerasDetected = [.front]
    state.rebuildTimelineForTesting()
    return state
  }

  /// 14:30:00 to 14:32:00, then 14:40:10 to 14:42:10.
  private func afternoon() -> AppState {
    loaded([(clock(14, 30), 120), (clock(14, 40, 10), 120)])
  }

  /// Exports without a save panel. The clip files do not exist, so nothing is rendered.
  private func exported(_ state: AppState) -> ExportRequest? {
    setenv("TESCAM_UI_TEST_MODE", "source", 1)
    defer { unsetenv("TESCAM_UI_TEST_MODE") }
    state.exportRange()
    return state.exporter.currentJob?.request
  }

  // MARK: Export while a time is being typed

  @Test func anExportUsesTheTimeThatIsStillBeingTyped() throws {
    let state = afternoon()
    state.moveTimeEntry(to: .end)
    state.timeEntry.type("0:30", in: .end)
    let request = try #require(exported(state))
    #expect(request.trimStartSeconds == 0 && request.trimEndSeconds == 30)
    #expect(state.timeEntry.text(in: .end) == "00:00:30")
  }

  @Test func anExportStopsAtATimeThatIsRefused() {
    let state = afternoon()
    state.applyTrimEdit(startSeconds: 10, endSeconds: 60)
    state.moveTimeEntry(to: .end)
    state.timeEntry.type("0:05", in: .end)
    #expect(exported(state) == nil)
    #expect(state.trimEditMessage == TrimRejection.crossed.message)
    #expect(state.trimEndSeconds == 60)
    #expect(state.timeEntry.text(in: .end) == "0:05")
  }

  @Test func anUntouchedFieldKeepsTheExactRange() throws {
    let state = afternoon()
    state.updateTrimRange(startSeconds: 12.3456, endSeconds: 60.7891)
    state.moveTimeEntry(to: .start)
    let request = try #require(exported(state))
    #expect(request.trimStartSeconds == 12.3456 && request.trimEndSeconds == 60.7891)
  }

  // MARK: The cursor

  @Test func returnLeavesTheFieldOnlyWhenTheTimeIsAccepted() {
    let state = afternoon()
    state.moveTimeEntry(to: .start)
    state.timeEntry.type("0:20", in: .start)
    state.submitTypedTime(in: .start)
    #expect(state.timeEntry.activeField == nil)
    #expect(state.trimStartSeconds == 20)

    state.moveTimeEntry(to: .start)
    state.timeEntry.type("soon", in: .start)
    state.submitTypedTime(in: .start)
    #expect(state.timeEntry.activeField == .start)
    #expect(state.timeEntry.text(in: .start) == "soon")

    state.cancelTimeEntry()
    #expect(state.timeEntry.activeField == nil)
    #expect(state.timeEntry.text(in: .start) == "00:00:20")
    #expect(state.trimStartSeconds == 20 && state.trimEditMessage == nil)
  }

  @Test func leavingAFieldAppliesItAndARefusedOneShowsTheRangeAgain() {
    let state = afternoon()
    state.moveTimeEntry(to: .start)
    state.timeEntry.type("0:20", in: .start)
    state.moveTimeEntry(to: .end)
    #expect(state.trimStartSeconds == 20)
    state.timeEntry.type("99:00:00", in: .end)
    state.moveTimeEntry(to: nil)
    #expect(state.trimEndSeconds == 240)
    #expect(state.timeEntry.text(in: .end) == "00:04:00")
    #expect(state.trimEditMessage != nil)
  }

  @Test func anotherControlReplacesWhatWasTyped() {
    let state = afternoon()
    state.moveTimeEntry(to: .end)
    state.timeEntry.type("0:3", in: .end)
    state.updateTrimRange(startSeconds: 0, endSeconds: 90)
    #expect(state.timeEntry.text(in: .end) == "00:01:30")
    #expect(state.applyTypedTimes())
    #expect(state.trimEndSeconds == 90)
  }

  // MARK: Another recording

  /// Opens recordings in turn, each when `finish` is called with its number.
  private final class Openings {
    var completions: [(Result<ClipIndex, Error>) -> Void] = []
    @MainActor func finish(_ number: Int, _ result: Result<ClipIndex, Error>) async throws {
      try #require(completions.indices.contains(number))
      completions[number](result)
      await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }
  }

  /// Runs `body` with a state that scans nothing by itself and a clip file that exists.
  private func withOpenings(_ body: (AppState, Openings, URL) async throws -> Void) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("synthetic.mp4")
    try Data("clip".utf8).write(to: clip)
    let suite = "TescamTests.timeEntry.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    let openings = Openings()
    let state = AppState(sourceStore: store, scanRunner: { _, finish in openings.completions.append(finish) })
    defer { state.shutdownForTermination() }
    try await body(state, openings, clip)
  }

  private func index(_ clips: [(start: Date, seconds: Double)], file: URL, zone: TimeZone = .current) -> ClipIndex {
    let sets = clips.enumerated().map { number, clip in
      ClipSet(timestamp: "clip-\(number)", date: clip.start, duration: clip.seconds, files: [.front: file])
    }
    return ClipIndex(
      sets: sets, minDate: sets[0].date, maxDate: sets[sets.count - 1].endDate,
      totalDuration: clips.reduce(0) { $0 + $1.seconds }, camerasFound: [.front], layoutProfile: .mixedUnknown,
      duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0),
      timeZone: zone
    )
  }

  @Test(arguments: [TrimTimeEntry.Field.start, .end], [60.0, 90])
  func aNewRecordingForgetsWhatWasTypedForTheOldOne(field: TrimTimeEntry.Field, seconds: Double) async throws {
    try await withOpenings { state, openings, file in
      let folder = file.deletingLastPathComponent()
      state.indexSources([folder])
      try await openings.finish(0, .success(index([(clock(14, 30), 60)], file: file)))

      state.indexSources([folder])
      state.moveTimeEntry(to: field)
      state.timeEntry.type("0:20", in: field)
      try await openings.finish(1, .success(index([(clock(16, 0), seconds)], file: file)))

      #expect(state.minDate == clock(16, 0))
      #expect(state.timeEntry.activeField == nil)
      #expect(state.timeEntry.typedText(in: field) == nil)
      #expect(state.timeEntry.text(in: .start) == "00:00:00")
      #expect(state.timeEntry.text(in: .end) == formatPreciseHMS(seconds))
      #expect(state.applyTypedTimes())
      #expect(state.trimStartSeconds == 0 && state.trimEndSeconds == seconds)
    }
  }

  @Test func aFailedScanAndAnUnchangedRangeKeepWhatWasTyped() async throws {
    try await withOpenings { state, openings, file in
      let folder = file.deletingLastPathComponent()
      state.indexSources([folder])
      try await openings.finish(0, .success(index([(clock(14, 30), 60)], file: file)))

      state.indexSources([folder])
      state.moveTimeEntry(to: .start)
      state.timeEntry.type("0:20", in: .start)
      try await openings.finish(1, .failure(CocoaError(.fileReadUnknown)))
      #expect(!state.isIndexing)
      #expect(state.timeEntry.activeField == .start)
      #expect(state.timeEntry.text(in: .start) == "0:20")

      state.updateTrimRange(startSeconds: 0, endSeconds: 60)
      #expect(state.timeEntry.activeField == .start)
      #expect(state.applyTypedTimes())
      #expect(state.trimStartSeconds == 20)
    }
  }

  // MARK: Clock times

  @Test func aRecordedClockTimeMeansItsPlaceOnTheTimeline() {
    let state = afternoon()
    #expect(state.applyTrimStartInput("2026-06-10 14:31"))
    #expect(state.trimStartSeconds == 60)
    #expect(state.applyTrimEndInput("14:41:10"))
    #expect(state.trimEndSeconds == 180)
    // Two numbers stay minutes and seconds from the start.
    #expect(state.applyTrimEndInput("2:10"))
    #expect(state.trimEndSeconds == 130)
  }

  @Test func aClockTimeWithoutFootageIsRefusedAndNamesTheNextRecording() throws {
    let state = afternoon()
    #expect(!state.applyTrimStartInput("14:35:00"))
    #expect(state.trimStartSeconds == 0)
    let message = try #require(state.trimEditMessage)
    #expect(message.contains("14:35:00") && message.contains("14:40:10"))
    #expect(!state.applyTrimStartInput("2026-06-11 14:35:00"))
    #expect(state.trimEditMessage?.contains("2026-06-10 14:42:10") == true)
    // Outside the recording a plain time is a position past the end.
    #expect(!state.applyTrimEndInput("20:00:00"))
    #expect(state.trimEditMessage == TrimRejection.pastEnd(limit: 240).message)
  }

  @Test func aTimeRecordedOnSeveralDaysNeedsItsDate() {
    let state = loaded([(clock(day: 10, 14, 30), 120), (clock(day: 11, 14, 30), 120), (clock(day: 12, 9, 0), 60)])
    #expect(!state.applyTrimStartInput("14:31:00"))
    #expect(state.trimEditMessage?.contains("2026-06-10 14:31:00") == true)
    #expect(state.applyTrimStartInput("2026-06-11 14:31:00"))
    #expect(state.trimStartSeconds == 180)
    // Recorded on one day only, so it is clear without the date.
    #expect(state.applyTrimEndInput("09:00:30"))
    #expect(state.trimEndSeconds == 270)
  }

  // MARK: Short gaps

  @Test(arguments: [
    (0.5, "14:31:00.25", "14:31:00.5"), (1, "14:31:00.5", "14:31:01"), (2, "14:31:01", "14:31:02"),
  ])
  func aTimeInAGapIsRefusedHoweverShortTheGap(gap: Double, typed: String, next: String) {
    let state = loaded([(clock(14, 30), 60), (clock(14, 31).addingTimeInterval(gap), 60)])
    // Only what is typed is checked more closely; the jumps are reported as before.
    #expect(state.clockCoverage.jumps.count == (gap > 1 ? 1 : 0))
    state.applyTrimEdit(startSeconds: 10, endSeconds: 110)
    #expect(!state.applyTrimStartInput("2026-06-10 \(typed)"))
    #expect(state.trimEditMessage?.contains(typed) == true && state.trimEditMessage?.contains(next) == true)
    #expect(!state.applyTrimEndInput("2026-06-10 \(typed)"))
    #expect(state.trimStartSeconds == 10 && state.trimEndSeconds == 110)

    // Both edges of the gap were recorded, and share one place on the timeline.
    for edge in ["14:31:00", next] {
      state.applyTrimEdit(startSeconds: 10, endSeconds: 110)
      #expect(state.applyTrimStartInput("2026-06-10 \(edge)"))
      #expect(state.trimStartSeconds == 60)
    }
  }

  @Test func theEndOfAClipBetweenTwoSecondsIsRecorded() {
    let state = loaded([(clock(14, 30), 59.97), (clock(14, 31), 59.966)])
    #expect(state.applyTrimStartInput("2026-06-10 14:30:59.97"))
    #expect(abs(state.trimStartSeconds - 59.97) < 0.001)
    #expect(!state.applyTrimStartInput("2026-06-10 14:30:59.971"))
    #expect(!state.applyTrimStartInput("2026-06-10 14:30:59.98"))
    // The last end as it is shown, which is rounded up.
    #expect(state.applyTrimEndInput("2026-06-10 14:31:59.97"))
    #expect(state.trimEndSeconds == state.totalDuration)
  }

  @Test func anOverlappingRecordingCoversTheGapBesideIt() {
    // A gap from 20 s to 20.5 s inside the first clip, and one from 120 s to 120.5 s that nothing covers.
    let state = loaded([
      (clock(14, 30), 120), (clock(14, 30, 10), 10),
      (clock(14, 30).addingTimeInterval(20.5), 10), (clock(14, 32).addingTimeInterval(0.5), 60),
    ])
    #expect(state.applyTrimStartInput("2026-06-10 14:30:20.25"))
    #expect(state.trimStartSeconds == 20.25)
    #expect(!state.applyTrimStartInput("2026-06-10 14:32:00.25"))
    #expect(state.trimEditMessage?.contains("14:32:00.5") == true)
    #expect(state.trimStartSeconds == 20.25)
    let rounded = loaded([(clock(14, 30), 119.966), (clock(14, 31), 10), (clock(14, 35), 60)])
    #expect(rounded.applyTrimEndInput("2026-06-10 14:31:59.97"))
    #expect(abs(rounded.trimEndSeconds - 119.966) < 1e-6)
  }

  // MARK: Clock changes

  private func utc(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
  }

  /// Footage that was indexed in the zone `name`, which need not be that of this computer.
  private func withFootage(
    in name: String, _ clips: [(start: Date, seconds: Double)], _ body: (AppState) throws -> Void
  ) async throws {
    let zone = try #require(TimeZone(identifier: name))
    try await withOpenings { state, openings, file in
      state.indexSources([file.deletingLastPathComponent()])
      try await openings.finish(0, .success(index(clips, file: file, zone: zone)))
      #expect(state.indexTimeZone == zone)
      try body(state)
    }
  }

  /// In London the clocks went back from 02:00 to 01:00 at 01:00 UTC on 25 October.
  @Test func aTimeInTheRepeatedHourMeansThePassThatWasRecorded() async throws {
    // 01:00 to 01:10 in the first pass, 01:25 to 01:35 in the second.
    let clips = [(start: utc("2026-10-25T00:00:00Z"), seconds: 600.0), (start: utc("2026-10-25T01:25:00Z"), seconds: 600.0)]
    try await withFootage(in: "Europe/London", clips) { state in
      #expect(state.applyTrimStartInput("2026-10-25 01:05:00"))
      #expect(state.trimStartSeconds == 300)
      #expect(state.applyTrimEndInput("2026-10-25 01:30:00"))
      #expect(state.trimEndSeconds == 900)
      // Without the date, as a time past the end of the timeline.
      #expect(state.applyTrimEndInput("01:31:00"))
      #expect(state.trimEndSeconds == 960)
      #expect(!state.applyTrimEndInput("2026-10-25 01:15:00"))
      #expect(state.trimEditMessage?.contains("01:15:00") == true)
      #expect(state.trimStartSeconds == 300 && state.trimEndSeconds == 960)
    }
  }

  @Test(arguments: ["2026-10-25 01:30:00", "01:30:00"])
  func aTimeRecordedInBothPassesAsksForItsPosition(typed: String) async throws {
    let clips = [(start: utc("2026-10-25T00:25:00Z"), seconds: 600.0), (start: utc("2026-10-25T01:25:00Z"), seconds: 600.0)]
    try await withFootage(in: "Europe/London", clips) { state in
      #expect(!state.applyTrimStartInput(typed))
      #expect(state.trimStartSeconds == 0 && state.trimEndSeconds == 1200)
      let message = try #require(state.trimEditMessage)
      #expect(message.contains("00:05:00") && message.contains("00:15:00"))
      #expect(state.applyTrimStartInput("00:15:00"))
      #expect(state.trimStartDate == utc("2026-10-25T01:30:00Z"))
    }
  }

  @Test func aTimeWhereOnePassEndsAndTheOtherBeginsIsOnePosition() async throws {
    let clips = [(start: utc("2026-10-25T00:00:00Z"), seconds: 600.0), (start: utc("2026-10-25T01:10:00Z"), seconds: 600.0)]
    try await withFootage(in: "Europe/London", clips) { state in
      #expect(state.applyTrimStartInput("2026-10-25 01:10:00"))
      #expect(state.trimStartSeconds == 600)
    }
  }

  @Test func fractionsBesideTheClockChangeStayInTheirPass() async throws {
    try await withFootage(in: "Europe/London", [(start: utc("2026-10-25T00:55:00Z"), seconds: 600)]) { state in
      #expect(state.applyTrimStartInput("2026-10-25 01:59:59.5"))
      #expect(state.trimStartSeconds == 299.5)
      #expect(state.applyTrimEndInput("2026-10-25 01:02:00.25"))
      #expect(state.trimEndSeconds == 420.25)
    }
  }

  /// In London the clocks went forward from 01:00 to 02:00 at 01:00 UTC on 29 March.
  @Test func aTimeThatTheClocksSkippedIsRefused() async throws {
    try await withFootage(in: "Europe/London", [(start: utc("2026-03-29T00:55:00Z"), seconds: 2400)]) { state in
      for typed in ["2026-03-29 01:30:00", "2026-03-29 01:00:00", "01:30:00"] {
        #expect(!state.applyTrimStartInput(typed))
        #expect(state.trimStartSeconds == 0)
        #expect(state.trimEditMessage?.contains("skipped") == true)
      }
      #expect(state.applyTrimStartInput("2026-03-29 00:59:59.5"))
      #expect(state.trimStartSeconds == 299.5)
      #expect(state.applyTrimEndInput("2026-03-29 02:01:00"))
      #expect(state.trimEndSeconds == 360)
    }
    // Without a date or a transition in the recording, a plain time is a position.
    try await withFootage(in: "Europe/London", [(start: utc("2026-03-29T01:10:00Z"), seconds: 1800)]) { state in
      #expect(state.timelineSeconds(typed: "01:30:00") == 5400)
      #expect(state.timelineSeconds(typed: "2026-03-29 01:30:00") == nil)
    }
  }

  /// In Beirut the clocks went forward at midnight, so 29 March began at 01:00.
  @Test func theDayAfterAShortMidnightIsSearchedToo() async throws {
    let clips = [(start: utc("2026-03-29T20:50:00Z"), seconds: 10.0), (start: utc("2026-03-29T21:10:00Z"), seconds: 60.0)]
    try await withFootage(in: "Asia/Beirut", clips) { state in
      #expect(state.applyTrimStartInput("00:10:30"))
      #expect(state.trimStartSeconds == 40)
    }
  }

  // MARK: Text that is no time

  @Test(arguments: ["2026-13-01 10:00", "2026-02-30 10:00", "2026-06-10 24:00", "2026-06-10 10:60", "2026-06-10", "10:00", "1 2 3"])
  func textThatIsNoClockTimeIsNotReadAsOne(text: String) {
    #expect(TypedClockTime(text) == nil)
  }

  @Test func goingToATimeWithoutFootageGoesToTheNextRecordingAndSaysSo() {
    let state = afternoon()
    #expect(state.goToRecordedTime(clock(14, 31)) == nil)
    #expect(abs(state.currentSeconds - 60) < 0.001)

    #expect(state.goToRecordedTime(clock(14, 35))?.contains("14:40:10") == true)
    #expect(abs(state.currentSeconds - 120) < 0.001)

    // Chosen to the minute, and that minute has footage.
    #expect(state.goToRecordedTime(clock(14, 40)) == nil)
    #expect(abs(state.currentSeconds - 120) < 0.001)
  }
}
