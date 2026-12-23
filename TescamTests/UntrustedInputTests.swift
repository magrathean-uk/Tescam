import Darwin
import Foundation
import Testing
@testable import Tescam

struct UntrustedInputTests {
  private let payload = Data(#"{"timestamp":"2026-01-02T03:04:05","city":"Sampletown","reason":"sentry"}"#.utf8)

  @Test func aNormalEventFileIsRead() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try payload.write(to: root.url.appendingPathComponent("event.json"))

    #expect(summary(of: root.url).city == "Sampletown")
    #expect(summary(of: root.url).hasRecordedTrigger)
  }

  @Test func aLinkedEventFileIsRefused() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let target = root.url.appendingPathComponent("target.json")
    let link = root.url.appendingPathComponent("event.json")
    try payload.write(to: target)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    #expect(TelemetryProcessor.readEventFile(at: target) == payload)
    #expect(TelemetryProcessor.readEventFile(at: link) == nil)
    #expect(summary(of: root.url).city.isEmpty)
    #expect(!summary(of: root.url).hasRecordedTrigger)
  }

  @Test func anEventFileAboveTheLimitIsRefused() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let limit = TelemetryProcessor.maxEventFileBytes
    let file = root.url.appendingPathComponent("event.json")

    try Data(repeating: 0x20, count: limit).write(to: file)
    #expect(TelemetryProcessor.readEventFile(at: file)?.count == limit)
    try Data(repeating: 0x20, count: limit + 1).write(to: file)
    #expect(TelemetryProcessor.readEventFile(at: file) == nil)
  }

  /// The read runs on another thread, so a helper that waits for a writer fails the test and does not hang it.
  @Test func aNamedPipeIsRefusedWithoutWaiting() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let pipe = root.url.appendingPathComponent("event.json")
    try #require(mkfifo(pipe.path, 0o600) == 0)

    let result = ReadResult()
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      result.data = TelemetryProcessor.readEventFile(at: pipe)
      finished.signal()
    }
    let returned = finished.wait(timeout: .now() + 10) == .success
    if !returned {
      // Lets a waiting reader go, so that its thread does not stay behind.
      let writer = open(pipe.path, O_RDWR | O_NONBLOCK)
      if writer >= 0 { close(writer) }
    }

    #expect(returned)
    if returned { #expect(result.data == nil) }
  }

  private func summary(of folder: URL) -> TescamEventSummary {
    TelemetryProcessor.loadEventSummary(folder: folder, fallbackDate: Date(timeIntervalSince1970: 0), clipIndex: 0)
  }
}

private final class ReadResult: @unchecked Sendable {
  var data: Data?
}
