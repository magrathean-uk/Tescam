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
