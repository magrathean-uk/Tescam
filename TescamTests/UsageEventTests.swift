import Foundation
import MagratheanStats
import Synchronization
import Testing
@testable import Tescam

@MainActor
struct UsageEventTests {
  /// The recordings are a minute each, the last one shorter, and last as long as the export.
  private func request(
    recorded: [Camera], enabled: Set<Camera>, preset: ExportPreset = .maxQualityHEVC, seconds: Double = 60,
    overlay: Bool = false, evidenceFiles: Bool = false
  ) -> ExportRequest {
    let start = Date(timeIntervalSince1970: 0)
    let sets = stride(from: 0, to: seconds, by: 60).map { offset in
      let duration = min(60, seconds - offset)
      return ClipSet(
        timestamp: "sample-\(Int(offset))", date: start.addingTimeInterval(offset), duration: duration,
        files: Dictionary(uniqueKeysWithValues: recorded.map {
          ($0, URL(fileURLWithPath: "/tmp/\(Int(offset))-\($0.rawValue).mp4"))
        }),
        cameraDurations: Dictionary(uniqueKeysWithValues: recorded.map { ($0, duration) }),
        naturalSizes: Dictionary(uniqueKeysWithValues: recorded.map { ($0, CGSize(width: 1280, height: 960)) })
      )
    }
    return ExportRequest(
      sets: sets, outputURL: URL(fileURLWithPath: "/tmp/usage.mp4"), preset: preset,
      enabledCameras: enabled, overlayOptions: ExportOverlayOptions(telemetryHUD: overlay),
      trimStartSeconds: 0, trimEndSeconds: seconds, trimStartDate: start,
      trimEndDate: start.addingTimeInterval(seconds), selectedRangeText: "sample", partialClipCount: 0, evidenceFiles: evidenceFiles
    )
  }

  @Test func theCameraCountIsWhatTheMovieShowsNotTheSizeOfItsGrid() {
    #expect(TescamTelemetry.cameraCount(in: request(recorded: Camera.hw3ClassicOrder, enabled: [.front, .back])) == 2)
    let five: [Camera] = [.front, .back, .left_repeater, .right_repeater, .left_pillar]
    #expect(TescamTelemetry.cameraCount(in: request(recorded: five, enabled: Set(five))) == 5)
    #expect(TescamTelemetry.cameraCount(in: request(recorded: [.front], enabled: Set(Camera.allCases))) == 1)
  }

  @Test func anExportWithoutEvidenceFilesSaysOffHoweverItEnded() {
    for evidence in TescamTelemetry.EvidenceResult.allCases {
      let data = TescamTelemetry.exportData(request(recorded: [.front], enabled: [.front]), ok: false, evidence: evidence)
      #expect(data["evidence"].map(Self.text) == "off")
    }
  }

  /// The usage package drops a value it does not accept without a word, so every value goes through the package here.
  /// The expected values are written out: taken from the event itself, a missing or swapped one would go unseen.
  @Test func everyValueOfAnExportReachesTheServer() async throws {
    let clips: [(seconds: Double, name: String)] = [
      (59.5, "<1m"), (60, "1-5m"), (299.5, "1-5m"), (300, "5-15m"), (899.5, "5-15m"), (900, ">15m"),
    ]
    var recorded: [[String: UsageValue]] = []
    var expected: [[String: String]] = []
    for (preset, codec) in [(ExportPreset.maxQualityH264, "h264"), (.maxQualityHEVC, "hevc")] {
      for (overlay, overlayText) in [(false, "false"), (true, "true")] {
        for (ok, result) in [(true, "ok"), (false, "failed")] {
          for clip in clips {
            let request = request(
              recorded: [.front, .back], enabled: [.front, .back], preset: preset, seconds: clip.seconds, overlay: overlay)
            recorded.append(TescamTelemetry.exportData(request, ok: ok, evidence: .off))
            expected.append([
              "cameras": "2", "overlay": overlayText, "result": result, "evidence": "off", "codec": codec, "clip": clip.name,
            ])
          }
        }
      }
    }
    try await expectSent(recorded, as: expected)

    // A local reporter accepts at most 50 events a day. Start a fresh batch.
    recorded.removeAll()
    expected.removeAll()
    for count in 0...Camera.allCases.count {
      let cameras = Array(Camera.allCases.prefix(count))
      recorded.append(TescamTelemetry.exportData(request(recorded: cameras, enabled: Set(cameras)), ok: true, evidence: .off))
      expected.append(["cameras": String(count), "overlay": "false", "result": "ok", "evidence": "off", "codec": "hevc", "clip": "1-5m"])
    }
    for (evidence, evidenceText) in [
      (TescamTelemetry.EvidenceResult.off, "off"), (.ok, "ok"), (.cancelled, "cancelled"), (.failed, "failed"),
    ] {
      for (ok, result) in [(true, "ok"), (false, "failed")] {
        recorded.append(
          TescamTelemetry.exportData(
            request(recorded: [.front], enabled: [.front], evidenceFiles: true), ok: ok, evidence: evidence))
        expected.append([
          "cameras": "1", "overlay": "false", "result": result, "evidence": evidenceText, "codec": "hevc", "clip": "1-5m",
        ])
      }
    }
    try await expectSent(recorded, as: expected)

    let errors = try await sentPayloads { reporter, day in
      reporter.count(.error, TescamTelemetry.exportFailed, now: day)
    }
    #expect(errors.map(\.name) == ["error"])
    #expect(errors.first?.data == ["type": "export_failed", "times": "1"])
  }

  /// A reporter sends at most 50 events a day, so no more than that fit in one call.
  private func expectSent(_ recorded: [[String: UsageValue]], as expected: [[String: String]]) async throws {
    let sent = try await sentPayloads { reporter, day in
      for data in recorded { reporter.event("export", data, now: day) }
    }
    #expect(sent.map(\.name) == expected.map { _ in "export" })
    #expect(sent.map(\.data) == expected)
  }

  private struct Payload: Sendable {
    var name: String
    var data: [String: String]
  }

  private nonisolated static func text(_ value: UsageValue) -> String {
    switch value {
    case .string(let text): text
    case .int(let number): String(number)
    case .bool(let flag): String(flag)
    }
  }

  /// Records into a reporter of its own and returns what it would send two days later. Nothing uses the network.
  private func sentPayloads(_ record: (UsageReporter, Date) -> Void) async throws -> [Payload] {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let bodies = Mutex<[Data]>([])
    let day = Date(timeIntervalSince1970: 1_800_000_000)
    let reporter = UsageReporter(
      configuration: .init(app: "tescam", appName: "Tescam", websiteID: "test", appVersion: "1.0", directory: folder),
      send: { request in
        bodies.withLock { $0.append(request.httpBody ?? Data()) }
        let url = try #require(request.url)
        return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
      },
      pause: { _ in })
    record(reporter, day)
    await reporter.sendDue(now: day.addingTimeInterval(2 * 86_400), allowed: true)
    return try bodies.withLock { $0 }.map { body in
      let document = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
      let payload = try #require(document["payload"] as? [String: Any])
      let data = try #require(payload["data"] as? [String: Any])
      return Payload(
        name: try #require(payload["name"] as? String),
        data: data.mapValues { value in
          if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return String(number.boolValue) }
          return String(describing: value)
        })
    }
  }
}
