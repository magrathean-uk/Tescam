import Foundation
import TescamTelemetry
import Darwin
import CryptoKit

// Evidence files written next to an export: a manifest with SHA-256 hashes, a
// telemetry CSV and a GPX track. Formatting is pure; the CSV and GPX are streamed
// row by row to temp files that only move into place once the whole set is done.

nonisolated enum EvidenceError: LocalizedError, Equatable {
  case cancelled
  case unreadable(file: String, detail: String)
  case writeFailed(file: String, detail: String)
  case sourceChanged(file: String)
  case movieChanged(file: String)

  var errorDescription: String? {
    switch self {
    case .cancelled:
      return "Evidence files were cancelled."
    case .unreadable(let file, let detail):
      return "Could not read \(file) to hash it: \(detail)"
    case .writeFailed(let file, let detail):
      return "Could not write evidence file \(file): \(detail)"
    case .sourceChanged(let file):
      return "Source clip \(file) changed while the export was running, so evidence files would not match the video."
    case .movieChanged(let file):
      return "\(file) was moved, replaced or changed while its evidence files were being written, so no manifest was saved."
    }
  }
}

// MARK: - Hashing

nonisolated struct FileFingerprint: Equatable {
  let sha256: String
  let byteCount: Int64
}

nonisolated enum FileHasher {
  static let defaultChunkSize = 1 << 20

  static func sha256Hex(of data: Data) -> String {
    hex(SHA256.hash(data: data))
  }

  /// Streams the file through SHA-256 in `chunkSize` pieces so a multi-gigabyte
  /// export never has to fit in memory. `onBytes` receives each chunk's size;
  /// `shouldCancel` is checked between chunks.
  static func fingerprint(
    of url: URL,
    chunkSize: Int = defaultChunkSize,
    onBytes: (Int) -> Void = { _ in },
    shouldCancel: () -> Bool = { false }
  ) throws -> FileFingerprint {
    let handle: FileHandle
    do {
      handle = try FileHandle(forReadingFrom: url)
    } catch {
      throw EvidenceError.unreadable(file: url.lastPathComponent, detail: error.localizedDescription)
    }
    defer { try? handle.close() }

    var hasher = SHA256()
    var total: Int64 = 0
    while true {
      if shouldCancel() { throw EvidenceError.cancelled }
      let chunk: Data?
      do {
        chunk = try autoreleasepool { try handle.read(upToCount: max(1, chunkSize)) }
      } catch {
        throw EvidenceError.unreadable(file: url.lastPathComponent, detail: error.localizedDescription)
      }
      guard let chunk, !chunk.isEmpty else { break }
      hasher.update(data: chunk)
      total += Int64(chunk.count)
      onBytes(chunk.count)
    }
    return FileFingerprint(sha256: hex(hasher.finalize()), byteCount: total)
  }

  static func hex(_ digest: SHA256.Digest) -> String {
    let digits = Array("0123456789abcdef")
    var out = ""
    out.reserveCapacity(64)
    for byte in digest {
      out.append(digits[Int(byte >> 4)])
      out.append(digits[Int(byte & 0x0F)])
    }
    return out
  }
}


// MARK: - Telemetry samples

nonisolated struct EvidenceTelemetrySample: Equatable {
  var date: Date
  /// True when the parser had no per-sample time and spaced the samples at a
  /// nominal frame interval, so `date` is an estimate.
  var timeEstimated = false
  var speedKmh: Double?
  var autopilotState: String
  var acceleratorPercent: Double?
  var brakeApplied: Bool
  var steeringAngleDeg: Double?
  var headingDeg: Double?
  var latitude: Double?
  var longitude: Double?
  var gear: String
  var leftIndicator: Bool
  var rightIndicator: Bool
  /// The clip the reading comes from, as in the manifest, and where the reading
  /// is in that clip and in the exported movie.
  var sourceClip = ""
  var camera = ""
  var clipSeconds: Double?
  var movieSeconds: Double?

  var hasPosition: Bool { latitude != nil && longitude != nil }

  init(sei: SeiMetadata, date: Date, timeEstimated: Bool = false) {
    func finite(_ value: Double) -> Double? { value.isFinite ? value : nil }
    self.date = date
    self.timeEstimated = timeEstimated
    speedKmh = finite(Double(sei.vehicleSpeedMps) * 3.6)
    switch sei.autopilotState {
    case .none: autopilotState = "none"
    case .selfDriving: autopilotState = "self_driving"
    case .autosteer: autopilotState = "autosteer"
    case .tacc: autopilotState = "tacc"
    case .unknown: autopilotState = "unknown"
    }
    acceleratorPercent = finite(Double(sei.acceleratorPedalPosition))
    brakeApplied = sei.brakeApplied
    steeringAngleDeg = finite(Double(sei.steeringWheelAngle))
    switch sei.gearState {
    case .park: gear = "park"
    case .drive: gear = "drive"
    case .reverse: gear = "reverse"
    case .neutral: gear = "neutral"
    default: gear = "unknown"
    }
    leftIndicator = sei.blinkerLeft
    rightIndicator = sei.blinkerRight
    let coordinate = TelemetryCoordinate(latitude: sei.latitudeDeg, longitude: sei.longitudeDeg)
    if coordinate.isUsable {
      latitude = coordinate.latitude
      longitude = coordinate.longitude
      // A heading the file left out reads as 0, which is north, so it counts only with a position.
      headingDeg = finite(sei.headingDeg)
    }
  }
}

/// Locale-free formatting helpers shared by the writers. Numbers are rendered
/// from integers so the decimal separator is always ".".
nonisolated enum EvidenceFormat {
  static let utc = TimeZone(secondsFromGMT: 0)!

  static func fixed(_ value: Double?, decimals: Int) -> String {
    guard let value, value.isFinite else { return "" }
    var scale: Double = 1
    for _ in 0..<decimals { scale *= 10 }
    let scaled = (abs(value) * scale).rounded(.toNearestOrAwayFromZero)
    guard scaled < 9e18 else { return "" }
    let units = Int64(scaled)
    let divisor = Int64(scale)
    var text = String(units / divisor)
    if decimals > 0 {
      let fraction = String(units % divisor)
      text += "." + String(repeating: "0", count: decimals - fraction.count) + fraction
    }
    return (value < 0 && units != 0) ? "-" + text : text
  }

  static func formatter(timeZone: TimeZone, fractional: Bool) -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = timeZone
    formatter.formatOptions = fractional
      ? [.withInternetDateTime, .withFractionalSeconds]
      : [.withInternetDateTime]
    return formatter
  }

  /// UTC (`...Z`) unless a time zone is given, which renders its offset (`...+01:00`).
  static func iso8601(_ date: Date, fractional: Bool, timeZone: TimeZone = utc) -> String {
    formatter(timeZone: timeZone, fractional: fractional).string(from: date)
  }

  static func rangeDescription(start: Date, end: Date, timeZone: TimeZone) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return "\(formatter.string(from: start))  ->  \(formatter.string(from: end))"
  }

  static func offsetText(for timeZone: TimeZone, at date: Date) -> String {
    let seconds = timeZone.secondsFromGMT(for: date)
    let minutes = abs(seconds) / 60
    return (seconds < 0 ? "-" : "+") + String(format: "%02d:%02d", minutes / 60, minutes % 60)
  }

  /// "Europe/London (UTC+01:00)".
  static func zoneText(_ timeZone: TimeZone, at date: Date) -> String {
    "\(timeZone.identifier) (UTC\(offsetText(for: timeZone, at: date)))"
  }
}

// MARK: - Streamed output files

