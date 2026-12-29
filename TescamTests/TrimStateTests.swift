import Foundation
import Testing
@testable import Tescam

/// What an accepted, refused or interrupted range edit leaves behind.
@MainActor
struct TrimStateTests {
  private let base = Date(timeIntervalSince1970: 1_700_000_000)

  private func clip(_ id: String, at offset: Double, length: Double) -> ClipSet {
    ClipSet(timestamp: id, date: base.addingTimeInterval(offset), duration: length,
            files: [.front: URL(fileURLWithPath: "/tmp/tescam-trim-state-\(id).mp4")])
  }

  private func makeState(_ sets: [ClipSet]) -> AppState {
    let state = AppState()
    state.clipSets = sets
    state.rebuildTimelineForTesting()
    return state
  }

  private var twoClips: [ClipSet] { [clip("a", at: 0, length: 60), clip("b", at: 60, length: 60)] }

  @Test func trimEditsLeaveTheTimelineCachesAndAnUnchangedPlanAlone() {
    let state = makeState(twoClips)
    state.eventSummaries = [TescamEventSummary(
      id: "e", clipIndex: 0, timestamp: base.addingTimeInterval(20), folderURL: nil, thumbnailURL: nil,
      city: "City", street: "Street", reason: "drive", camera: "front", coordinate: nil
    )]
    state.updateTrimRange(startSeconds: 10, endSeconds: 50)
    _ = state.eventTriggers
    let builds = state.derivedWorkCounters.eventOffsetBuilds
    let plan = state.exportPlanKey

    // Picked up and let go without moving.
    state.beginTrimDrag()
    state.updateTrimRange(startSeconds: 10, endSeconds: 50)
    state.endTrimDrag(startSeconds: 10, endSeconds: 50)
    #expect(state.exportPlanKey == plan)

    state.updateTrimRange(startSeconds: 15, endSeconds: 50)
    _ = state.eventTriggers
    #expect(state.exportPlanKey != plan)
    #expect(state.derivedWorkCounters.eventOffsetBuilds == builds)

    // Another timeline is another matter.
    state.clipSets = [clip("c", at: 0, length: 60)]
    state.rebuildTimelineForTesting()
    _ = state.eventTriggers
    #expect(state.derivedWorkCounters.eventOffsetBuilds > builds)
  }

  @Test func aLoadedTimelineHasItsWholeRangeSelected() {
    let shapes: [String: [ClipSet]] = [
      "adjoining": twoClips,
      "separated": [clip("a", at: 0, length: 60), clip("b", at: 600, length: 60)],
      "overlapping": [clip("a", at: 0, length: 100), clip("b", at: 10, length: 10)],
      "repeated": [clip("a", at: 0, length: 60), clip("a", at: 0, length: 30)],
      "out of order": [clip("b", at: 60, length: 45.5), clip("a", at: 0, length: 0.01)],
      "empty": []
    ]
    for (name, sets) in shapes {
      var store = TimelineStore()
      store.load(sets: twoClips)
      store.setTrimRange(startSeconds: 20, endSeconds: 30)
      store.load(sets: sets)
      guard !sets.isEmpty else {
        #expect(store.selectedIntervals.isEmpty && store.trimEndSeconds == 0, "\(name)")
        continue
      }
      let loaded = store
      store.setFullRange()
      #expect(loaded.trimStartSeconds == 0 && loaded.trimEndSeconds == loaded.totalDuration, "\(name)")
      #expect(loaded.trimEndSeconds == store.trimEndSeconds, "\(name)")
      #expect(loaded.trimStartDate == store.trimStartDate, "\(name)")
      #expect(loaded.trimEndDate == store.trimEndDate, "\(name)")
      #expect(loaded.selectedIntervals == store.selectedIntervals, "\(name)")
      #expect(loaded.selectedIntervals.count == sets.count, "\(name)")
    }
  }

  @Test func theDemoOpensWithItsWholeRangeSelected() {
    let state = makeState(twoClips)
    state.updateTrimRange(startSeconds: 5, endSeconds: 15)
    state.loadDemoTimeline()
    defer { state.playback.stop() }
    #expect(state.trimStartSeconds == 0 && state.trimEndSeconds == state.totalDuration)
    #expect(state.selectedSetsForExport.map(\.id) == state.clipSets.map(\.id))
  }

