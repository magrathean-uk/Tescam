import Foundation
import Testing
import TescamTelemetry
@testable import Tescam

/// Telemetry of clips without an index: where its readings land in the evidence
/// files, and that a clip which could not be read to its end is named.
@MainActor
struct IncompleteTelemetryTests {
  private let start = Date(timeIntervalSince1970: 1_775_650_200)
  private let size = CGSize(width: 160, height: 120)

  private func mediaData(_ units: [Data]) -> Data {
    func be(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
    let payload = units.reduce(into: Data()) { $0 += be($1.count) + $1 }
    return be(8 + payload.count) + Data("mdat".utf8) + payload
  }

  private let picture = Data([0x41, 0x9A, 0x9A, 0x9A, 0x9A, 0x9A])

  private func reading(speed: Float, latitude: Double) -> Data {
    var sei = SeiMetadata()
    sei.vehicleSpeedMps = speed
    sei.latitudeDeg = latitude
    sei.longitudeDeg = -0.12
    return makeTeslaSeiNal(metadata: sei)
  }

  private func telemetry(inManifestAt url: URL) throws -> [String: Any] {
    let manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    return try #require(manifest["telemetry"] as? [String: Any])
  }

  // MARK: Pictures without a reading

  /// Forty pictures without an index, with readings on pictures 0 and 37. The second belongs to 1.027 s, so a
  /// selection of the first second must not hold it and one that starts there must.
  @Test func aGapInTheReadingsKeepsTheTimesOfTheEvidenceFiles() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("gap-front.mp4")
    try mediaData((0..<40).flatMap { index -> [Data] in
      switch index {
      case 0: return [reading(speed: 10, latitude: 51.5), picture]
      case 37: return [reading(speed: 20, latitude: 51.6), picture]
      default: return [picture]
      }
    }).write(to: clip)
    let set = ClipSet(timestamp: "t", date: start, duration: 2, files: [.front: clip])

    func write(_ name: String, from: Double, to: Double) throws -> (rows: [[String]], gpx: String, telemetry: [String: Any]) {
      let output = root.url.appendingPathComponent(name)
      try Data("video".utf8).write(to: output)
      let input = EvidenceExportInput(
        outputURL: output, sets: [set], cameras: [.front], sourceRoots: [root.url],
        trimStartDate: start.addingTimeInterval(from), trimEndDate: start.addingTimeInterval(to),
        trimStartSeconds: from, trimEndSeconds: to, rangeText: "range", layout: "auto", useSixCam: false,
        canvasWidth: 640, canvasHeight: 480, preset: "maxQualityHEVC", presetName: "Evidence HEVC",
        codec: "hevc", overlays: ExportOverlayOptions(), includeTelemetryFiles: true, timeZone: .gmt
      )
      let usage = EvidenceSourceUsage()
      usage.record(url: clip, camera: .front, clipStart: start)
      _ = try EvidenceExporter.write(input, prepared: try EvidenceExporter.prepare(input), usage: usage)
      let csv = try String(contentsOf: EvidenceExporter.csvURL(for: output), encoding: .utf8)
      return (
        csv.components(separatedBy: "\r\n").dropFirst().filter { !$0.isEmpty }.map { $0.components(separatedBy: ",") },
        try String(contentsOf: EvidenceExporter.gpxURL(for: output), encoding: .utf8),
        try telemetry(inManifestAt: EvidenceExporter.manifestURL(for: output))
      )
    }
    func column(_ name: String) throws -> Int { try #require(TelemetryCSVWriter.header.firstIndex(of: name)) }
    let clipSeconds = try column("clip_seconds")
    let movieSeconds = try column("movie_seconds")
    let estimated = try column("time_estimated")

    let whole = try write("whole.mp4", from: 0, to: 2)
    #expect(whole.rows.map { $0[clipSeconds] } == ["0.000", "1.027"])
    #expect(whole.rows.map { $0[movieSeconds] } == ["0.000", "1.027"])
    #expect(whole.rows.map { $0[estimated] } == ["1", "1"])
    #expect(whole.gpx.contains("<time>\(EvidenceFormat.iso8601(start.addingTimeInterval(37 / 36.027), fractional: true))</time>"))
    #expect(whole.telemetry["timing"] as? String == "estimated")
    #expect((whole.telemetry["incomplete_clips"] as? [[String: Any]])?.isEmpty == true)

    let first = try write("first.mp4", from: 0, to: 1)
    #expect(first.rows.map { $0[clipSeconds] } == ["0.000"])
    #expect(first.gpx.contains("lat=\"51.5000000\"") && !first.gpx.contains("lat=\"51.6000000\""))

    let second = try write("second.mp4", from: 1, to: 2)
    #expect(second.rows.map { $0[clipSeconds] } == ["1.027"])
    #expect(second.rows.map { $0[movieSeconds] } == ["0.027"])
    #expect(second.gpx.contains("lat=\"51.6000000\"") && !second.gpx.contains("lat=\"51.5000000\""))
  }

  // MARK: Readings that stop early

  @Test func incompleteTelemetryWithoutReadingsHasStoppedBeforeEveryMoment() {
    let frame = TelemetryFrame(timestampMs: 2_000, sei: SeiMetadata())
    for seconds in [0.5, 1, 1.01, 30] {
      #expect(TelemetryTimeline(frames: [], isComplete: false).stopped(before: seconds))
      #expect(!TelemetryTimeline(frames: [], isComplete: true).stopped(before: seconds))
    }
    // With readings, the last of them counts for a second.
    #expect(!TelemetryTimeline(frames: [frame], isComplete: false).stopped(before: 3))
    #expect(TelemetryTimeline(frames: [frame], isComplete: false).stopped(before: 3.01))
    #expect(!TelemetryTimeline(frames: [frame], isComplete: true).stopped(before: 30))
  }

  /// The front clip gives the telemetry and the back clip the picture. A unit of the front clip claims more than
  /// the file holds, so no reading is found and nobody can say that there was none.
  @Test(arguments: [0.5, 1, 1.01], [true, false])
  func aShortExportNamesTelemetryThatCouldNotBeRead(seconds: Double, isDamaged: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let recordings = root.url.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let front = recordings.appendingPathComponent("t-front.mp4")
    var bytes = mediaData([picture, picture])
    if isDamaged { bytes.replaceSubrange(8..<12, with: [0x7F, 0xFF, 0xFF, 0xFF]) }
    try bytes.write(to: front)
    let back = recordings.appendingPathComponent("t-back.mov")
    try await makeVideo(at: back, duration: 2, size: size, fill: 90)
    let set = ClipSet(
      timestamp: "t", date: start, duration: 2, files: [.front: front, .back: back],
      cameraDurations: [.back: 2], naturalSizes: [.back: size]
    )
    let output = root.url.appendingPathComponent("out.mp4")
    let controller = NativeExportController.forTests()

    controller.export(request: ExportRequest(
      sets: [set], outputURL: output, preset: .maxQualityH264, enabledCameras: [.back],
      trimStartSeconds: 0, trimEndSeconds: seconds, trimStartDate: start, trimEndDate: start.addingTimeInterval(seconds),
      selectedRangeText: "evidence", partialClipCount: 0,
      evidenceFiles: true, evidenceTelemetry: true, evidenceSourceRoots: [recordings]
    ))
    #expect(await waitForTerminalExport(controller, timeout: 90))

    #expect(controller.currentJob?.phase == .completed)
    let section = try telemetry(inManifestAt: EvidenceExporter.manifestURL(for: output))
    let clips = try #require(section["incomplete_clips"] as? [[String: Any]])
    #expect(clips.map { $0["path"] as? String } == (isDamaged ? ["t-front.mp4"] : []))
    #expect(clips.map { $0["reason"] as? String } == (isDamaged ? ["ended_early"] : []))
    #expect(controller.log.contains("The telemetry of t-front.mp4 stops early") == isDamaged)
  }
}