/// A file written in pieces in the work folder of its evidence step, hashing as it
/// goes. Nothing replaces the final name until `promote()`, so a failed or
/// cancelled run never touches an earlier run's files.
nonisolated final class EvidenceStreamFile {
  static let flushThreshold = 1 << 16

  let finalURL: URL
  let tempURL: URL
  private var handle: FileHandle?
  private var buffer = Data()
  private var hasher = SHA256()
  private(set) var byteCount: Int64 = 0
  private(set) var sha256 = ""

  init(finalURL: URL, in folder: URL) throws {
    self.finalURL = finalURL
    tempURL = folder.appendingPathComponent(finalURL.lastPathComponent)
    guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
      throw EvidenceError.writeFailed(file: finalURL.lastPathComponent, detail: "could not create a temporary file")
    }
    do {
      handle = try FileHandle(forWritingTo: tempURL)
    } catch {
      try? FileManager.default.removeItem(at: tempURL)
      throw EvidenceError.writeFailed(file: finalURL.lastPathComponent, detail: error.localizedDescription)
    }
  }

  func append(_ text: String) throws {
    buffer.append(contentsOf: text.utf8)
    if buffer.count >= Self.flushThreshold { try flush() }
  }

  func append(_ data: Data) throws {
    buffer.append(data)
    if buffer.count >= Self.flushThreshold { try flush() }
  }

  private func flush() throws {
    guard !buffer.isEmpty, let handle else { return }
    do {
      try handle.write(contentsOf: buffer)
    } catch {
      throw EvidenceError.writeFailed(file: finalURL.lastPathComponent, detail: error.localizedDescription)
    }
    hasher.update(data: buffer)
    byteCount += Int64(buffer.count)
    buffer.removeAll(keepingCapacity: true)
  }

  /// Writes everything to the drive and closes; returns the name, size and
  /// SHA-256 of what was written. Some file systems report a failed write only here.
  func finish(beforeFlush: () throws -> Void = {}) throws -> EvidenceFileRecord {
    try beforeFlush()
    try flush()
    if let open = handle {
      handle = nil
      do {
        try Self.synchronize(open)
        try open.close()
      } catch {
        try? open.close()
        throw EvidenceError.writeFailed(file: finalURL.lastPathComponent, detail: error.localizedDescription)
      }
    }
    sha256 = FileHasher.hex(hasher.finalize())
    return EvidenceFileRecord(name: finalURL.lastPathComponent, byteCount: byteCount, sha256: sha256)
  }

  private static func synchronize(_ handle: FileHandle) throws {
    let descriptor = handle.fileDescriptor
    if fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 { return }
    let code = errno
    // Not every file system can do this; closing the file still reports a failed write.
    guard code != ENOTSUP, code != EINVAL else { return }
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
  }

  func promote() throws {
    let code = ExclusiveMove.move(from: tempURL, to: finalURL)
    guard code == 0 else {
      let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
      throw EvidenceError.writeFailed(file: finalURL.lastPathComponent, detail: error.localizedDescription)
    }
  }

  func discard() {
    try? handle?.close()
    handle = nil
    try? FileManager.default.removeItem(at: tempURL)
  }
}

// MARK: - Telemetry that could not be read

/// A clip whose telemetry is missing or stops early although the clip was used.
/// Without it a car that recorded nothing and a failed read look the same.
nonisolated struct TelemetryProblem: Equatable {
  enum Reason: String {
    /// H.265 video, whose telemetry this app cannot read.
    case unsupportedVideo = "unsupported_video"
    case unreadable
    /// Damaged part of the way through; the readings before that were used.
    case endedEarly = "ended_early"

    init(_ error: Error) {
      self = error as? TelemetryParserError == .unsupportedVideoFormat ? .unsupportedVideo : .unreadable
    }
  }

  let url: URL
  let camera: Camera
  let clipStart: Date
  let reason: Reason

  init(_ source: TelemetrySource.Choice, clipStart: Date, reason: Reason) {
    url = source.url
    camera = source.camera
    self.clipStart = clipStart
    self.reason = reason
  }

  /// For the export log.
  var message: String {
    let name = url.lastPathComponent
    switch reason {
    case .unsupportedVideo: return "The telemetry of \(name) cannot be read, because its video is H.265."
    case .unreadable: return "The telemetry of \(name) could not be read."
    case .endedEarly: return "The telemetry of \(name) stops early, because the clip is damaged."
    }
  }
}

nonisolated extension TelemetryTimeline {
  /// Whether reading stopped so early that nothing is known about this moment of the clip.
  func stopped(before seconds: Double) -> Bool {
    guard !isComplete else { return false }
    return (frames.last?.timestampMs ?? 0) / 1000 < seconds - TelemetryReading.staleThresholdSeconds
  }
}

// MARK: - CSV

nonisolated enum EvidenceCSV {
  /// RFC 4180: quote a field containing a comma, quote, CR or LF; double embedded quotes.
  static func escape(_ field: String) -> String {
    guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\r" || $0 == "\n" }) else {
      return field
    }
    return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }
}

nonisolated enum TelemetryCSVWriter {
  /// `timestamp_utc` is derived from the clip file name (local wall-clock time in
  /// the assumed zone, named in `time_zone`); `timestamp_local` shows the same
  /// instant with that zone's offset. `time_estimated` is 1 when the parser had
  /// no real per-sample time. New columns go at the end.
  static let header = [
    "timestamp_utc",
    "speed_kmh",
    "autopilot_state",
    "accelerator_pedal_percent",
    "brake_applied",
    "steering_angle_deg",
    "heading_deg",
    "latitude",
    "longitude",
    "timestamp_local",
    "time_estimated",
    "time_zone",
    "source_clip",
    "camera",
    "clip_seconds",
    "movie_seconds",
    "gear",
    "indicator_left",
    "indicator_right"
  ]

  static var headerLine: String { header.map(EvidenceCSV.escape).joined(separator: ",") + "\r\n" }

  struct RowFormatter {
    private let utc = EvidenceFormat.formatter(timeZone: EvidenceFormat.utc, fractional: true)
    private let local: ISO8601DateFormatter
    private let zoneName: String

    init(timeZone: TimeZone) {
      zoneName = timeZone.identifier
      local = EvidenceFormat.formatter(timeZone: timeZone, fractional: true)
    }

    func row(_ sample: EvidenceTelemetrySample) -> String {
      let cells = [
        utc.string(from: sample.date),
        EvidenceFormat.fixed(sample.speedKmh, decimals: 2),
        sample.autopilotState,
        EvidenceFormat.fixed(sample.acceleratorPercent, decimals: 1),
        sample.brakeApplied ? "1" : "0",
        EvidenceFormat.fixed(sample.steeringAngleDeg, decimals: 1),
        EvidenceFormat.fixed(sample.headingDeg, decimals: 1),
        EvidenceFormat.fixed(sample.latitude, decimals: 7),
        EvidenceFormat.fixed(sample.longitude, decimals: 7),
        local.string(from: sample.date),
        sample.timeEstimated ? "1" : "0",
        zoneName,
        sample.sourceClip,
        sample.camera,
        EvidenceFormat.fixed(sample.clipSeconds, decimals: 3),
        EvidenceFormat.fixed(sample.movieSeconds, decimals: 3),
        sample.gear,
        sample.leftIndicator ? "1" : "0",
        sample.rightIndicator ? "1" : "0"
      ]
      return cells.map(EvidenceCSV.escape).joined(separator: ",") + "\r\n"
    }
  }

  static func data(samples: [EvidenceTelemetrySample], timeZone: TimeZone = .current) -> Data {
    let formatter = RowFormatter(timeZone: timeZone)
    var out = headerLine
    for sample in samples { out += formatter.row(sample) }
    return Data(out.utf8)
  }
}

// MARK: - GPX

nonisolated enum GPXWriter {
  static let garminNamespace = "http://www.garmin.com/xmlschemas/TrackPointExtension/v2"
  static let garminSchema = "http://www.garmin.com/xmlschemas/TrackPointExtensionv2.xsd"
  static let segmentStart = "    <trkseg>\n"
  static let segmentEnd = "    </trkseg>\n"
  static let footer = segmentEnd + "  </trk>\n</gpx>\n"

  /// A track segment is an unbroken run of points, so a new one starts where the
  /// recording or the position has a hole and where the clock goes back.
  struct Segments {
    private var lastDate: Date?

    /// What goes in front of the point at `date`.
    mutating func opening(at date: Date) -> String {
      let previous = lastDate
      lastDate = date
      guard let previous else { return segmentStart }
      let step = date.timeIntervalSince(previous)
      let isUnbroken = step >= 0 && step <= TelemetryReading.staleThresholdSeconds + 0.001
      return isUnbroken ? "" : segmentEnd + segmentStart
    }
  }

  static func escape(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      case "'": out += "&apos;"
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out
  }

  static func latitudeText(_ value: Double) -> String {
    EvidenceFormat.fixed(min(max(value, -90), 90), decimals: 7)
  }

  /// GPX longitude is [-180, 180): 180 is written as -180, the same meridian.
  static func longitudeText(_ value: Double) -> String {
    let text = EvidenceFormat.fixed(min(max(value, -180), 180), decimals: 7)
    return text == "180.0000000" ? "-180.0000000" : text
  }

  /// GPX 1.1 has no speed element, so speed (m/s) and heading go in the Garmin
  /// TrackPointExtension v2 (`gpxtpx:speed`, `gpxtpx:course`); those elements
  /// first appear in v2.
  static func header(name: String, firstDate: Date, timeZone: TimeZone) -> String {
    let caveat = "Clip file names hold local time without a time zone. The times in this file assume "
      + "\(EvidenceFormat.zoneText(timeZone, at: firstDate)); the camera did not record a zone."
    var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    out += "<gpx version=\"1.1\" creator=\"Tescam\""
    out += " xmlns=\"http://www.topografix.com/GPX/1/1\""
    out += " xmlns:gpxtpx=\"\(garminNamespace)\""
    out += " xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\""
    out += " xsi:schemaLocation=\"http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd"
    out += " \(garminNamespace) \(garminSchema)\">\n"
    out += "  <metadata>\n    <name>\(escape(name))</name>\n"
    out += "    <desc>\(escape(caveat))</desc>\n"
    out += "    <time>\(EvidenceFormat.iso8601(firstDate, fractional: true))</time>\n  </metadata>\n"
    out += "  <trk>\n    <name>\(escape(name))</name>\n"
    return out
  }

  /// One `trkpt`, or nil when the sample has no usable position.
  static func point(_ sample: EvidenceTelemetrySample, formatter: ISO8601DateFormatter? = nil) -> String? {
    guard let latitude = sample.latitude, let longitude = sample.longitude else { return nil }
    let time = formatter?.string(from: sample.date) ?? EvidenceFormat.iso8601(sample.date, fractional: true)
    var out = "      <trkpt lat=\"\(latitudeText(latitude))\" lon=\"\(longitudeText(longitude))\">\n"
    out += "        <time>\(time)</time>\n"
    var extensionLines = ""
    if let speed = sample.speedKmh {
      extensionLines += "            <gpxtpx:speed>\(EvidenceFormat.fixed(speed / 3.6, decimals: 2))</gpxtpx:speed>\n"
    }
    if let heading = sample.headingDeg {
      let course = heading.truncatingRemainder(dividingBy: 360)
      extensionLines += "            <gpxtpx:course>\(EvidenceFormat.fixed(course < 0 ? course + 360 : course, decimals: 1))</gpxtpx:course>\n"
    }
    if !extensionLines.isEmpty {
      out += "        <extensions>\n          <gpxtpx:TrackPointExtension>\n\(extensionLines)          </gpxtpx:TrackPointExtension>\n        </extensions>\n"
    }
    out += "      </trkpt>\n"
    return out
  }

  /// Whole-file convenience for small inputs; the export streams `header`,
  /// `point` and `footer` instead. Nil when no sample has a position.
  static func data(samples: [EvidenceTelemetrySample], name: String, timeZone: TimeZone = .current) -> Data? {
    guard let first = samples.first(where: \.hasPosition) else { return nil }
    var out = header(name: name, firstDate: first.date, timeZone: timeZone)
    var segments = Segments()
    for sample in samples {
      if let point = point(sample) { out += segments.opening(at: sample.date) + point }
    }
    return Data((out + footer).utf8)
  }
}