  @Test func everyNewRangeTakesTheRefusalOfTheLastEditAway() {
    let changes: [(AppState) -> Void] = [
      { $0.setFullRange() },
      { $0.setCurrentMinuteRange() },
      { $0.setRangeAroundPlayhead(minutes: 1) },
      { $0.updateTrimRange(startSeconds: 5, endSeconds: 50) },
      { $0.rebuildTimelineForTesting() }
    ]
    for change in changes {
      let state = makeState(twoClips)
      #expect(!state.applyTrimEdit(startSeconds: 50, endSeconds: 10))
      #expect(state.trimEditMessage != nil)
      change(state)
      #expect(state.trimEditMessage == nil)
    }
  }

  @Test func leavingTheForegroundEndsADragThatWasUnderWay() {
    let state = makeState(twoClips)
    state.beginSeek()
    state.liveSeek(to: 30)
    state.beginTrimDrag()
    state.updateTrimRange(startSeconds: 5, endSeconds: 50)

    state.leaveForeground()

    #expect(!state.isDraggingTrim)
    #expect(state.trimStartSeconds == 5 && state.trimEndSeconds == 50)
    #expect(abs(state.currentSeconds - 30) < 0.05)
    // The clock follows playback again.
    state.playback.onTimeUpdate?(40)
    #expect(abs(state.currentSeconds - 40) < 0.05)
  }

  // MARK: Jumps of a selection

  /// A runs for 100 s, B lies inside it, C starts 20 s after A ends.
  private var clipInsideALongerOne: [ClipSet] {
    [clip("a", at: 0, length: 100), clip("b", at: 10, length: 10), clip("c", at: 120, length: 10)]
  }

  @Test func aJumpIsMeasuredFromTheSelectedFootageOnly() throws {
    let state = makeState(clipInsideALongerOne)
    #expect(state.selectionSummary.clockJumps.map(\.skippedSeconds) == [20])

    // B and C: from 20 s after the start straight to 120 s.
    #expect(state.applyTrimEdit(startSeconds: 100, endSeconds: 120))
    let jump = try #require(state.selectionSummary.clockJumps.first)
    #expect(state.selectionSummary.clockJumps.count == 1)
    #expect(jump.skippedSeconds == 100)
    #expect(jump.timelineSeconds == 110)
    #expect(state.selectionClockLine.hasSuffix("20 s of footage · 1 clock jump (1 min 40 s skipped)"))
  }

  @Test func aJumpAcrossAClockChangeNamesTheChange() throws {
    let london = try #require(TimeZone(identifier: "Europe/London"))
    let formatter = ISO8601DateFormatter()
    func label(_ from: String, _ to: String) throws -> String {
      let start = try #require(formatter.date(from: from))
      let end = try #require(formatter.date(from: to))
      return ClockText.jumpLabel(
        ClockJump(timelineSeconds: 0, skippedSeconds: end.timeIntervalSince(start), lastCoveredDate: start, nextStartDate: end),
        timeZone: london
      )
    }
    #expect(try label("2026-03-28T23:30:00Z", "2026-03-29T06:00:00Z")
      == "Skips 6 h 30 min: 2026-03-28 23:30:00 → 2026-03-29 07:00:00 · clock change +00:00 → +01:00")
    // The change inside one day still needs the dates to be read as elapsed time.
    #expect(try label("2026-10-25T00:30:00Z", "2026-10-25T03:00:00Z")
      == "Skips 2 h 30 min: 2026-10-25 01:30:00 → 2026-10-25 03:00:00 · clock change +01:00 → +00:00")
    #expect(try label("2026-06-01T10:00:00Z", "2026-06-01T10:01:00Z") == "Skips 1 min: 11:00:00 → 11:01:00")
  }

  // MARK: Demo

  @Test func demoReadingsStayCurrentInEveryClip() {
    let state = AppState()
    state.loadDemoTimeline()
    defer { state.playback.stop() }
    #expect(state.telemetryReading.status == .current)
    for event in [state.eventSummaries[1], state.eventSummaries[2], state.eventSummaries[0]] {
      state.jumpToEvent(event)
      #expect(state.telemetryReading.status == .current)
      #expect(state.telemetryModel != nil)
    }
    // A drag into another clip, too.
    state.beginSeek()
    state.liveSeek(to: 15)
    state.endSeek()
    #expect(state.telemetryReading.status == .current)
  }
}
