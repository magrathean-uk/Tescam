import Foundation
import Testing
@testable import Tescam

struct EventTriggerTests {
  private let utc = TimeZone(identifier: "UTC")!

  private func event(
    _ id: String,
    clip: Int,
    at date: Date,
    reason: String = "drive",
    recorded: Bool = true
  ) -> TescamEventSummary {
    TescamEventSummary(
      id: id, clipIndex: clip, timestamp: date, folderURL: nil, thumbnailURL: nil,
      city: "City", street: id, reason: reason, camera: "front", coordinate: nil,
      hasRecordedTrigger: recorded
    )
  }

  private let day1 = Date(timeIntervalSince1970: 1_700_000_000)           // 2023-11-14 22:13:20 UTC
  private var day2: Date { day1.addingTimeInterval(86_400) }

  // MARK: resolution

  /// 60 s clips of one folder; `clips` holds (timeline start, seconds after `day1`).
  private func resolve(_ offset: Double?, _ clips: [(start: Double, offset: Double)]) -> EventTrigger.Resolution {
    EventTrigger.resolve(
      trigger: offset.map { day1.addingTimeInterval($0) },
      clips: clips.map { .init(timelineStart: $0.start, date: day1.addingTimeInterval($0.offset), duration: 60) }
    )
  }

  @Test func aRecordedTriggerWithPreRollWinsOverTheFolderStart() {
    #expect(resolve(130, [(60, 60), (120, 120)]) == .init(seconds: 130, usedFallback: false))
  }

  @Test func withoutATriggerTheFolderStartStandsIn() {
    #expect(resolve(nil, [(60, 60), (120, 120)]) == .init(seconds: 60, usedFallback: true))
    #expect(resolve(10, []) == .init(seconds: 0, usedFallback: true))
  }

  @Test func aTriggerJustBeforeTheFolderIsClampedToIt() {
    #expect(resolve(59.7, [(60, 60)]) == .init(seconds: 60, usedFallback: false))
    #expect(resolve(10, [(60, 60)]) == .init(seconds: 60, usedFallback: true))
  }

  /// Two recordings run at the same time and share the timeline: A at 0 s and 60 s,
  /// B (the event's folder) at 20 s and 80 s.
  @Test func overlappingRecordingsDoNotTakeTheTrigger() {
    let own: [(start: Double, offset: Double)] = [(60, 20), (180, 80)]
    #expect(resolve(90, own) == .init(seconds: 190, usedFallback: false))
    #expect(resolve(30, own) == .init(seconds: 70, usedFallback: false))
  }

  @Test func aTriggerAfterTheLastClipStaysOnItsLastFrame() {
    let resolved = resolve(122, [(0, 0), (60, 60)])
    #expect(abs(resolved.seconds - (120 - 1.0 / 30.0)) < 0.001)
    #expect(resolved.usedFallback)
  }

  @Test func aTriggerInAMissingMinuteGoesToTheNearerClip() {
    let own: [(start: Double, offset: Double)] = [(0, 0), (60, 120)]
    #expect(resolve(110, own) == .init(seconds: 60, usedFallback: true))
    #expect(resolve(70, own).seconds < 60)
  }

  // MARK: export range

  private func jump(at seconds: Double) -> ClockJump {
    ClockJump(timelineSeconds: seconds, skippedSeconds: 3600, lastCoveredDate: day1, nextStartDate: day2)
  }

  private func range(around seconds: Double, of total: Double, jumps: [Double] = []) -> [Double] {
    let range = EventTrigger.exportRange(around: seconds, totalDuration: total, jumps: jumps.map(jump(at:)))
    return [range.start, range.end]
  }

  @Test func theEventRangeStopsAtTheTimelineAndAtClockJumps() {
    #expect(range(around: 100, of: 600) == [70, 130])
    #expect(range(around: 10, of: 25) == [0, 25])
    #expect(range(around: 100, of: 600, jumps: [20, 80, 110, 300]) == [80, 110])
    #expect(range(around: 80, of: 600, jumps: [20, 80, 110, 300]) == [80, 110])
  }

  // MARK: table

