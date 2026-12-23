import Foundation
import Testing
@testable import Tescam

/// #17: one coordinate system and time mapping for the selection track, exact
/// edits, and minute snapping only for deliberate preset choices.
struct TrimAlignmentTests {
  private let anchor = Date(timeIntervalSince1970: 1_775_650_200)

  private func twoMinuteStore() -> TimelineStore {
    var store = TimelineStore()
    store.load(sets: [ClipSet(timestamp: "clip", date: anchor, duration: 120, files: [:])])
    return store
  }

  // MARK: Geometry

  @Test func geometryRoundTripsAndKeepsEndpointsOnTheTrackEdges() {
    let geometry = TrimTrackGeometry(totalWidth: 640, inset: 20, duration: 120)
    #expect(geometry.trackWidth == 600)
    #expect(geometry.x(forSeconds: 0) == 20)
    #expect(geometry.x(forSeconds: 120) == 620)   // not pulled in by the control size
    #expect(geometry.x(forSeconds: 60) == 320)
    for seconds in [0.0, 12, 18.37, 60, 119.9, 120] {
      #expect(abs(geometry.seconds(forX: geometry.x(forSeconds: seconds)) - seconds) < 1e-9)
    }
    #expect(geometry.seconds(forX: -50) == 0)
    #expect(geometry.seconds(forX: 5000) == 120)
  }

  @Test func ticksAndMidpointsLandOnTheSameMarksAfterResizing() {
    for width in [300.0, 640, 1180] {
      let geometry = TrimTrackGeometry(totalWidth: width, inset: 20, duration: 120)
      // A tick at 40 % sits at 40 % of the track, and the midpoint of 12–18 s
      // sits halfway between the two handles, at every size.
      let tickX = geometry.x(forSeconds: 120 * 0.4)
      #expect(abs(tickX - (20 + geometry.trackWidth * 0.4)) < 1e-9)
      let mid = (geometry.x(forSeconds: 12) + geometry.x(forSeconds: 18)) / 2
      #expect(abs(geometry.seconds(forX: mid) - 15) < 1e-9)
    }
  }

  @Test func translationMapsToTimeThroughTheTrackWidth() {
    let geometry = TrimTrackGeometry(totalWidth: 640, inset: 20, duration: 120)
    #expect(geometry.seconds(forTranslation: 300) == 60)
    #expect(geometry.seconds(forTranslation: -30) == -6)
  }

  @Test func nearbyHandlesShareTheGapButKeepTheirOuterReach() {
    let apart = TrimTrackGeometry.handleReach(startX: 100, endX: 300)
    #expect(apart.start.left == 12 && apart.start.right == 12)
    #expect(apart.end.left == 12 && apart.end.right == 12)

    let close = TrimTrackGeometry.handleReach(startX: 100, endX: 110)
    #expect(close.start.left == 12 && close.start.right == 5)
    #expect(close.end.left == 5 && close.end.right == 12)
    // The two grab areas meet at the midpoint and never overlap.
    #expect(100 + close.start.right <= 110 - close.end.left)

    let same = TrimTrackGeometry.handleReach(startX: 100, endX: 100)
    #expect(same.start.right == 0 && same.end.left == 0)
  }

  // MARK: Edit rules

  @Test func draggedHandleKeepsTheGrabOffsetAndNeverCrosses() {
    let moved = TrimRules.draggedRange(
      .start, anchorStart: 10, anchorEnd: 50, pointerSeconds: 22, grabOffsetSeconds: 1, totalDuration: 120
    )
    #expect(moved.start == 21 && moved.end == 50)

    let pushedPast = TrimRules.draggedRange(
      .start, anchorStart: 10, anchorEnd: 50, pointerSeconds: 90, totalDuration: 120
    )
    #expect(pushedPast.end == 50)
    #expect(pushedPast.start < 50 && pushedPast.start == 50 - TrimRules.minimumDuration)

    let endBefore = TrimRules.draggedRange(
      .end, anchorStart: 10, anchorEnd: 50, pointerSeconds: 2, totalDuration: 120
    )
    #expect(endBefore.start == 10 && endBefore.end == 10 + TrimRules.minimumDuration)

    let endPast = TrimRules.draggedRange(.end, anchorStart: 10, anchorEnd: 50, pointerSeconds: 500, totalDuration: 120)
    #expect(endPast.end == 120)
  }

  @Test func movingASelectionPreservesItsLengthAtBothEnds() {
    let moved = TrimRules.movedRange(anchorStart: 12, anchorEnd: 18, delta: 30, totalDuration: 120)
    #expect(moved.start == 42 && moved.end == 48)
    let early = TrimRules.movedRange(anchorStart: 12, anchorEnd: 18, delta: -500, totalDuration: 120)
    #expect(early.start == 0 && early.end == 6)
    let late = TrimRules.movedRange(anchorStart: 12, anchorEnd: 18, delta: 500, totalDuration: 120)
    #expect(late.start == 114 && late.end == 120)
    let odd = TrimRules.movedRange(anchorStart: 12.37, anchorEnd: 18.91, delta: 7.3, totalDuration: 120)
    #expect(abs((odd.end - odd.start) - 6.54) < 1e-9)
  }

