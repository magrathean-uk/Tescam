import Foundation

/// How many times each derived collection was really recomputed. Tests read
/// this to show that a playback tick alone rebuilds nothing.
nonisolated struct DerivedWorkCounters: Equatable {
  var eventSorts = 0
  var eventFilters = 0
  var eventOffsetBuilds = 0
  var selectionSummaries = 0
}

/// What the selection and coverage tiles show.
nonisolated struct SelectionSummary: Equatable {
  var selectedSpanCount = 0
  var partialSetCount = 0
  var hiddenCameraCount = 0
  /// Selected clips that could not be read, and cameras that stop before their clip set does.
  var unreadableClipCount = 0
  var endedEarlyCount = 0
  /// Selected clip sets from an hour that came twice when the clocks went back.
  var repeatedTimeCount = 0
  /// Cameras with a file in at least one selected clip set. They choose the grid.
  var recordedCameras = Set<Camera>()
  /// Joins of the selection where the clock goes back because recordings overlap.
  var clockRewinds: [ClockRewind] = []
  /// Joins of the selection where the clock skips time that the movie does not show.
  var clockJumps: [ClockJump] = []
}

/// Inputs of the selection summary; the summary is recomputed only when one changes.
nonisolated struct SelectionSummaryKey: Equatable {
  var clipSetsRevision: Int
  var trimStartSeconds: Double
  var trimEndSeconds: Double
  var enabledCameras: Set<Camera>
  var detectedCameras: [Camera]
  var layoutRequest: CameraLayoutRequest
}

nonisolated struct EventFilterKey: Equatable {
  var revision: Int
  var query: String
  var reason: String
  var mode: TescamEventSortMode
  /// The zone the footage was indexed in: a search for a time means the recorded time.
  var timeZone: TimeZone
}

/// Event ordering, filtering, the "current event" lookup and the selection
/// summary, each recomputed when its inputs change rather than on every read.
final class DerivedBrowsingCache {
  private(set) var counters = DerivedWorkCounters()

  private var sortedRevision: Int?
  private var sortedByTime: [TescamEventSummary] = []

  private var filterKey: EventFilterKey?
  private var filtered: [TescamEventSummary] = []

  private var triggersKey: [Int]?
  private var triggers = EventTriggerTable.empty

  private var selectionKey: SelectionSummaryKey?
  private var selection = SelectionSummary()

  func eventsByTime(_ events: [TescamEventSummary], revision: Int) -> [TescamEventSummary] {
    if sortedRevision != revision {
      counters.eventSorts += 1
      sortedByTime = events.sorted { $0.timestamp < $1.timestamp }
      sortedRevision = revision
    }
    return sortedByTime
  }

  func filteredEvents(_ events: [TescamEventSummary], key: EventFilterKey) -> [TescamEventSummary] {
    if filterKey != key {
      counters.eventFilters += 1
      filtered = Self.filter(events, query: key.query, reason: key.reason, mode: key.mode, timeZone: key.timeZone)
      filterKey = key
    }
    return filtered
  }

  /// Each event's resolved trigger, rebuilt only when the events or the timeline change.
  func triggerTable(
    for events: [TescamEventSummary],
    revision: Int,
    timelineRevision: Int,
    build: ([TescamEventSummary]) -> EventTriggerTable
  ) -> EventTriggerTable {
    let key = [revision, timelineRevision]
    if triggersKey != key {
      counters.eventOffsetBuilds += 1
      triggers = build(events)
      triggersKey = key
    }
    return triggers
  }

  func selectionSummary(key: SelectionSummaryKey, compute: () -> SelectionSummary) -> SelectionSummary {
    if selectionKey != key {
      counters.selectionSummaries += 1
      selection = compute()
      selectionKey = key
    }
    return selection
  }

  static func filter(
    _ events: [TescamEventSummary],
    query rawQuery: String,
    reason: String,
    mode: TescamEventSortMode,
    timeZone: TimeZone
  ) -> [TescamEventSummary] {
    let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let selectedReason = reason == "all" ? "" : reason.lowercased()
    let dateTime = TelemetryClock.formatter("yyyy-MM-dd HH:mm:ss", timeZone: timeZone)
    let matches = events.filter { event in
      let matchesReason = selectedReason.isEmpty || event.reasonTitle.lowercased() == selectedReason
      guard matchesReason else { return false }
      guard !query.isEmpty else { return true }
      return event.locationTitle.lowercased().contains(query)
        || event.reasonTitle.lowercased().contains(query)
        || dateTime.string(from: event.timestamp).contains(query)
    }
    switch mode {
    case .oldestFirst:
      return matches.sorted { $0.timestamp < $1.timestamp }
    case .newestFirst:
      return matches.sorted { $0.timestamp > $1.timestamp }
    case .location:
      return matches.sorted {
        if $0.locationTitle == $1.locationTitle {
          return $0.timestamp < $1.timestamp
        }
        return $0.locationTitle.localizedCaseInsensitiveCompare($1.locationTitle) == .orderedAscending
      }
    }
  }
}