// MARK: - Passages

/// One passage of the movie: which clip it shows, from where to where, and
/// where it starts in the movie. Time between two passages is not in the movie.
nonisolated struct EvidencePassage: Equatable {
  var clipID: String
  var clipStart: Date
  var inSeconds: Double
  var outSeconds: Double
  var movieStart: Double

  var start: Date { clipStart.addingTimeInterval(inSeconds) }
  var end: Date { clipStart.addingTimeInterval(outSeconds) }
  var duration: Double { outSeconds - inSeconds }

  static func list(_ intervals: [ResolvedClipInterval]) -> [EvidencePassage] {
    var movieStart = 0.0
    return intervals.map { item in
      defer { movieStart += item.duration }
      return EvidencePassage(
        clipID: item.set.id, clipStart: item.set.date,
        inSeconds: item.localStart, outSeconds: item.localEnd, movieStart: movieStart
      )
    }
  }

  /// Where the movie skips unrecorded time, with positions in the movie. The
  /// same rule as the timeline's clock jumps, applied to the exported passages.
  static func clockJumps(_ passages: [EvidencePassage], minimumSkip: Double = 1) -> [ClockJump] {
    guard var coveredEnd = passages.first?.end else { return [] }
    var jumps: [ClockJump] = []
    for passage in passages.dropFirst() {
      let skipped = passage.start.timeIntervalSince(coveredEnd)
      if skipped > minimumSkip {
        jumps.append(ClockJump(
          timelineSeconds: passage.movieStart, skippedSeconds: skipped,
          lastCoveredDate: coveredEnd, nextStartDate: passage.start
        ))
      }
      coveredEnd = max(coveredEnd, passage.end)
    }
    return jumps
  }
}

// MARK: - Manifest

nonisolated struct EvidenceFileRecord: Equatable {
  var name: String
  var byteCount: Int64
  var sha256: String
}

nonisolated struct EvidenceSourceRecord: Equatable {
  var path: String
  var camera: String
  var clipStart: Date
  var byteCount: Int64
  var sha256: String
}

/// A clip the export used that could not be read to the end before it, so it has no hash.
nonisolated struct EvidenceUnreadableRecord: Equatable {
  var path: String
  var camera: String
  var clipStart: Date
  var reason: String
}

/// A stretch in which one camera's cell is black. Seconds on the movie's own clock.
nonisolated struct EvidenceMissingFootage {
  var camera: String
  var start: Double
  var end: Double
  var reason: String
}

nonisolated struct EvidenceManifestInput {
  var appName = "Tescam"
  var appVersion = "unknown"
  var appBuild = "unknown"
  var exportedAt: Date
  var rangeStart: Date
  var rangeEnd: Date
  var rangeText: String
  var trimStartSeconds: Double
  var trimEndSeconds: Double
  var cameras: [String]
  var layout: String
  var useSixCam: Bool
  var canvasWidth: Int
  var canvasHeight: Int
  var preset: String
  var presetName: String
  var codec: String
  var cameraCutCount: Int
  var overlays: ExportOverlayOptions
  var sources: [EvidenceSourceRecord]
  var output: EvidenceFileRecord
  var companions: [(kind: String, file: EvidenceFileRecord)]
  /// Where a camera is black in the movie, planned or found while rendering.
  var missingFootage: [EvidenceMissingFootage] = []
  /// Clips the telemetry was read from (may be outside the exported cameras).
  var telemetrySources: [EvidenceSourceRecord] = []
  var telemetrySampleCount = 0
  var telemetryEstimatedCount = 0
  /// Readings timed after the end of their clip, which are not in the files.
  var telemetryOutsideClipCount = 0
  /// Selected clips whose telemetry could not be read (H.265 or damaged).
  var telemetryUnreadableClipCount = 0
  /// The clips whose telemetry is missing or stops early, with the reason.
  var telemetryProblems: [EvidenceUnreadableRecord] = []
  /// Dashcam file names carry local wall-clock time; this is the zone assumed to
  /// turn them into UTC.
  var timeZone = TimeZone.current
  /// What became of the recorded cameras; `cameras` is only what was enabled.
  var camerasInMovie: [String] = []
  var camerasLeftOutByLayout: [String] = []
  var camerasSwitchedOff: [String] = []
  var passages: [EvidencePassage] = []
  var unreadableClips: [EvidenceUnreadableRecord] = []
  /// `written`, `none_in_range`, `left_out_by_choice` or `left_out_by_privacy_mode`.
  var telemetryFiles = "none_in_range"
}