  @Test func validationAcceptsExactValuesAndRejectsCrossedOrOutOfRange() {
    #expect(TrimRules.validate(start: 12, end: 18, totalDuration: 120) == .accepted(start: 12, end: 18))
    #expect(TrimRules.validate(start: 12.37, end: 18.5, totalDuration: 120) == .accepted(start: 12.37, end: 18.5))
    #expect(TrimRules.validate(start: 0, end: 120, totalDuration: 120) == .accepted(start: 0, end: 120))
    #expect(TrimRules.validate(start: 30, end: 20, totalDuration: 120) == .rejected(.crossed))
    #expect(TrimRules.validate(start: 20, end: 20, totalDuration: 120) == .rejected(.crossed))
    #expect(TrimRules.validate(start: 20, end: 20.01, totalDuration: 120) == .rejected(.tooShort))
    #expect(TrimRules.validate(start: 10, end: 500, totalDuration: 120) == .rejected(.pastEnd(limit: 120)))
    #expect(TrimRules.validate(start: -1, end: 10, totalDuration: 120) == .rejected(.beforeStart))
    #expect(TrimRules.validate(start: .nan, end: 10, totalDuration: 120) == .rejected(.notANumber))
  }

  @Test func presetsAroundThePlayheadGiveTheRequestedDuration() {
    let five = TrimRules.centredRange(minutes: 5, currentSeconds: 600, totalDuration: 1234.5)
    #expect(five.start == 450 && five.end == 750)
    let all = TrimRules.centredRange(minutes: 15, currentSeconds: 90, totalDuration: 200)
    #expect(all.start == 0 && all.end == 200)   // shorter timeline: the whole of it
    let centred = TrimRules.centredRange(minutes: 3, currentSeconds: 100, totalDuration: 1000)
    #expect(centred.start == 10 && centred.end == 190)
    let atEdge = TrimRules.centredRange(minutes: 3, currentSeconds: 5, totalDuration: 1000)
    #expect(atEdge.start == 0 && atEdge.end == 180)
  }

  @Test func currentMinutePresetIsADeliberateWholeMinute() {
    let minute = TrimRules.currentMinuteRange(currentSeconds: 95, totalDuration: 400)
    #expect(minute.start == 60 && minute.end == 120)
    let tail = TrimRules.currentMinuteRange(currentSeconds: 390, totalDuration: 400)
    #expect(tail.start == 360 && tail.end == 400)
  }

  @Test(arguments: [(60.03, 0.0, 60.0), (120, 60, 120), (60.10, 0.10, 60.10), (43, 0, 43), (90, 60, 90)])
  func theMinuteAtTheEndOfTheTimelineIsTheOneJustWatched(total: Double, start: Double, end: Double) {
    let minute = TrimRules.currentMinuteRange(currentSeconds: total, totalDuration: total)
    #expect(abs(minute.start - start) < 1e-9 && abs(minute.end - end) < 1e-9)
  }

  @Test func theEndAsItIsShownIsAcceptedWhereItRoundsUp() {
    let total = 119.966
    let shown = parseHMS(formatPreciseHMS(total))!
    #expect(shown > total)
    #expect(TrimRules.validate(start: 10, end: shown, totalDuration: total) == .accepted(start: 10, end: total))
    #expect(TrimRules.validate(start: 10, end: 119.98, totalDuration: total) == .rejected(.pastEnd(limit: total)))
  }

  // MARK: Same six seconds three ways

