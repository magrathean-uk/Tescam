import Foundation
import MagratheanStats
import Synchronization
import Testing
@testable import Tescam

@MainActor
struct UsageEventTests {
  private func request(
    recorded: [Camera], enabled: Set<Camera>, preset: ExportPreset = .maxQualityHEVC, seconds: Double = 60,
    evidenceFiles: Bool = false
  ) -> ExportRequest {
    let start = Date(timeIntervalSince1970: 0)
    let set = ClipSet(
      timestamp: "sample", date: start, duration: 60,
      files: Dictionary(uniqueKeysWithValues: recorded.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) }),
      cameraDurations: [:], naturalSizes: [:]
    )
    return ExportRequest(
      sets: [set], outputURL: URL(fileURLWithPath: "/tmp/usage.mp4"), preset: preset,
      enabledCameras: enabled, trimStartSeconds: 0, trimEndSeconds: seconds, trimStartDate: start,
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
  @Test func everyValueOfAnExportReachesTheServer() async throws {
    var events: [[String: UsageValue]] = []
    for preset in [ExportPreset.maxQualityH264, .maxQualityHEVC] {
      for seconds in [30.0, 60, 300, 900] {
        for ok in [true, false] {
          events.append(
            TescamTelemetry.exportData(request(recorded: [.front], enabled: [.front], preset: preset, seconds: seconds), ok: ok, evidence: .off))
        }
      }
    }
    for count in 0...Camera.allCases.count {
      let cameras = Array(Camera.allCases.prefix(count))
      events.append(TescamTelemetry.exportData(request(recorded: cameras, enabled: Set(cameras)), ok: true, evidence: .off))
    }
    for evidence in TescamTelemetry.EvidenceResult.allCases {
      for ok in [true, false] {
        events.append(
          TescamTelemetry.exportData(
            request(recorded: [.front], enabled: [.front], evidenceFiles: true), ok: ok, evidence: evidence))
      }
    }
    #expect(Set(events.compactMap { $0["clip"].map(Self.text) }) == ["<1m", "1-5m", "5-15m", ">15m"])
    #expect(Set(events.compactMap { $0["evidence"].map(Self.text) }) == ["off", "ok", "cancelled", "failed"])
    #expect(events.allSatisfy { $0["evidence"] != nil })

    let recorded = events
    let sent = try await sentPayloads { reporter, day in
      for data in recorded { reporter.event("export", data, now: day) }
    }
    #expect(sent.map(\.name) == recorded.map { _ in "export" })
    #expect(sent.map(\.data) == recorded.map { $0.mapValues(Self.text) })

    let errors = try await sentPayloads { reporter, day in
      reporter.count(.error, TescamTelemetry.exportFailed, now: day)
    }
    #expect(errors.map(\.name) == ["error"])
    #expect(errors.first?.data == ["type": "export_failed", "times": "1"])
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
