import Foundation
import Testing
@testable import Tescam

/// The track: what part of the timeline it shows, how a drag follows the pointer, and
/// the texts beside it.
struct TimelineTrackTests {
  @Test func zoomingKeepsThePlayheadInItsPlace() {
    var window = TimelineWindow()
    window.setZoom(4, around: 900, total: 3600)
    #expect(window.length(total: 3600) == 900)
    // A quarter along the whole track before, a quarter along the part shown now.
    #expect(window.start == 675)
    window.setZoom(1, around: 900, total: 3600)
    #expect(window == TimelineWindow())
  }

  @Test func theWindowStaysOnTheTimelineAndNeverShowsLessThanTenSeconds() {
    var window = TimelineWindow()
    window.setZoom(100_000, around: 3600, total: 3600)
    #expect(window.length(total: 3600) == TimelineWindow.shortestLength)
    #expect(window.start == 3590)
    window.move(to: -50, total: 3600)
    #expect(window.start == 0)
  }

  @Test func theWindowFollowsThePlayheadUnlessItWasScrolledAway() {
    var window = TimelineWindow()
    window.setZoom(6, around: 0, total: 600)            // shows 0 to 100 s
    window.follow(from: 99.95, to: 100.05, total: 600)  // playback runs off the edge
    #expect(abs(window.start - 90.05) < 1e-9)

    window.move(to: 400, total: 600)
    let scrolled = window
    window.follow(from: 100.05, to: 100.13, total: 600)
    #expect(window == scrolled)

    window.follow(from: 100, to: 250, total: 600)       // an event, or a typed place
    #expect(window.start == 240)
  }

  @Test func aZoomedTrackMapsItsOwnPartOfTheTimeline() {
    let geometry = TrimTrackGeometry(totalWidth: 640, inset: 20, duration: 3600, windowStart: 600, windowLength: 60)
    #expect(geometry.x(forSeconds: 600) == 20)
    #expect(geometry.x(forSeconds: 660) == 620)
    #expect(geometry.seconds(forX: 320) == 630)
    #expect(geometry.seconds(forTranslation: 10) == 1)
    #expect(geometry.shows(seconds: 660) && !geometry.shows(seconds: 661) && !geometry.shows(seconds: 599))
  }

  @Test func aHandleReachesFurtherOutsideTheSelectionThanInside() {
    let reach = TrimTrackGeometry.handleReach(startX: 100, endX: 110, outerReach: 32)
    #expect(reach.start.left == 32 && reach.start.right == 5)
    #expect(reach.end.left == 5 && reach.end.right == 32)
  }

  @Test func aDragSlowsDownAwayFromTheTrackAndDoesNotJumpOnTheWayBack() {
    var drag = FineDrag(pointer: 100)
    #expect(drag.move(pointer: 110, distance: 0) == 110)
    #expect(drag.move(pointer: 130, distance: 60) == 120)
    #expect(drag.move(pointer: 170, distance: 120) == 130)
    #expect(drag.move(pointer: 170, distance: 0) == 130)
    #expect(drag.move(pointer: 180, distance: 0) == 140)
  }

  @Test func positionsDropTheFractionLikeTheRecordingClock() {
    #expect(formatHMS(3.6) == "00:00:03")
    #expect(formatHMS(59.99) == "00:00:59")
    #expect(formatHMS(3.9999999) == "00:00:04")
    #expect(formatHMS(-1) == "00:00:00")
  }

  @Test func lengthsShowTenthsBelowOneMinute() {
    #expect(ClockText.length(8.7) == "8.7 s")
    #expect(ClockText.length(24) == "24 s")
    #expect(ClockText.length(59.97) == "1 min")
    #expect(ClockText.length(130.4) == "2 min 10 s")
  }

  // MARK: Short timelines