  /// Three folders of 60 s each. Event A has 20 s of pre-roll, B has no recorded
  /// trigger, C is on the second day (a later clip) with a trigger 45 s in.
  private func table() -> (EventTriggerTable, [TescamEventSummary]) {
    let a = event("a", clip: 0, at: day1.addingTimeInterval(20))
    let b = event("b", clip: 1, at: day1.addingTimeInterval(60), recorded: false)
    let c = event("c", clip: 2, at: day1.addingTimeInterval(120 + 45))
    let events = [c, a, b]
    let table = EventTriggerTable.build(
      events: events,
      clip: { .init(timelineStart: Double($0) * 60, date: self.day1.addingTimeInterval(Double($0) * 60), duration: 60) }
    )
    return (table, events)
  }

  @Test func theTableResolvesEachTriggerOnceAndOrdersThemByTime() {
    let (table, events) = table()
    #expect(table.entries.map(\.event.id) == ["a", "b", "c"])
    #expect(table.entries.map(\.seconds) == [20, 60, 165])
    #expect(table.triggerSeconds == [20, 60, 165])
    #expect(table.entries.map(\.usedFallback) == [false, true, false])
    #expect(table.seconds(for: events[0]) == 165)
  }

  @Test func theHighlightFollowsTheTriggerNotTheFolderStart() {
    let (table, _) = table()
    #expect(table.event(at: 0) == nil)               // pre-roll before the first trigger
    #expect(table.event(at: 19.6)?.id == "a")        // within the half-second tolerance
    #expect(table.event(at: 59)?.id == "a")          // still in A's folder, past its trigger
    #expect(table.event(at: 60)?.id == "b")          // the fallback event starts at its folder
    #expect(table.event(at: 164)?.id == "b")
    #expect(table.event(at: 170)?.id == "c")

    // Compare the search with a linear lookup, including a backward seek and a tie at the cutoff.
    let times = [60.0, 20, 60, 120, 20]
    let entries = times.enumerated().map { index, seconds in
      EventTriggerTable.Entry(event: event("e\(index)", clip: index, at: day1), seconds: seconds, usedFallback: false)
    }
    for count in 0...entries.count {
      let table = EventTriggerTable(entries: Array(entries.prefix(count)))
      #expect(table.triggerSeconds == times.prefix(count).sorted())
      for position in [0.0, 19.499, 19.5, 60, 119.5, 200, 59.5, 59.499, 0] {
        let expected = table.entries.last { $0.seconds <= position + 0.5 }
        #expect(table.event(at: position)?.id == expected?.event.id)
      }
    }
    let tied = EventTriggerTable(entries: entries)
    #expect(tied.event(at: 19.5)?.id == "e4")
    #expect(tied.event(at: 59.5)?.id == "e2")
  }

  // MARK: navigation

  @Test func movementFollowsTheDisplayedOrderNotTheTimeline() {
    let (table, events) = table()
    let byID = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
    let newestFirst = [byID["c"]!, byID["b"]!, byID["a"]!]
    let next = EventNavigation.target(visible: newestFirst, triggers: table, current: byID["c"], playhead: 165, direction: 1)
    #expect(next?.id == "b")
    let previous = EventNavigation.target(visible: newestFirst, triggers: table, current: byID["c"], playhead: 165, direction: -1)
    #expect(previous == nil)                          // the list's first row: no wrap
    let last = EventNavigation.target(visible: newestFirst, triggers: table, current: byID["a"], playhead: 20, direction: 1)
    #expect(last == nil)
  }

  @Test func movementNeverLeavesTheVisibleCollection() {
    let (table, events) = table()
    let byID = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
    // A filter keeps only A and C; B is hidden.
    let visible = [byID["a"]!, byID["c"]!]
    #expect(EventNavigation.target(visible: visible, triggers: table, current: byID["a"], playhead: 20, direction: 1)?.id == "c")
    // The selected event is itself hidden: move from the playhead through visible ones.
    #expect(EventNavigation.target(visible: visible, triggers: table, current: byID["b"], playhead: 61, direction: 1)?.id == "c")
    #expect(EventNavigation.target(visible: visible, triggers: table, current: byID["b"], playhead: 61, direction: -1)?.id == "a")
    #expect(EventNavigation.target(visible: visible, triggers: table, current: nil, playhead: 0, direction: 1)?.id == "a")
    #expect(EventNavigation.target(visible: visible, triggers: table, current: nil, playhead: 170, direction: 1) == nil)

    // A and C have the same time, and B has no trigger in this table.
    let tied = EventTriggerTable(entries: visible.map { .init(event: $0, seconds: 10, usedFallback: false) })
    func target(_ time: Double, _ direction: Int) -> String? {
      EventNavigation.target(visible: events, triggers: tied, current: nil, playhead: time, direction: direction)?.id
    }
    #expect(target(9, 1) == "c")
    #expect(target(11, -1) == "a")
    #expect(target(9.5, 1) == nil)
    #expect(target(10.5, -1) == nil)
  }

