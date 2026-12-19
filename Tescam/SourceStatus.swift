import Foundation

// MARK: Scan progress

/// The three slow parts of opening a large folder, in order. The indexer reports
/// each, so a long probe of thousands of clips is not a stalled counter.
nonisolated enum ScanPhase: Int, Equatable, Comparable {
  case discovering
  case probing
  case matching

  static func < (lhs: ScanPhase, rhs: ScanPhase) -> Bool { lhs.rawValue < rhs.rawValue }
}

nonisolated struct ScanProgress: Equatable {
  var phase: ScanPhase
  var completed: Int
  /// Known once discovery is done (probing and matching); nil while files are still being found.
  var total: Int?

  static let starting = ScanProgress(phase: .discovering, completed: 0, total: nil)

  var title: String {
    switch phase {
    case .discovering: return "Looking for clips"
    case .probing: return "Reading clip details"
    case .matching: return "Matching clips by time"
    }
  }

  var detail: String {
    switch phase {
    case .discovering:
      return completed > 0 ? "\(completed) files found" : "Scanning folders"
    case .probing, .matching:
      guard let total else { return "\(completed) clips" }
      return "\(completed) of \(total) clips"
    }
  }

  /// 0...1 when the total is known; nil leaves the progress indicator indeterminate.
  var fraction: Double? {
    guard let total, total > 0 else { return nil }
    return min(1, max(0, Double(completed) / Double(total)))
  }
}

/// Decides which progress reports reach the screen. A scan of thousands of clips
/// reports far faster than the screen can use; this passes a report when the phase
/// changes, when a phase completes, and otherwise at most once per interval.
nonisolated struct ScanProgressCoalescer {
  var minimumInterval: TimeInterval
  private var last: (progress: ScanProgress, time: TimeInterval)?

  init(minimumInterval: TimeInterval = 0.1) {
    self.minimumInterval = minimumInterval
  }

  mutating func shouldEmit(_ progress: ScanProgress, now: TimeInterval) -> Bool {
    guard let previous = last else {
      last = (progress, now)
      return true
    }
    if progress == previous.progress { return false }
    let phaseChanged = progress.phase != previous.progress.phase
    let finished = progress.total.map { progress.completed >= $0 } ?? false
    guard phaseChanged || finished || now - previous.time >= minimumInterval else { return false }
    last = (progress, now)
    return true
  }
}

/// Thread-safe front for the coalescer: the indexer reports from background queues.
nonisolated final class ScanProgressReporter: @unchecked Sendable {
  private let lock = NSLock()
  private var coalescer: ScanProgressCoalescer
  private let sink: (ScanProgress) -> Void
  private let clock: () -> TimeInterval

  init(
    minimumInterval: TimeInterval = 0.1,
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    sink: @escaping (ScanProgress) -> Void
  ) {
    coalescer = ScanProgressCoalescer(minimumInterval: minimumInterval)
    self.clock = clock
    self.sink = sink
  }

  func report(_ progress: ScanProgress) {
    lock.lock()
    let emit = coalescer.shouldEmit(progress, now: clock())
    lock.unlock()
    if emit { sink(progress) }
  }
}

/// Carries the indexer's progress from whichever scan is running to the app state.
nonisolated final class ScanProgressRelay: @unchecked Sendable {
  private let lock = NSLock()
  private var handler: ((ScanProgress) -> Void)?

  func setHandler(_ handler: ((ScanProgress) -> Void)?) {
    lock.lock(); self.handler = handler; lock.unlock()
  }

  func send(_ progress: ScanProgress) {
    lock.lock(); let handler = handler; lock.unlock()
    handler?(progress)
  }
}

// MARK: Restoration

/// What reopening the previous session found, when it was not everything.
nonisolated struct RestorationReport: Equatable {
  var restoredNames: [String]
  var missingNames: [String]

  /// nil when every remembered folder came back (or none was remembered).
  static func make(restored: [String], missing: [String]) -> RestorationReport? {
    missing.isEmpty ? nil : RestorationReport(restoredNames: restored, missingNames: missing)
  }

  var isPartial: Bool { !restoredNames.isEmpty }

  var title: String {
    if isPartial {
      return "Reopened \(restoredNames.count) of \(restoredNames.count + missingNames.count) folders"
    }
    return missingNames.count == 1 ? "The previous folder is unavailable" : "The previous folders are unavailable"
  }

  var message: String {
    let list = missingNames.map { $0.isEmpty ? "a previous folder" : "“\($0)”" }.joined(separator: ", ")
    let verb = missingNames.count == 1 ? "was" : "were"
    let tail = isPartial
      ? "The timeline shows only what was reopened. Reconnect the drive and try again, or choose a folder."
      : "Reconnect the drive and try again, or choose a folder."
    return "\(list) \(verb) not found. \(tail)"
  }
}

// MARK: Export availability

/// Whether an ordinary recording export may start. Demo has no recording behind
/// it, so a button or menu item must never produce a file that looks like one.
nonisolated struct ExportAvailability: Equatable {
  var hasClips: Bool
  var isDemo: Bool
  var isExporting: Bool

  var canExport: Bool { unavailableReason == nil }

  var unavailableReason: String? {
    if isExporting { return "An export is already running." }
    if isDemo { return "Demo is sample footage, not a recording, so there is nothing to export. Open dashcam recordings to export." }
    if !hasClips { return "Open dashcam recordings to export." }
    return nil
  }
}
