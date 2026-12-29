import Foundation
import CryptoKit
import Testing
@testable import Tescam
import TescamTelemetry

// Evidence files: streaming hash, manifest bytes, CSV/GPX output, and one round
// trip through the real export controller.

private func sample(
  at seconds: Double,
  speedMps: Float = 0,
  autopilot: SeiMetadata.AutopilotState = .none,
  accelerator: Float = 0,
  brake: Bool = false,
  steering: Float = 0,
  heading: Double = 0,
  latitude: Double = 0,
  longitude: Double = 0
) -> EvidenceTelemetrySample {
  var sei = SeiMetadata()
  sei.vehicleSpeedMps = speedMps
  sei.autopilotState = autopilot
  sei.acceleratorPedalPosition = accelerator
  sei.brakeApplied = brake
  sei.steeringWheelAngle = steering
  sei.headingDeg = heading
  sei.latitudeDeg = latitude
  sei.longitudeDeg = longitude
  return EvidenceTelemetrySample(sei: sei, date: Date(timeIntervalSince1970: seconds))
}

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

private let london = TimeZone(identifier: "Europe/London")!

private func evidenceInput(
  output: URL, sets: [ClipSet], cameras: [Camera], root: URL, start: Date, seconds: Double = 5,
  telemetryFiles: Bool = true
) -> EvidenceExportInput {
  EvidenceExportInput(
    outputURL: output, sets: sets, cameras: cameras, sourceRoots: [root],
    trimStartDate: start, trimEndDate: start.addingTimeInterval(seconds),
    trimStartSeconds: 0, trimEndSeconds: seconds, rangeText: "range", layout: "auto", useSixCam: false,
    canvasWidth: 640, canvasHeight: 480, preset: "maxQualityHEVC", presetName: "Evidence HEVC",
    codec: "hevc", overlays: ExportOverlayOptions(),
    includeTelemetryFiles: telemetryFiles, timeZone: london
  )
}

/// Prepare (before the "export"), optionally mutate, then write, like the controller does.
private func writeEvidence(
  _ input: EvidenceExportInput,
  used: [(url: URL, camera: Camera, start: Date)],
  between: () throws -> Void = {},
  shouldCancel: () -> Bool = { false },
  beforeCSVFlush: () throws -> Void = {},
  afterPromotion: (URL) throws -> Void = { _ in },
  onPublished: (URL) -> Void = { _ in }
) throws -> [URL] {
  let usage = EvidenceSourceUsage()
  for clip in used { usage.record(url: clip.url, camera: clip.camera, clipStart: clip.start) }
  let prepared = try EvidenceExporter.prepare(input)
  try between()
  return try EvidenceExporter.write(input, prepared: prepared, usage: usage, shouldCancel: shouldCancel, beforeCSVFlush: beforeCSVFlush, afterPromotion: afterPromotion, onPublished: onPublished)
}

/// A clip with one picture per second, a reading for each `true` in `positions`
/// (with a position) or `false` (without one). The speed is ten times the
/// reading's second and the latitude has it in its third decimal.
private func timedClip(latitude: Double, positions: [Bool]) -> Data {
  func be<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
  func box(_ type: String, _ payload: Data) -> Data { be(UInt32(8 + payload.count)) + Data(type.utf8) + payload }

  let sps = Data([0x67, 0x42, 0xC0, 0x1F, 0xDA, 0x01])
  let pps = Data([0x68, 0xCE, 0x3C, 0x80])
  var avcC = Data([1, 0x42, 0xC0, 0x1F, 0xFF, 0xE1]) + be(UInt16(sps.count)) + sps
  avcC += Data([1]) + be(UInt16(pps.count)) + pps
  let stsd = box("stsd", be(UInt32(0)) + be(UInt32(1)) + box("avc1", Data(count: 78) + box("avcC", avcC)))
  let stts = box("stts", be(UInt32(0)) + be(UInt32(1)) + be(UInt32(positions.count)) + be(UInt32(1_000)))
  let mdhd = box("mdhd", Data(count: 12) + be(UInt32(1_000)) + be(UInt32(positions.count * 1_000)) + Data(count: 4))
  let mdia = box("mdia", mdhd + box("minf", box("stbl", stsd + stts)))

  let picture = Data([0x41, 0x9A, 0x9A, 0x9A, 0x9A, 0x9A])
  var media = Data()
  for (second, hasPosition) in positions.enumerated() {
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = Float(second * 10)
    sei.latitudeDeg = hasPosition ? latitude + Double(second) / 1_000 : 0
    sei.longitudeDeg = hasPosition ? -0.12 : 0
    media += makeMp4WithTeslaSei(metadata: sei).dropFirst(8) // the unit without its box header
    media += be(UInt32(picture.count)) + picture
  }
  return box("moov", box("trak", mdia)) + box("mdat", media)
}

/// The points of each track segment, as "latitude at UTC time of day".
private func segments(ofTrack gpx: String) -> [[String]] {
  gpx.components(separatedBy: "<trkseg>").dropFirst().map { segment in
    segment.components(separatedBy: "<trkpt lat=\"").dropFirst().map { point in
      let latitude = point.prefix { $0 != "\"" }
      let time = point.components(separatedBy: "<time>")[1].prefix { $0 != "<" }
      return "\(latitude) at \(time.dropFirst(11))"
    }
  }
}

/// The fields of each record as a reader that follows RFC 4180 finds them, byte by byte.
private func csvRecords(_ data: Data) -> [[String]] {
  let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
  let bytes = Array(data)
  var records: [[String]] = []
  var record: [String] = []
  var field: [UInt8] = []
  var isQuoted = false
  var index = 0
  func endField() {
    record.append(String(decoding: field, as: UTF8.self))
    field = []
  }
  while index < bytes.count {
    let byte = bytes[index]
    let next = index + 1 < bytes.count ? bytes[index + 1] : nil
    index += 1
    if isQuoted {
      if byte != quote {
        field.append(byte)
      } else if next == quote {
        field.append(quote)
        index += 1
      } else {
        isQuoted = false
      }
    } else if byte == quote {
      isQuoted = true
    } else if byte == comma {
      endField()
    } else if byte == cr || byte == lf {
      if byte == cr, next == lf { index += 1 }
      endField()
      records.append(record)
      record = []
    } else {
      field.append(byte)
    }
  }
  if !field.isEmpty || !record.isEmpty {
    endField()
    records.append(record)
  }
  return records
}

/// What is wrong with the companion entries of a manifest: their kinds and names, in
/// order, then the size and hash of the file that each names. Empty when all is right.
private func companionFaults(
  _ entries: [[String: Any]], expected: [(kind: String, name: String)], in folder: URL
) throws -> [String] {
  let found = entries.map { "\($0["kind"] as? String ?? "?") \($0["name"] as? String ?? "?")" }
  let wanted = expected.map { "\($0.kind) \($0.name)" }
  guard found == wanted else { return ["entries \(found), not \(wanted)"] }
  var faults: [String] = []
  for (entry, file) in zip(entries, expected) {
    let fingerprint = try FileHasher.fingerprint(of: folder.appendingPathComponent(file.name))
    if entry["sha256"] as? String != fingerprint.sha256 { faults.append("hash of \(file.name)") }
    if entry["bytes"] as? Int != Int(fingerprint.byteCount) { faults.append("size of \(file.name)") }
  }
  return faults
}

private let abcHash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

private func manifestInput(
  exportedAt: Double = 1_775_700_000, passages: [EvidencePassage] = []
) -> EvidenceManifestInput {
  EvidenceManifestInput(
    appVersion: "1.0.1",
    appBuild: "8",
    exportedAt: Date(timeIntervalSince1970: exportedAt),
    rangeStart: Date(timeIntervalSince1970: 1_775_650_200),
    rangeEnd: Date(timeIntervalSince1970: 1_775_650_260),
    rangeText: "12:50:00 - 12:51:00",
    trimStartSeconds: 0,
    trimEndSeconds: 60,
    cameras: ["front"],
    layout: "auto",
    useSixCam: false,
    canvasWidth: 1280,
    canvasHeight: 960,
    preset: "maxQualityHEVC",
    presetName: "Evidence HEVC",
    codec: "hevc",
    overlays: ExportOverlayOptions(),
    sources: [EvidenceSourceRecord(
      path: "RecentClips/clip-front.mp4",
      camera: "front",
      clipStart: Date(timeIntervalSince1970: 1_775_650_200),
      byteCount: 3,
      sha256: abcHash
    )],
    output: EvidenceFileRecord(name: "out.mp4", byteCount: 3, sha256: abcHash),
    companions: [("gpx", EvidenceFileRecord(name: "out.gpx", byteCount: 3, sha256: abcHash))],
    timeZone: london,
    passages: passages
  )
}

