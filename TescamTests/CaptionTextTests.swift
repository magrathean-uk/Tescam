import Testing
@testable import Tescam

struct CaptionTextTests {
  @Test func recordingClockSplitsDateAndTime() {
    let parts = RecordingClock.parts(overlayText: "2026-12-19 14:03:22")
    #expect(parts == RecordingClock.Parts(date: "2026-12-19", time: "14:03:22"))
    #expect(parts.line == "2026-12-19 14:03:22")
  }

  @Test func recordingClockHasSafeFallbacks() {
    #expect(RecordingClock.parts(overlayText: "").time == "00:00:00")
    #expect(RecordingClock.parts(overlayText: "2026-12-19").time == "00:00:00")
  }

  @Test func completeCoverageSaysSoInWords() {
    let report = CoverageReport.make(gapCount: 0, incompleteSpanCount: 0, excludedCameraCount: 0)
    #expect(report.items.map(\.severity) == [.complete])
    #expect(report.warnings.isEmpty)
    #expect(report.warningLine == nil)
  }

  @Test func incompleteSpansGapsAndExcludedCamerasAreNamedNotCoded() {
    let report = CoverageReport.make(gapCount: 2, incompleteSpanCount: 3, excludedCameraCount: 1)
    #expect(report.warnings.map(\.text) == [
      "2 gaps with no recording",
      "3 clips are missing a camera",
      "1 camera left out of the export"
    ])
    let line = report.warningLine ?? ""
    #expect(!line.contains("G2") && !line.contains("P3") && !line.contains("H1"))
  }

  @Test func duplicatesAreNotesNotWarnings() {
    let report = CoverageReport.make(
      gapCount: 0, incompleteSpanCount: 0, excludedCameraCount: 0,
      duplicateFileCount: 4, duplicateTimestampCount: 2, overlapSeconds: 420
    )
    #expect(report.items.map(\.severity) == [.note, .note, .note])
    #expect(report.warningLine == nil)
  }

  @Test func warningsAndNotesStayInADeterministicOrder() {
    let report = CoverageReport.make(gapCount: 1, incompleteSpanCount: 1, excludedCameraCount: 0, duplicateFileCount: 2)
    #expect(report.items.map(\.severity) == [.warning, .warning, .note])
  }
}
