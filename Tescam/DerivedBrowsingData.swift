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
}

/// Inputs of the selection summary; the summary is recomputed only when one changes.
nonisolated struct SelectionSummaryKey: Equatable {
  var clipSetsRevision: Int
  var trimStartSeconds: Double
  var trimEndSeconds: Double
  var enabledCameras: Set<Camera>
  var detectedCameras: [Camera]
}

nonisolated struct EventFilterKey: Equatable {
  var revision: Int
  var query: String
  var reason: String
  var mode: TescamEventSortMode
}

/// Event ordering, filtering, the "current event" lookup and the selection
/// summary, each recomputed when its inputs change rather than on every read.
final class DerivedBrowsingCache {
  private(set) var counters = DerivedWorkCounters()

  private var sortedRevision: Int?
  private var sortedByTime: [TescamEventSummary] = []

  private var filterKey: EventFilterKey?
  private var filtered: [TescamEventSummary] = []

  private var offsetsKey: [Int]?
  private var offsets: [Double] = []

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
      filtered = Self.filter(events, query: key.query, reason: key.reason, mode: key.mode)
      filterKey = key
    }
    return filtered
  }

  /// The last event, in list order, whose clip starts within half a second of `seconds`.
  func currentEvent(
    in events: [TescamEventSummary],
    revision: Int,
    timelineRevision: Int,
    at seconds: Double,
    startOffset: (Int) -> Double
  ) -> TescamEventSummary? {
    let key = [revision, timelineRevision]
    if offsetsKey != key {
      counters.eventOffsetBuilds += 1
      offsets = events.map { startOffset($0.clipIndex) }
      offsetsKey = key
    }
    guard offsets.count == events.count else { return nil }
    var index = offsets.count - 1
    while index >= 0 {
      if offsets[index] <= seconds + 0.5 { return events[index] }
      index -= 1
    }
    return nil
  }

  func selectionSummary(key: SelectionSummaryKey, compute: () -> SelectionSummary) -> SelectionSummary {
    if selectionKey != key {
      counters.selectionSummaries += 1
      selection = compute()
      selectionKey = key
    }
    return selection
  }

  static func filter(_ events: [TescamEventSummary], query rawQuery: String, reason: String, mode: TescamEventSortMode) -> [TescamEventSummary] {
    let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let selectedReason = reason == "all" ? "" : reason.lowercased()
    let matches = events.filter { event in
      let matchesReason = selectedReason.isEmpty || event.reasonTitle.lowercased() == selectedReason
      guard matchesReason else { return false }
      guard !query.isEmpty else { return true }
      return event.locationTitle.lowercased().contains(query)
        || event.reasonTitle.lowercased().contains(query)
        || TescamFormatters.timelineSameDay.string(from: event.timestamp).lowercased().contains(query)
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
