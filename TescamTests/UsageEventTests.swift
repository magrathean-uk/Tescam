import Foundation
import Testing
@testable import Tescam

@MainActor
struct UsageEventTests {
  private func request(recorded: [Camera], enabled: Set<Camera>) -> ExportRequest {
    let start = Date(timeIntervalSince1970: 0)
    let set = ClipSet(
      timestamp: "sample", date: start, duration: 60,
      files: Dictionary(uniqueKeysWithValues: recorded.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) }),
      cameraDurations: [:], naturalSizes: [:]
    )
    return ExportRequest(
      sets: [set], outputURL: URL(fileURLWithPath: "/tmp/usage.mp4"), preset: .maxQualityHEVC,
      enabledCameras: enabled, trimStartSeconds: 0, trimEndSeconds: 60, trimStartDate: start,
      trimEndDate: start.addingTimeInterval(60), selectedRangeText: "sample", partialClipCount: 0
    )
  }

  @Test func theCameraCountIsWhatTheMovieShowsNotTheSizeOfItsGrid() {
    #expect(TescamTelemetry.cameraCount(in: request(recorded: Camera.hw3ClassicOrder, enabled: [.front, .back])) == 2)
    let five: [Camera] = [.front, .back, .left_repeater, .right_repeater, .left_pillar]
    #expect(TescamTelemetry.cameraCount(in: request(recorded: five, enabled: Set(five))) == 5)
    #expect(TescamTelemetry.cameraCount(in: request(recorded: [.front], enabled: Set(Camera.allCases))) == 1)
  }
}