  // MARK: labels

  @Test func minutesAloneAreEnoughWhenTheyAreUnique() {
    let events = [event("a", clip: 0, at: day1), event("b", clip: 1, at: day1.addingTimeInterval(120))]
    let labels = EventTimeLabels.labels(for: events, timeZone: utc)
    #expect(labels["a"] == "22:13")
    #expect(labels["b"] == "22:15")
  }

  @Test func eventsInTheSameMinuteShowSeconds() {
    let events = [event("a", clip: 0, at: day1), event("b", clip: 1, at: day1.addingTimeInterval(25))]
    let labels = EventTimeLabels.labels(for: events, timeZone: utc)
    #expect(labels["a"] == "22:13:20")
    #expect(labels["b"] == "22:13:45")
  }

  @Test func eventsOnTwoDaysWithTheSameMinuteShowTheDate() {
    let events = [event("a", clip: 0, at: day1), event("b", clip: 1, at: day2)]
    let labels = EventTimeLabels.labels(for: events, timeZone: utc)
    #expect(labels["a"] == "14 Nov, 22:13")
    #expect(labels["b"] == "15 Nov, 22:13")
    #expect(labels["a"] != labels["b"])
  }

  @Test func theDateAndSecondsCombineAndYearsAppearAcrossYears() {
    let nextYear = day1.addingTimeInterval(86_400 * 400)
    let events = [
      event("a", clip: 0, at: day1), event("b", clip: 1, at: day1.addingTimeInterval(5)),
      event("c", clip: 2, at: nextYear)
    ]
    let labels = EventTimeLabels.labels(for: events, timeZone: utc)
    #expect(labels["a"] == "14 Nov 2023, 22:13:20")
    #expect(labels["b"] == "14 Nov 2023, 22:13:25")
    #expect(labels["c"]?.hasPrefix("18 Dec 2024") == true)
  }
}

@MainActor
struct EventTriggerAppStateTests {
  private let base = Date(timeIntervalSince1970: 1_700_000_000)

  /// Four 60 s clips. e0 has 20 s of pre-roll; e1 has no trigger; e2 and e3 are
  /// "Sentry" and "drive" events with triggers 30 s and 40 s in.
  private func makeState() -> AppState {
    let state = AppState()
    state.clipSets = (0..<4).map { index in
      ClipSet(timestamp: "clip-\(index)", date: base.addingTimeInterval(Double(index) * 60), duration: 60,
              files: [.front: URL(fileURLWithPath: "/tmp/tescam-trigger-\(index)-front.mp4")])
    }
    state.minDate = base
    state.maxDate = base.addingTimeInterval(240)
    state.rebuildTimelineForTesting()
    func make(_ i: Int, _ offset: Double, _ reason: String, recorded: Bool = true) -> TescamEventSummary {
      TescamEventSummary(id: "e\(i)", clipIndex: i, timestamp: base.addingTimeInterval(Double(i) * 60 + offset),
                         folderURL: nil, thumbnailURL: nil, city: "City\(i)", street: "Street", reason: reason,
                         camera: "front", coordinate: nil, hasRecordedTrigger: recorded)
    }
    state.eventSummaries = [make(0, 20, "drive"), make(1, 0, "drive", recorded: false), make(2, 30, "sentry"), make(3, 40, "drive")]
    return state
  }

  @Test func activationPlaybackAndHighlightAgreeOnThePreRollTrigger() {
    let state = makeState()
    defer { state.playback.pause() }
    let first = state.eventSummaries[0]
    state.jumpToEvent(first)
    #expect(abs(state.currentSeconds - 20) < 0.05)       // trigger, not the folder start (0)
    #expect(state.currentEvent?.id == "e0")
    state.playback.onTimeUpdate?(20)                    // the player reports the landing
    #expect(state.currentEvent?.id == "e0")
    state.playback.onTimeUpdate?(10)                    // earlier in the pre-roll
    #expect(state.currentEvent == nil)
  }