  @Test(arguments: [0.1, 0.5, 1, 60])
  func theControlsWorkWithTheLengthOfTheFootage(length: Double) throws {
    let total = TimelineWindow.controlLength(of: length)
    #expect(total == length)
    // The ends of the track are the ends of the footage, also for a seek.
    let geometry = TrimTrackGeometry(
      totalWidth: 640, inset: 20, duration: total, windowLength: TimelineWindow().length(total: total)
    )
    #expect(geometry.seconds(forX: 20) == 0)
    #expect(geometry.seconds(forX: 620) == length)
    #expect(geometry.seconds(forX: 900) == length)
    #expect(geometry.x(forSeconds: length) == 620)

    // The middle fifth of the footage, dragged far past the end, keeps its length.
    let moved = TrimRules.movedRange(
      anchorStart: length * 0.4, anchorEnd: length * 0.6, delta: length * 5, totalDuration: total
    )
    #expect(abs(moved.start - length * 0.8) < 1e-9 && abs(moved.end - length) < 1e-9)

    // A step of one second stops at the ends and at one frame.
    let frame = TrimRules.minimumDuration
    let earlier = try #require(TrimRules.adjustedRange(.start, start: 0, end: length, by: -1, totalDuration: total))
    #expect(earlier.start == 0 && earlier.end == length)
    let shorter = try #require(TrimRules.adjustedRange(.start, start: 0, end: length, by: 1, totalDuration: total))
    #expect(abs(shorter.start - min(1, length - frame)) < 1e-9 && shorter.end == length)
    let later = try #require(TrimRules.adjustedRange(.end, start: 0, end: length, by: 1, totalDuration: total))
    #expect(later.start == 0 && later.end == length)
    let sooner = try #require(TrimRules.adjustedRange(.end, start: 0, end: length, by: -1, totalDuration: total))
    #expect(sooner.start == 0 && abs(sooner.end - max(frame, length - 1)) < 1e-9)
  }

  @Test @MainActor func aRangeDraggedInAShortClipStaysOnItsFootage() {
    let state = AppState()
    #expect(TimelineWindow.controlLength(of: state.totalDuration) == 1)
    #expect(TimelineWindow.controlLength(of: TrimRules.minimumDuration) == TrimRules.minimumDuration)
    state.clipSets = [ClipSet(timestamp: "a", date: date(10, 12, 0), duration: 0.5, files: [:])]
    state.rebuildTimelineForTesting()
    let moved = TrimRules.movedRange(
      anchorStart: 0.1, anchorEnd: 0.2, delta: 5, totalDuration: TimelineWindow.controlLength(of: state.totalDuration)
    )
    state.updateTrimRange(startSeconds: moved.start, endSeconds: moved.end)
    #expect(abs(state.trimStartSeconds - 0.4) < 1e-9 && abs(state.trimEndSeconds - 0.5) < 1e-9)
    #expect(state.selectedIntervalsForExport.count == 1)
    state.updateTrimRange(startSeconds: 0.5, endSeconds: 1)
    #expect(abs(state.trimStartSeconds - (0.5 - TrimRules.minimumDuration)) < 1e-9)
    #expect(state.trimEndSeconds == 0.5 && state.selectedIntervalsForExport.count == 1)
  }

  // MARK: Clock times under the handles

  @Test @MainActor func eachHandleShowsItsOwnMomentOverOverlappingClips() {
    // The `overlapping_sets` case: the last ten seconds of one clip and the first ten
    // of the next show the same moment, so both ends are at 12:00:50.
    let state = timeline([(date(10, 12, 0), 60), (date(10, 12, 0, 40), 60)])
    state.updateTrimRange(startSeconds: 50, endSeconds: 70)
    #expect(state.startHandleClock == "12:00:50")
    #expect(state.endHandleClock == "12:00:50")
    // The export and its evidence still cover everything that was recorded.
    #expect(state.trimStartDate == date(10, 12, 0, 40))
    #expect(state.trimEndDate == date(10, 12, 1))

    // Handles at the join: the end closes the first clip, the start opens the second.
    state.updateTrimRange(startSeconds: 20, endSeconds: 60)
    #expect(state.startHandleClock == "12:00:20" && state.endHandleClock == "12:01:00")
    state.updateTrimRange(startSeconds: 60, endSeconds: 90)
    #expect(state.startHandleClock == "12:00:40" && state.endHandleClock == "12:01:10")
  }

  @Test @MainActor func theHandlesReadTheClockOnBothSidesOfAGap() {
    let state = timeline([(date(10, 12, 0), 60), (date(10, 12, 5), 60)])
    state.updateTrimRange(startSeconds: 50, endSeconds: 70)
    #expect(state.startHandleClock == "12:00:50" && state.endHandleClock == "12:05:10")
    state.updateTrimRange(startSeconds: 50, endSeconds: 60)
    #expect(state.endHandleClock == "12:01:00")
    state.updateTrimRange(startSeconds: 60, endSeconds: 70)
    #expect(state.startHandleClock == "12:05:00")
  }

  @Test @MainActor func theHandlesNameTheDayOfTheirOwnMoment() {
    let state = timeline([(date(10, 23, 59, 30), 60), (date(10, 23, 59, 50), 60)])
    state.updateTrimRange(startSeconds: 40, endSeconds: 65)
    #expect(state.startHandleClock == "11 Jun 00:00:10")
    #expect(state.endHandleClock == "10 Jun 23:59:55")
    // Midnight is the first moment of the new day for either handle.
    state.updateTrimRange(startSeconds: 10, endSeconds: 30)
    #expect(state.startHandleClock == "10 Jun 23:59:40" && state.endHandleClock == "11 Jun 00:00:00")
    state.updateTrimRange(startSeconds: 30, endSeconds: 40)
    #expect(state.startHandleClock == "11 Jun 00:00:00" && state.endHandleClock == "11 Jun 00:00:10")
  }

