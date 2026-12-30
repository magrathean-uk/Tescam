import Foundation
import Combine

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
/// changes, when a phase completes, and otherwise at most once per interval. A report
/// that is behind the last one, from a worker that was overtaken, is dropped.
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
    if progress == previous.progress || progress.phase < previous.progress.phase { return false }
    if progress.phase == previous.progress.phase, progress.completed < previous.progress.completed { return false }
    let phaseChanged = progress.phase != previous.progress.phase
    let finished = progress.total.map { progress.completed >= $0 } ?? false
    guard phaseChanged || finished || now - previous.time >= minimumInterval else { return false }
    last = (progress, now)
    return true
  }
}

/// Thread-safe front for the coalescer: the indexer reports from background queues.
/// The sink gets one report at a time, in order, and is never called under the lock:
/// whoever finds no delivery under way delivers, also what the others add meanwhile.
/// Nothing is delivered once the scan is cancelled.
nonisolated final class ScanProgressReporter: @unchecked Sendable {
  private let lock = NSLock()
  private var coalescer: ScanProgressCoalescer
  private let sink: @Sendable (ScanProgress) -> Void
  private let clock: @Sendable () -> TimeInterval
  private let isCancelled: @Sendable () -> Bool
  private var waiting: [ScanProgress] = []
  private var isDelivering = false

  init(
    minimumInterval: TimeInterval = 0.1,
    clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    isCancelled: @escaping @Sendable () -> Bool = { false },
    sink: @escaping @Sendable (ScanProgress) -> Void
  ) {
    coalescer = ScanProgressCoalescer(minimumInterval: minimumInterval)
    self.clock = clock
    self.isCancelled = isCancelled
    self.sink = sink
  }

  func report(_ progress: ScanProgress) {
    lock.lock()
    if coalescer.shouldEmit(progress, now: clock()) { waiting.append(progress) }
    let delivers = !isDelivering && !waiting.isEmpty
    if delivers { isDelivering = true }
    lock.unlock()
    guard delivers else { return }
    while let next = nextWaiting() {
      if !isCancelled() { sink(next) }
    }
  }

  /// nil, which ends the delivery, when nothing is waiting any more.
  private func nextWaiting() -> ScanProgress? {
    lock.lock(); defer { lock.unlock() }
    guard !waiting.isEmpty else {
      isDelivering = false
      return nil
    }
    return waiting.removeFirst()
  }
}

/// One scan of the chosen sources: whether its result is still wanted, and where
/// it reports. A cancelled or replaced scan reaches nobody any more.
nonisolated final class SourceScan: @unchecked Sendable {
  private let lock = NSLock()
  private var handler: (@Sendable (ScanProgress) -> Void)?
  private var cancelled = false
  let sources: [URL]

  init(sources: [URL] = []) {
    self.sources = sources
  }

  var isCancelled: Bool {
    lock.lock(); defer { lock.unlock() }
    return cancelled
  }

  func setHandler(_ handler: @escaping @Sendable (ScanProgress) -> Void) {
    lock.lock(); self.handler = handler; lock.unlock()
  }

  func send(_ progress: ScanProgress) {
    lock.lock(); let handler = handler; lock.unlock()
    handler?(progress)
  }

  /// The indexer stops at the next file or clip.
  func cancel() {
    lock.lock(); cancelled = true; handler = nil; lock.unlock()
  }
}

/// Where the running scan is: discovery, probing or matching, coalesced; nil
/// without one. Apart from `AppState`, so that a step redraws the progress views
/// and not the workspace, which stays in use during a replacement scan.
final class ScanStatus: ObservableObject {
  @Published var progress: ScanProgress?
}

// MARK: Encrypted clips

/// What is said about recordings that the car encrypted. Kept in one place so that
/// every notice gives the same two ways out.
nonisolated enum EncryptedClipsText {
  /// How to watch them, and how to stop the car from making more.
  static func waysOut(count: Int) -> String {
    let them = count == 1 ? "it" : "them"
    return "To watch \(them), decrypt \(them) at dashcam.tesla.com with a Tesla account that was linked to the car when it recorded \(them), then open the decrypted \(count == 1 ? "clip" : "clips"). For future recordings, switch off Controls > Safety > Encrypt Dashcam Recordings in the car."
  }

  /// The title of the notice beside a timeline that has some of the recordings.
  static func noticeTitle(count: Int) -> String {
    "\(count) encrypted \(count == 1 ? "clip is" : "clips are") not shown"
  }

  /// Why clips can be missing, for the support sheet.
  static var support: String {
    "Newer cars can encrypt recordings and put them in the EncryptedClips folder. Tescam cannot open those. " + waysOut(count: 2)
  }
}

// MARK: Failure