private func json(_ url: URL) throws -> [String: Any] {
  try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

@MainActor
struct EvidenceFilesTests {

  @Test func hashesStreamAcrossChunksAndFailClearly() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = root.url.appendingPathComponent("fixture.bin")
    // NIST two-block test vector, read in 7-byte chunks.
    try Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8).write(to: file)

    var reported = 0
    let fingerprint = try FileHasher.fingerprint(of: file, chunkSize: 7, onBytes: { reported += $0 })
    #expect(fingerprint.sha256 == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    #expect(fingerprint.byteCount == 56)
    #expect(reported == 56)

    #expect(throws: EvidenceError.cancelled) {
      try FileHasher.fingerprint(of: file, chunkSize: 7, shouldCancel: { true })
    }
    do {
      _ = try FileHasher.fingerprint(of: URL(fileURLWithPath: "/nonexistent/clip-front.mp4"))
      Issue.record("expected failure")
    } catch let error as EvidenceError {
      #expect(error.localizedDescription.contains("clip-front.mp4"))
    }
  }

  @Test func manifestIsStableAndCarriesHashesOfAKnownInput() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("RecentClips/clip-front.mp4")
    try FileManager.default.createDirectory(at: clip.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("abc".utf8).write(to: clip)
    let fingerprint = try FileHasher.fingerprint(of: clip)
    #expect(fingerprint == FileFingerprint(sha256: abcHash, byteCount: 3))
    #expect(EvidenceExporter.relativePath(of: clip, roots: [root.url]) == "RecentClips/clip-front.mp4")
    #expect(EvidenceExporter.relativePath(of: clip, roots: []) == "clip-front.mp4")

    let first = try EvidenceManifest.data(manifestInput())
    let second = try EvidenceManifest.data(manifestInput())
    #expect(first == second)

    let json = try #require(JSONSerialization.jsonObject(with: first) as? [String: Any])
    #expect(Array(json.keys).sorted() == [
      "app", "cameras", "cameras_in_movie", "cameras_left_out_by_layout", "cameras_switched_off", "clock_jumps",
      "companion_files", "export", "exported_at", "manifest_version", "missing_footage", "output", "passages", "range",
      "source_clips", "telemetry", "time_basis", "unreadable_clips"
    ])
    // Programs that read version 2 still find the keys of features that are gone.
    let export = try #require(json["export"] as? [String: Any])
    #expect(export["camera_cuts"] as? Int == 0)
    #expect(export["overlays"] as? [String: Bool] == [
      "telemetry_hud": false, "route_map": false, "privacy_mask": false, "report": false, "screenshot": false
    ])
    let sources = try #require(json["source_clips"] as? [[String: Any]])
    #expect(sources.first?["sha256"] as? String == abcHash)
    #expect(sources.first?["path"] as? String == "RecentClips/clip-front.mp4")
    #expect(sources.first?["bytes"] as? Int == 3)
    #expect(json["exported_at"] as? String == "2026-04-09T02:00:00Z")
    // File names are local wall-clock time: the zone is recorded and UTC is labelled as derived.
    let basis = try #require(json["time_basis"] as? [String: Any])
    #expect(basis["assumed_time_zone"] as? String == "Europe/London")
    #expect(basis["utc_offset_at_range_start"] as? String == "+01:00")
    let range = try #require(json["range"] as? [String: Any])
    #expect(range["start_utc"] as? String == "2026-04-08T12:10:00.000Z")
    #expect(range["start_local"] as? String == "2026-04-08T13:10:00.000+01:00")
    #expect(sources.first?["clip_start_local"] as? String == "2026-04-08T13:10:00.000+01:00")

    // Every byte is part of the format: a change here needs a new version or a good reason.
    #expect(EvidenceManifest.formatVersion == 2)
    #expect(json["manifest_version"] as? Int == 2)
    let expected = Data(Self.manifestVersion2.utf8)
    /// The manifest with the export time, and nothing else, replaced by a placeholder.
    func withoutExportTime(_ data: Data, _ time: String) -> Data {
      Data(text(data).replacingOccurrences(of: "\"exported_at\" : \"\(time)\"", with: "\"exported_at\" : \"TIME\"").utf8)
    }
    #expect(withoutExportTime(first, "2026-04-09T02:00:00Z") == expected, "\(text(first))")
    // Only the export time differs between two exports of the same inputs.
    let later = try EvidenceManifest.data(manifestInput(exportedAt: 1_775_800_000))
    #expect(withoutExportTime(later, "2026-04-10T05:46:40Z") == expected)

    // The comparison notices each of these.
    let whole = text(later)
    let altered = [
      whole + "\n",
      whole + "{}\n",
      String(whole.dropLast()),
      whole.replacingOccurrences(of: "\n  \"app\"", with: "\n    \"app\""),
      whole.replacingOccurrences(of: "\"manifest_version\" : 2", with: "\"manifest_version\" : 3"),
      whole.replacingOccurrences(of: "\"width\" : 1280", with: "\"width\" : 1281")
    ]
    for manifest in altered {
      #expect(manifest != whole)
      #expect(withoutExportTime(Data(manifest.utf8), "2026-04-10T05:46:40Z") != expected)
    }
  }

  /// The bytes of `manifestInput()` with its export time replaced.
  private static let manifestVersion2 = """
    {
      "app" : {
        "build" : "8",
        "name" : "Tescam",
        "version" : "1.0.1"
      },
      "cameras" : [
        "front"
      ],
      "cameras_in_movie" : [

      ],
      "cameras_left_out_by_layout" : [

      ],
      "cameras_switched_off" : [

      ],
      "clock_jumps" : [

      ],
      "companion_files" : [
        {
          "bytes" : 3,
          "kind" : "gpx",
          "name" : "out.gpx",
          "sha256" : "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        }
      ],
      "export" : {
        "camera_cuts" : 0,
        "canvas" : {
          "height" : 960,
          "width" : 1280
        },
        "codec" : "hevc",
        "layout" : "auto",
        "overlays" : {
          "privacy_mask" : false,
          "report" : false,
          "route_map" : false,
          "screenshot" : false,
          "telemetry_hud" : false
        },
        "preset" : "maxQualityHEVC",
        "preset_name" : "Evidence HEVC",
        "six_camera_grid" : false
      },
      "exported_at" : "TIME",
      "manifest_version" : 2,
      "missing_footage" : [

      ],
      "output" : {
        "bytes" : 3,
        "name" : "out.mp4",
        "sha256" : "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      },
      "passages" : [

      ],
      "range" : {
        "clock_span_seconds" : 60,
        "description" : "12:50:00 - 12:51:00",
        "duration_seconds" : 60,
        "end_local" : "2026-04-08T13:11:00.000+01:00",
        "end_utc" : "2026-04-08T12:11:00.000Z",
        "footage_seconds" : 0,
        "start_local" : "2026-04-08T13:10:00.000+01:00",
        "start_utc" : "2026-04-08T12:10:00.000Z",
        "trim_end_seconds" : 60,
        "trim_start_seconds" : 0
      },
      "source_clips" : [
        {
          "bytes" : 3,
          "camera" : "front",
          "clip_start_local" : "2026-04-08T13:10:00.000+01:00",
          "clip_start_utc" : "2026-04-08T12:10:00.000Z",
          "path" : "RecentClips/clip-front.mp4",
          "sha256" : "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        }
      ],
      "telemetry" : {
        "estimated_time_samples" : 0,
        "files" : "none_in_range",
        "incomplete_clips" : [

        ],
        "samples" : 0,
        "samples_after_clip_end" : 0,
        "source_clips" : [

        ],
        "timing" : "none",
        "unreadable_clips" : 0
      },
      "time_basis" : {
        "assumed_time_zone" : "Europe/London",
        "source" : "Clip file names hold local wall-clock time. UTC values are derived from the assumed time zone, not recorded by the camera.",
        "utc_offset_at_range_start" : "+01:00"
      },
      "unreadable_clips" : [

      ]
    }

    """
  @Test func scanTimeZoneSurvivesExportInDifferentZone() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("2026-07-01_12-00-00-front.mp4")
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = 10
    try makeMp4WithTeslaSei(metadata: sei).write(to: clip)
    let index = try ClipIndexer.index(inputURLs: [root.url], timeZone: london)
    let set = try #require(index.sets.first)
    #expect(set.timestamp == "2026-07-01_12-00-00")
    #expect(EvidenceFormat.iso8601(set.date, fractional: true) == "2026-07-01T11:00:00.000Z")
    #expect(index.domainScanManifest(relativeTo: root.url).clipSets.first?.startTime == "2026-07-01T12:00:00")

    // Simulate an export environment in UTC without changing the host setting.
    let exportZone = TimeZone(secondsFromGMT: 0)!
    #expect(EvidenceFormat.iso8601(set.date, fractional: true, timeZone: exportZone) == "2026-07-01T11:00:00.000Z")
    let output = root.url.appendingPathComponent("out.mp4")
    try Data("video".utf8).write(to: output)
    let request = try #require(ExportStore().makeRequest(
      sets: index.sets, chosenURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 5, trimStartDate: set.date,
      trimEndDate: set.date.addingTimeInterval(5), selectedRangeText: "2026-07-01 11:00:00  ->  2026-07-01 11:00:05", partialClipCount: 0,
      evidenceFiles: true, evidenceTelemetry: true, evidenceSourceRoots: [root.url], evidenceTimeZone: index.timeZone,
      preserveChosenFileURL: true
    ))
    let input = try ExportPlan(request: request).evidenceInput
    #expect(input.timeZone == london)
    let files = try writeEvidence(input, used: [(clip, .front, set.date)])
    let manifestURL = try #require(files.first { $0.lastPathComponent.hasSuffix("manifest.json") })
    let manifest = try json(manifestURL)
    let basis = try #require(manifest["time_basis"] as? [String: Any])
    let range = try #require(manifest["range"] as? [String: Any])
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    #expect(basis["assumed_time_zone"] as? String == "Europe/London")
    #expect(basis["utc_offset_at_range_start"] as? String == "+01:00")
    #expect(range["start_local"] as? String == "2026-07-01T12:00:00.000+01:00")
    #expect(range["start_utc"] as? String == "2026-07-01T11:00:00.000Z")
    #expect(range["description"] as? String == "2026-07-01 12:00:00  ->  2026-07-01 12:00:05")
    #expect(sources.first?["clip_start_local"] as? String == "2026-07-01T12:00:00.000+01:00")
    #expect(sources.first?["clip_start_utc"] as? String == "2026-07-01T11:00:00.000Z")
    let csvURL = try #require(files.first { $0.lastPathComponent.hasSuffix("telemetry.csv") })
    let csv = text(try Data(contentsOf: csvURL))
    #expect(csv.contains("2026-07-01T11:00:00.000Z"))
    #expect(csv.contains("2026-07-01T12:00:00.000+01:00"))

    // Two real filenames straddle London's spring transition, one second apart.
    let before = root.url.appendingPathComponent("2026-03-29_00-59-59-front.mp4")
    let after = root.url.appendingPathComponent("2026-03-29_02-00-00-front.mp4")
    try Data("synthetic".utf8).write(to: before)
    try Data("synthetic".utf8).write(to: after)
    let boundary = try ClipIndexer.index(inputURLs: [before, after], timeZone: london)
    let first = try #require(boundary.sets.first)
    let last = try #require(boundary.sets.last)
    #expect(last.date.timeIntervalSince(first.date) == 1)
    #expect(EvidenceFormat.offsetText(for: boundary.timeZone, at: first.date) == "+00:00")
    #expect(EvidenceFormat.offsetText(for: boundary.timeZone, at: last.date) == "+01:00")
    #expect(EvidenceFormat.rangeDescription(start: first.date, end: last.date, timeZone: boundary.timeZone)
      == "2026-03-29 00:59:59  ->  2026-03-29 02:00:00")
  }

  @Test func csvAndGpxFromSamples() throws {
    let rows = [
      sample(at: 1_775_650_200.5, speedMps: 10, autopilot: .autosteer, accelerator: 12.5, brake: true,
             steering: -3.25, heading: 271.5, latitude: 51.5074, longitude: -0.1278),
      sample(at: 1_775_650_201.0)
    ]

    var estimated = rows[1]
    estimated.timeEstimated = true
    let lines = text(TelemetryCSVWriter.data(samples: [rows[0], estimated], timeZone: london)).components(separatedBy: "\r\n")
    #expect(lines[0] == "timestamp_utc,speed_kmh,autopilot_state,accelerator_pedal_percent,brake_applied,steering_angle_deg,heading_deg,latitude,longitude,timestamp_local,time_estimated"
      + ",time_zone,source_clip,camera,clip_seconds,movie_seconds,gear,indicator_left,indicator_right")
    // "." decimals regardless of locale; no position means empty cells, not 0.
    #expect(lines[1] == "2026-04-08T12:10:00.500Z,36.00,autosteer,12.5,1,-3.3,271.5,51.5074000,-0.1278000,2026-04-08T13:10:00.500+01:00,0,Europe/London,,,,,park,0,0")
    #expect(lines[2] == "2026-04-08T12:10:01.000Z,0.00,none,0.0,0,0.0,,,,2026-04-08T13:10:01.000+01:00,1,Europe/London,,,,,park,0,0")
    #expect(lines.count == 4)
    #expect(EvidenceCSV.escape("say \"hi\", ok") == "\"say \"\"hi\"\", ok\"")
    #expect(EvidenceCSV.escape("plain") == "plain")

    let gpx = text(try #require(GPXWriter.data(samples: rows, name: "a & b", timeZone: london)))
    #expect(gpx.contains("<gpx version=\"1.1\" creator=\"Tescam\""))
    #expect(gpx.contains("<name>a &amp; b</name>"))
    #expect(gpx.contains("assume Europe/London (UTC+01:00); the camera did not record a zone.</desc>"))
    #expect(gpx.components(separatedBy: "<trkpt ").count == 2) // only the positioned sample
    #expect(gpx.contains("<trkpt lat=\"51.5074000\" lon=\"-0.1278000\">"))
    #expect(gpx.contains("<time>2026-04-08T12:10:00.500Z</time>"))
    #expect(gpx.contains("<gpxtpx:speed>10.00</gpxtpx:speed>"))
    #expect(gpx.contains("<gpxtpx:course>271.5</gpxtpx:course>"))
    #expect(GPXWriter.data(samples: [sample(at: 0)], name: "none") == nil)
  }

  /// Folder names are the user's. CRLF, and a comma or quote with a combining mark, are
  /// single characters in Swift, but a reader of the file sees the bytes.
  @Test func folderNamesWithSeparatorsKeepTheirCell() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let folders = ["plain", "a,b", "a\nb", "a\rb", "a\r\nb", "a\"b", "a,\u{301}b", "a\"\u{301}b", "a\r\n,\u{301}\"\u{301}b"]
    for field in folders {
      let row = Data(("x," + EvidenceCSV.escape(field) + ",y\r\n").utf8)
      let cells = try #require(csvRecords(row).first)
      #expect(csvRecords(row).count == 1)
      #expect(cells.map { Array($0.utf8) } == ["x", field, "y"].map { Array($0.utf8) }, "\(field.debugDescription)")
    }
    // Everything else is written as it is.
    for field in ["", "plain", "Clips/2026-04-08 13.10", "a;b\tc", "e\u{301}", "\u{1F697}"] {
      #expect(Array(EvidenceCSV.escape(field).utf8) == Array(field.utf8))
    }

    let start = Date(timeIntervalSince1970: 1_775_650_200)
    var sets: [ClipSet] = []
    for (index, folder) in folders.enumerated() {
      let clip = root.url.appendingPathComponent(folder, isDirectory: true).appendingPathComponent("\(index)-front.mp4")
      try FileManager.default.createDirectory(at: clip.deletingLastPathComponent(), withIntermediateDirectories: true)
      try timedClip(latitude: 51, positions: [true]).write(to: clip)
      sets.append(ClipSet(
        timestamp: "\(index)", date: start.addingTimeInterval(Double(index)), duration: 1, files: [.front: clip]
      ))
    }
    let output = root.url.appendingPathComponent("names.mp4")
    try Data("video".utf8).write(to: output)
    let input = evidenceInput(
      output: output, sets: sets, cameras: [.front], root: root.url, start: start, seconds: Double(sets.count)
    )
    let files = try writeEvidence(input, used: sets.map { ($0.files[.front]!, .front, $0.date) })

    let records = csvRecords(try Data(contentsOf: files[0]))
    let paths = folders.enumerated().map { "\($1)/\($0)-front.mp4" }
    try #require(records.count == folders.count + 1)
    #expect(records.allSatisfy { $0.count == 19 })
    #expect(records[0][12] == "source_clip")
    #expect(records.dropFirst().map { Array($0[12].utf8) } == paths.map { Array($0.utf8) })
    let companions = try #require(try json(files[2])["companion_files"] as? [[String: Any]])
    let expected = [("gpx", "names.mp4.gpx"), ("telemetry_csv", "names.mp4.telemetry.csv")]
    #expect(try companionFaults(companions, expected: expected, in: root.url) == [])
  }

  @Test func gpxDeclaresTrackPointExtensionV2AndClampsCoordinates() throws {
    let rows = [
      sample(at: 1_775_650_200, speedMps: 5, heading: 10, latitude: 89.99999999, longitude: 179.99999999),
      sample(at: 1_775_650_201, speedMps: 5, heading: 10, latitude: 45, longitude: 45)
    ]
    let gpx = text(try #require(GPXWriter.data(samples: rows, name: "edge")))
    #expect(gpx.contains("xmlns:gpxtpx=\"http://www.garmin.com/xmlschemas/TrackPointExtension/v2\""))
    #expect(gpx.contains("http://www.garmin.com/xmlschemas/TrackPointExtensionv2.xsd"))
    #expect(!gpx.contains("TrackPointExtension/v1"))
    #expect(gpx.contains("lon=\"-180.0000000\"")) // 180 is outside GPX's [-180, 180)
    #expect(GPXWriter.latitudeText(90.5) == "90.0000000")
    #expect(GPXWriter.latitudeText(-91) == "-90.0000000")
    #expect(GPXWriter.longitudeText(-200) == "-180.0000000")
    #expect(GPXWriter.longitudeText(180) == "-180.0000000")
    #expect(GPXWriter.longitudeText(12.5) == "12.5000000")
  }

  @Test func writesCsvGpxAndManifestWithMatchingHashesAndSkipsThemWithoutTelemetry() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = 13.4
    sei.latitudeDeg = 51.5074
    sei.longitudeDeg = -0.1278
    let withTelemetry = root.url.appendingPathComponent("with-telemetry-front.mp4")
    try makeMp4WithTeslaSei(metadata: sei).write(to: withTelemetry)
    let withoutTelemetry = root.url.appendingPathComponent("plain-front.mp4")
    try Data("not a telemetry clip".utf8).write(to: withoutTelemetry)
    let start = Date(timeIntervalSince1970: 1_775_650_200)

    func run(clip: URL, name: String, telemetryFiles: Bool = true) throws -> [URL] {
      let output = root.url.appendingPathComponent(name)
      try Data("video bytes".utf8).write(to: output)
      let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
      return try writeEvidence(
        evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, telemetryFiles: telemetryFiles),
        used: [(clip, .front, start)]
      )
    }

    let full = try run(clip: withTelemetry, name: "full.mp4")
    #expect(full.map(\.lastPathComponent) == ["full.mp4.telemetry.csv", "full.mp4.gpx", "full.mp4.manifest.json"])
    let manifest = try json(full[2])
    let companions = try #require(manifest["companion_files"] as? [[String: Any]])
    let expected = [("gpx", "full.mp4.gpx"), ("telemetry_csv", "full.mp4.telemetry.csv")]
    #expect(try companionFaults(companions, expected: expected, in: root.url) == [])
    // The check notices each of these.
    let (gpx, csv) = (companions[0], companions[1])
    func changed(_ entry: [String: Any], _ key: String, _ value: Any) -> [String: Any] {
      entry.merging([key: value]) { $1 }
    }
    let wrong: [[[String: Any]]] = [
      [], [gpx], [csv], [csv, csv], [gpx, csv, csv], [csv, gpx],
      [changed(gpx, "kind", "telemetry_csv"), csv],
      [gpx, changed(csv, "name", "full.mp4.gpx")],
      [gpx, changed(csv, "sha256", abcHash)],
      [changed(gpx, "bytes", 1), csv]
    ]
    for entries in wrong {
      #expect(try companionFaults(entries, expected: expected, in: root.url) != [], "\(entries)")
    }
    // No per-sample timing in this clip: the samples are flagged as estimates, never exact.
    let telemetry = try #require(manifest["telemetry"] as? [String: Any])
    #expect(telemetry["timing"] as? String == "estimated")
    #expect(telemetry["samples"] as? Int == 1)
    #expect(telemetry["estimated_time_samples"] as? Int == 1)
    let csvLines = text(try Data(contentsOf: full[0])).components(separatedBy: "\r\n")
    #expect(csvLines.count == 3) // header, one reading and the end of the last line
    #expect(csvLines[1].components(separatedBy: ",")[10] == "1")

    #expect(try run(clip: withoutTelemetry, name: "plain.mp4").map(\.lastPathComponent) == ["plain.mp4.manifest.json"])
    #expect(try run(clip: withTelemetry, name: "hashes.mp4", telemetryFiles: false).map(\.lastPathComponent) == ["hashes.mp4.manifest.json"])
  }

  /// 200 untimed readings are 5.5 seconds at the nominal rate, and the clip is taken as 5 seconds long.
  @Test func readingsAfterTheEndOfTheClipAreCounted() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let unit = makeMp4WithTeslaSei(metadata: SeiMetadata()).dropFirst(8)
    let payload = Data(repeatElement(unit, count: 200).joined())
    let header = withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian) { Data($0) }
    let clip = root.url.appendingPathComponent("cut-front.mp4")
    try (header + Data("mdat".utf8) + payload).write(to: clip)
    let damaged = root.url.appendingPathComponent("damaged-front.mp4")
    try Data("not a clip".utf8).write(to: damaged)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let output = root.url.appendingPathComponent("cut.mp4")
    try Data("video".utf8).write(to: output)
    let sets = [
      ClipSet(timestamp: "a", date: start, duration: 5, files: [.front: clip]),
      ClipSet(timestamp: "b", date: start.addingTimeInterval(5), duration: 5, files: [.front: damaged])
    ]

    let written = try writeEvidence(
      evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, seconds: 10),
      used: [(clip, .front, start)]
    )

    let manifest = try json(try #require(written.last))
    let telemetry = try #require(manifest["telemetry"] as? [String: Any])
    #expect(telemetry["samples"] as? Int == 181)
    #expect(telemetry["samples_after_clip_end"] as? Int == 19)
    #expect(telemetry["unreadable_clips"] as? Int == 1)
  }

  /// Ten seconds of readings of which only the first three can be reached, and a clip that is no movie.
  @Test func telemetryThatCouldNotBeReadInFullIsNamedWithTheReason() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    var bytes = timedClip(latitude: 51.5, positions: Array(repeating: true, count: 10))
    let movieBox = bytes.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    let second = (bytes.count - movieBox - 8) / 10
    let brokenLength = movieBox + 8 + 3 * second
    bytes.replaceSubrange(brokenLength..<(brokenLength + 4), with: [0x7F, 0xFF, 0xFF, 0xFF])
    let cut = root.url.appendingPathComponent("cut-front.mp4")
    try bytes.write(to: cut)
    let broken = root.url.appendingPathComponent("broken-front.mp4")
    try Data("not a clip".utf8).write(to: broken)
    let output = root.url.appendingPathComponent("out.mp4")
    try Data("video".utf8).write(to: output)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let sets = [
      ClipSet(timestamp: "a", date: start, duration: 10, files: [.front: cut]),
      ClipSet(timestamp: "b", date: start.addingTimeInterval(10), duration: 10, files: [.front: broken])
    ]
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, seconds: 20)
    let usage = EvidenceSourceUsage()
    usage.record(url: cut, camera: .front, clipStart: start)

    var reported: [TelemetryProblem] = []
    let written = try EvidenceExporter.write(
      input, prepared: try EvidenceExporter.prepare(input), usage: usage, onTelemetryProblem: { reported.append($0) }
    )

    let manifest = try json(try #require(written.last))
    let telemetry = try #require(manifest["telemetry"] as? [String: Any])
    let clips = try #require(telemetry["incomplete_clips"] as? [[String: Any]])
    #expect(telemetry["samples"] as? Int == 3)
    #expect(clips.map { $0["path"] as? String } == ["broken-front.mp4", "cut-front.mp4"])
    #expect(clips.map { $0["reason"] as? String } == ["unreadable", "ended_early"])
    #expect(reported.map(\.reason) == [.endedEarly, .unreadable])
  }

  @Test func aDamagedClipWithoutReadingsIsNotAClipWithoutTelemetry() {
    let source = TelemetrySource.Choice(camera: .front, url: URL(fileURLWithPath: "/tmp/front.mp4"))
    func status(isComplete: Bool) -> TelemetryStatus {
      let timeline = TelemetryTimeline(frames: [], isComplete: isComplete)
      return TelemetryReading.resolve(timeline: timeline, source: source, localSeconds: 1).status
    }
    #expect(status(isComplete: true) == .unavailable)
    #expect(status(isComplete: false) == .unreadable)
  }

  @Test func companionsKeepTheVideoNameAndAFailedRunLeavesEarlierFilesIntact() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("a-front.mp4")
    try Data("source".utf8).write(to: clip)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]

    // clip.mov and clip.mp4 no longer share companion paths.
    let mov = root.url.appendingPathComponent("clip.mov")
    let mp4 = root.url.appendingPathComponent("clip.mp4")
    #expect(EvidenceExporter.manifestURL(for: mov).lastPathComponent == "clip.mov.manifest.json")
    #expect(EvidenceExporter.csvURL(for: mov).lastPathComponent == "clip.mov.telemetry.csv")
    #expect(EvidenceExporter.gpxURL(for: mov).lastPathComponent == "clip.mov.gpx")
    #expect(EvidenceExporter.manifestURL(for: mov) != EvidenceExporter.manifestURL(for: mp4))

    try Data("mov video".utf8).write(to: mov)
    try Data("mp4 video".utf8).write(to: mp4)
    let first = try writeEvidence(
      evidenceInput(output: mov, sets: sets, cameras: [.front], root: root.url, start: start),
      used: [(clip, .front, start)]
    )
    let earlier = try Data(contentsOf: first[0])

    // The source is swapped after hashing: the second run fails and touches nothing.
    do {
      _ = try writeEvidence(
        evidenceInput(output: mp4, sets: sets, cameras: [.front], root: root.url, start: start),
        used: [(clip, .front, start)],
        between: { try Data("swapped source!".utf8).write(to: clip) }
      )
      Issue.record("expected the source swap to be detected")
    } catch let error as EvidenceError {
      #expect(error == .sourceChanged(file: "a-front.mp4"))
    }
    #expect(try Data(contentsOf: first[0]) == earlier)
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: mp4).path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).allSatisfy { !$0.hasPrefix(ExportLeftovers.folderPrefix) })
  }

  @Test func sourceFingerprintDetectsSameSizeReplacementWithRestoredDate() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("source-front.mp4")
    let original = Data("original".utf8)
    let replacement = Data("replaced".utf8)
    try original.write(to: clip)
    let date = Date(timeIntervalSince1970: 1_775_650_200)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: clip.path)
    #expect(try FileManager.default.attributesOfItem(atPath: clip.path)[.modificationDate] as? Date == date)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let output = root.url.appendingPathComponent("video.mp4")
    let movie = Data("finished movie".utf8)
    try movie.write(to: output)
    let unrelated = root.url.appendingPathComponent("unrelated")
    try Data("keep".utf8).write(to: unrelated)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, telemetryFiles: false)
    let usage = EvidenceSourceUsage()
    usage.record(url: clip, camera: .front, clipStart: start)
    let prepared = try EvidenceExporter.prepare(input)

    try replacement.write(to: clip)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: clip.path)
    #expect(try FileManager.default.attributesOfItem(atPath: clip.path)[.modificationDate] as? Date == date)
    #expect(throws: EvidenceError.sourceChanged(file: clip.lastPathComponent)) {
      try EvidenceExporter.write(input, prepared: prepared, usage: usage)
    }
    #expect(try Data(contentsOf: output) == movie)
    #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: output).path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).sorted() == ["source-front.mp4", "unrelated", "video.mp4"])
  }

  @Test func rearOnlyExportChecksFrontOverlaySourceWithoutAddingCameraTrack() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let front = root.url.appendingPathComponent("front.mp4")
    let rear = root.url.appendingPathComponent("rear.mp4")
    try Data("front123".utf8).write(to: front)
    try Data("rear".utf8).write(to: rear)
    let date = Date(timeIntervalSince1970: 1_775_650_200)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: front.path)
    let output = root.url.appendingPathComponent("video.mp4")
    let movie = Data("movie".utf8)
    try movie.write(to: output)
    let set = ClipSet(timestamp: "t", date: date, duration: 5, files: [.front: front, .back: rear])
    var input = evidenceInput(output: output, sets: [set], cameras: [.back], root: root.url, start: date, telemetryFiles: false)
    input.overlays = ExportOverlayOptions(telemetryHUD: true)
    let usage = EvidenceSourceUsage()
    usage.record(url: rear, camera: .back, clipStart: date)
    let prepared = try EvidenceExporter.prepare(input)
    #expect(prepared.sources[front.path] != nil)
    #expect(usage.recordOverlaySource(for: set) == front)

    let written = try EvidenceExporter.write(input, prepared: prepared, usage: usage)
    let manifest = try json(try #require(written.last))
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    #expect(sources.map { $0["path"] as? String } == ["rear.mp4"])
    try FileManager.default.removeItem(at: try #require(written.last))

    try Data("changed!".utf8).write(to: front)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: front.path)
    #expect(throws: EvidenceError.sourceChanged(file: front.lastPathComponent)) {
      try EvidenceExporter.write(input, prepared: prepared, usage: usage)
    }
    #expect(try Data(contentsOf: output) == movie)
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: output).path))
  }

  @Test func stableSourceMatchesIndependentDigestAndPostCheckCancellationCleansStaging() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("source-front.mp4")
    let bytes = Data(repeating: 42, count: (1 << 20) + 1)
    try bytes.write(to: clip)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let output = root.url.appendingPathComponent("video.mp4")
    let movie = Data("finished movie".utf8)
    try movie.write(to: output)
    let unrelated = root.url.appendingPathComponent("unrelated")
    try Data("keep".utf8).write(to: unrelated)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, telemetryFiles: false)
    let usage = EvidenceSourceUsage()
    usage.record(url: clip, camera: .front, clipStart: start)
    let prepared = try EvidenceExporter.prepare(input)
    var postBytes = 0
    #expect(throws: EvidenceError.cancelled) {
      try EvidenceExporter.write(input, prepared: prepared, usage: usage,
        shouldCancel: { postBytes > 0 }, onSourceCheckBytes: { postBytes += $0 })
    }
    #expect(postBytes > 0)
    #expect(try Data(contentsOf: output) == movie)
    #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).sorted() == ["source-front.mp4", "unrelated", "video.mp4"])

    let written = try EvidenceExporter.write(input, prepared: prepared, usage: usage)
    let manifest = try json(try #require(written.last))
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    let independent = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    #expect(sources.first?["sha256"] as? String == independent)
    #expect(sources.first?["bytes"] as? Int == bytes.count)
    #expect(throws: EvidenceError.sourceChanged(file: clip.lastPathComponent)) {
      try EvidenceExporter.write(input, prepared: EvidencePreparedSources(), usage: usage)
    }
  }

  @Test func evidenceFamilyRefusesExistingAndLateCollisionsAndCleansOnlyItsOwnFiles() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    var sei = SeiMetadata()
    sei.latitudeDeg = 51.5
    sei.longitudeDeg = -0.12
    let clip = root.url.appendingPathComponent("source-front.mp4")
    try makeMp4WithTeslaSei(metadata: sei).write(to: clip)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
    let output = root.url.appendingPathComponent("video.mp4")
    let movie = Data("finished movie".utf8)
    try movie.write(to: output)
    let family = [EvidenceExporter.csvURL(for: output), EvidenceExporter.gpxURL(for: output), EvidenceExporter.manifestURL(for: output)]
    let orphan = Data("existing orphan".utf8)
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start)
    let used: [(url: URL, camera: Camera, start: Date)] = [(clip, .front, start)]

    func clearFamily() throws {
      for url in family where FileManager.default.fileExists(atPath: url.path) {
        try FileManager.default.removeItem(at: url)
      }
    }
    func noTemps() throws -> Bool {
      try FileManager.default.contentsOfDirectory(atPath: root.url.path).allSatisfy { !$0.hasPrefix(ExportLeftovers.folderPrefix) }
    }

    for (index, target) in family.enumerated() {
      try orphan.write(to: target)
      #expect(throws: (any Error).self) { try EvidenceExporter.checkAvailable(for: output, includeTelemetry: true) }
      var published: [URL] = []
      #expect(throws: (any Error).self) {
        try writeEvidence(input, used: used, onPublished: { published.append($0) })
      }
      #expect(published == Array(family.prefix(index)))
      #expect(try Data(contentsOf: target) == orphan)
      #expect(try Data(contentsOf: output) == movie)
      #expect(try noTemps())
      try clearFamily()
    }

    // A destination appears after a previous publication, including just before manifest.
    for index in 1..<family.count {
      var published: [URL] = []
      #expect(throws: (any Error).self) {
        try writeEvidence(input, used: used, afterPromotion: { url in
          if url == family[index - 1] { try orphan.write(to: family[index]) }
        }, onPublished: { published.append($0) })
      }
      #expect(published == Array(family.prefix(index)))
      #expect(try Data(contentsOf: family[index]) == orphan)
      #expect(try Data(contentsOf: output) == movie)
      #expect(try noTemps())
      try clearFamily()
    }

    // Cancel after each companion leaves the published prefix and no manifest.
    for index in 0..<2 {
      var published: [URL] = []
      #expect(throws: EvidenceError.cancelled) {
        try writeEvidence(input, used: used, afterPromotion: { url in
          if url == family[index] { throw EvidenceError.cancelled }
        }, onPublished: { published.append($0) })
      }
      #expect(published == Array(family.prefix(index + 1)))
      #expect(!FileManager.default.fileExists(atPath: family[2].path))
      #expect(try Data(contentsOf: output) == movie)
      #expect(try noTemps())
      try clearFamily()
    }

    // A substituted sidecar must never be attested by a new manifest.
    let substituted = root.url.appendingPathComponent("substituted.csv")
    var reported: [URL] = []
    #expect(throws: (any Error).self) {
      try writeEvidence(input, used: used, afterPromotion: { url in
        if url == family[0] {
          try FileManager.default.moveItem(at: url, to: substituted)
          try orphan.write(to: url)
        }
      }, onPublished: { reported.append($0) })
    }
    #expect(reported == Array(family.prefix(2)))
    #expect(try Data(contentsOf: family[0]) == orphan)
    #expect(!FileManager.default.fileExists(atPath: family[2].path))
    #expect(try Data(contentsOf: output) == movie)
    #expect(try noTemps())
    try clearFamily()
    try FileManager.default.removeItem(at: substituted)

    // Replacement of a published file must never be removed by error cleanup.
    let displaced = root.url.appendingPathComponent("displaced.csv")
    #expect(throws: EvidenceError.cancelled) {
      try writeEvidence(input, used: used, afterPromotion: { url in
        if url == family[0] {
          try FileManager.default.moveItem(at: url, to: displaced)
          try orphan.write(to: url)
          throw EvidenceError.cancelled
        }
      })
    }
    #expect(try Data(contentsOf: family[0]) == orphan)
    try clearFamily()
    try FileManager.default.removeItem(at: displaced)

    #expect(throws: EvidenceError.cancelled) {
      try writeEvidence(input, used: used, beforeCSVFlush: { throw EvidenceError.cancelled })
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).sorted() == ["source-front.mp4", "video.mp4"])
    let dangling = family[0]
    try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: root.url.appendingPathComponent("missing").path)
    #expect(throws: (any Error).self) { try EvidenceExporter.checkAvailable(for: output, includeTelemetry: true) }
  }

  @Test func telemetrySourceOutsideTheExportedCamerasIsListedWithItsHash() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = 10
    sei.latitudeDeg = 51.5
    sei.longitudeDeg = -0.12
    let front = root.url.appendingPathComponent("t-front.mp4")
    try makeMp4WithTeslaSei(metadata: sei).write(to: front)
    let back = root.url.appendingPathComponent("t-back.mp4")
    try Data("rear video".utf8).write(to: back)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let output = root.url.appendingPathComponent("rear.mp4")
    try Data("video".utf8).write(to: output)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: front, .back: back])]

    let written = try writeEvidence(
      evidenceInput(output: output, sets: sets, cameras: [.back], root: root.url, start: start),
      used: [(back, .back, start)]
    )
    let manifest = try json(try #require(written.last))
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    #expect(sources.map { $0["path"] as? String } == ["t-back.mp4"])
    let telemetry = try #require(manifest["telemetry"] as? [String: Any])
    let telemetrySources = try #require(telemetry["source_clips"] as? [[String: Any]])
    #expect(telemetrySources.count == 1)
    #expect(telemetrySources[0]["path"] as? String == "t-front.mp4")
    #expect(telemetrySources[0]["camera"] as? String == "front")
    let fingerprint = try FileHasher.fingerprint(of: front)
    #expect(telemetrySources[0]["sha256"] as? String == fingerprint.sha256)
    #expect(telemetrySources[0]["bytes"] as? Int == Int(fingerprint.byteCount))
  }

  @Test func cancellationAfterManifestPublicationKeepsCommittedFamily() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    var sei = SeiMetadata()
    sei.latitudeDeg = 51.5
    sei.longitudeDeg = -0.12
    let clip = root.url.appendingPathComponent("c-front.mp4")
    try makeMp4WithTeslaSei(metadata: sei).write(to: clip)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let output = root.url.appendingPathComponent("cancel.mp4")
    try Data("video".utf8).write(to: output)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
    let manifestURL = EvidenceExporter.manifestURL(for: output)
    let written = try writeEvidence(
      evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start),
      used: [(clip, .front, start)],
      shouldCancel: { FileManager.default.fileExists(atPath: manifestURL.path) }
    )
    #expect(written == [EvidenceExporter.csvURL(for: output), EvidenceExporter.gpxURL(for: output), manifestURL])
    #expect(try json(manifestURL)["companion_files"] != nil)
    #expect(try Data(contentsOf: output) == Data("video".utf8))
  }

  @Test func exportWithEvidenceOptionWritesManifestMatchingFilesOnDisk() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)

    let timestamp = "2026-07-29_17-00-00"
    let clipDate = try #require(teslaTimestampDate(timestamp))
    let size = CGSize(width: 160, height: 120)
    let clip = recordings.appendingPathComponent("\(timestamp)-front.mov")
    try await makeVideo(at: clip, duration: 1, size: size, fill: 90)
    let outputURL = root.url.appendingPathComponent("evidence.mp4")

    func request(evidence: Bool, output: URL) -> ExportRequest {
      ExportRequest(
        sets: [ClipSet(
          timestamp: timestamp, date: clipDate, duration: 1, files: [.front: clip],
          cameraDurations: [.front: 1], naturalSizes: [.front: size]
        )],
        outputURL: output,
        preset: .maxQualityH264,
        enabledCameras: [.front],
        trimStartSeconds: 0,
        trimEndSeconds: 1,
        trimStartDate: clipDate,
        trimEndDate: clipDate.addingTimeInterval(1),
        selectedRangeText: "evidence",
        partialClipCount: 0,
        evidenceFiles: evidence,
        evidenceSourceRoots: [recordings]
      )
    }

    let controller = NativeExportController.forTests()
    controller.export(request: request(evidence: true, output: outputURL))
    _ = await waitForTerminalExport(controller, timeout: 90)

    #expect(controller.currentJob?.phase == .completed)
    let manifestURL = EvidenceExporter.manifestURL(for: outputURL)
    #expect(controller.currentJob?.evidenceFileURLs == [manifestURL]) // no telemetry in this clip
    let manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
    let output = try #require(manifest["output"] as? [String: Any])
    let outputPrint = try FileHasher.fingerprint(of: outputURL)
    #expect(output["name"] as? String == "evidence.mp4")
    #expect(output["sha256"] as? String == outputPrint.sha256)
    #expect(output["bytes"] as? Int == Int(outputPrint.byteCount))
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    #expect(sources.count == 1)
    #expect(sources[0]["path"] as? String == "\(timestamp)-front.mov")
    #expect(sources[0]["sha256"] as? String == (try FileHasher.fingerprint(of: clip)).sha256)
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.csvURL(for: outputURL).path))
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.gpxURL(for: outputURL).path))

    // Option off: no evidence files, same flow as before.
    let plainURL = root.url.appendingPathComponent("plain.mp4")
    controller.dismissStatus()
    controller.export(request: request(evidence: false, output: plainURL))
    _ = await waitForTerminalExport(controller, timeout: 90)
    #expect(controller.currentJob?.phase == .completed)
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: plainURL).path))
  }

  @Test func manifestListsOnlyTheClipsThatTheExportRead() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let size = CGSize(width: 160, height: 120)
    let firstStamp = "2026-07-29_17-00-00"
    let secondStamp = "2026-07-29_17-00-01"
    let firstDate = try #require(teslaTimestampDate(firstStamp))
    let secondDate = try #require(teslaTimestampDate(secondStamp))
    var sets: [ClipSet] = []
    for (stamp, date) in [(firstStamp, firstDate), (secondStamp, secondDate)] {
      let front = recordings.appendingPathComponent("\(stamp)-front.mov")
      let back = recordings.appendingPathComponent("\(stamp)-back.mov")
      try await makeVideo(at: front, duration: 1, size: size, fill: 60)
      try await makeVideo(at: back, duration: 1, size: size, fill: 120)
      sets.append(ClipSet(
        timestamp: stamp, date: date, duration: 1, files: [.front: front, .back: back],
        cameraDurations: [.front: 1, .back: 1], naturalSizes: [.front: size, .back: size]
      ))
    }
    let outputURL = root.url.appendingPathComponent("second.mp4")
    // The trim starts where the first set ends, so nothing of it is read.
    let request = ExportRequest(
      sets: sets, outputURL: outputURL, preset: .maxQualityH264,
      enabledCameras: [.front, .back], trimStartSeconds: 1, trimEndSeconds: 2,
      trimStartDate: secondDate, trimEndDate: secondDate.addingTimeInterval(1),
      selectedRangeText: "second clip", partialClipCount: 0,
      evidenceFiles: true, evidenceSourceRoots: [recordings]
    )
    let controller = NativeExportController.forTests()
    controller.export(request: request)
    _ = await waitForTerminalExport(controller, timeout: 90)
    #expect(controller.currentJob?.phase == .completed)

    let manifest = try json(EvidenceExporter.manifestURL(for: outputURL))
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    #expect(sources.compactMap { $0["path"] as? String } == ["\(secondStamp)-back.mov", "\(secondStamp)-front.mov"])
  }

  // MARK: Range, passages and cameras

  /// Two recordings that overlap by the clock: the second starts three seconds after the first.
  private func overlappingSets(in folder: URL, start: Date) throws -> [ClipSet] {
    let first = folder.appendingPathComponent("a-front.mp4")
    let second = folder.appendingPathComponent("b-front.mp4")
    try timedClip(latitude: 51, positions: Array(repeating: true, count: 10)).write(to: first)
    try timedClip(latitude: 52, positions: Array(repeating: true, count: 10)).write(to: second)
    return [
      ClipSet(timestamp: "a", date: start, duration: 10, files: [.front: first]),
      ClipSet(timestamp: "b", date: start.addingTimeInterval(3), duration: 10, files: [.front: second])
    ]
  }

  @Test func telemetryFilesHoldOnlyTheSelectedPassages() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let sets = try overlappingSets(in: root.url, start: start)
    let output = root.url.appendingPathComponent("cut.mp4")
    try Data("video".utf8).write(to: output)
    var input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, seconds: 13)
    input.intervals = [
      SelectedClipInterval(clipID: "a", localStart: 2, localEnd: 4),
      SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 1)
    ]
    let files = try writeEvidence(input, used: sets.map { ($0.files[.front]!, .front, $0.date) })

    let rows = text(try Data(contentsOf: files[0])).components(separatedBy: "\r\n").dropFirst().filter { !$0.isEmpty }
    func row(_ clock: String, speed: String, latitude: String, clip: String, clipSeconds: String, movieSeconds: String) -> String {
      "2026-04-08T12:10:\(clock).000Z,\(speed),none,0.0,0,0.0,0.0,\(latitude),-0.1200000,"
        + "2026-04-08T13:10:\(clock).000+01:00,0,Europe/London,\(clip),front,\(clipSeconds),\(movieSeconds),park,0,0"
    }
    #expect(Array(rows) == [
      row("02", speed: "72.00", latitude: "51.0020000", clip: "a-front.mp4", clipSeconds: "2.000", movieSeconds: "0.000"),
      row("03", speed: "108.00", latitude: "51.0030000", clip: "a-front.mp4", clipSeconds: "3.000", movieSeconds: "1.000"),
      row("04", speed: "144.00", latitude: "51.0040000", clip: "a-front.mp4", clipSeconds: "4.000", movieSeconds: "2.000"),
      row("03", speed: "0.00", latitude: "52.0000000", clip: "b-front.mp4", clipSeconds: "0.000", movieSeconds: "2.000"),
      row("04", speed: "36.00", latitude: "52.0010000", clip: "b-front.mp4", clipSeconds: "1.000", movieSeconds: "3.000")
    ])
    // The clock goes back between the two recordings, so their points are not joined.
    #expect(segments(ofTrack: text(try Data(contentsOf: files[1]))) == [
      ["51.0020000 at 12:10:02.000Z", "51.0030000 at 12:10:03.000Z", "51.0040000 at 12:10:04.000Z"],
      ["52.0000000 at 12:10:03.000Z", "52.0010000 at 12:10:04.000Z"]
    ])
  }

  @Test func telemetryOfAnExportThroughTheControllerIsCutToThePassages() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    // The rear camera is the picture; the readings come from the front clip of each set.
    let size = CGSize(width: 160, height: 120)
    var sets: [ClipSet] = []
    for set in try overlappingSets(in: recordings, start: start) {
      let rear = recordings.appendingPathComponent("\(set.timestamp)-back.mov")
      try await makeVideo(at: rear, duration: 4, size: size, fill: 90)
      var files = set.files
      files[.back] = rear
      sets.append(ClipSet(
        timestamp: set.timestamp, date: set.date, duration: 4, files: files,
        cameraDurations: [.front: 4, .back: 4], naturalSizes: [.front: size, .back: size]
      ))
    }
    let output = root.url.appendingPathComponent("cut.mp4")
    let request = ExportRequest(
      sets: sets, outputURL: output, preset: .maxQualityH264, enabledCameras: [.back],
      trimStartSeconds: 2, trimEndSeconds: 5, trimStartDate: start.addingTimeInterval(2),
      trimEndDate: start.addingTimeInterval(4),
      intervals: [
        SelectedClipInterval(clipID: "a", localStart: 2, localEnd: 4),
        SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 1)
      ],
      selectedRangeText: "cut", partialClipCount: 0,
      evidenceFiles: true, evidenceTelemetry: true, evidenceSourceRoots: [recordings], evidenceTimeZone: london
    )
    let controller = NativeExportController.forTests()
    controller.export(request: request)
    _ = await waitForTerminalExport(controller, timeout: 90)
    #expect(controller.currentJob?.phase == .completed)
    #expect(controller.currentJob?.failureReason == nil)

    let rows = text(try Data(contentsOf: EvidenceExporter.csvURL(for: output)))
      .components(separatedBy: "\r\n").dropFirst().filter { !$0.isEmpty }.map { $0.components(separatedBy: ",") }
    #expect(rows.map { "\($0[12]) \($0[14])" } == [
      "a-front.mp4 2.000", "a-front.mp4 3.000", "a-front.mp4 4.000", "b-front.mp4 0.000", "b-front.mp4 1.000"
    ])
  }

  @Test func trackBreaksAtAGapAndWhereThePositionIsLost() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let first = root.url.appendingPathComponent("a-front.mp4")
    let next = root.url.appendingPathComponent("b-front.mp4")
    let late = root.url.appendingPathComponent("c-front.mp4")
    try timedClip(latitude: 51, positions: [true, true, false, false, true]).write(to: first)
    try timedClip(latitude: 52, positions: [true, true]).write(to: next)
    try timedClip(latitude: 53, positions: [true, true]).write(to: late)
    let sets = [
      ClipSet(timestamp: "a", date: start, duration: 5, files: [.front: first]),
      ClipSet(timestamp: "b", date: start.addingTimeInterval(5), duration: 2, files: [.front: next]),
      ClipSet(timestamp: "c", date: start.addingTimeInterval(27), duration: 2, files: [.front: late])
    ]
    let output = root.url.appendingPathComponent("gap.mp4")
    try Data("video".utf8).write(to: output)
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, seconds: 29)
    let files = try writeEvidence(input, used: sets.map { ($0.files[.front]!, .front, $0.date) })

    #expect(segments(ofTrack: text(try Data(contentsOf: files[1]))) == [
      ["51.0000000 at 12:10:00.000Z", "51.0010000 at 12:10:01.000Z"],
      // The next clip follows without a gap, so the segment goes on.
      ["51.0040000 at 12:10:04.000Z", "52.0000000 at 12:10:05.000Z", "52.0010000 at 12:10:06.000Z"],
      ["53.0000000 at 12:10:27.000Z", "53.0010000 at 12:10:28.000Z"]
    ])

    // The manifest says how much is missing and where the movie skips it.
    let manifest = try json(files[2])
    let range = try #require(manifest["range"] as? [String: Any])
    #expect(range["clock_span_seconds"] as? Double == 29)
    #expect(range["footage_seconds"] as? Double == 9)
    let jumps = try #require(manifest["clock_jumps"] as? [[String: Any]])
    #expect(jumps.count == 1)
    #expect(jumps.first?["movie_seconds"] as? Double == 7)
    #expect(jumps.first?["skipped_seconds"] as? Double == 20)
    #expect(jumps.first?["next_start_local"] as? String == "2026-04-08T13:10:27.000+01:00")
    let passages = try #require(manifest["passages"] as? [[String: Any]])
    #expect(passages.map { $0["clip"] as? String } == ["a", "b", "c"])
    #expect(passages.map { $0["movie_start_seconds"] as? Double } == [0, 5, 7])
    #expect(passages.map { $0["out_seconds"] as? Double } == [5, 2, 2])
  }

  /// A trimmed selection with a recording inside a longer one, one that follows at once,
  /// a skip of exactly one second, one just over it, an overlap and a long gap.
  @Test func theManifestListsTheJumpsOfTheTimeline() throws {
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let clips: [(id: String, at: Double, length: Double)] = [
      ("long", 0, 100), ("nested", 10, 10), ("adjacent", 100, 10), ("one second", 111, 10),
      ("just over", 122.125, 10), ("overlapping", 130, 10), ("late", 200, 20)
    ]
    let sets = clips.map {
      ClipSet(timestamp: $0.id, date: start.addingTimeInterval($0.at), duration: $0.length, files: [:])
    }
    // The last 10 seconds of the first recording to the first 10 of the last one.
    let selected = TimelineCoverageMap(sets: sets).selectedIntervals(startSeconds: 90, endSeconds: 160)
    let resolved = ResolvedClipInterval.resolve(selected, sets: sets)
    let passages = EvidencePassage.list(resolved)
    #expect(passages.map(\.movieStart) == [0, 10, 20, 30, 40, 50, 60])

    let jumps = EvidencePassage.clockJumps(passages)
    #expect(jumps.map(\.timelineSeconds) == [40, 60])
    #expect(jumps.map(\.skippedSeconds) == [1.125, 60])
    // The timeline counts from its own start, 90 seconds before the movie's.
    #expect(ClockJump.all(in: resolved) == jumps.map {
      ClockJump(
        timelineSeconds: $0.timelineSeconds + 90, skippedSeconds: $0.skippedSeconds,
        lastCoveredDate: $0.lastCoveredDate, nextStartDate: $0.nextStartDate
      )
    })

    let manifest = text(try EvidenceManifest.data(manifestInput(passages: passages)))
    #expect(manifest.contains("""

        "clock_jumps" : [
          {
            "last_covered_local" : "2026-04-08T13:12:01.000+01:00",
            "last_covered_utc" : "2026-04-08T12:12:01.000Z",
            "movie_seconds" : 40,
            "next_start_local" : "2026-04-08T13:12:02.125+01:00",
            "next_start_utc" : "2026-04-08T12:12:02.125Z",
            "skipped_seconds" : 1.125
          },
          {
            "last_covered_local" : "2026-04-08T13:12:20.000+01:00",
            "last_covered_utc" : "2026-04-08T12:12:20.000Z",
            "movie_seconds" : 60,
            "next_start_local" : "2026-04-08T13:13:20.000+01:00",
            "next_start_utc" : "2026-04-08T12:13:20.000Z",
            "skipped_seconds" : 60
          }
        ],

      """), "\(manifest)")
  }

  @Test func theExportLogAndTheManifestPlaceAJumpAlike() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let size = CGSize(width: 160, height: 120)
    var sets: [ClipSet] = []
    for (id, offset) in [("a", 0.0), ("b", 20.0)] {
      let clip = recordings.appendingPathComponent("\(id)-front.mov")
      try await makeVideo(at: clip, duration: 2, size: size, fill: 90)
      sets.append(ClipSet(
        timestamp: id, date: start.addingTimeInterval(offset), duration: 2, files: [.front: clip],
        cameraDurations: [.front: 2], naturalSizes: [.front: size]
      ))
    }
    let output = root.url.appendingPathComponent("jump.mp4")
    let controller = NativeExportController.forTests()
    controller.export(request: ExportRequest(
      sets: sets, outputURL: output, preset: .maxQualityH264, enabledCameras: [.front],
      trimStartSeconds: 1, trimEndSeconds: 3, trimStartDate: start.addingTimeInterval(1),
      trimEndDate: start.addingTimeInterval(21),
      intervals: [
        SelectedClipInterval(clipID: "a", localStart: 1, localEnd: 2, timelineStart: 1),
        SelectedClipInterval(clipID: "b", localStart: 0, localEnd: 1, timelineStart: 2)
      ],
      selectedRangeText: "jump", partialClipCount: 0,
      evidenceFiles: true, evidenceSourceRoots: [recordings], evidenceTimeZone: london
    ))
    _ = await waitForTerminalExport(controller, timeout: 90)
    #expect(controller.currentJob?.phase == .completed)

    // One second into the movie, two into the timeline.
    let jumps = try #require(try json(EvidenceExporter.manifestURL(for: output))["clock_jumps"] as? [[String: Any]])
    #expect(jumps.map { $0["movie_seconds"] as? Double } == [1])
    #expect(jumps.map { $0["skipped_seconds"] as? Double } == [18])
    #expect(controller.log.components(separatedBy: "Clock jump at ").count == 2)
    #expect(controller.log.contains("Clock jump at 00:00:01 in the video."))
    #expect(controller.log.contains("\"movie_seconds\":\"1.000\""))
    #expect(controller.log.contains("\"skipped_seconds\":\"18.000\""))
  }

  @Test func onlyCamerasInTheMovieAreHashedAndTheOthersAreNamed() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let recorded: [Camera] = [.front, .back, .left_repeater, .right_repeater, .left_pillar, .right_pillar]
    var clips: [Camera: URL] = [:]
    for camera in recorded {
      let clip = root.url.appendingPathComponent("t-\(camera.rawValue).mp4")
      try Data(camera.rawValue.utf8).write(to: clip)
      clips[camera] = clip
    }
    let output = root.url.appendingPathComponent("six.mp4")
    try Data("video".utf8).write(to: output)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: clips)]
    var input = evidenceInput(
      output: output, sets: sets, cameras: recorded.filter { $0 != .back }, root: root.url, start: start, telemetryFiles: false
    )
    input.layoutCameras = [.front, .back, .right_repeater, .left_pillar, .right_pillar]

    let prepared = try EvidenceExporter.prepare(input)
    let shown: [Camera] = [.front, .left_pillar, .right_pillar, .right_repeater]
    #expect(Set(prepared.sources.keys) == Set(shown.compactMap { clips[$0]?.path }))

    let usage = EvidenceSourceUsage()
    for camera in shown { usage.record(url: try #require(clips[camera]), camera: camera, clipStart: start) }
    let written = try EvidenceExporter.write(input, prepared: prepared, usage: usage)
    let manifest = try json(try #require(written.last))
    #expect(manifest["cameras_in_movie"] as? [String] == ["front", "left_pillar", "right_pillar", "right_repeater"])
    #expect(manifest["cameras_left_out_by_layout"] as? [String] == ["left_repeater"])
    #expect(manifest["cameras_switched_off"] as? [String] == ["back"])
    #expect((manifest["telemetry"] as? [String: Any])?["files"] as? String == "left_out_by_choice")
  }

  // MARK: Unreadable clips, progress and late changes

  @Test func anUnreadableClipIsListedAndDoesNotCostTheOthersTheirHashes() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let good = root.url.appendingPathComponent("t-front.mp4")
    try Data("abc".utf8).write(to: good)
    let bad = root.url.appendingPathComponent("t-back.mp4") // not there, like a clip a failing stick cannot give
    let output = root.url.appendingPathComponent("out.mp4")
    try Data("video".utf8).write(to: output)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: good, .back: bad])]
    let input = evidenceInput(output: output, sets: sets, cameras: [.front, .back], root: root.url, start: start)

    let prepared = try EvidenceExporter.prepare(input)
    #expect(prepared.unreadableNames == ["t-back.mp4"])
    let written = try writeEvidence(input, used: [(good, .front, start), (bad, .back, start)])
    let manifest = try json(try #require(written.last))
    let sources = try #require(manifest["source_clips"] as? [[String: Any]])
    #expect(sources.map { $0["path"] as? String } == ["t-front.mp4"])
    let unreadable = try #require(manifest["unreadable_clips"] as? [[String: Any]])
    #expect(unreadable.count == 1)
    #expect(unreadable.first?["path"] as? String == "t-back.mp4")
    #expect(unreadable.first?["camera"] as? String == "back")
    #expect((unreadable.first?["reason"] as? String)?.isEmpty == false)
    #expect(unreadable.first?["sha256"] == nil)
  }

  @Test func progressAdvancesWhileTheSourceClipsAreReadAgain() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let output = root.url.appendingPathComponent("out.mp4")
    try Data(repeating: 1, count: 100).write(to: output)
    let sets = try (0..<3).map { index -> ClipSet in
      let clip = root.url.appendingPathComponent("\(index)-front.mp4")
      try Data(repeating: UInt8(index), count: 300).write(to: clip)
      return ClipSet(timestamp: "\(index)", date: start.addingTimeInterval(Double(index)), duration: 1, files: [.front: clip])
    }
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, telemetryFiles: false)
    let usage = EvidenceSourceUsage()
    for set in sets { usage.record(url: try #require(set.files[.front]), camera: .front, clipStart: set.date) }
    let prepared = try EvidenceExporter.prepare(input)

    var beforeCheck: [Double] = []
    var duringCheck: [Double] = []
    var isChecking = false
    _ = try EvidenceExporter.write(
      input, prepared: prepared, usage: usage,
      progress: { if isChecking { duringCheck.append($0) } else { beforeCheck.append($0) } },
      onCheckingSources: { isChecking = true }
    )
    // The movie is a tenth of the bytes, each clip three tenths.
    #expect(beforeCheck.map { ($0 * 100).rounded() } == [10])
    #expect(duringCheck.map { ($0 * 100).rounded() } == [40, 70, 99, 100])
  }

  @Test func aMovieThatIsMovedOrReplacedGetsNoManifest() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = root.url.appendingPathComponent("a-front.mp4")
    try Data("source".utf8).write(to: clip)
    let output = root.url.appendingPathComponent("out.mp4")
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, telemetryFiles: false)
    let usage = EvidenceSourceUsage()
    usage.record(url: clip, camera: .front, clipStart: start)
    let prepared = try EvidenceExporter.prepare(input)

    let changes: [() throws -> Void] = [
      { try FileManager.default.moveItem(at: output, to: root.url.appendingPathComponent("elsewhere.mp4")) },
      { try Data("video".utf8).write(to: output, options: .atomic) } // same bytes, another file
    ]
    for change in changes {
      try Data("video".utf8).write(to: output)
      #expect(throws: EvidenceError.movieChanged(file: "out.mp4")) {
        try EvidenceExporter.write(input, prepared: prepared, usage: usage, onCheckingSources: { try? change() })
      }
      #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: output).path))
      #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path).allSatisfy { !$0.hasPrefix(ExportLeftovers.folderPrefix) })
    }

    // A new date on the same file and bytes is not a change.
    let written = try EvidenceExporter.write(input, prepared: prepared, usage: usage, onCheckingSources: {
      try? FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: output.path)
    })
    #expect(written == [EvidenceExporter.manifestURL(for: output)])
  }

  @Test func aManifestThatIsNotWhatWasWrittenIsNotPublished() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let clip = root.url.appendingPathComponent("a-front.mp4")
    try Data("source".utf8).write(to: clip)
    let output = root.url.appendingPathComponent("out.mp4")
    try Data("video".utf8).write(to: output)
    let sets = [ClipSet(timestamp: "t", date: start, duration: 5, files: [.front: clip])]
    let input = evidenceInput(output: output, sets: sets, cameras: [.front], root: root.url, start: start, telemetryFiles: false)
    let usage = EvidenceSourceUsage()
    usage.record(url: clip, camera: .front, clipStart: start)
    let prepared = try EvidenceExporter.prepare(input)

    // The staged manifest is cut short, as a drive that loses its last write would leave it.
    var cut = false
    do {
      _ = try EvidenceExporter.write(input, prepared: prepared, usage: usage, onCheckingSources: {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.url.path)) ?? []
        for name in names where name.hasPrefix(ExportLeftovers.folderPrefix) {
          cut = truncate(root.url.appendingPathComponent("\(name)/out.mp4.manifest.json").path, 10) == 0
        }
      })
      Issue.record("expected the damaged manifest to be noticed")
    } catch let error as EvidenceError {
      guard case .writeFailed(let file, _) = error else { throw error }
      #expect(file == "out.mp4.manifest.json")
    }
    #expect(cut)
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: output).path))
  }

  // MARK: What the export sheet and the quit prompt say

  private func snapshot(output: URL, phase: ExportJobPhase, isTerminal: Bool) -> ExportJobSnapshot {
    let start = Date(timeIntervalSince1970: 1_775_650_200)
    let request = ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: start, trimEndDate: start.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0, evidenceFiles: true
    )
    return ExportJobSnapshot(
      id: UUID(), request: request, phase: phase, progress: 0.9, phaseLabel: "Checking source clips", startedAt: start,
      finishedAt: nil, outputURL: output, logFileURL: URL(fileURLWithPath: "/tmp/log.txt"),
      failureReason: nil, completedParts: 1, totalParts: 1, completedDuration: 10,
      totalDuration: 10, isTerminal: isTerminal, canRevealOutput: isTerminal
    )
  }

  @Test func stopTextsFollowWhatAStopWouldKeep() {
    var job = snapshot(output: URL(fileURLWithPath: "/tmp/never.mp4"), phase: .renderingParts, isTerminal: false)
    #expect(job.presentation.detail.contains("as a partial video"))
    #expect(job.presentation.detail.contains("No evidence files are written if you stop."))
    job.evidenceUnreadableClips = ["a.mp4", "b.mp4", "c.mp4", "d.mp4"]
    #expect(job.presentation.detail.contains("no hash for: a.mp4, b.mp4, c.mp4 and 1 more."))

    job.phase = .finishing
    job.movieIsComplete = true
    #expect(job.presentation.detail.contains("The video is complete. Stopping now leaves it without evidence files."))
    #expect(!job.presentation.detail.contains("partial"))

    let rendering = ExportQuitPrompt.make(phaseLabel: "Rendering timeline", progressPercent: 40, writesEvidence: true)
    #expect(rendering.message.contains("as a partial video"))
    #expect(rendering.message.contains("No evidence files are written if you stop."))
    let evidence = ExportQuitPrompt.make(
      phaseLabel: "Checking source clips", progressPercent: 95, writesEvidence: true, movieIsComplete: true
    )
    #expect(evidence.message.contains("Stopping now leaves it without evidence files."))
    #expect(!evidence.message.contains("partial"))
  }

  @Test func aResultWithoutItsMovieIsNotAFinishedExport() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let movie = root.url.appendingPathComponent("movie.mp4")
    let manifest = EvidenceExporter.manifestURL(for: movie)
    try Data("movie".utf8).write(to: movie)
    try Data("manifest".utf8).write(to: manifest)
    var job = snapshot(output: movie, phase: .completed, isTerminal: true)
    job.evidenceFileURLs = [manifest]
    #expect(job.presentation(placement: .chosenDestination, transfer: nil).title == "Export Complete")

    try FileManager.default.removeItem(at: movie)
    for placement in [ExportResultPlacement.chosenDestination, .temporaryStorage] {
      let view = job.presentation(placement: placement, transfer: nil)
      #expect(view.title == "Video Not Found")
      #expect(view.detail.contains("Only these files are left: movie.mp4.manifest.json"))
    }
  }
}