  @Test func dragTypedAndPlayheadEditsGiveTheSameSixSecondSelection() {
    // 1. Drag 12–18 s, released exactly where it was dragged.
    var dragged = twoMinuteStore()
    let first = TrimRules.draggedRange(.start, anchorStart: 0, anchorEnd: 120, pointerSeconds: 12, totalDuration: 120)
    let second = TrimRules.draggedRange(.end, anchorStart: first.start, anchorEnd: first.end, pointerSeconds: 18, totalDuration: 120)
    dragged.setTrimRange(startSeconds: second.start, endSeconds: second.end)

    // 2. Typed range.
    var typed = twoMinuteStore()
    typed.applyTrimEdit(startSeconds: parseHMS("0:12")!, endSeconds: 120)
    typed.applyTrimEdit(startSeconds: 12, endSeconds: parseHMS("00:00:18")!)

    // 3. Set at playhead: start at 12 s, then end at 18 s.
    var playhead = twoMinuteStore()
    playhead.applyTrimEdit(startSeconds: 12, endSeconds: playhead.trimEndSeconds)
    playhead.applyTrimEdit(startSeconds: playhead.trimStartSeconds, endSeconds: 18)

    for store in [dragged, typed, playhead] {
      #expect(store.trimStartSeconds == 12)
      #expect(store.trimEndSeconds == 18)
      #expect(store.selectedTrimDuration == 6)
      #expect(store.selectedIntervals == [
        SelectedClipInterval(clipID: "clip", localStart: 12, localEnd: 18, timelineStart: 12)
      ])
      #expect(store.trimStartDate == anchor.addingTimeInterval(12))
      #expect(store.trimEndDate == anchor.addingTimeInterval(18))
    }
  }

  @Test func rejectedEditsLeaveTheAcceptedSelectionUntouched() {
    var store = twoMinuteStore()
    store.applyTrimEdit(startSeconds: 12, endSeconds: 18)

    #expect(store.applyTrimEdit(startSeconds: 40, endSeconds: 18) == .rejected(.crossed))
    #expect(store.applyTrimEdit(startSeconds: 12, endSeconds: 500) == .rejected(.pastEnd(limit: 120)))
    #expect(store.trimStartSeconds == 12)
    #expect(store.trimEndSeconds == 18)
  }

  @Test func releasingADragDoesNotWidenToWholeMinutes() {
    var store = twoMinuteStore()
    store.setTrimRange(startSeconds: 12, endSeconds: 18)
    #expect(store.trimStartSeconds == 12 && store.trimEndSeconds == 18)
    // The snap remains available when a caller asks for it deliberately.
    store.setTrimRange(startSeconds: 12, endSeconds: 18, snapToMinute: true)
    #expect(store.trimStartSeconds == 0 && store.trimEndSeconds == 60)
  }

  @Test func presetsOnTheStoreAreExact() {
    var store = TimelineStore()
    store.load(sets: [ClipSet(timestamp: "long", date: anchor, duration: 1234.5, files: [:])])
    store.setRangeAroundPlayhead(minutes: 5, currentSeconds: 600)
    #expect(store.trimStartSeconds == 450 && store.trimEndSeconds == 750)
    store.setRangeAroundPlayhead(minutes: 5, currentSeconds: 1234.5)
    #expect(abs(store.selectedTrimDuration - 300) < 1e-9)
    #expect(store.trimEndSeconds == 1234.5)
    store.setFullRange()
    #expect(store.trimStartSeconds == 0 && store.trimEndSeconds == 1234.5)
  }

  @Test @MainActor func appStateEditsMatchAndExplainRefusals() {
    let state = AppState()
    state.clipSets = [ClipSet(timestamp: "clip", date: anchor, duration: 120,
                              files: [.front: URL(fileURLWithPath: "/tmp/tescam-trim-front.mp4")])]
    state.minDate = anchor
    state.maxDate = anchor.addingTimeInterval(120)
    state.rebuildTimelineForTesting()

    state.currentSeconds = 12
    #expect(state.setTrimStartAtPlayhead())
    state.currentSeconds = 18
    #expect(state.setTrimEndAtPlayhead())
    #expect(state.trimStartSeconds == 12 && state.trimEndSeconds == 18)
    #expect(state.trimEditMessage == nil)

    // Playhead before the start would cross: refused, range kept, reason given.
    state.currentSeconds = 5
    #expect(!state.setTrimEndAtPlayhead())
    #expect(state.trimStartSeconds == 12 && state.trimEndSeconds == 18)
    #expect(state.trimEditMessage == TrimRejection.crossed.message)

    #expect(!state.applyTrimStartInput("banana"))
    #expect(state.trimEditMessage == TrimRejection.notANumber.message)

    #expect(state.applyTrimEndInput("0:30.5"))
    #expect(state.trimEndSeconds == 30.5)
    #expect(state.trimEditMessage == nil)

    state.endTrimDrag(startSeconds: 12, endSeconds: 18)
    #expect(state.trimStartSeconds == 12 && state.trimEndSeconds == 18)
  }

  // MARK: Time text

  @Test func typedAndDisplayedTimesRoundTripExactly() {
    #expect(parseHMS("0:12") == 12)
    #expect(parseHMS("1:05:30") == 3930)
    #expect(parseHMS("12.5") == 12.5)
    #expect(parseHMS("0:12.37") == 12.37)
    #expect(parseHMS("-5") == nil)
    #expect(parseHMS("1.5:00") == nil)
    #expect(parseHMS("abc") == nil)
    #expect(formatPreciseHMS(12) == "00:00:12")
    #expect(formatPreciseHMS(12.37) == "00:00:12.37")
    #expect(formatPreciseHMS(12.5) == "00:00:12.5")
    #expect(parseHMS(formatPreciseHMS(12.37)) == 12.37)
  }
}
