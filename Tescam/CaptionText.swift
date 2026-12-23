import Foundation

/// The wall-clock time the picture was recorded at, split for display. This is
/// recording time: not the playback position along the timeline and not the length
/// of the selected range, which are shown (and labelled) elsewhere.
nonisolated enum RecordingClock {
  struct Parts: Equatable {
    let date: String
    let time: String
    var line: String { "\(date) \(time)" }
  }

  /// `overlayText` is "<date> <time>" as the playback clock formats it.
  static func parts(overlayText: String, privacyMode: Bool) -> Parts {
    if privacyMode { return Parts(date: "Privacy", time: "Hidden") }
    let words = overlayText.split(separator: " ")
    guard let first = words.first else { return Parts(date: "Loaded", time: "00:00:00") }
    let time = words.count >= 2 ? String(words[1]) : "00:00:00"
    return Parts(date: String(first), time: time)
  }
}

/// What is missing from the footage, in plain words, instead of letter codes.
/// Every incomplete span, missing recording or excluded camera is a warning that
/// names what is affected; the outcome "nothing missing" is stated too.
nonisolated struct CoverageReport: Equatable {
  enum Severity: Equatable {
    case complete
    case warning
    case note
  }

  struct Item: Equatable, Identifiable {
    let severity: Severity
    let text: String
    var id: String { text }
  }

  let items: [Item]

  /// Only the items that need attention, for the dock beside Export.
  var warnings: [Item] { items.filter { $0.severity == .warning } }

  /// One short line for the warnings, or nil when nothing needs attention.
  var warningLine: String? {
    let texts = warnings.map(\.text)
    return texts.isEmpty ? nil : texts.joined(separator: " · ")
  }

  static func make(
    gapCount: Int,
    skippedSeconds: Double = 0,
    clockRewinds: [ClockRewind] = [],
    incompleteSpanCount: Int,
    excludedCameraCount: Int,
    duplicateFileCount: Int = 0,
    duplicateTimestampCount: Int = 0,
    overlapMinuteCount: Int = 0
  ) -> CoverageReport {
    var items: [Item] = []
    if gapCount > 0 {
      if skippedSeconds > 0 {
        // The clock jumps over this time; no footage exists for it.
        items.append(Item(
          severity: .warning,
          text: "\(gapCount) clock \(gapCount == 1 ? "jump" : "jumps") · \(ClockText.duration(skippedSeconds)) not recorded"
        ))
      } else {
        items.append(Item(severity: .warning, text: "\(gapCount) \(gapCount == 1 ? "gap" : "gaps") with no recording"))
      }
    }
    if !clockRewinds.isEmpty {
      let seconds = clockRewinds.reduce(0) { $0 + $1.seconds }
      items.append(Item(
        severity: .warning,
        text: "\(clockRewinds.count) \(clockRewinds.count == 1 ? "recording overlaps" : "recordings overlap") the one before · clock goes back \(ClockText.duration(seconds))"
      ))
    }
    if incompleteSpanCount > 0 {
      items.append(Item(
        severity: .warning,
        text: "\(incompleteSpanCount) \(incompleteSpanCount == 1 ? "span is" : "spans are") missing a camera"
      ))
    }
    if excludedCameraCount > 0 {
      items.append(Item(
        severity: .warning,
        text: "\(excludedCameraCount) \(excludedCameraCount == 1 ? "camera" : "cameras") left out of the export"
      ))
    }
    if duplicateFileCount > 0 {
      items.append(Item(severity: .note, text: "\(duplicateFileCount) duplicate \(duplicateFileCount == 1 ? "file" : "files") ignored"))
    }
    if duplicateTimestampCount > 0 {
      items.append(Item(
        severity: .note,
        text: "\(duplicateTimestampCount) \(duplicateTimestampCount == 1 ? "clip shares" : "clips share") a start time"
      ))
    }
    if overlapMinuteCount > 0 {
      items.append(Item(
        severity: .note,
        text: "\(overlapMinuteCount) \(overlapMinuteCount == 1 ? "minute" : "minutes") recorded twice"
      ))
    }
    if items.isEmpty {
      items.append(Item(severity: .complete, text: "Every camera recorded the whole selection"))
    }
    return CoverageReport(items: items)
  }
}