  @Test func anEventWithoutATriggerLandsOnItsFolderStart() {
    let state = makeState()
    defer { state.playback.pause() }
    state.jumpToEvent(state.eventSummaries[1])
    #expect(abs(state.currentSeconds - 60) < 0.05)
    #expect(state.currentEvent?.id == "e1")
  }

  @Test func previousAndNextStayInsideTheFilteredCollection() {
    let state = makeState()
    defer { state.playback.pause() }
    state.eventReasonFilter = "Drive"                   // e0, e1, e3 are visible; e2 is not
    state.jumpToNextEvent(direction: 1)                 // nothing selected, playhead 0 -> first by time
    #expect(state.currentEvent?.id == "e0")
    state.jumpToNextEvent(direction: 1)
    #expect(state.currentEvent?.id == "e1")
    state.jumpToNextEvent(direction: 1)
    #expect(state.currentEvent?.id == "e3")             // e2 is skipped
    state.jumpToNextEvent(direction: 1)
    #expect(state.currentEvent?.id == "e3")             // the end: no wrap
    #expect(!state.canJumpToEvent(direction: 1))
    #expect(state.canJumpToEvent(direction: -1))
  }

  @Test func sortOrderDecidesWhichRowIsNext() {
    let state = makeState()
    defer { state.playback.pause() }
    state.eventSortMode = .newestFirst
    state.jumpToEvent(state.eventSummaries[3])
    state.jumpToNextEvent(direction: 1)
    #expect(state.currentEvent?.id == "e2")             // the row below e3 when newest is first
  }

  @Test func aSearchWithNoMatchesLeavesNothingToMoveTo() {
    let state = makeState()
    state.eventSearchText = "no such place"
    #expect(state.filteredEventSummaries.isEmpty)
    #expect(!state.canJumpToEvent(direction: 1))
    #expect(!state.canJumpToEvent(direction: -1))
    state.jumpToNextEvent(direction: 1)
    #expect(state.currentEvent == nil)
  }

  @Test func theSearchAlsoMatchesTheFullDateAndSeconds() {
    let state = makeState()
    state.eventSearchText = ClockText.timeOfDay(state.eventSummaries[2].timestamp, timeZone: state.indexTimeZone, withDate: true)
    #expect(state.filteredEventSummaries.map(\.id) == ["e2"])
  }

  @Test func selectingAnEventSetsTheRangeAroundItsTrigger() {
    let state = makeState()
    defer { state.playback.pause() }
    state.selectEventRange(state.eventSummaries[2])     // trigger at 150 s
    #expect(abs(state.trimStartSeconds - 120) < 0.001)
    #expect(abs(state.trimEndSeconds - 180) < 0.001)
    state.selectEventRange(state.eventSummaries[0])     // trigger at 20 s
    #expect(state.trimStartSeconds == 0)
    #expect(abs(state.trimEndSeconds - 50) < 0.001)
    state.selectEventRange(nil)
    #expect(abs(state.trimEndSeconds - 50) < 0.001)
  }

  /// The first event opens on the last frame of its footage, a moment before the next event.
  @Test func aPickedEventStaysSelectedBesideTheNextOne() {
    let state = makeState()
    defer { state.playback.pause() }
    state.eventSummaries = [
      TescamEventSummary(id: "late", clipIndex: 0, timestamp: base.addingTimeInterval(62), folderURL: nil, thumbnailURL: nil,
                         city: "", street: "", reason: "sentry", camera: "", coordinate: nil, clipIndices: [0]),
      TescamEventSummary(id: "next", clipIndex: 1, timestamp: base.addingTimeInterval(60), folderURL: nil, thumbnailURL: nil,
                         city: "", street: "", reason: "sentry", camera: "", coordinate: nil, clipIndices: [1])
    ]
    state.jumpToEvent(state.eventSummaries[0])
    #expect(state.currentSeconds < 60)
    state.playback.onTimeUpdate?(state.currentSeconds)
    #expect(state.currentEvent?.id == "late")
    #expect(state.eventTriggers.isOutsideClips(state.eventSummaries[0]))
    #expect(!state.eventTriggers.isOutsideClips(state.eventSummaries[1]))
  }
}