nonisolated enum EvidenceManifest {
  static let formatVersion = 2

  /// Stable bytes: sorted keys, fixed number rounding, sources sorted by path.
  /// Only `exported_at` changes between two exports of the same inputs.
  static func data(_ input: EvidenceManifestInput) throws -> Data {
    func ms(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
    func file(_ record: EvidenceFileRecord) -> [String: Any] {
      ["name": record.name, "bytes": record.byteCount, "sha256": record.sha256]
    }
    func clips(_ records: [EvidenceSourceRecord]) -> [[String: Any]] {
      records
        .sorted { ($0.path, $0.camera) < ($1.path, $1.camera) }
        .map { source -> [String: Any] in
          [
            "path": source.path,
            "camera": source.camera,
            "clip_start_utc": EvidenceFormat.iso8601(source.clipStart, fractional: true),
            "clip_start_local": EvidenceFormat.iso8601(source.clipStart, fractional: true, timeZone: input.timeZone),
            "bytes": source.byteCount,
            "sha256": source.sha256
          ]
        }
    }
    func utc(_ date: Date) -> String { EvidenceFormat.iso8601(date, fractional: true) }
    func local(_ date: Date) -> String { EvidenceFormat.iso8601(date, fractional: true, timeZone: input.timeZone) }
    func unread(_ records: [EvidenceUnreadableRecord]) -> [[String: Any]] {
      records
        .sorted { ($0.path, $0.camera) < ($1.path, $1.camera) }
        .map { clip -> [String: Any] in
          [
            "path": clip.path,
            "camera": clip.camera,
            "clip_start_utc": utc(clip.clipStart),
            "clip_start_local": local(clip.clipStart),
            "reason": clip.reason
          ]
        }
    }
    let passages = input.passages.map { passage -> [String: Any] in
      [
        "clip": passage.clipID,
        "clip_start_utc": utc(passage.clipStart),
        "clip_start_local": local(passage.clipStart),
        "in_seconds": ms(passage.inSeconds),
        "out_seconds": ms(passage.outSeconds),
        "start_local": local(passage.start),
        "end_local": local(passage.end),
        "movie_start_seconds": ms(passage.movieStart)
      ]
    }
    let jumps = EvidencePassage.clockJumps(input.passages).map { jump -> [String: Any] in
      [
        "movie_seconds": ms(jump.timelineSeconds),
        "skipped_seconds": ms(jump.skippedSeconds),
        "last_covered_utc": utc(jump.lastCoveredDate),
        "last_covered_local": local(jump.lastCoveredDate),
        "next_start_utc": utc(jump.nextStartDate),
        "next_start_local": local(jump.nextStartDate)
      ]
    }
    let clockSpan = ms(input.rangeEnd.timeIntervalSince(input.rangeStart))
    let footage = ms(input.passages.reduce(0.0) { $0 + $1.duration })
    let companions = input.companions
      .sorted { $0.file.name < $1.file.name }
      .map { entry -> [String: Any] in
        var item = file(entry.file)
        item["kind"] = entry.kind
        return item
      }
    let timing: String
    if input.telemetrySampleCount == 0 {
      timing = "none"
    } else if input.telemetryEstimatedCount == 0 {
      timing = "exact"
    } else if input.telemetryEstimatedCount == input.telemetrySampleCount {
      timing = "estimated"
    } else {
      timing = "mixed"
    }
    let overlays = input.overlays
    let root: [String: Any] = [
      "manifest_version": formatVersion,
      "app": ["name": input.appName, "version": input.appVersion, "build": input.appBuild],
      "exported_at": EvidenceFormat.iso8601(input.exportedAt, fractional: false),
      "time_basis": [
        "assumed_time_zone": input.timeZone.identifier,
        "utc_offset_at_range_start": EvidenceFormat.offsetText(for: input.timeZone, at: input.rangeStart),
        "source": "Clip file names hold local wall-clock time. UTC values are derived from the assumed time zone, not recorded by the camera."
      ],
      "range": [
        "start_utc": EvidenceFormat.iso8601(input.rangeStart, fractional: true),
        "end_utc": EvidenceFormat.iso8601(input.rangeEnd, fractional: true),
        "start_local": EvidenceFormat.iso8601(input.rangeStart, fractional: true, timeZone: input.timeZone),
        "end_local": EvidenceFormat.iso8601(input.rangeEnd, fractional: true, timeZone: input.timeZone),
        "duration_seconds": clockSpan,
        "clock_span_seconds": clockSpan,
        "footage_seconds": footage,
        "trim_start_seconds": ms(input.trimStartSeconds),
        "trim_end_seconds": ms(input.trimEndSeconds),
        "description": input.rangeText
      ] as [String: Any],
      "passages": passages,
      "clock_jumps": jumps,
      "cameras": input.cameras,
      "cameras_in_movie": input.camerasInMovie,
      "cameras_left_out_by_layout": input.camerasLeftOutByLayout,
      "cameras_switched_off": input.camerasSwitchedOff,
      "export": [
        "preset": input.preset,
        "preset_name": input.presetName,
        "codec": input.codec,
        "layout": input.layout,
        "six_camera_grid": input.useSixCam,
        "canvas": ["width": input.canvasWidth, "height": input.canvasHeight],
        "camera_cuts": input.cameraCutCount,
        "overlays": [
          "telemetry_hud": overlays.telemetryHUD,
          "route_map": overlays.routeMap,
          "privacy_mask": overlays.privacyMask,
          "report": overlays.includeReport,
          "screenshot": overlays.includeScreenshot
        ]
      ] as [String: Any],
      "source_clips": clips(input.sources),
      "unreadable_clips": unread(input.unreadableClips),
      "missing_footage": input.missingFootage
        .sorted { ($0.start, $0.camera) < ($1.start, $1.camera) }
        .map { gap -> [String: Any] in
          ["camera": gap.camera, "start_seconds": ms(gap.start), "end_seconds": ms(gap.end), "reason": gap.reason]
        },
      "telemetry": [
        "files": input.telemetryFiles,
        "samples": input.telemetrySampleCount,
        "estimated_time_samples": input.telemetryEstimatedCount,
        "samples_after_clip_end": input.telemetryOutsideClipCount,
        "unreadable_clips": input.telemetryUnreadableClipCount,
        "incomplete_clips": unread(input.telemetryProblems),
        "timing": timing,
        "source_clips": clips(input.telemetrySources)
      ] as [String: Any],
      "output": file(input.output),
      "companion_files": companions
    ]
    var data = try JSONSerialization.data(
      withJSONObject: root,
      options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    )
    data.append(0x0A)
    return data
  }
}

// MARK: - Export step

nonisolated struct EvidenceExportInput {
  var outputURL: URL
  var sets: [ClipSet]
  /// Cameras enabled for the export.
  var cameras: [Camera]
  var sourceRoots: [URL]
  var trimStartDate: Date
  var trimEndDate: Date
  var trimStartSeconds: Double
  var trimEndSeconds: Double
  /// The selected passages in movie order. Telemetry is cut by these local
  /// in/out times, not by dates, so overlapping recordings stay apart. Empty
  /// derives them from the trim dates.
  var intervals: [SelectedClipInterval] = []
  var rangeText: String
  var layout: String
  var useSixCam: Bool
  var canvasWidth: Int
  var canvasHeight: Int
  var preset: String
  var presetName: String
  var codec: String
  var cameraCutCount: Int
  var overlays: ExportOverlayOptions
  /// False unless the user asked for the route and driving data, and always
  /// false when privacy masking is on: the manifest is still written, but no
  /// telemetry or GPS leaves the app.
  var includeTelemetryFiles: Bool
  var timeZone = TimeZone.current
  /// Cameras the layout has a cell for; nil when the export has no layout and
  /// keeps every enabled camera (original tracks).
  var layoutCameras: [Camera]?
  /// Cameras that camera cuts show full frame, also without a cell of their own.
  var cutCameras: [Camera] = []
  var missingFootage: [EvidenceMissingFootage] = []
  /// Clips whose telemetry failed while the panel was engraved.
  var telemetryProblems: [TelemetryProblem] = []

  /// Enabled cameras that can appear in the movie; their clips are hashed.
  var renderedCameras: [Camera] {
    guard let layoutCameras else { return cameras }
    return cameras.filter { layoutCameras.contains($0) || cutCameras.contains($0) }
  }

  var resolvedIntervals: [ResolvedClipInterval] {
    let selected = intervals.isEmpty
      ? SelectedClipInterval.derived(from: sets, trimStartDate: trimStartDate, trimEndDate: trimEndDate)
      : intervals
    return ResolvedClipInterval.resolve(selected, sets: sets)
  }
}

extension ExportPlan {
  /// Whether the telemetry CSV and GPX track are written with the manifest.
  var writesEvidenceTelemetry: Bool { evidenceTelemetry && !overlayOptions.privacyMask }

  var evidenceInput: EvidenceExportInput {
    let codec: String
    switch preset {
    case .originalTracksMOV: codec = "passthrough"
    case .maxQualityHEVC, .fastHEVC, .socialShareHEVC, .proxyHEVC: codec = "hevc"
    case .maxQualityH264: codec = "h264"
    case .editFriendlyProRes: codec = "prores_422_hq"
    }
    return EvidenceExportInput(
      outputURL: outputURL,
      sets: sets,
      cameras: enabledCameras.sorted { $0.rawValue < $1.rawValue },
      sourceRoots: evidenceSourceRoots,
      trimStartDate: trimStartDate,
      trimEndDate: trimEndDate,
      trimStartSeconds: trimStartSeconds,
      trimEndSeconds: trimEndSeconds,
      intervals: intervals,
      rangeText: EvidenceFormat.rangeDescription(start: trimStartDate, end: trimEndDate, timeZone: evidenceTimeZone),
      layout: layoutRequest.rawValue,
      useSixCam: useSixCam,
      canvasWidth: Int(canvasSize.width.rounded()),
      canvasHeight: Int(canvasSize.height.rounded()),
      preset: preset.rawValue,
      presetName: preset.displayName,
      codec: codec,
      cameraCutCount: cameraTrack.keyframes.count,
      overlays: overlayOptions,
      includeTelemetryFiles: writesEvidenceTelemetry,
      timeZone: evidenceTimeZone,
      layoutCameras: preset == .originalTracksMOV ? nil : cameraOrder,
      cutCameras: cameraTrack.keyframes.map(\.camera)
    )
  }
}

/// A source clip as it was before the export started: content hash plus the size
/// and modification date used to notice a swap afterwards.
nonisolated struct EvidenceHashedSource {
  var url: URL
  var fingerprint: FileFingerprint
  var size: Int64
  var modified: Date?
}

nonisolated struct EvidencePreparedSources {
  var sources: [String: EvidenceHashedSource] = [:]
  /// Clips that could not be read to the end, by path, with the reason.
  var unreadable: [String: String] = [:]

  var unreadableNames: [String] {
    unreadable.keys.map { ($0 as NSString).lastPathComponent }.sorted()
  }
}

/// Which file is at a path: enough to notice that it was moved or replaced.
nonisolated private struct EvidenceFileIdentity: Equatable {
  let device: dev_t
  let inode: ino_t
  let size: Int64
  let modifiedSeconds: Int
  let modifiedNanoseconds: Int

  init?(_ url: URL) {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    device = info.st_dev
    inode = info.st_ino
    size = Int64(info.st_size)
    modifiedSeconds = info.st_mtimespec.tv_sec
    modifiedNanoseconds = info.st_mtimespec.tv_nsec
  }

  func isSameFile(as other: EvidenceFileIdentity) -> Bool {
    device == other.device && inode == other.inode && size == other.size
  }
}

/// Records the clips and tracks the export really read or inserted (renderer
/// requests, muxer insertions), so the manifest lists what is in the video.
nonisolated final class EvidenceSourceUsage: @unchecked Sendable {
  struct Entry {
    var url: URL
    var camera: Camera
    var clipStart: Date
  }

  private let lock = NSLock()
  private var recorded: [String: Entry] = [:]
  private var overlaySources: [String: URL] = [:]

  func record(url: URL, camera: Camera, clipStart: Date) {
    lock.lock()
    defer { lock.unlock() }
    let key = camera.rawValue + "|" + url.path
    if recorded[key] == nil { recorded[key] = Entry(url: url, camera: camera, clipStart: clipStart) }
  }

  /// Select and record the telemetry source actually consulted by the renderer.
  func recordOverlaySource(for set: ClipSet) -> URL? {
    guard let url = EvidenceExporter.telemetrySourceURL(for: set) else { return nil }
    lock.lock()
    overlaySources[url.path] = url
    lock.unlock()
    return url
  }

  var overlayURLs: [URL] {
    lock.lock()
    defer { lock.unlock() }
    return overlaySources.values.sorted { $0.path < $1.path }
  }

  var entries: [Entry] {
    lock.lock()
    defer { lock.unlock() }
    return recorded.values.sorted { ($0.url.path, $0.camera.rawValue) < ($1.url.path, $1.camera.rawValue) }
  }
}

nonisolated enum EvidenceExporter {
  struct AppInfo {
    var name = "Tescam"
    var version = "unknown"
    var build = "unknown"

    static var current: AppInfo {
      let info = Bundle.main.infoDictionary
      return AppInfo(
        name: "Tescam",
        version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
        build: info?["CFBundleVersion"] as? String ?? "unknown"
      )
    }
  }

  static func manifestURL(for output: URL) -> URL { companion(output, "manifest.json") }
  static func csvURL(for output: URL) -> URL { companion(output, "telemetry.csv") }
  static func gpxURL(for output: URL) -> URL { companion(output, "gpx") }

  /// Refuse the entire requested family before rendering, including dangling symlinks.
  static func checkAvailable(for output: URL, includeTelemetry: Bool) throws {
    var urls = [manifestURL(for: output)]
    if includeTelemetry { urls += [csvURL(for: output), gpxURL(for: output)] }
    for url in urls {
      var info = stat()
      if lstat(url.path, &info) == 0 || errno != ENOENT {
        throw EvidenceError.writeFailed(file: url.lastPathComponent, detail: "Destination already exists or cannot be inspected. Choose another name.")
      }
    }
  }

  /// Keeps the full video file name (`clip.mov.manifest.json`) so `clip.mov` and
  /// `clip.mp4` never share companions.
  private static func companion(_ output: URL, _ suffix: String) -> URL {
    output.deletingLastPathComponent().appendingPathComponent(output.lastPathComponent + "." + suffix)
  }

  /// Path of `file` relative to the longest matching source root; the bare file
  /// name when it sits under none of them.
  static func relativePath(of file: URL, roots: [URL]) -> String {
    let filePath = file.standardizedFileURL.resolvingSymlinksInPath().path
    var best: String?
    var bestLength = -1
    for root in roots {
      let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
      let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
      if filePath.hasPrefix(prefix), rootPath.count > bestLength {
        best = String(filePath.dropFirst(prefix.count))
        bestLength = rootPath.count
      }
    }
    return best ?? file.lastPathComponent
  }

  /// The clip a set's telemetry is read from, chosen by `TelemetrySource` (the
  /// same rule the preview and the native HUD use): front, else back, else the
  /// next camera in the fixed camera order. It need not be an exported camera.
  static func telemetrySourceURL(for set: ClipSet) -> URL? {
    TelemetrySource.choose(for: set)?.url
  }

  private static func stamp(_ url: URL) -> (size: Int64, modified: Date?) {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (
      (attributes?[.size] as? NSNumber)?.int64Value ?? -1,
      attributes?[.modificationDate] as? Date
    )
  }

  private static func hashSource(
    _ url: URL,
    onBytes: (Int) -> Void,
    shouldCancel: () -> Bool
  ) throws -> EvidenceHashedSource {
    let before = stamp(url)
    let fingerprint = try FileHasher.fingerprint(of: url, onBytes: onBytes, shouldCancel: shouldCancel)
    return EvidenceHashedSource(url: url, fingerprint: fingerprint, size: before.size, modified: before.modified)
  }

  /// Run before rendering starts: hashes every candidate source clip once (cameras
  /// that can appear in the movie, plus the clips telemetry is read from) and
  /// records its size and modification date. A clip that cannot be read is noted
  /// and does not stop the others. `progress` receives 0...1.
  static func prepare(
    _ input: EvidenceExportInput,
    shouldCancel: () -> Bool = { false },
    progress: (Double) -> Void = { _ in }
  ) throws -> EvidencePreparedSources {
    var urls: [URL] = []
    var seen = Set<String>()
    for set in input.sets {
      var candidates = input.renderedCameras.compactMap { set.file(for: $0) }
      if (input.includeTelemetryFiles || input.overlays.needsTelemetry), let url = telemetrySourceURL(for: set) { candidates.append(url) }
      for url in candidates where seen.insert(url.path).inserted { urls.append(url) }
    }
    let totalBytes = max(1, urls.reduce(Int64(0)) { $0 + max(0, stamp($1).size) })
    var doneBytes: Int64 = 0
    var prepared = EvidencePreparedSources()
    for url in urls {
      do {
        prepared.sources[url.path] = try hashSource(url, onBytes: { count in
          doneBytes += Int64(count)
          progress(min(1, Double(doneBytes) / Double(totalBytes)))
        }, shouldCancel: shouldCancel)
      } catch EvidenceError.unreadable(_, let detail) {
        prepared.unreadable[url.path] = detail
      }
    }
    progress(1)
    return prepared
  }

  /// The clips that the movie or its telemetry came from and that have no hash.
  static func unreadableClips(
    _ input: EvidenceExportInput, prepared: EvidencePreparedSources, usage: EvidenceSourceUsage
  ) -> [EvidenceUnreadableRecord] {
    guard !prepared.unreadable.isEmpty else { return [] }
    var records: [EvidenceUnreadableRecord] = []
    func add(_ url: URL, _ camera: Camera, _ clipStart: Date) {
      guard let reason = prepared.unreadable[url.path] else { return }
      let record = EvidenceUnreadableRecord(
        path: relativePath(of: url, roots: input.sourceRoots), camera: camera.rawValue, clipStart: clipStart, reason: reason
      )
      if !records.contains(record) { records.append(record) }
    }
    for entry in usage.entries { add(entry.url, entry.camera, entry.clipStart) }
    let overlayPaths = Set(usage.overlayURLs.map(\.path))
    for item in input.resolvedIntervals {
      guard let choice = TelemetrySource.choose(for: item.set),
            input.includeTelemetryFiles || overlayPaths.contains(choice.url.path) else { continue }
      add(choice.url, choice.camera, item.set.date)
    }
    return records
  }

  private struct TelemetryStream {
    var csv: EvidenceStreamFile?
    var gpx: EvidenceStreamFile?
    var sources: [TelemetrySource.Choice] = []
    var clipStarts: [Date] = []
    var sampleCount = 0
    var estimatedCount = 0
    var outsideClipCount = 0
    var unreadableClipCount = 0
    var problems: [TelemetryProblem] = []
  }

  /// Reads telemetry set by set and writes each sample straight to the CSV and
  /// GPX files in `folder`, so no more than one clip's samples are in memory.
  private static func streamTelemetry(
    _ input: EvidenceExportInput,
    prepared: EvidencePreparedSources,
    in folder: URL,
    shouldCancel: () -> Bool
  ) throws -> TelemetryStream {
    var result = TelemetryStream()
    guard input.includeTelemetryFiles else { return result }
    let rows = TelemetryCSVWriter.RowFormatter(timeZone: input.timeZone)
    let gpxTime = EvidenceFormat.formatter(timeZone: EvidenceFormat.utc, fractional: true)
    let gpxName = input.outputURL.deletingPathExtension().lastPathComponent
    var segments = GPXWriter.Segments()
    var movieStart = 0.0
    do {
      for item in input.resolvedIntervals {
        if shouldCancel() { throw EvidenceError.cancelled }
        defer { movieStart += item.duration }
        let set = item.set
        guard let choice = TelemetrySource.choose(for: set) else { continue }
        // Nothing is quoted from a clip that the manifest cannot name with a hash.
        guard prepared.unreadable[choice.url.path] == nil else {
          result.problems.append(TelemetryProblem(choice, clipStart: set.date, reason: .unreadable))
          continue
        }
        let timeline: TelemetryTimeline
        do {
          timeline = try TelemetryParser.parseTimeline(url: choice.url, shouldStop: shouldCancel)
        } catch {
          if shouldCancel() { throw EvidenceError.cancelled }
          result.unreadableClipCount += 1
          result.problems.append(TelemetryProblem(choice, clipStart: set.date, reason: .init(error)))
          continue
        }
        if timeline.stopped(before: item.localEnd) {
          result.problems.append(TelemetryProblem(choice, clipStart: set.date, reason: .endedEarly))
        }
        let clipPath = relativePath(of: choice.url, roots: input.sourceRoots)
        var contributed = false
        for frame in timeline.frames {
          let local = frame.timestampMs / 1000
          if local < item.localStart || local > item.localEnd {
            // A reading after the end of the whole clip is missing without anyone having cut it off.
            if local > set.duration, item.localEnd >= set.duration - 0.001 { result.outsideClipCount += 1 }
            continue
          }
          let date = set.date.addingTimeInterval(local)
          var sample = EvidenceTelemetrySample(sei: frame.sei, date: date, timeEstimated: frame.isTimeEstimated)
          sample.sourceClip = clipPath
          sample.camera = choice.camera.rawValue
          sample.clipSeconds = local
          sample.movieSeconds = movieStart + local - item.localStart
          if result.csv == nil {
            let file = try EvidenceStreamFile(finalURL: csvURL(for: input.outputURL), in: folder)
            result.csv = file
            try file.append(TelemetryCSVWriter.headerLine)
          }
          try result.csv?.append(rows.row(sample))
          if let point = GPXWriter.point(sample, formatter: gpxTime) {
            if result.gpx == nil {
              let file = try EvidenceStreamFile(finalURL: gpxURL(for: input.outputURL), in: folder)
              result.gpx = file
              try file.append(GPXWriter.header(name: gpxName, firstDate: sample.date, timeZone: input.timeZone))
            }
            try result.gpx?.append(segments.opening(at: sample.date) + point)
          }
          result.sampleCount += 1
          if sample.timeEstimated { result.estimatedCount += 1 }
          contributed = true
        }
        if contributed {
          result.sources.append(choice)
          result.clipStarts.append(set.date)
        }
      }
      try result.gpx?.append(GPXWriter.footer)
    } catch {
      result.csv?.discard()
      result.gpx?.discard()
      throw error
    }
    return result
  }

  /// Writes the CSV, GPX and manifest next to the video and returns the files.
  /// Everything is written in a hidden work folder first and moved into place only after
  /// the sources have been re-checked and cancellation tested, so a failed or
  /// cancelled run leaves earlier files alone. Published companions remain on a
  /// late failure; without a new manifest they are an incomplete set. The video
  /// is never touched; the
  /// error names the file at fault. `progress` receives 0...1 by the bytes read;
  /// `onCheckingSources` is called when the second read of the clips starts and
  /// `onTelemetryProblem` for each clip whose telemetry could not be read in full.
  /// With `noteDirectory`, the next launch can remove the work folder after a crash.
  static func write(
    _ input: EvidenceExportInput,
    prepared: EvidencePreparedSources,
    usage: EvidenceSourceUsage,
    exportedAt: Date = Date(),
    appInfo: AppInfo = .current,
    noteDirectory: URL? = nil,
    shouldCancel: () -> Bool = { false },
    progress: (Double) -> Void = { _ in },
    onTelemetryProblem: (TelemetryProblem) -> Void = { _ in },
    onCheckingSources: () -> Void = {},
    beforeCSVFlush: () throws -> Void = {},
    onSourceCheckBytes: (Int) -> Void = { _ in },
    afterPromotion: (URL) throws -> Void = { _ in },
    onPublished: (URL) -> Void = { _ in }
  ) throws -> [URL] {
    var temps: [EvidenceStreamFile] = []
    var promoted: [URL] = []
    var workFolder: EvidenceWorkFolder?
    // After `cleanup`, which removes the files in it.
    defer { workFolder?.remove() }
    func cleanup() {
      // Public names may have been replaced by another process. Never unlink them.
      temps.forEach { $0.discard() }
    }

    do {
      var sourceChecks: [String: EvidenceHashedSource] = [:]
      func hashed(_ url: URL) throws -> EvidenceHashedSource {
        guard let source = prepared.sources[url.path] else {
          throw EvidenceError.sourceChanged(file: url.lastPathComponent)
        }
        sourceChecks[url.path] = source
        return source
      }

      // What the export actually read, not what was requested.
      var sources: [EvidenceSourceRecord] = []
      for entry in usage.entries where prepared.unreadable[entry.url.path] == nil {
        let source = try hashed(entry.url)
        sources.append(EvidenceSourceRecord(
          path: relativePath(of: entry.url, roots: input.sourceRoots),
          camera: entry.camera.rawValue,
          clipStart: entry.clipStart,
          byteCount: source.fingerprint.byteCount,
          sha256: source.fingerprint.sha256
        ))
      }

      // Overlay inputs are verified without adding camera tracks to the manifest.
      for url in usage.overlayURLs where prepared.unreadable[url.path] == nil { _ = try hashed(url) }

      // The movie is read once and every used clip a second time.
      var pathsToCheck = Set(sourceChecks.keys)
      if input.includeTelemetryFiles {
        pathsToCheck.formUnion(input.sets.compactMap { telemetrySourceURL(for: $0)?.path })
      }
      let sourceBytes = pathsToCheck.reduce(Int64(0)) { $0 + (prepared.sources[$1]?.fingerprint.byteCount ?? 0) }
      let totalBytes = max(1, max(0, stamp(input.outputURL).size) + sourceBytes)
      var doneBytes: Int64 = 0
      let movie = EvidenceFileIdentity(input.outputURL)
      let outputFingerprint = try FileHasher.fingerprint(
        of: input.outputURL,
        onBytes: { count in
          doneBytes += Int64(count)
          progress(min(0.99, Double(doneBytes) / Double(totalBytes)))
        },
        shouldCancel: shouldCancel
      )
      func checkMovie() throws {
        let current = EvidenceFileIdentity(input.outputURL)
        if let current, current == movie { return }
        // A share can report another date for the same bytes, so those decide.
        guard let current, let movie, current.isSameFile(as: movie),
              try FileHasher.fingerprint(of: input.outputURL, shouldCancel: shouldCancel) == outputFingerprint else {
          throw EvidenceError.movieChanged(file: input.outputURL.lastPathComponent)
        }
      }

      let folder = try EvidenceWorkFolder(beside: input.outputURL, noteDirectory: noteDirectory)
      workFolder = folder
      let telemetry = try streamTelemetry(input, prepared: prepared, in: folder.url, shouldCancel: shouldCancel)
      telemetry.problems.forEach(onTelemetryProblem)
      // Register both before either flush can fail.
      if let csv = telemetry.csv { temps.append(csv) }
      if let gpx = telemetry.gpx { temps.append(gpx) }
      var companions: [(kind: String, file: EvidenceFileRecord)] = []
      if let csv = telemetry.csv {
        companions.append(("telemetry_csv", try csv.finish(beforeFlush: beforeCSVFlush)))
      }
      if let gpx = telemetry.gpx {
        companions.append(("gpx", try gpx.finish()))
      }

      var telemetrySources: [EvidenceSourceRecord] = []
      for (choice, clipStart) in zip(telemetry.sources, telemetry.clipStarts) {
        let source = try hashed(choice.url)
        telemetrySources.append(EvidenceSourceRecord(
          path: relativePath(of: choice.url, roots: input.sourceRoots),
          camera: choice.camera.rawValue,
          clipStart: clipStart,
          byteCount: source.fingerprint.byteCount,
          sha256: source.fingerprint.sha256
        ))
      }

      let recorded = Set(input.sets.flatMap { $0.files.keys })
      let enabled = Set(input.cameras)
      // A camera whose every clip was unreadable was black throughout.
      let shown = Set(usage.entries.filter { entry in
        !input.sets.contains { $0.files[entry.camera] == entry.url && $0.unreadableCameras.contains(entry.camera) }
      }.map(\.camera))
      let leftOut = input.layoutCameras.map { recorded.intersection(enabled).subtracting($0).subtracting(shown) } ?? []
      func names(_ cameras: Set<Camera>) -> [String] { cameras.map(\.rawValue).sorted() }
      let telemetryFiles: String
      if input.includeTelemetryFiles {
        telemetryFiles = telemetry.sampleCount > 0 ? "written" : "none_in_range"
      } else {
        telemetryFiles = input.overlays.privacyMask ? "left_out_by_privacy_mode" : "left_out_by_choice"
      }

      var telemetryProblems: [EvidenceUnreadableRecord] = []
      for problem in input.telemetryProblems + telemetry.problems {
        let record = EvidenceUnreadableRecord(
          path: relativePath(of: problem.url, roots: input.sourceRoots), camera: problem.camera.rawValue,
          clipStart: problem.clipStart, reason: problem.reason.rawValue
        )
        if !telemetryProblems.contains(record) { telemetryProblems.append(record) }
      }

      let manifest = try EvidenceManifest.data(EvidenceManifestInput(
        appName: appInfo.name,
        appVersion: appInfo.version,
        appBuild: appInfo.build,
        exportedAt: exportedAt,
        rangeStart: input.trimStartDate,
        rangeEnd: input.trimEndDate,
        rangeText: input.rangeText,
        trimStartSeconds: input.trimStartSeconds,
        trimEndSeconds: input.trimEndSeconds,
        cameras: input.cameras.map(\.rawValue).sorted(),
        layout: input.layout,
        useSixCam: input.useSixCam,
        canvasWidth: input.canvasWidth,
        canvasHeight: input.canvasHeight,
        preset: input.preset,
        presetName: input.presetName,
        codec: input.codec,
        cameraCutCount: input.cameraCutCount,
        overlays: input.overlays,
        sources: sources,
        output: EvidenceFileRecord(
          name: input.outputURL.lastPathComponent,
          byteCount: outputFingerprint.byteCount,
          sha256: outputFingerprint.sha256
        ),
        companions: companions,
        missingFootage: input.missingFootage,
        telemetrySources: telemetrySources,
        telemetrySampleCount: telemetry.sampleCount,
        telemetryEstimatedCount: telemetry.estimatedCount,
        telemetryOutsideClipCount: telemetry.outsideClipCount,
        telemetryUnreadableClipCount: telemetry.unreadableClipCount,
        telemetryProblems: telemetryProblems,
        timeZone: input.timeZone,
        camerasInMovie: names(shown),
        camerasLeftOutByLayout: names(leftOut),
        camerasSwitchedOff: names(recorded.subtracting(enabled)),
        passages: EvidencePassage.list(input.resolvedIntervals),
        unreadableClips: unreadableClips(input, prepared: prepared, usage: usage),
        telemetryFiles: telemetryFiles
      ))
      let manifestFile = try EvidenceStreamFile(finalURL: manifestURL(for: input.outputURL), in: folder.url)
      temps.append(manifestFile)
      try manifestFile.append(manifest)
      let manifestRecord = try manifestFile.finish()

      // Compare each used source with its pre-render fingerprint, including
      // sources that contributed telemetry but were not rendered as video.
      onCheckingSources()
      for source in sourceChecks.values.sorted(by: { $0.url.path < $1.url.path }) {
        let before = stamp(source.url)
        guard before.size == source.size, before.modified == source.modified else {
          throw EvidenceError.sourceChanged(file: source.url.lastPathComponent)
        }
        let fingerprint = try FileHasher.fingerprint(
          of: source.url,
          onBytes: { count in
            doneBytes += Int64(count)
            progress(min(0.99, Double(doneBytes) / Double(totalBytes)))
            onSourceCheckBytes(count)
          },
          shouldCancel: shouldCancel
        )
        let after = stamp(source.url)
        guard fingerprint == source.fingerprint, after.size == source.size,
              after.modified == source.modified else {
          throw EvidenceError.sourceChanged(file: source.url.lastPathComponent)
        }
      }
      if shouldCancel() { throw EvidenceError.cancelled }
      try checkMovie()

      var publishedChecks: [(url: URL, device: dev_t, inode: ino_t, fingerprint: FileFingerprint)] = []
      // The manifest is the commit point. Never roll back public names: they
      // can be replaced by another process between inspection and removal.
      for file in temps.dropLast() {
        if shouldCancel() { throw EvidenceError.cancelled }
        var staged = stat()
        guard lstat(file.tempURL.path, &staged) == 0 else {
          throw EvidenceError.writeFailed(file: file.finalURL.lastPathComponent, detail: "Temporary file is unavailable.")
        }
        try file.promote()
        promoted.append(file.finalURL)
        publishedChecks.append((file.finalURL, staged.st_dev, staged.st_ino,
                                FileFingerprint(sha256: file.sha256, byteCount: file.byteCount)))
        onPublished(file.finalURL)
        try afterPromotion(file.finalURL)
      }
      if shouldCancel() { throw EvidenceError.cancelled }
      for item in publishedChecks {
        var before = stat()
        guard lstat(item.url.path, &before) == 0,
              before.st_dev == item.device, before.st_ino == item.inode else {
          throw EvidenceError.writeFailed(file: item.url.lastPathComponent, detail: "Published companion changed before the manifest was saved.")
        }
        let fingerprint = try FileHasher.fingerprint(of: item.url, shouldCancel: shouldCancel)
        var after = stat()
        guard fingerprint == item.fingerprint, lstat(item.url.path, &after) == 0,
              after.st_dev == item.device, after.st_ino == item.inode else {
          throw EvidenceError.writeFailed(file: item.url.lastPathComponent, detail: "Published companion changed before the manifest was saved.")
        }
      }
      let staged = try FileHasher.fingerprint(of: manifestFile.tempURL, shouldCancel: shouldCancel)
      guard staged.sha256 == manifestRecord.sha256, staged.byteCount == manifestRecord.byteCount else {
        throw EvidenceError.writeFailed(file: manifestRecord.name, detail: "What reached the drive is not what was written.")
      }
      try checkMovie()
      if shouldCancel() { throw EvidenceError.cancelled }
      try manifestFile.promote()
      promoted.append(manifestFile.finalURL)
      onPublished(manifestFile.finalURL)
      progress(1)
      return promoted
    } catch let error as EvidenceError {
      cleanup()
      throw error
    } catch {
      cleanup()
      throw EvidenceError.writeFailed(
        file: manifestURL(for: input.outputURL).lastPathComponent,
        detail: error.localizedDescription
      )
    }
  }
}

// MARK: - Publishing without replacing

/// Moves a finished file to its public name on the same volume and never
/// replaces what is already there.
nonisolated enum ExclusiveMove {
  /// Renames without replacing; returns 0 or the error number.
  typealias Rename = (_ source: String, _ destination: String) -> Int32

  static let kernelRename: Rename = { source, destination in
    renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
  }

  /// Returns 0 or the error number (`EEXIST` when the name is taken).
  static func move(from source: URL, to destination: URL, rename exclusiveRename: Rename = kernelRename) -> Int32 {
    let code = exclusiveRename(source.path, destination.path)
    guard code == ENOTSUP || code == EINVAL else { return code }
    return moveOverReservation(from: source.path, to: destination.path)
  }

  /// exFAT and FAT32 have no exclusive rename. An exclusive create takes the
  /// name instead, and the file then replaces that empty reservation.
  private static func moveOverReservation(from source: String, to destination: String) -> Int32 {
    let reservation = open(destination, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard reservation >= 0 else { return errno }
    close(reservation)
    guard Darwin.rename(source, destination) != 0 else { return 0 }
    let code = errno
    // Remove the reservation only while it is still the empty file made above.
    var info = stat()
    if lstat(destination, &info) == 0, info.st_size == 0 { _ = unlink(destination) }
    return code
  }
}

// MARK: - Unfinished exports

/// A note about the hidden folder an export works in. It is written when the
/// folder is made and removed with it, so a note that is there at the next launch
/// names what a crash, a forced quit or a power loss left behind. The export holds
/// a lock on its note. The system releases the lock however the app ends, so a
/// note that can be locked belongs to no running copy of the app.
nonisolated final class ExportFolderNote {
  struct Contents: Codable {
    var folder: String
    /// Reaches the place after a new launch, where the system allows that: the
    /// folder around one that the app made, or a folder that the system made itself.
    var bookmark: Data?
    var movieName: String
    /// The movie was finished and only its evidence files were being written.
    var isEvidence: Bool
    /// The app also made the folder around it, which goes when nothing is in it.
    var madeParent = false
    /// The export ended while the app was open and said so; only its folder stayed.
    var isReported = false
  }

  static var defaultDirectory: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Tescam/UnfinishedExports", isDirectory: true)
  }

  #if os(macOS)
  private static let bookmarkOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
  #else
  private static let bookmarkOptions: URL.BookmarkCreationOptions = []
  #endif

  private let path: String
  private let descriptor: Int32
  private var contents: Contents

  init?(folder: URL, movieName: String, isEvidence: Bool, madeParent: Bool = false, in directory: URL) {
    let marked = ExportLeftovers.isNamedByApp(folder) ? folder.deletingLastPathComponent() : folder
    contents = Contents(
      folder: folder.path,
      bookmark: try? marked.bookmarkData(
        options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil
      ),
      movieName: movieName,
      isEvidence: isEvidence,
      madeParent: madeParent
    )
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    path = directory.appendingPathComponent("\(UUID().uuidString).json").path
    guard let data = try? JSONEncoder().encode(contents) else { return nil }
    descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY | O_EXLOCK | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return nil }
    let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    if written != data.count { _ = unlink(path) }
    _ = fsync(descriptor)
  }

  /// The folder is gone or is meant to stay. Without this call the note outlives the export.
  func remove() {
    _ = unlink(path)
  }

  /// The folder could not be removed, for example because its drive is gone. The next
  /// launch removes it without a word: this one has said how the export ended.
  func keepForNextLaunch() {
    contents.isReported = true
    guard let data = try? JSONEncoder().encode(contents) else { return }
    // The new text is one character shorter, so the end of the old one is cut off.
    let written = data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
    if written == data.count { _ = ftruncate(descriptor, off_t(data.count)) }
    _ = fsync(descriptor)
  }

  deinit {
    if descriptor >= 0 { close(descriptor) }
  }
}

