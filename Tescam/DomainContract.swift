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

// MARK: - Clip length

/// What a clip's own metadata makes of it. The command line has the same limit.
nonisolated enum ClipLengthRule {
  /// The car starts a new clip about every minute. A clip that declares more than this
  /// is damaged or prepared, and its length would become the length of the timeline.
  /// Only the length is not believed: its pictures can be good footage.
  static let maxClipSeconds = 600.0

  /// One entry of a track's edit list, in seconds. An empty one has no media.
  nonisolated struct Edit {
    let isEmpty: Bool
    let mediaStart, mediaSeconds, clipStart, clipSeconds: Double
  }

  /// The cursor reports media time. Only extrapolate a single, unscaled stretch
  /// of footage preceded by zero or more empty edits.
  static func clipTime(ofMedia time: Double, edits: some BidirectionalCollection<Edit>) -> Double? {
    guard let edit = edits.last, !edit.isEmpty, edits.dropLast().allSatisfy(\.isEmpty),
          edit.mediaSeconds > 0, edit.mediaSeconds == edit.clipSeconds, edit.clipStart >= 0
    else { return nil }
    let mapped = time - edit.mediaStart + edit.clipStart
    let end = edit.clipStart + edit.clipSeconds
    guard mapped.isFinite, end.isFinite else { return nil }
    // Subtracting a media origin can round a picture at the end just below it.
    return abs(mapped - end) <= 4 * end.ulp ? end : mapped
  }

  /// A sparse file can declare the end in decoding order and show a picture later.
  /// All three times are on the clip's clock.
  static func endIncludingLastPicture(declared: Double, last: Double, usual: Double) -> Double {
    let end = last + usual
    return declared > 0 && declared <= last && end <= maxClipSeconds ? end : declared
  }

  /// `declaredSeconds` is the length of the file, not finite when it declares none;
  /// `videoSeconds` is the end of its pictures and `naturalSize` nil without a video track.
  static func probe(
    declaredSeconds fileSeconds: Double, videoSeconds: Double? = nil, naturalSize: CGSize?, frameRate: Double?
  ) -> ClipAssetProbe {
    // Sound can go on after the pictures. The command line goes by the pictures, so a
    // file that is too long only because of its sound is not damaged.
    var declaredSeconds = fileSeconds
    if fileSeconds > maxClipSeconds, let videoSeconds, videoSeconds.isFinite, videoSeconds > 0 {
      declaredSeconds = videoSeconds
    }
    let hasLength = declaredSeconds.isFinite && declaredSeconds > 0
    let isTooLong = declaredSeconds > maxClipSeconds
    return ClipAssetProbe(
      // Never the declared length of a clip that is too long: a set without any
      // other length takes this one.
      duration: hasLength && !isTooLong ? max(0.1, declaredSeconds) : 60,
      naturalSize: naturalSize ?? CGSize(width: 1280, height: 960),
      frameRate: frameRate,
      isReadable: hasLength && naturalSize != nil,
      isLengthKnown: !isTooLong
    )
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

  /// A size that cannot be read counts as 0.
  static func fileSize(of url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
  }

  /// Index of the copy to use: a readable one before a damaged one, then the longest,
  /// then the larger file, then the earliest path. A copy that was cut off can still
  /// declare the full length, but it is smaller. `size` is asked only when length
  /// leaves more than one copy.
  static func preferredIndex(
    of copies: [(url: URL, probe: ClipAssetProbe)],
    size: (URL) -> Int = { ClipCopyRule.fileSize(of: $0) }
  ) -> Int {
    let readable = copies.indices.filter { copies[$0].probe.hasUsableLength }
    var candidates = readable.isEmpty ? Array(copies.indices) : readable
    if !readable.isEmpty {
      let longest = candidates.map { copies[$0].probe.duration }.max() ?? 0
      candidates = candidates.filter { copies[$0].probe.duration >= longest - lengthTolerance }
    }
    if candidates.count > 1 {
      let sizes = Dictionary(uniqueKeysWithValues: candidates.map { ($0, size(copies[$0].url)) })
      let largest = sizes.values.max() ?? 0
      candidates = candidates.filter { sizes[$0] == largest }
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
  /// Encrypted recordings, which nothing on a computer can play, so they are left out.
  var encryptedClipCount = 0
}

// MARK: - Movie length

nonisolated enum ExportFrameCount {
  /// The app renders one sequence of frames and rounds its length up to a whole frame.
  static func frames(seconds: Double, fps: Double) -> Int {
    max(1, Int((seconds * fps).rounded(.up)))
  }
}
