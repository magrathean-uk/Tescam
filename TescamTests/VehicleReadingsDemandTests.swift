import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// Clips are read for the vehicle readings only while an open Vehicle section is on screen.
@MainActor
struct VehicleReadingsDemandTests {
  private let base = Date(timeIntervalSince1970: 1_700_000_000)

  private func makeState(_ files: [URL], length: Double) -> AppState {
    let state = AppState()
    state.clipSets = files.enumerated().map { index, file in
      ClipSet(timestamp: "clip-\(index)", date: base.addingTimeInterval(Double(index) * length), duration: length,
              files: [.front: file])
    }
    state.rebuildTimelineForTesting()
    return state
  }

  private func twoMissingClips() -> [URL] {
    (0..<2).map { URL(fileURLWithPath: "/tmp/tescam-vehicle-demand-\($0).mp4") }
  }

  /// Nothing is being read and nothing read before is kept: a kept timeline would answer here.
  private func expectNoReadings(_ state: AppState, sourceLocation: SourceLocation = #_sourceLocation) {
    state.refreshTelemetryOverlay()
    #expect(state.telemetryReading.status == .unavailable, sourceLocation: sourceLocation)
    #expect(state.telemetryReading.source == nil, sourceLocation: sourceLocation)
    #expect(state.telemetryModel == nil, sourceLocation: sourceLocation)
  }

  private func waitForReadings(_ state: AppState) async throws {
    for _ in 0..<500 where state.telemetryReading.status == .pending {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(state.telemetryReading.status == .current)
    #expect(state.telemetryModel != nil)
  }

  @Test func aClosedPopoverStopsReadingTheClipsThatFollow() {
    let files = twoMissingClips()
    let state = makeState(files, length: 60)
    defer { state.playback.stop() }
    let popover = UUID()

    state.setVehiclePanel(popover, isOnScreen: true)
    expectNoReadings(state)
    state.showsVehicleReadings = true
    #expect(state.telemetryReading.status == .pending)
    #expect(state.telemetryReading.source?.url == files[0])

    state.setVehiclePanel(popover, isOnScreen: false)
    expectNoReadings(state)
    state.stepPlayback(by: 70)
    #expect(state.currentIndex == 1)
    expectNoReadings(state)

    // Opened again, it is as it was left and reads the clip that is loaded now.
    #expect(state.showsVehicleReadings)
    state.setVehiclePanel(UUID(), isOnScreen: true)
    #expect(state.telemetryReading.status == .pending)
    #expect(state.telemetryReading.source?.url == files[1])

    state.showsVehicleReadings = false
    expectNoReadings(state)
  }

  @Test func aResizeEndsWithReadingsWhicheverPanelChangesFirst() {
    let state = makeState(twoMissingClips(), length: 60)
    defer { state.playback.stop() }
    let inline = UUID()
    let popover = UUID()
    state.showsVehicleReadings = true
    expectNoReadings(state)
    state.setVehiclePanel(popover, isOnScreen: true)

    state.setVehiclePanel(inline, isOnScreen: true)
    state.setVehiclePanel(popover, isOnScreen: false)
    #expect(state.telemetryReading.status == .pending)

    // The other order leaves a moment without a panel: the clip is dropped and read again.
    state.setVehiclePanel(inline, isOnScreen: false)
    expectNoReadings(state)
    state.setVehiclePanel(popover, isOnScreen: true)
    #expect(state.telemetryReading.status == .pending)

    // Neither a repeated message nor one from a panel already gone changes the count.
    state.setVehiclePanel(popover, isOnScreen: true)
    state.setVehiclePanel(inline, isOnScreen: false)
    #expect(state.telemetryReading.status == .pending)
    state.setVehiclePanel(popover, isOnScreen: false)
    expectNoReadings(state)
  }

  @Test func readingsAreDroppedWithThePopoverAndReadAgainWhenItOpens() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let files = ["a.mov", "b.mov"].map { root.url.appendingPathComponent($0) }
    try await EngravedTelemetryTests().makeRecording(at: files[0], in: root.url)
    try FileManager.default.copyItem(at: files[0], to: files[1])
    let state = makeState(files, length: 2)
    defer { state.playback.stop() }
    let popover = UUID()

    state.showsVehicleReadings = true
    state.setVehiclePanel(popover, isOnScreen: true)
    try await waitForReadings(state)

    state.setVehiclePanel(popover, isOnScreen: false)
    expectNoReadings(state)
    state.stepPlayback(by: 2.5)
    #expect(state.currentIndex == 1)
    // Longer than the wait before a read, so that one started by mistake would show.
    try await Task.sleep(for: .milliseconds(600))
    expectNoReadings(state)

    state.setVehiclePanel(popover, isOnScreen: true)
    try await waitForReadings(state)
    #expect(state.telemetryReading.source?.url == files[1])
  }
}