/// Removes what interrupted exports left behind: only folders that the app has
/// noted, and only when they still look like the ones it made.
nonisolated enum ExportLeftovers {
  struct Interrupted: Equatable {
    let movieName: String
    let isEvidence: Bool
    /// Its unfinished files are gone.
    var isRemoved = true
  }

  private enum Outcome {
    /// The folder is gone, now or since earlier.
    case removed
    /// Something else is in its place, which is left alone.
    case notOurs
    /// It is still there or cannot be reached, so another launch tries again.
    case unreachable
  }

  static let folderPrefix = ".tescam-export-"
  /// The movie in a folder that the system named has this name plus an extension.
  static let movieBaseName = "movie"
  /// A note whose drive has not been seen again by then is given up.
  private static let longestWait: TimeInterval = 90 * 24 * 60 * 60

  #if os(macOS)
  private static let bookmarkOptions: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]
  #else
  private static let bookmarkOptions: URL.BookmarkResolutionOptions = []
  #endif

  /// Call it off the main thread, once at launch. Returns the exports that were
  /// interrupted. A folder that cannot be reached now is tried again next time.
  static func remove(in directory: URL, now: Date = Date()) -> [Interrupted] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    var interrupted: [Interrupted] = []
    for name in names.sorted() where name.hasSuffix(".json") {
      let note = directory.appendingPathComponent(name)
      let descriptor = open(note.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
      // An export of this or another copy of the app is at work there.
      guard descriptor >= 0 else { continue }
      defer { close(descriptor) }
      guard let data = try? Data(contentsOf: note),
            let contents = try? JSONDecoder().decode(ExportFolderNote.Contents.self, from: data) else {
        _ = unlink(note.path)
        continue
      }
      let outcome = removeFolder(contents)
      if outcome != .unreachable {
        if !contents.isReported {
          interrupted.append(Interrupted(
            movieName: contents.movieName, isEvidence: contents.isEvidence, isRemoved: outcome == .removed
          ))
        }
        _ = unlink(note.path)
      } else {
        var info = stat()
        if fstat(descriptor, &info) == 0, now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > longestWait {
          _ = unlink(note.path)
        }
      }
    }
    return interrupted
  }

  /// What to tell the person at launch; nil when nothing was interrupted.
  static func message(for interrupted: [Interrupted]) -> String? {
    guard !interrupted.isEmpty else { return nil }
    return interrupted.map { export in
      export.isEvidence
        ? "Tescam closed while the evidence files for \(export.movieName) were being written. The video was finished, but its evidence files may be missing."
        : "Tescam closed before \(export.movieName) was finished. "
          + (export.isRemoved ? "The unfinished files were removed. " : "") + "Export the range again to get the video."
    }.joined(separator: "\n\n")
  }

  /// Whether the app gave the folder its name. The other ones are made by the system.
  static func isNamedByApp(_ folder: URL) -> Bool {
    let name = folder.lastPathComponent
    return name.hasPrefix(folderPrefix) && UUID(uuidString: String(name.dropFirst(folderPrefix.count))) != nil
  }

  private static func removeFolder(_ contents: ExportFolderNote.Contents) -> Outcome {
    let noted = URL(fileURLWithPath: contents.folder, isDirectory: true)
    let hasOwnName = isNamedByApp(noted)
    var isStale = false
    let marked = contents.bookmark.flatMap {
      try? URL(resolvingBookmarkData: $0, options: bookmarkOptions, relativeTo: nil, bookmarkDataIsStale: &isStale)
    }
    let hasAccess = marked?.startAccessingSecurityScopedResource() ?? false
    defer { if hasAccess { marked?.stopAccessingSecurityScopedResource() } }

    // Without a bookmark that works, the path is tried as it was noted.
    let folder = marked.map {
      hasOwnName ? $0.appendingPathComponent(noted.lastPathComponent, isDirectory: true) : $0
    } ?? noted
    let parent = folder.deletingLastPathComponent()
    var info = stat()
    guard lstat(folder.path, &info) == 0 else {
      return errno == ENOENT && access(parent.path, F_OK) == 0 ? .removed : .unreachable
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR else { return .notOurs }
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return .unreachable }
    guard hasOwnName || files.allSatisfy({ $0.hasPrefix(movieBaseName + ".") }) else { return .notOurs }
    files.forEach { try? FileManager.default.removeItem(at: folder.appendingPathComponent($0)) }
    // An empty folder that only the system may remove holds nothing of the export.
    if rmdir(folder.path) != 0 {
      let left = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
      guard !hasOwnName, left?.isEmpty == true else { return .unreachable }
    }
    if contents.madeParent, hasOwnName { _ = rmdir(parent.path) }
    return .removed
  }
}

