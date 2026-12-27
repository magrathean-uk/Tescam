import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Reads what the car wrote about its events: `event.json` and `thumb.png` beside the
/// recordings. No instance state, so it is easy to test.
nonisolated enum TelemetryProcessor {
  /// One summary per event folder among the scanned recordings. Folders come from
  /// every recording found, also from those whose clips lost to a duplicate in
  /// another folder: the event is attached to the clip sets of its minutes.
  /// Reads files, so it belongs on the scan queue.
  static func buildEventSummaries(
    recordings: [URL],
    sets: [ClipSet],
    timeZone: TimeZone
  ) -> [TescamEventSummary] {
    var setsByTimestamp: [String: [Int]] = [:]
    for (index, set) in sets.enumerated() { setsByTimestamp[set.timestamp, default: []].append(index) }

    var folders: [URL: Set<Int>] = [:]
    for file in recordings {
      let candidates = setsByTimestamp[String(file.lastPathComponent.prefix(timestampLength))] ?? []
      // In the hour that comes twice, two sets share a minute: take the one that holds this file.
      let own = candidates.count > 1 ? candidates.first { sets[$0].files.values.contains(file) } : nil
      guard let index = own ?? candidates.first else { continue }
      folders[file.deletingLastPathComponent(), default: []].insert(index)
    }

    let timestamps = EventTimestampParser(timeZone: timeZone)
    var events: [TescamEventSummary] = []
    for (folder, indices) in folders {
      let clips = indices.sorted()
      guard let first = clips.first, isEventFolder(folder) || hasEventFile(in: folder) else { continue }
      events.append(loadEventSummary(
        folder: folder, fallbackDate: sets[first].date, clipIndex: first, clipIndices: clips, timestamps: timestamps,
        recorded: clips.map { sets[$0].date...max(sets[$0].date, sets[$0].endDate) }
      ))
    }
    return events.sorted { $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp }
  }

  /// "yyyy-MM-dd_HH-mm-ss" at the start of every recording's name.
  private static let timestampLength = 19

  /// What the car wrote as an event even if its event.json is missing: a folder in
  /// SentryClips or SavedClips. Rolling footage and plain folders are not events.
  private static func isEventFolder(_ folder: URL) -> Bool { eventCategory(of: folder) != nil }

  /// "sentry" or "saved", after the folder that holds the event folder.
  private static func eventCategory(of folder: URL) -> String? {
    switch folder.deletingLastPathComponent().lastPathComponent.lowercased() {
    case "sentryclips": return "sentry"
    case "savedclips": return "saved"
    default: return nil
    }
  }

  /// True for anything of that name, readable or not. Does not follow a link.
  private static func hasEventFile(in folder: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("event.json").path)) != nil
  }

  /// Largest `event.json` that is read. A recorded one is well under 1 KB.
  static let maxEventFileBytes = 64 * 1024
  /// Largest `thumb.png` that is read, and its largest width or height.
  static let maxEventPictureBytes = 4 * 1024 * 1024
  static let maxEventPictureSide = 2048

  static func readEventFile(at url: URL) -> Data? {
    readUntrustedFile(at: url, limit: maxEventFileBytes)
  }

  /// Reads a file that may come from anybody. Returns nil for anything but a regular
  /// file of at most `limit` bytes. Follows no link and never waits on a pipe.
  private static func readUntrustedFile(at url: URL, limit: Int) -> Data? {
    let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }
    guard descriptor >= 0 else { return nil }
    defer { _ = Darwin.close(descriptor) }

    var info = stat()
    guard fstat(descriptor, &info) == 0,
          info.st_mode & S_IFMT == S_IFREG,
          info.st_size <= off_t(limit) else { return nil }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
    return try? handle.read(upToCount: limit)
  }

  /// The event's picture, decoded no larger than `maxPixels` on its longer side.
  /// Nil when it is missing, not a PNG or larger than the limits. Do not call it on
  /// the main thread.
  static func eventPicture(at url: URL, maxPixels: Int) -> CGImage? {
    guard let data = readUntrustedFile(at: url, limit: maxEventPictureBytes),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetType(source) as String? == "public.png",
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          (1...maxEventPictureSide).contains(width),
          (1...maxEventPictureSide).contains(height) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixels
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
  }

  /// Reads a single `event.json` payload alongside the clip folder, falling back
  /// to the clip's own timestamp and skipping a missing thumbnail. `recorded` holds
  /// the stretches of the event's clips, which place a trigger in a repeated hour.
  static func loadEventSummary(
    folder: URL,
    fallbackDate: Date,
    clipIndex: Int,
    clipIndices: [Int] = [],
    timestamps: EventTimestampParser = EventTimestampParser(timeZone: .current),
    recorded: [ClosedRange<Date>] = []
  ) -> TescamEventSummary {
    let thumbnailURL = folder.appendingPathComponent("thumb.png")
    let payload = readEventFile(at: folder.appendingPathComponent("event.json")).flatMap(EventJSON.init(data:))
    let trigger = payload?.timestamp.flatMap { timestamps.date(from: $0, near: recorded) }
    var coordinate: TelemetryCoordinate?
    if let latitude = payload?.latitude, let longitude = payload?.longitude {
      coordinate = TelemetryCoordinate(latitude: latitude, longitude: longitude)
    }
    return TescamEventSummary(
      id: folder.standardizedFileURL.path,
      clipIndex: clipIndex,
      timestamp: trigger ?? fallbackDate,
      folderURL: folder,
      thumbnailURL: FileManager.default.fileExists(atPath: thumbnailURL.path) ? thumbnailURL : nil,
      city: payload?.city ?? "",
      street: payload?.street ?? "",
      reason: payload?.reason ?? eventCategory(of: folder) ?? "recording",
      camera: payload?.camera ?? "",
      coordinate: coordinate?.isUsable == true ? coordinate : nil,
      hasRecordedTrigger: trigger != nil,
      clipIndices: clipIndices,
      isEventFileUnreadable: payload == nil && hasEventFile(in: folder)
    )
  }
}

