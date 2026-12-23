import CoreGraphics
import Darwin
import Foundation
import ImageIO
import TescamTelemetry

/// Pure helpers extracted from `AppState` for telemetry-derived computation.
/// Kept as a value-namespace so it has no instance state and is trivially testable.
nonisolated enum TelemetryProcessor {
  /// Builds a deduplicated route from a parsed telemetry timeline. Skips frames
  /// inside the same whole second and frames whose coordinate did not move.
  static func routePoints(from timeline: TelemetryTimeline) -> [TelemetryRoutePoint] {
    CameraFitting.routePoints(from: timeline)
  }

  /// Compact one-line telemetry overlay text. Returns empty when no SEI frame is available.
  static func formatTelemetryCompact(_ sei: SeiMetadata?, unit: TelemetrySpeedUnit = .kilometersPerHour) -> String {
    guard let sei else { return "" }
    return TelemetryDisplayModel(sei: sei).compactText(unit: unit)
  }

  static func formatTelemetryDetailed(_ sei: SeiMetadata?, unit: TelemetrySpeedUnit = .kilometersPerHour) -> String {
    guard let sei else { return "" }
    return formatTelemetryDetailed(TelemetryDisplayModel(sei: sei), unit: unit)
  }

  /// Detailed one-line text for a reading: the caveat (pending, unavailable,
  /// estimated or stale) leads, so such values never read as exact.
  static func formatTelemetryDetailed(_ reading: TelemetryReading, unit: TelemetrySpeedUnit = .kilometersPerHour) -> String {
    guard let model = reading.model else { return reading.caveat ?? "" }
    let text = formatTelemetryDetailed(model, unit: unit)
    guard let caveat = reading.caveat else { return text }
    return "[\(caveat)]  \(text)"
  }

  static func formatTelemetryDetailed(_ model: TelemetryDisplayModel, unit: TelemetrySpeedUnit = .kilometersPerHour) -> String {
    [
      "Speed: \(model.speedText(unit: unit))",
      "Pedal: \(model.acceleratorText)",
      "Steer: \(model.steeringText)",
      "Gear: \(model.gear)",
      "Assist: \(model.autopilot)",
      "Brake: \(model.brakeApplied ? "On" : "Off")",
      "Signal: \(model.signalText)",
      "Heading: \(model.headingText)",
      "GPS: \(model.locationText)",
      "G: \(model.gForceText)"
    ].joined(separator: "  ")
  }

  /// Cameras that should be present for a clip set based on which cameras were
  /// captured: a pillar camera, or Left/Right without repeaters, means a
  /// six-camera car, repeaters alone a four-camera one. Without any of them the
  /// supplied profile decides.
  static func expectedCoverageCameras(for set: ClipSet, layoutProfile: CameraLayoutProfile) -> Set<Camera> {
    let present = Set(set.files.keys)
    let containsClassicSides = !present.intersection([.left_repeater, .right_repeater]).isEmpty
    let containsPlainSides = !present.intersection([.left, .right]).isEmpty
    let containsPillars = !present.intersection([.left_pillar, .right_pillar]).isEmpty

    if containsPillars || (containsPlainSides && !containsClassicSides) {
      return Set(Camera.sixCamOrder(present: present))
    }
    if containsClassicSides {
      return containsPlainSides ? present : Set(Camera.hw3ClassicOrder)
    }

    switch layoutProfile {
    case .hw3FourCam:
      return Set(Camera.hw3ClassicOrder)
    case .hw4SixCam:
      return Set(Camera.hw4SixCamOrder)
    case .mixedUnknown:
      return present
    }
  }

  /// Builds the summary surfaced on the loaded screen (timeline minutes, gap
  /// count, partial-set count, HW3 vs HW4 counts, per-camera missing counts).
  /// Pure given the supplied layout profile; the profile only matters for
  /// clip sets that are ambiguous (no side cameras detected at all).
  static func buildHealthSummary(
    from sets: [ClipSet],
    layoutProfile: CameraLayoutProfile
  ) -> ExportHealthSummary {
    var partialSetCount = 0
    var four = 0
    var six = 0
    var missingCameraCounts: [Camera: Int] = [:]

    for set in sets {
      let expected = expectedCoverageCameras(for: set, layoutProfile: layoutProfile)
      // A camera whose clip cannot be read is as good as missing.
      let present = Set(set.files.keys).subtracting(set.unreadableCameras)

      if expected == Set(Camera.hw3ClassicOrder) {
        four += 1
      } else if !expected.isDisjoint(with: [.left_pillar, .right_pillar]) {
        six += 1
      }

      if !expected.isEmpty {
        let missing = expected.subtracting(present)
        if !missing.isEmpty {
          partialSetCount += 1
          for camera in missing {
            missingCameraCounts[camera, default: 0] += 1
          }
        }
      }
    }

    // Jumps come from the covered source intervals, so overlapping or
    // adjacent clips never count as a gap and unsorted input is fine.
    let clock = ClockCoverage(sets: sets)
    let gapCount = clock.jumps.count

    let timelineMinutes: Int
    if let minStart = sets.map(\.date).min(), let maxEnd = sets.map(\.endDate).max() {
      timelineMinutes = max(1, Int((maxEnd.timeIntervalSince(minStart) / 60).rounded(.up)))
    } else {
      timelineMinutes = max(1, Int((sets.reduce(0) { $0 + $1.duration } / 60).rounded(.up)))
    }

    return ExportHealthSummary(
      totalMinutes: timelineMinutes,
      recordedSeconds: clock.recordedSeconds,
      clockSpanSeconds: clock.clockSpanSeconds,
      gapCount: gapCount,
      partialSetCount: partialSetCount,
      fourCameraSetCount: four,
      sixCameraSetCount: six,
      missingCameraCounts: missingCameraCounts
    )
  }

  /// Builds high-level facts about a clip set (file count, total duration,
  /// most common resolution, missing-camera count) for the iPad health panel.
  static func buildClipHealthFacts(
    from sets: [ClipSet],
    layoutProfile: CameraLayoutProfile
  ) -> [ClipHealthFact] {
    let totalDuration = sets.reduce(0) { $0 + $1.duration }
    let fileCount = sets.reduce(0) { $0 + $1.files.count }
    let expectedMissing = sets.reduce(0) { partials, set in
      let expected = expectedCoverageCameras(for: set, layoutProfile: layoutProfile)
      return partials + max(0, expected.subtracting(Set(set.files.keys)).count)
    }
    let resolutions = sets.flatMap { set in
      set.naturalSizes.values.map { size in
        "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))"
      }
    }
    let mostCommonResolution = Dictionary(grouping: resolutions, by: { $0 })
      .max { lhs, rhs in lhs.value.count < rhs.value.count }?
      .key ?? "Unknown"

    return [
      ClipHealthFact(title: "Files", value: "\(fileCount)", severity: .info),
      ClipHealthFact(title: "Duration", value: ClockText.duration(totalDuration), severity: .info),
      ClipHealthFact(title: "Main Size", value: mostCommonResolution, severity: .info),
      ClipHealthFact(
        title: "Missing",
        value: "\(expectedMissing)",
        severity: expectedMissing == 0 ? .info : .warning
      )
    ]
  }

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
      // With all duplicates kept, several sets share a minute: take the one that holds this file.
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
        folder: folder, fallbackDate: sets[first].date, clipIndex: first, clipIndices: clips, timestamps: timestamps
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
  /// to the clip's own timestamp and skipping a missing thumbnail.
  static func loadEventSummary(
    folder: URL,
    fallbackDate: Date,
    clipIndex: Int,
    clipIndices: [Int] = [],
    timestamps: EventTimestampParser = EventTimestampParser(timeZone: .current)
  ) -> TescamEventSummary {
    let thumbnailURL = folder.appendingPathComponent("thumb.png")
    let payload = readEventFile(at: folder.appendingPathComponent("event.json")).flatMap(EventJSON.init(data:))
    let trigger = payload?.timestamp.flatMap { timestamps.date(from: $0) }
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

nonisolated struct TelemetryRouteFrame: Equatable, Hashable {
  let seconds: Double
  let coordinate: TelemetryCoordinate
  let speedKmh: Double
  let headingDeg: Double
  let progress: Double
}

nonisolated struct TelemetryRouteReplay {
  let route: [TelemetryRoutePoint]

  init(route: [TelemetryRoutePoint]) {
    self.route = route.sorted { $0.seconds < $1.seconds }
  }

  func frame(at seconds: Double) -> TelemetryRouteFrame {
    guard let first = route.first else {
      return TelemetryRouteFrame(
        seconds: 0,
        coordinate: TelemetryCoordinate(latitude: 0, longitude: 0),
        speedKmh: 0,
        headingDeg: 0,
        progress: 0
      )
    }
    guard let last = route.last, last != first else {
      return Self.frame(from: first, progress: 0)
    }

    if seconds <= first.seconds {
      return Self.frame(from: first, progress: 0)
    }
    if seconds >= last.seconds {
      return Self.frame(from: last, progress: 1)
    }

    let upperIndex = upperBound(for: seconds)
    let lower = route[max(0, upperIndex - 1)]
    let upper = route[min(upperIndex, route.count - 1)]
    let span = max(upper.seconds - lower.seconds, 0.0001)
    let ratio = min(max((seconds - lower.seconds) / span, 0), 1)
    let duration = max(last.seconds - first.seconds, 0.0001)

    return TelemetryRouteFrame(
      seconds: seconds,
      coordinate: TelemetryCoordinate(
        latitude: Self.interpolate(lower.coordinate.latitude, upper.coordinate.latitude, ratio),
        longitude: Self.interpolate(lower.coordinate.longitude, upper.coordinate.longitude, ratio)
      ),
      speedKmh: Self.interpolate(lower.speedKmh, upper.speedKmh, ratio),
      headingDeg: Self.interpolateHeading(from: lower.headingDeg, to: upper.headingDeg, ratio: ratio),
      progress: min(max((seconds - first.seconds) / duration, 0), 1)
    )
  }

  static func displaySamples(from route: [TelemetryRoutePoint], maxPoints: Int = 8_000) -> [TelemetryRoutePoint] {
    guard route.count > maxPoints, maxPoints > 2 else { return route }

    struct ScoredPoint {
      let index: Int
      let score: Double
    }

    var scored: [ScoredPoint] = []
    scored.reserveCapacity(route.count - 2)
    for index in 1..<(route.count - 1) {
      let previous = route[index - 1]
      let current = route[index]
      let next = route[index + 1]
      let headingDelta = Self.headingDelta(from: previous.headingDeg, to: next.headingDeg)
      let distance = Self.distanceMeters(from: previous.coordinate, to: next.coordinate)
      let speedBoost = min(max(current.speedKmh, 0), 140) * 2
      scored.append(ScoredPoint(index: index, score: abs(headingDelta) * 30 + distance + speedBoost))
    }

    let keepCount = maxPoints - 2
    let kept = Set(scored.sorted { $0.score > $1.score }.prefix(keepCount).map(\.index))
    var result = [route[0]]
    result.reserveCapacity(maxPoints)
    for index in 1..<(route.count - 1) where kept.contains(index) {
      result.append(route[index])
    }
    result.append(route[route.count - 1])
    return result
  }

  private static func frame(from point: TelemetryRoutePoint, progress: Double) -> TelemetryRouteFrame {
    TelemetryRouteFrame(
      seconds: point.seconds,
      coordinate: point.coordinate,
      speedKmh: point.speedKmh,
      headingDeg: point.headingDeg,
      progress: progress
    )
  }

  private func upperBound(for seconds: Double) -> Int {
    var low = 0
    var high = route.count
    while low < high {
      let mid = (low + high) / 2
      if route[mid].seconds <= seconds {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return low
  }

  private static func interpolate(_ left: Double, _ right: Double, _ ratio: Double) -> Double {
    left + ((right - left) * ratio)
  }

  private static func interpolateHeading(from left: Double, to right: Double, ratio: Double) -> Double {
    let delta = headingDelta(from: left, to: right)
    let value = left + (delta * ratio)
    if value < 0 {
      return value + 360
    }
    if value >= 360 {
      return value - 360
    }
    return value
  }

  private static func headingDelta(from left: Double, to right: Double) -> Double {
    var delta = right - left
    if delta > 180 {
      delta -= 360
    } else if delta < -180 {
      delta += 360
    }
    return delta
  }

  private static func distanceMeters(from left: TelemetryCoordinate, to right: TelemetryCoordinate) -> Double {
    let earthRadius = 6_371_000.0
    let lat1 = left.latitude * .pi / 180
    let lat2 = right.latitude * .pi / 180
    let dLat = (right.latitude - left.latitude) * .pi / 180
    let dLon = (right.longitude - left.longitude) * .pi / 180
    let a = sin(dLat / 2) * sin(dLat / 2)
      + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
    return earthRadius * 2 * atan2(sqrt(a), sqrt(1 - a))
  }
}

nonisolated enum TelemetryRouteStyle {
  static func lineWidth(latitudeDelta: Double, longitudeDelta: Double) -> Double {
    let delta = max(latitudeDelta, longitudeDelta)
    switch delta {
    case let value where value > 8.0:
      return 2.0
    case let value where value > 4.0:
      return 2.6
    case let value where value > 1.5:
      return 3.1
    case let value where value > 0.7:
      return 3.6
    default:
      return 4.0
    }
  }
}

nonisolated enum TelemetryRouteSignature {
  static func route(_ route: [TelemetryRoutePoint]) -> String {
    route.map { point in
      "\(roundedString(point.seconds)):\(roundedString(point.coordinate.latitude)),\(roundedString(point.coordinate.longitude))"
    }.joined(separator: "|")
  }

  private static func roundedString(_ value: Double) -> String {
    let rounded = (value * 1000).rounded() / 1000
    if rounded.rounded() == rounded {
      return "\(Int(rounded))"
    }
    return "\(rounded)"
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
  private let formatters: [DateFormatter]

  init(timeZone: TimeZone) {
    formatters = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd_HH-mm-ss", "yyyy-MM-dd'T'HH:mm"].map { format in
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = timeZone
      formatter.dateFormat = format
      return formatter
    }
  }

  func date(from text: String) -> Date? {
    for formatter in formatters {
      if let date = formatter.date(from: text) { return date }
    }
    return nil
  }
}