/// The hidden folder beside the movie in which its evidence files are written.
/// Until they are finished nobody can take them for part of the export, and after
/// a crash the folder and the route in it are found again by its note.
nonisolated final class EvidenceWorkFolder {
  let url: URL
  private let note: ExportFolderNote?

  init(beside movie: URL, noteDirectory: URL?) throws {
    let folder = movie.deletingLastPathComponent()
      .appendingPathComponent(ExportLeftovers.folderPrefix + UUID().uuidString, isDirectory: true)
    guard mkdir(folder.path, 0o700) == 0 else {
      let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      throw EvidenceError.writeFailed(
        file: EvidenceExporter.manifestURL(for: movie).lastPathComponent, detail: error.localizedDescription
      )
    }
    url = folder
    note = noteDirectory.flatMap {
      ExportFolderNote(folder: folder, movieName: movie.lastPathComponent, isEvidence: true, in: $0)
    }
  }

  /// Removes the folder once its files are published or discarded. The note stays
  /// when that fails, for example because the drive is gone.
  func remove() {
    if rmdir(url.path) == 0 { note?.remove() } else { note?.keepForNextLaunch() }
  }
}

// MARK: - Sidecar files (poster, report)

/// Writes one file through a hidden temp name next to its final name and moves
/// it into place without replacing anything, like the movie and the evidence
/// files: an earlier run's file is never overwritten and a failed write never
/// leaves a truncated file under the final name.
nonisolated enum ExportSidecarFile {
  struct Conflict: LocalizedError {
    let name: String
    var errorDescription: String? { "\(name) already exists and was not replaced." }
  }

  static func write(to finalURL: URL, _ body: (URL) throws -> Void) throws {
    let tempURL = finalURL.deletingLastPathComponent()
      .appendingPathComponent(".\(finalURL.lastPathComponent).\(UUID().uuidString).tmp")
    // Refuse early so a slow render is not wasted on a name that is taken.
    if FileManager.default.fileExists(atPath: finalURL.path) { throw Conflict(name: finalURL.lastPathComponent) }
    do {
      try body(tempURL)
      let code = ExclusiveMove.move(from: tempURL, to: finalURL)
      guard code == 0 else {
        if code == EEXIST { throw Conflict(name: finalURL.lastPathComponent) }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
      }
    } catch {
      try? FileManager.default.removeItem(at: tempURL)
      throw error
    }
  }
}

/// A Bool that the main thread and the export thread can both touch.
nonisolated final class AtomicFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = false
  var value: Bool {
    get { lock.lock(); defer { lock.unlock() }; return stored }
    set { lock.lock(); stored = newValue; lock.unlock() }
  }
}