/// The fields of an `event.json` that the app uses. Each is read on its own, so one
/// of an unexpected type does not cost the others.
nonisolated private struct EventJSON: Decodable {
  let timestamp: String?
  let city: String?
  let street: String?
  let latitude: Double?
  let longitude: Double?
  let reason: String?
  let camera: String?

  enum CodingKeys: String, CodingKey {
    case timestamp
    case city
    case street
    case latitude = "est_lat"
    case longitude = "est_lon"
    case reason
    case camera
  }

  init?(data: Data) {
    let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]
    let json = data.starts(with: byteOrderMark) ? Data(data.dropFirst(byteOrderMark.count)) : data
    guard let payload = try? JSONDecoder().decode(EventJSON.self, from: json) else { return nil }
    self = payload
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    func text(_ key: CodingKeys) -> String? {
      guard let raw = try? values.decode(String.self, forKey: key) else { return nil }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    func number(_ key: CodingKeys) -> Double? {
      if let value = try? values.decode(Double.self, forKey: key) { return value }
      return text(key).flatMap { Double($0) }
    }
    timestamp = text(.timestamp)
    city = text(.city)
    street = text(.street)
    latitude = number(.latitude)
    longitude = number(.longitude)
    reason = text(.reason)
    camera = text(.camera)
  }
}

/// Reads an event's trigger time in the zone the recordings were indexed in. The
/// accepted forms are those of the command line.
nonisolated struct EventTimestampParser {
  private let clock: ClipClock
  private let formatters: [DateFormatter]

  init(timeZone: TimeZone) {
    clock = ClipClock(timeZone: timeZone)
    // The text is a wall time, read as if it were UTC. `clock` turns it into an instant.
    formatters = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd_HH-mm-ss", "yyyy-MM-dd'T'HH:mm"].map { format in
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      formatter.dateFormat = format
      return formatter
    }
  }

  /// A time in a repeated hour means the instant nearest to the `recorded` stretches.
  /// When both are equally near, also without any stretch, it is the second, as for clips.
  func date(from text: String, near recorded: [ClosedRange<Date>] = []) -> Date? {
    for formatter in formatters {
      guard let wall = formatter.date(from: text) else { continue }
      switch clock.reading(of: wall) {
      case .once(let date), .skipped(let date):
        return date
      case .repeated(let first, let second):
        return distance(from: first, to: recorded) < distance(from: second, to: recorded) ? first : second
      }
    }
    return nil
  }

  private func distance(from instant: Date, to recorded: [ClosedRange<Date>]) -> TimeInterval {
    recorded.map { stretch in
      max(0, stretch.lowerBound.timeIntervalSince(instant), instant.timeIntervalSince(stretch.upperBound))
    }.min() ?? .infinity
  }
}
