import Testing
@testable import Tescam

struct CaptionTextTests {
  @Test func recordingClockSplitsDateAndTime() {
    let parts = RecordingClock.parts(overlayText: "2026-12-19 14:03:22", privacyMode: false)
    #expect(parts == RecordingClock.Parts(date: "2026-12-19", time: "14:03:22"))
    #expect(parts.line == "2026-12-19 14:03:22")
  }

  @Test func recordingClockHasSafeFallbacksAndHidesInPrivacyMode() {
    #expect(RecordingClock.parts(overlayText: "", privacyMode: false) == RecordingClock.Parts(date: "Loaded", time: "00:00:00"))
    #expect(RecordingClock.parts(overlayText: "2026-12-19", privacyMode: false).time == "00:00:00")
    let hidden = RecordingClock.parts(overlayText: "2026-12-19 14:03:22", privacyMode: true)
    #expect(hidden.date == "Privacy" && hidden.time == "Hidden")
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
      "3 spans are missing a camera",
      "1 camera left out of the export"
    ])
    let line = report.warningLine ?? ""
    #expect(!line.contains("G2") && !line.contains("P3") && !line.contains("H1"))
  }

  @Test func singularsAreUsedForOne() {
    let report = CoverageReport.make(
      gapCount: 1, incompleteSpanCount: 1, excludedCameraCount: 1,
      duplicateFileCount: 1, duplicateTimestampCount: 1, overlapMinuteCount: 1
    )
    #expect(report.items.map(\.text) == [
      "1 gap with no recording",
      "1 span is missing a camera",
      "1 camera left out of the export",
      "1 duplicate file ignored",
      "1 clip shares a start time",
      "1 minute recorded twice"
    ])
  }

  @Test func duplicatesAreNotesNotWarnings() {
    let report = CoverageReport.make(
      gapCount: 0, incompleteSpanCount: 0, excludedCameraCount: 0,
      duplicateFileCount: 4, duplicateTimestampCount: 2, overlapMinuteCount: 7
    )
    #expect(report.items.allSatisfy { $0.severity == .note })
    #expect(report.warningLine == nil)
    #expect(report.items.map(\.text).contains("7 minutes recorded twice"))
  }

  @Test func warningsAndNotesStayInADeterministicOrder() {
    let report = CoverageReport.make(gapCount: 1, incompleteSpanCount: 1, excludedCameraCount: 0, duplicateFileCount: 2)
    #expect(report.items.map(\.severity) == [.warning, .warning, .note])
  }
}
