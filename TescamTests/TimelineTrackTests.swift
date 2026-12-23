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

  @Test @MainActor func eachNewDayIsMarkedWhereItsFootageBegins() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    func date(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
      calendar.date(from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute, second: second))!
    }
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