/// Why a chosen source did not open, in words for the person who chose it.
nonisolated enum SourceFailure: Error, Equatable {
  /// The scan went through and no file is named like a car recording.
  case noRecordings
  /// The scan found no recording, but these items could not be read and may hold some.
  case noReadableRecordings(unreadable: [UnreadableSourceItem])
  /// The source holds recordings, and every one that could make a timeline is encrypted.
  /// `isPartial` when something in it could not be read, so there may be others.
  case onlyEncryptedClips(count: Int, isPartial: Bool)
  /// The source was there and is not any more.
  case disappeared
  case notLoaded

  /// This failure if it is `onlyEncryptedClips`, otherwise nil.
  var encryptedOnly: SourceFailure? {
    if case .onlyEncryptedClips = self { return self }
    return nil
  }

  /// The items of `noReadableRecordings`, otherwise none.
  var unreadableItems: [UnreadableSourceItem] {
    if case .noReadableRecordings(let unreadable) = self { return unreadable }
    return []
  }

  init(_ error: Error) {
    if let failure = error as? SourceFailure {
      self = failure
    } else if let indexError = error as? ClipIndexError {
      switch indexError {
      case .noClipsFound: self = .noRecordings
      case .noReadableClips(let unreadable): self = .noReadableRecordings(unreadable: unreadable)
      case .onlyEncryptedClips(let count, let isPartial): self = .onlyEncryptedClips(count: count, isPartial: isPartial)
      }
    } else {
      self = .notLoaded
    }
  }

  func message(names: [String]) -> String {
    let list = SourceNames.list(names)
    switch self {
    case .noRecordings:
      return "No car recordings found in \(list). Choose the drive itself or the folder that contains RecentClips, SavedClips or SentryClips. Recordings from standalone dash cams are not supported."
    case .noReadableRecordings(let unreadable):
      let what = CoverageReport.unreadableTexts(unreadable, namingSome: true).joined(separator: " and ")
      return "Tescam found no car recordings in \(list), but \(what). Recordings may be there. Check that the drive is connected and that you have permission to open \(unreadable.count == 1 ? "this item" : "these items"), then try again."
    case .onlyEncryptedClips(let count, let isPartial):
      let clips = "\(count) \(count == 1 ? "clip" : "clips")"
      let found = isPartial
        ? "Tescam found only encrypted recordings (\(clips)) in \(list), and it cannot open those. Some items could not be read and may hold others."
        : "\(list) \(names.count == 1 ? "holds" : "hold") only encrypted recordings (\(clips)) that Tescam cannot open."
      return "\(found) \(EncryptedClipsText.waysOut(count: count))"
    case .disappeared:
      return "\(list) \(names.count == 1 ? "is" : "are") no longer available. Check that the drive is connected, then try again."
    case .notLoaded:
      return "Couldn't load the recordings in \(list). Check that the drive is connected, then try again."
    }
  }
}

nonisolated enum SourceNames {
  /// The names in quotes; long lists end with a count.
  static func list(_ names: [String], unnamed: String = "a previous folder") -> String {
    let shown = names.count > 4 ? Array(names.prefix(3)) : names
    var list = shown.map { $0.isEmpty ? unnamed : "“\($0)”" }.joined(separator: ", ")
    if names.count > shown.count { list += " and \(names.count - shown.count) more" }
    return list
  }
}

// MARK: Restoration

