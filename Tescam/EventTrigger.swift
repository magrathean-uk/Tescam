import Foundation

/// Where an event's trigger lands on the timeline. Resolved once per event (see
/// `EventTriggerTable`) so row highlight, row activation, playback and the
/// previous/next commands all use the same answer.
nonisolated enum EventTrigger {
  struct Resolution: Equatable {
    var seconds: Double
    /// True when the event's clips do not show the recorded trigger (or none was
    /// recorded), so this is only the nearest moment they do show.
    var usedFallback: Bool
  }

  /// One clip set of the event's own folder: its place on the timeline and in clock time.
  struct Clip {
    var timelineStart: Double
    var date: Date
    var duration: Double
  }

  /// How far outside the clips a trigger may lie and still count as shown.
  static let tolerance = 0.5
  private static let lastFrame = 1.0 / 30.0

  /// The recorded trigger moment (event.json timestamp) inside the event's own
  /// clips, never in another recording that covers the same clock time. A trigger
  /// that the clips do not cover lands on their nearest moment. Without a trigger
  /// the start of the folder stands in: it is about a minute before the incident,
  /// so it is only the fallback.
  /// - clips: in timeline order.
  static func resolve(trigger: Date?, clips: [Clip]) -> Resolution {
    guard let first = clips.first else { return Resolution(seconds: 0, usedFallback: true) }
    var best = Resolution(seconds: first.timelineStart, usedFallback: true)
    guard let trigger else { return best }
    var smallestDistance = Double.infinity
    for clip in clips {
      let local = trigger.timeIntervalSince(clip.date)
      let nearest = min(max(0, local), max(0, clip.duration - lastFrame))
      let distance = abs(local - nearest)
      if distance < smallestDistance {
        smallestDistance = distance
        best = Resolution(seconds: clip.timelineStart + nearest, usedFallback: distance > tolerance)
      }
    }
    return best
  }

  /// Seconds before and after the trigger that selecting an event puts in the export range.
  static let exportMargin = 30.0

  /// The export range around a trigger. It stops where the clock jumps, because the
  /// footage on the other side of a jump belongs to another moment.
  static func exportRange(
    around seconds: Double,
    totalDuration: Double,
    jumps: [ClockJump]
  ) -> (start: Double, end: Double) {
    let earliest = jumps.last { $0.timelineSeconds <= seconds }?.timelineSeconds ?? 0
    let latest = jumps.first { $0.timelineSeconds > seconds }?.timelineSeconds ?? totalDuration
    return (max(earliest, seconds - exportMargin), min(latest, seconds + exportMargin))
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
  /// Shared by playback lookup and the timeline marks for the lifetime of this table.
  let triggerSeconds: [Double]
  private let entriesByID: [String: Entry]

  init(entries: [Entry]) {
    self.entries = entries
      .enumerated()
      .sorted { $0.element.seconds == $1.element.seconds ? $0.offset < $1.offset : $0.element.seconds < $1.element.seconds }
      .map(\.element)
    triggerSeconds = self.entries.map(\.seconds)
    // Duplicate ids keep the first entry.
    entriesByID = Dictionary(entries.map { ($0.event.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// - clip: the clip set at an index of the loaded sets.
  static func build(events: [TescamEventSummary], clip: (Int) -> EventTrigger.Clip?) -> EventTriggerTable {
    EventTriggerTable(entries: events.map { event in
      let indices = event.clipIndices.isEmpty ? [event.clipIndex] : event.clipIndices
      let resolution = EventTrigger.resolve(
        trigger: event.hasRecordedTrigger ? event.timestamp : nil,
        clips: indices.compactMap { clip($0) }
      )
      return Entry(event: event, seconds: resolution.seconds, usedFallback: resolution.usedFallback)
    })
  }

  func seconds(for event: TescamEventSummary) -> Double? { entriesByID[event.id]?.seconds }

  /// The event has a recorded time, but its own clips do not show that moment.
  func isOutsideClips(_ event: TescamEventSummary) -> Bool {
    event.hasRecordedTrigger && entriesByID[event.id]?.usedFallback == true
  }

  /// The last event whose trigger the playhead has reached (within half a second).
  func event(at seconds: Double) -> TescamEventSummary? {
    // Find the first later trigger so the last of any equal times still wins.
    let cutoff = seconds + 0.5
    var low = 0
    var high = triggerSeconds.count
    while low < high {
      let mid = low + (high - low) / 2
      if triggerSeconds[mid] <= cutoff {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return low == 0 ? nil : entries[low - 1].event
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
    // Equal times follow display order: first going forwards, last going back.
    var nearest: (event: TescamEventSummary, seconds: Double)?
    for event in visible {
      guard let seconds = triggers.seconds(for: event) else { continue }
      if step > 0 {
        guard seconds > playhead + 0.5 else { continue }
        if let nearest, seconds >= nearest.seconds { continue }
      } else {
        guard seconds < playhead - 0.5 else { continue }
        if let nearest, seconds < nearest.seconds { continue }
      }
      nearest = (event, seconds)
    }
    return nearest?.event
  }
}

/// Row time text. Minutes alone read the same for two days or two events a few
/// seconds apart, so the date joins when the shown events span days and seconds
/// join where two events share a minute of the same day.
nonisolated enum EventTimeLabels {
  static func labels(
    for events: [TescamEventSummary],
    timeZone: TimeZone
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

    var days = Set<String>()
    var perMinute: [String: Int] = [:]
    var times: [(key: String, minute: String)] = []
    times.reserveCapacity(events.count)
    for event in events {
      let day = dayKey.string(from: event.timestamp)
      days.insert(day)
      let text = minute.string(from: event.timestamp)
      let key = "\(day) \(text)"
      perMinute[key, default: 0] += 1
      times.append((key, text))
    }
    var result: [String: String] = [:]
    for (event, stamp) in zip(events, times) {
      let time = (perMinute[stamp.key] ?? 0) > 1 ? second.string(from: event.timestamp) : stamp.minute
      result[event.id] = days.count > 1 ? "\(date.string(from: event.timestamp)), \(time)" : time
    }
    return result
  }
}
