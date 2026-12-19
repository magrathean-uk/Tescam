import Foundation

/// Where an event's trigger lands on the timeline. Resolved once per event (see
/// `EventTriggerTable`) so row highlight, row activation, playback and the
/// previous/next commands all use the same answer.
nonisolated enum EventTrigger {
  struct Resolution: Equatable {
    var seconds: Double
    /// True when the recorded trigger could not be used and the folder start stands in.
    var usedFallback: Bool
  }

  /// The recorded trigger moment (event.json timestamp) when the event has one and
  /// it falls on the timeline; otherwise the start of the event's clip folder.
  /// Tesla writes about 70 s of pre-roll before the trigger, so the folder start
  /// buries the incident and is only the fallback.
  static func resolve(
    triggerSeconds: Double,
    hasRecordedTrigger: Bool,
    folderStart: Double,
    totalDuration: Double
  ) -> Resolution {
    guard hasRecordedTrigger,
          triggerSeconds.isFinite,
          triggerSeconds >= folderStart - 0.5,
          triggerSeconds < totalDuration else {
      return Resolution(seconds: folderStart, usedFallback: true)
    }
    return Resolution(seconds: max(triggerSeconds, folderStart), usedFallback: false)
  }
}

/// Every event's resolved trigger, in trigger order.
nonisolated struct EventTriggerTable {
  struct Entry {
    var event: TescamEventSummary
    var seconds: Double
    var usedFallback: Bool
  }

  static let empty = EventTriggerTable(entries: [])

  /// Ascending by trigger seconds; equal triggers keep the events' own order.
  let entries: [Entry]
  private let secondsByID: [String: Double]

  init(entries: [Entry]) {
    self.entries = entries
      .enumerated()
      .sorted { $0.element.seconds == $1.element.seconds ? $0.offset < $1.offset : $0.element.seconds < $1.element.seconds }
      .map(\.element)
    // Duplicate ids keep the first entry.
    var seconds: [String: Double] = [:]
    for entry in entries where seconds[entry.event.id] == nil { seconds[entry.event.id] = entry.seconds }
    secondsByID = seconds
  }

  static func build(
    events: [TescamEventSummary],
    totalDuration: Double,
    folderStart: (Int) -> Double,
    seconds secondsForDate: (Date) -> Double
  ) -> EventTriggerTable {
    EventTriggerTable(entries: events.map { event in
      let start = folderStart(event.clipIndex)
      let resolution = EventTrigger.resolve(
        triggerSeconds: secondsForDate(event.timestamp),
        hasRecordedTrigger: event.hasRecordedTrigger,
        folderStart: start,
        totalDuration: totalDuration
      )
      return Entry(event: event, seconds: resolution.seconds, usedFallback: resolution.usedFallback)
    })
  }

  func seconds(for event: TescamEventSummary) -> Double? { secondsByID[event.id] }

  /// The last event whose trigger the playhead has reached (within half a second).
  func event(at seconds: Double) -> TescamEventSummary? {
    var result: TescamEventSummary?
    for entry in entries {
      if entry.seconds <= seconds + 0.5 { result = entry.event } else { break }
    }
    return result
  }
}

/// Previous/next movement. It stays inside the events the browser shows, in the
/// order it shows them, so a search, a type filter or a sort order is never
/// bypassed and no invisible event is selected.
nonisolated enum EventNavigation {
  /// - visible: the displayed collection, in display order.
  /// - current: the selected event, when there is one.
  /// - direction: +1 for the row after, -1 for the row before.
  /// Returns nil at either end of the list and when nothing is visible: the
  /// commands stop there rather than wrapping.
  static func target(
    visible: [TescamEventSummary],
    triggers: EventTriggerTable,
    current: TescamEventSummary?,
    playhead: Double,
    direction: Int
  ) -> TescamEventSummary? {
    guard !visible.isEmpty else { return nil }
    let step = direction >= 0 ? 1 : -1
    if let current, let row = visible.firstIndex(where: { $0.id == current.id }) {
      let next = row + step
      return visible.indices.contains(next) ? visible[next] : nil
    }
    // The selection is hidden by the search or filter (or there is none): move
    // from the playhead through the visible events in time order.
    let timed = visible.compactMap { event in triggers.seconds(for: event).map { (event, $0) } }
      .sorted { $0.1 < $1.1 }
    if step > 0 {
      return timed.first { $0.1 > playhead + 0.5 }?.0
    }
    return timed.last { $0.1 < playhead - 0.5 }?.0
  }

  static func canMove(
    visible: [TescamEventSummary],
    triggers: EventTriggerTable,
    current: TescamEventSummary?,
    playhead: Double,
    direction: Int
  ) -> Bool {
    target(visible: visible, triggers: triggers, current: current, playhead: playhead, direction: direction) != nil
  }
}

/// Row time text. Minutes alone read the same for two days or two events a few
/// seconds apart, so the date joins when the shown events span days and seconds
/// join where two events share a minute of the same day.
nonisolated enum EventTimeLabels {
  static func labels(
    for events: [TescamEventSummary],
    timeZone: TimeZone = .current
  ) -> [String: String] {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    func formatter(_ format: String) -> DateFormatter {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat = format
      return formatter
    }
    let minute = formatter("HH:mm")
    let second = formatter("HH:mm:ss")
    let dayKey = formatter("yyyy-MM-dd")
    let years = Set(events.map { calendar.component(.year, from: $0.timestamp) })
    let date = formatter(years.count > 1 ? "d MMM yyyy" : "d MMM")

    let days = Set(events.map { dayKey.string(from: $0.timestamp) })
    var perMinute: [String: Int] = [:]
    for event in events {
      perMinute["\(dayKey.string(from: event.timestamp)) \(minute.string(from: event.timestamp))", default: 0] += 1
    }
    var result: [String: String] = [:]
    for event in events {
      let key = "\(dayKey.string(from: event.timestamp)) \(minute.string(from: event.timestamp))"
      let time = (perMinute[key] ?? 0) > 1 ? second.string(from: event.timestamp) : minute.string(from: event.timestamp)
      result[event.id] = days.count > 1 ? "\(date.string(from: event.timestamp)), \(time)" : time
    }
    return result
  }
}