/// What opening several folders found, when it was not everything.
nonisolated struct RestorationReport: Equatable {
  nonisolated enum Cause: Equatable {
    /// The remembered folders were opened again, at launch or on reload.
    case reopening
    /// The person chose or dropped these items.
    case opening
    /// The app stopped while it opened the remembered folders, so it left them alone.
    case stoppedWhileOpening
  }

  var restoredNames: [String]
  var missingNames: [String]
  /// Remembered folders that are there but could not be loaded.
  var unloadedNames: [String] = []
  /// Folders of the last choice whose access could not be saved. Straight after the
  /// choice (`opening`) they are open; later they are not, and only a new choice helps.
  var unrememberedNames: [String] = []
  /// With another folder gone (`reopening`): folders that are open now, but whose
  /// access could not be saved. They are among `restoredNames`.
  var unsavedOpenNames: [String] = []
  var cause: Cause = .reopening
  /// Set to `onlyEncryptedClips` when the unloaded folders hold encrypted recordings,
  /// so the drive is not at fault.
  var encryptedFailure: SourceFailure?
  /// What could not be read in the unloaded folders, when no recording was found in them.
  var unreadableItems: [UnreadableSourceItem] = []
  private var unloadedAreEncrypted: Bool { encryptedFailure != nil }

  /// nil when every folder of the last choice came back and can come back next time.
  static func make(
    restored: [String], missing: [String], unremembered: [String] = [], unsavedOpen: [String] = [],
    cause: Cause = .reopening
  ) -> RestorationReport? {
    guard !missing.isEmpty || !unremembered.isEmpty else { return nil }
    return RestorationReport(
      restoredNames: restored, missingNames: missing, unrememberedNames: unremembered, unsavedOpenNames: unsavedOpen,
      cause: cause
    )
  }

  private static func unsaved(_ names: [String]) -> String {
    let them = names.count == 1 ? "it" : "them"
    return "Tescam could not save its access to \(SourceNames.list(names)). You can use \(them) now, but the next launch will not reopen \(them)."
  }

  private static func notReopened(_ names: [String]) -> String {
    "\(SourceNames.list(names)) \(names.count == 1 ? "was" : "were") not reopened, because Tescam could not save its access."
  }

  var isPartial: Bool { !restoredNames.isEmpty }

  /// Only remembered folders can be looked for again.
  var canTryAgain: Bool { cause != .opening && !(missingNames.isEmpty && unloadedNames.isEmpty) }

  var title: String {
    var total = restoredNames.count + missingNames.count + unloadedNames.count
    switch cause {
    case .opening:
      if missingNames.isEmpty { return "The next launch will not reopen everything" }
      return "Opened \(restoredNames.count) of \(total) items"
    case .stoppedWhileOpening:
      total += unrememberedNames.count
      return total == 1 ? "The previous folder was not reopened" : "The previous folders were not reopened"
    case .reopening:
      total += unrememberedNames.count
      if isPartial { return "Reopened \(restoredNames.count) of \(total) folders" }
      if unloadedAreEncrypted, missingNames.isEmpty {
        return total == 1 ? "The previous folder has encrypted recordings" : "The previous folders have encrypted recordings"
      }
      if !unloadedNames.isEmpty {
        return total == 1 ? "The previous folder could not be loaded" : "The previous folders could not be loaded"
      }
      if missingNames.isEmpty {
        return total == 1 ? "The previous folder was not remembered" : "The previous folders were not remembered"
      }
      return total == 1 ? "The previous folder is unavailable" : "The previous folders are unavailable"
    }
  }

  var message: String {
    switch cause {
    case .opening:
      var parts: [String] = []
      if !missingNames.isEmpty {
        let list = SourceNames.list(missingNames, unnamed: "an item")
        parts.append("\(list) could not be opened. The timeline shows only what was opened. To see everything, open all the items together again.")
      }
      if !unrememberedNames.isEmpty { parts.append(Self.unsaved(unrememberedNames)) }
      return parts.map(Self.sentence).joined(separator: " ")
    case .stoppedWhileOpening:
      let stopped = "Tescam stopped while it was opening \(SourceNames.list(missingNames)). Try again, or choose another folder."
      guard !unrememberedNames.isEmpty else { return stopped }
      return Self.sentence(Self.notReopened(unrememberedNames)) + " " + stopped + " To see everything, choose all the folders together again."
    case .reopening:
      var parts: [String] = []
      if let encryptedFailure {
        parts.append(encryptedFailure.message(names: unloadedNames))
      } else if !unloadedNames.isEmpty {
        let verb = unloadedNames.count == 1 ? "was" : "were"
        parts.append("\(SourceNames.list(unloadedNames)) \(verb) found, but no recordings could be loaded.")
        parts += CoverageReport.unreadableTexts(unreadableItems, namingSome: true).map { $0 + "." }
      }
      if !missingNames.isEmpty {
        let verb = missingNames.count == 1 ? "was" : "were"
        parts.append("\(SourceNames.list(missingNames)) \(verb) not found.")
      }
      if !unrememberedNames.isEmpty { parts.append(Self.notReopened(unrememberedNames)) }
      if isPartial { parts.append("The timeline shows only what was reopened.") }
      // Checking the drive helps neither against encryption nor without saved access.
      if !missingNames.isEmpty || (!unloadedNames.isEmpty && !unloadedAreEncrypted) {
        parts.append("\(missingNames.isEmpty ? "Check" : "Reconnect") the drive and try again, or choose a folder.")
      }
      if !unrememberedNames.isEmpty {
        let isOnlyOne = restoredNames.isEmpty && missingNames.isEmpty && unloadedNames.isEmpty && unrememberedNames.count == 1
        parts.append(isOnlyOne ? "Choose the folder again." : "To see everything, choose all the folders together again.")
      }
      if !unsavedOpenNames.isEmpty { parts.append(Self.unsaved(unsavedOpenNames)) }
      return parts.map(Self.sentence).joined(separator: " ")
    }
  }

  private static func sentence(_ text: String) -> String {
    text.prefix(1).uppercased() + text.dropFirst()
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
