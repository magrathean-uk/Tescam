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
  static func parts(overlayText: String) -> Parts {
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
    unreadableClipCount: Int = 0,
    endedEarlyCount: Int = 0,
    repeatedTimeCount: Int = 0,
    excludedCameraCount: Int,
    duplicateFileCount: Int = 0,
    duplicateTimestampCount: Int = 0,
    overlapSeconds: Double = 0,
    notes: ScanNotes = ScanNotes()
  ) -> CoverageReport {
    var items: [Item] = []
    items += unreadableTexts(notes.unreadableItems).map { Item(severity: .warning, text: $0) }
    if notes.encryptedClipCount > 0 {
      let n = notes.encryptedClipCount
      items.append(Item(severity: .warning, text: "\(n) encrypted \(n == 1 ? "clip" : "clips") left out"))
    }
    if gapCount > 0 {
      // What could not be read or is encrypted may hold this time, so it is only known
      // to be missing here.
      let mayExist = !notes.unreadableItems.isEmpty || notes.encryptedClipCount > 0
      if skippedSeconds > 0 {
        items.append(Item(
          severity: .warning,
          text: "\(gapCount) clock \(gapCount == 1 ? "jump" : "jumps") · \(ClockText.duration(skippedSeconds)) "
            + (mayExist ? "without clips" : "not recorded")
        ))
      } else {
        items.append(Item(
          severity: .warning,
          text: "\(gapCount) \(gapCount == 1 ? "gap" : "gaps") " + (mayExist ? "without clips" : "with no recording")
        ))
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
        text: "\(incompleteSpanCount) \(incompleteSpanCount == 1 ? "clip is" : "clips are") missing a camera"
      ))
    }
    if unreadableClipCount > 0 {
      items.append(Item(
        severity: .warning,
        text: "\(unreadableClipCount) \(unreadableClipCount == 1 ? "clip" : "clips") could not be read"
      ))
    }
    if endedEarlyCount > 0 {
      items.append(Item(
        severity: .warning,
        text: "\(endedEarlyCount) \(endedEarlyCount == 1 ? "camera" : "cameras") ended early"
      ))
    }
    if repeatedTimeCount > 0 {
      items.append(Item(
        severity: .warning,
        text: "\(repeatedTimeCount) \(repeatedTimeCount == 1 ? "clip" : "clips") from the hour the clocks went back: "
          + "\(repeatedTimeCount == 1 ? "its time" : "their times") may be an hour off"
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
    if notes.damagedCopyCount > 0 {
      let n = notes.damagedCopyCount
      items.append(Item(severity: .note, text: "\(n) damaged \(n == 1 ? "copy" : "copies") replaced by a good one"))
    }
    if overlapSeconds > 0 {
      items.append(Item(severity: .note, text: "\(ClockText.duration(overlapSeconds)) recorded twice"))
    }
    if notes.rejectedNameCount > 0 {
      let n = notes.rejectedNameCount
      items.append(Item(
        severity: .note, text: "\(n) dated \(n == 1 ? "video" : "videos") left out: date or camera not recognised"
      ))
    }
    if notes.skippedTimeCount > 0 {
      items.append(Item(
        severity: .note, text: "The camera’s clock did not follow a clock change here. Times are shown as in the file names"
      ))
    }
    if items.isEmpty {
      items.append(Item(severity: .complete, text: "Every camera recorded the whole selection"))
    }
    return CoverageReport(items: items)
  }

  /// What the scan could not read: one text for the folders and one for the files, if any.
  /// Each names up to two items; for more, `namingSome` still names two instead of only counting.
  static func unreadableTexts(_ unreadable: [UnreadableSourceItem], namingSome: Bool = false) -> [String] {
    let folders = unreadable.filter(\.isFolder)
    let files = unreadable.filter { !$0.isFolder }
    return (folders.isEmpty ? [] : [unreadableText(folders, one: "folder", many: "folders", namingSome: namingSome)])
      + (files.isEmpty ? [] : [unreadableText(files, one: "file", many: "files", namingSome: namingSome)])
  }

  /// The local log includes details for the first fifty items.
  private static func unreadableText(
    _ unreadable: [UnreadableSourceItem], one: String, many: String, namingSome: Bool
  ) -> String {
    let count = "\(unreadable.count) \(unreadable.count == 1 ? one : many) could not be read"
    guard unreadable.count <= 2 || namingSome else { return count }
    let names = unreadable.prefix(2).map(\.url.lastPathComponent).joined(separator: ", ")
    return "\(count): \(names)" + (unreadable.count > 2 ? " and \(unreadable.count - 2) more" : "")
  }
}
