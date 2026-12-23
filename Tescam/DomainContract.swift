import Foundation

// The rules of docs/architecture/domain-contract.md that the scan and the export
// apply. The command line has its own implementation of the same rules, and the
// cases under fixtures/domain hold for both.

// MARK: - Recording time

/// Turns the wall-clock times in clip names into instants.
nonisolated struct ClipClock {
  enum Reading: Equatable {
    case once(Date)
    /// The clocks went back, so the time came twice.
    case repeated(first: Date, second: Date)
    /// The clocks went forward over this time. The instant has the offset in force before that.
    case skipped(Date)
  }

  let timeZone: TimeZone

  /// The time in a clip name as if it were UTC, or nil when no calendar has it.
  static func wallTimeParser() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return formatter
  }

  /// `wall` is a time from `wallTimeParser`.
  func reading(of wall: Date) -> Reading {
    let day = 86_400.0
    let offsetBefore = Double(timeZone.secondsFromGMT(for: wall.addingTimeInterval(-day)))
    let offsetAfter = Double(timeZone.secondsFromGMT(for: wall.addingTimeInterval(day)))
    let before = wall.addingTimeInterval(-offsetBefore)
    let after = wall.addingTimeInterval(-offsetAfter)
    guard offsetBefore != offsetAfter else { return .once(before) }
    let beforeHolds = Double(timeZone.secondsFromGMT(for: before)) == offsetBefore
    let afterHolds = Double(timeZone.secondsFromGMT(for: after)) == offsetAfter
    switch (beforeHolds, afterHolds) {
    case (true, true): return .repeated(first: before, second: after)
    case (true, false): return .once(before)
    case (false, true): return .once(after)
    case (false, false): return .skipped(before)
    }
  }

  func isSkipped(_ wall: Date) -> Bool {
    if case .skipped = reading(of: wall) { return true }
    return false
  }

  /// The clock that named the clips. A name inside an hour that `timeZone` skipped
  /// shows that the camera did not follow the zone. All names are then read with
  /// the offset in force before that change.
  static func thatNamed(_ walls: [Date], timeZone: TimeZone) -> ClipClock {
    let clock = ClipClock(timeZone: timeZone)
    guard let first = walls.filter(clock.isSkipped).min(),
          case .skipped(let instant) = clock.reading(of: first),
          let fixed = TimeZone(secondsFromGMT: Int(first.timeIntervalSince(instant).rounded())) else { return clock }
    return ClipClock(timeZone: fixed)
  }

  enum Pass: Int { case first, second }

  /// The pass through a repeated hour in which a file was written: it was last
  /// changed between the two instants its name can mean, or within the same length
  /// of time after the second. Nil when the date proves neither, as after a copy.
  static func pass(changed: Date?, first: Date, second: Date) -> Pass? {
    guard let changed else { return nil }
    let shift = second.timeIntervalSince(first)
    let sinceFirst = changed.timeIntervalSince(first)
    if sinceFirst >= 0, sinceFirst < shift { return .first }
    if sinceFirst >= shift, sinceFirst < 2 * shift { return .second }
    return nil
  }
}

// MARK: - Copies of one clip

/// Which copy of a clip is used when the sources hold more than one.
nonisolated enum ClipCopyRule {
  /// Copies whose lengths differ by no more than this count as equally long.
  static let lengthTolerance = 0.25

  /// Paths are compared byte by byte in UTF-8, so the order is the same on every platform.
  static func precedes(_ lhs: URL, _ rhs: URL) -> Bool {
    lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
  }

  /// Index of the copy to use: a readable one before a damaged one, then the longest
  /// (`preferNewest`: the last changed), then the earliest path.
  static func preferredIndex(
    of copies: [(url: URL, probe: ClipAssetProbe)],
    policy: DuplicateClipPolicy,
    changed: (URL) -> Date
  ) -> Int {
    let readable = copies.indices.filter { copies[$0].probe.isReadable }
    var candidates = readable.isEmpty ? Array(copies.indices) : readable
    if policy == .preferNewest {
      let dates = candidates.map { changed(copies[$0].url) }
      let newest = dates.max()
      candidates = zip(candidates, dates).filter { $0.1 == newest }.map { $0.0 }
    } else if !readable.isEmpty {
      let longest = candidates.map { copies[$0].probe.duration }.max() ?? 0
      candidates = candidates.filter { copies[$0].probe.duration >= longest - lengthTolerance }
    }
    return candidates.min { precedes(copies[$0].url, copies[$1].url) } ?? 0
  }
}

// MARK: - What the scan could not use

/// A folder or file that the scan could not read, so what it holds is left out.
nonisolated struct UnreadableSourceItem: Equatable {
  let url: URL
  let isFolder: Bool
  let reason: String
}

/// What the scan left out or could not be sure about.
nonisolated struct ScanNotes: Equatable {
  var unreadableItems: [UnreadableSourceItem] = []
  /// Dated videos with an impossible date or an unknown camera in the name.
  var rejectedNameCount = 0
  /// Damaged files left out because another copy of the same clip can be read.
  var damagedCopyCount = 0
  /// Clip sets from an hour that came twice when the clocks went back.
  var repeatedTimeSetIDs: Set<String> = []
  /// Clip sets named with a time that was skipped when the clocks went forward.
  var skippedTimeCount = 0
}

// MARK: - Movie length

nonisolated enum ExportFrameCount {
  /// The app renders one sequence of frames and rounds its length up to a whole frame.
  static func frames(seconds: Double, fps: Double) -> Int {
    max(1, Int((seconds * fps).rounded(.up)))
  }
}
