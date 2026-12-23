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
