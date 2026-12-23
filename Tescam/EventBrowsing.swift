import Foundation

/// What the event list says when it has nothing to show, and whether a reset helps.
nonisolated enum EventListEmptyState: Equatable {
  case hasRows
  /// The source has no events at all.
  case noEvents
  /// Events exist but the search or type filter hides them all.
  case noMatches(summary: String)

  var canReset: Bool {
    if case .noMatches = self { return true }
    return false
  }

  var message: String {
    switch self {
    case .hasRows: return ""
    case .noEvents: return "This source has no recorded events."
    case .noMatches(let summary): return summary
    }
  }

  static func resolve(total: Int, visible: Int, query: String, reason: String) -> EventListEmptyState {
    guard visible == 0 else { return .hasRows }
    guard total > 0 else { return .noEvents }
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = reason != "all"
    switch (trimmed.isEmpty, filtered) {
    case (false, true): return .noMatches(summary: "No \(reason) events match “\(trimmed)”.")
    case (false, false): return .noMatches(summary: "No events match “\(trimmed)”.")
    case (true, true): return .noMatches(summary: "No \(reason) events in this source.")
    case (true, false): return .noMatches(summary: "No events to show.")
    }
  }
}

/// The words of the event list that depend on what it holds.
nonisolated enum EventListText {
  /// "3 events", or "3 matching events" while a search or type filter is active.
  static func count(_ visible: Int, query: String, reason: String) -> String {
    let isNarrowed = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || reason != "all"
    return "\(visible) \(isNarrowed ? "matching " : "")\(visible == 1 ? "event" : "events")"
  }

  /// A time that is only the start of the event's footage says so.
  static func time(_ timeText: String, of event: TescamEventSummary) -> String {
    event.hasRecordedTrigger ? timeText : "Starts \(timeText)"
  }

  /// Date and time to the second.
  static func fullTime(of event: TescamEventSummary, timeZone: TimeZone) -> String {
    let time = ClockText.timeOfDay(event.timestamp, timeZone: timeZone, withDate: true)
    return event.hasRecordedTrigger ? time : "\(time) (start of the footage)"
  }

  /// What the viewer should know before relying on the event's time or place on the timeline.
  static func note(for event: TescamEventSummary, isOutsideClips: Bool) -> String? {
    if event.isEventFileUnreadable { return "Event file could not be read" }
    return isOutsideClips ? "Event time is not in the footage" : nil
  }
}

/// The source summary above the event list.
nonisolated enum SourceText {
  static func counts(spans: Int, clips: Int) -> String {
    "\(spans) \(spans == 1 ? "span" : "spans"), \(clips) \(clips == 1 ? "clip" : "clips")"
  }

  /// "12 Jun 2026", or "12 Jun 2026 – 14 Jun 2026" when the footage spans days.
  static func dateRange(from start: Date, to end: Date, timeZone: TimeZone) -> String {
    let day = TelemetryClock.formatter("d MMM yyyy", timeZone: timeZone)
    let first = day.string(from: start)
    let last = day.string(from: end)
    return first == last ? first : "\(first) – \(last)"
  }
}

/// Where the event browser lives: beside the player when the arrangement has a
/// side column wide enough to give the picture its room, otherwise in a sheet.
nonisolated enum EventBrowserPlacement: Equatable {
  case sidebar
  case sheet

  static let minimumWidthForSidebar: Double = 1_100

  static func resolve(isSideColumn: Bool, windowWidth: Double) -> EventBrowserPlacement {
    isSideColumn && windowWidth >= minimumWidthForSidebar ? .sidebar : .sheet
  }
}
