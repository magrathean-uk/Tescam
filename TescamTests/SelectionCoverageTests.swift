import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// The count of incomplete spans, from the clips and the selection to the words on screen.
@MainActor
struct SelectionCoverageTests {
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  /// Three minutes in a row; the back camera did not record the second one.
  private func clips() -> [ClipSet] {
    (0..<3).map { minute in
      let cameras = Camera.hw3ClassicOrder.filter { minute != 1 || $0 != .back }
      return ClipSet(
        timestamp: "minute-\(minute)", date: start.addingTimeInterval(Double(minute) * 60), duration: 60,
        files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\(minute)-\($0.rawValue).mp4")) }),
        cameraDurations: Dictionary(uniqueKeysWithValues: cameras.map { ($0, 60.0) }),
        naturalSizes: Dictionary(uniqueKeysWithValues: cameras.map { ($0, CGSize(width: 1280, height: 960)) })
      )
    }
  }

  private func state() -> AppState {
    let state = AppState()
    state.clipSets = clips()
    state.camerasDetected = Camera.hw3ClassicOrder
    state.selectedExportCameras = Set(Camera.hw3ClassicOrder)
    state.rebuildTimelineForTesting()
    return state
  }

  private func planWarnings(of state: AppState) throws -> [String] {
    let request = try #require(state.prepareExport(previewOnly: false))
    state.exporter.releaseSourceAccess(for: request)
    return ExportPreflight().summary(for: try ExportPlan(request: request)).warnings.map(\.message)
  }

  @Test func theCountFollowsTheSelectionAndTheCameras() throws {
    let state = state()
    #expect(state.partialSelectedSetCount == 1)
    #expect(state.coverageReport.items.map(\.text) == ["1 span is missing a camera"])
    let warnings = try planWarnings(of: state)
    #expect(warnings.contains { $0.hasPrefix("1 selected clip span(s) are missing") })
    #expect(warnings.contains("Back camera has no clip: black from 1:00.0 to 2:00.0."))

    // The first minute alone is complete.
    #expect(state.applyTrimEdit(startSeconds: 0, endSeconds: 60))
    #expect(state.partialSelectedSetCount == 0)
    #expect(state.coverageReport.items.map(\.text) == ["Every camera recorded the whole selection"])

    // A camera that is left out by choice is not missing.
    #expect(state.applyTrimEdit(startSeconds: 0, endSeconds: 180))
    state.toggleExportCamera(.back, isEnabled: false)
    #expect(state.partialSelectedSetCount == 0)
    #expect(state.coverageReport.items.map(\.text) == ["1 camera left out of the export"])
  }

  @Test func aCameraThatMissesTheWholeSelectionIsMissingToo() throws {
    let state = state()
    #expect(state.applyTrimEdit(startSeconds: 60, endSeconds: 120))
    #expect(state.partialSelectedSetCount == 1)
    #expect(state.coverageReport.warningLine == "1 span is missing a camera")
    #expect(try planWarnings(of: state).contains("Back camera has no clip: black from 0:00.0 to 1:00.0."))
  }

  @Test func theDemoHasNoFilesAndMissesNoCamera() {
    let state = AppState()
    state.loadDemoTimeline()
    #expect(state.partialSelectedSetCount == 0)
  }

  @Test func theHealthSummaryCountsIncompleteMinutesAndNamesTheirCameras() {
    let summary = TelemetryProcessor.buildHealthSummary(from: clips(), layoutProfile: .hw3FourCam)
    #expect(summary.partialSetCount == 1)
    #expect(summary.missingCameraCounts == [.back: 1])
    let complete = TelemetryProcessor.buildHealthSummary(from: [clips()[0]], layoutProfile: .hw3FourCam)
    #expect(complete.partialSetCount == 0)
    #expect(complete.missingCameraCounts.isEmpty)
  }
}