  // MARK: Days

  private func date(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar.date(from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute, second: second))!
  }

  @MainActor private func timeline(_ clips: [(start: Date, seconds: Double)]) -> AppState {
    let state = AppState()
    state.clipSets = clips.enumerated().map { index, clip in
      ClipSet(timestamp: "clip-\(index)", date: clip.start, duration: clip.seconds, files: [:])
    }
    state.rebuildTimelineForTesting()
    return state
  }

  @Test @MainActor func clipsThatOverlapAtMidnightGoBackToTheEarlierDay() {
    let state = timeline([(date(10, 23, 59, 30), 60), (date(10, 23, 59, 50), 60)])
    #expect(state.timelineDays() == [
      TimelineDayChange(seconds: 0, label: "10 Jun"),
      TimelineDayChange(seconds: 30, label: "11 Jun"),
      TimelineDayChange(seconds: 60, label: "10 Jun"),
      TimelineDayChange(seconds: 70, label: "11 Jun")
    ])
  }

  @Test @MainActor func aClipThatEndsAtMidnightAddsNoDay() {
    // A long gap follows: nothing was recorded on 11 June.
    #expect(timeline([(date(10, 23, 59), 60), (date(13, 8, 0), 60)]).timelineDays() == [
      TimelineDayChange(seconds: 0, label: "10 Jun"),
      TimelineDayChange(seconds: 60, label: "13 Jun")
    ])
    // The next clip begins at that midnight.
    #expect(timeline([(date(10, 23, 59), 60), (date(11, 0, 0), 60)]).timelineDays() == [
      TimelineDayChange(seconds: 0, label: "10 Jun"),
      TimelineDayChange(seconds: 60, label: "11 Jun")
    ])
    #expect(timeline([(date(10, 23, 59), 60)]).timelineDays() == [TimelineDayChange(seconds: 0, label: "10 Jun")])
  }

  @Test func aDayLabelGivesWayOnlyToADayWithRoomForItsOwn() {
    func labels(_ days: [(Double, String)], width: Double) -> [String] {
      TimelineDayChange.labels(
        for: days.map { TimelineDayChange(seconds: $0.0, label: $0.1) },
        geometry: TrimTrackGeometry(totalWidth: width + 40, inset: 20, duration: 120), labelWidth: 72
      ).map(\.label)
    }
    let overlap = [(0.0, "10 Jun"), (30, "11 Jun"), (60, "10 Jun"), (70, "11 Jun")]
    #expect(labels(overlap, width: 1200) == ["10 Jun", "11 Jun", "10 Jun", "11 Jun"])
    // Ten seconds are too narrow for a label. The fifty after them keep the right day.
    #expect(labels(overlap, width: 600) == ["10 Jun", "11 Jun"])
    // The label at the left edge still gives way to the first change of day.
    #expect(labels([(0, "10 Jun"), (10, "11 Jun")], width: 600) == ["11 Jun"])
    // Among days that are all too short for a label the earlier one stays.
    #expect(labels([(0, "1 Jun"), (40, "2 Jun"), (60, "3 Jun"), (80, "4 Jun"), (100, "5 Jun")], width: 300)
      == ["1 Jun", "2 Jun", "4 Jun"])
  }

  @Test @MainActor func eachNewDayIsMarkedWhereItsFootageBegins() {
    let state = AppState()
    state.clipSets = [
      ClipSet(timestamp: "a", date: date(10, 12, 0), duration: 60, files: [:]),
      ClipSet(timestamp: "b", date: date(10, 23, 59, 30), duration: 60, files: [:]),
      ClipSet(timestamp: "c", date: date(13, 8, 0), duration: 60, files: [:])
    ]
    state.rebuildTimelineForTesting()
    #expect(state.timelineDays() == [
      TimelineDayChange(seconds: 0, label: "10 Jun"),
      TimelineDayChange(seconds: 90, label: "11 Jun"),
      TimelineDayChange(seconds: 120, label: "13 Jun")
    ])

    state.clipSets = [ClipSet(timestamp: "a", date: date(10, 12, 0), duration: 60, files: [:])]
    state.rebuildTimelineForTesting()
    #expect(state.timelineDays().isEmpty)
  }
}
