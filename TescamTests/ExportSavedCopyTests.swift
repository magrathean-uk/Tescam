import Foundation
import Testing
@testable import Tescam

/// After Save to Files the temporary movie goes only when the copies are as large
/// as what was given to the picker.
@MainActor
struct ExportSavedCopyTests {
  private let originals = ["movie.mp4", "manifest.json"].map { URL(fileURLWithPath: "/own/\($0)") }
  private let copies = ["a.json", "b.mp4"].map { URL(fileURLWithPath: "/chosen/Incident/\($0)") }

  private func outcome(_ sizes: [String: Int64], copies: [URL]? = nil, originals: [URL]? = nil) -> ExportTransferOutcome {
    PlatformFileAccess.savedOutcome(
      originals: originals ?? self.originals, copies: copies ?? self.copies, size: { sizes[$0.lastPathComponent] }
    )
  }

  @Test func copiesOfTheSameSizesCountUnderAnyNameAndOrder() {
    let saved = ExportTransferOutcome.savedToFiles(count: 2, folder: "Incident")
    #expect(outcome(["movie.mp4": 10, "manifest.json": 3, "a.json": 10, "b.mp4": 3]) == saved)
    #expect(outcome(["movie.mp4": 10, "manifest.json": 3, "a.json": 3, "b.mp4": 10]) == saved)
  }

  @Test func aShortMissingOrUnreadableCopyIsNotConfirmed() {
    let unconfirmed = ExportTransferOutcome.copyNotConfirmed(folder: "Incident")
    let sizes: [String: Int64] = ["movie.mp4": 10, "manifest.json": 3, "a.json": 3, "b.mp4": 9]
    #expect(outcome(sizes) == unconfirmed)
    #expect(outcome(["movie.mp4": 10, "manifest.json": 3, "b.mp4": 10], copies: [copies[1]]) == unconfirmed)
    #expect(outcome(["movie.mp4": 10, "manifest.json": 3, "a.json": 3]) == unconfirmed)
    // An original that cannot be read cannot vouch for its copy.
    #expect(outcome(["manifest.json": 3, "a.json": 3]) == unconfirmed)
    #expect(outcome([:], copies: []) == .copyNotConfirmed(folder: nil))
    #expect(outcome([:], copies: [], originals: []) == .copyNotConfirmed(folder: nil))
  }

  private func job(_ output: URL) -> ExportJobSnapshot {
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let request = ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: date, trimEndDate: date.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0
    )
    return ExportJobSnapshot(
      id: UUID(), request: request, phase: .completed, progress: 1, phaseLabel: "Export complete", startedAt: date,
      finishedAt: date, outputURL: output, logFileURL: URL(fileURLWithPath: "/tmp/log.txt"),
      failureReason: nil, completedParts: 1, totalParts: 1,
      completedDuration: 10, totalDuration: 10, isTerminal: true, canRevealOutput: true
    )
  }

  /// Saves a movie from temporary storage, with a copy that holds `saved`, and
  /// closes the result. Reads the real files.
  private func saveAndClose(
    copyHolding saved: String, confirmedBefore: Bool = false, closesBeforeTheAnswer: Bool = false
  ) throws -> (kept: Bool, confirmed: Bool) {
    let temporary = NativeExportController.temporaryResultsFolder
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    let movie = temporary.appendingPathComponent("tescam-saved-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: movie) }
    try Data("movie".utf8).write(to: movie)
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let copy = root.url.appendingPathComponent("renamed.mp4")
    try Data(saved.utf8).write(to: copy)

    let result = job(movie)
    let state = AppState()
    state.exporter.exportHistory = [result]
    state.reopenExportResult(result)
    if confirmedBefore { state.recordExportTransfer(.savedToFiles(count: 1, folder: "Incident"), for: result.id) }
    state.exportCopyIsBeingChecked(for: result.id)
    if !closesBeforeTheAnswer {
      state.recordExportTransfer(PlatformFileAccess.savedOutcome(originals: [movie], copies: [copy]), for: result.id)
    }
    let confirmed = state.confirmedExportCopies[result.id] != nil
    state.dismissExportStatus()
    return (FileManager.default.fileExists(atPath: movie.path), confirmed)
  }

  @Test func theMovieStaysAfterAnUnconfirmedCopyAndGoesAfterAConfirmedOne() throws {
    let short = try saveAndClose(copyHolding: "mov")
    #expect(short.kept && !short.confirmed)
    let whole = try saveAndClose(copyHolding: "movie")
    #expect(!whole.kept && whole.confirmed)
  }

  @Test func aLaterShortCopyWithdrawsTheEarlierConfirmation() throws {
    // It may have been written over the whole one.
    let result = try saveAndClose(copyHolding: "mov", confirmedBefore: true)
    #expect(result.kept && !result.confirmed)
  }

  @Test func closingWhileANewCopyIsCheckedKeepsTheMovie() throws {
    let result = try saveAndClose(copyHolding: "mov", confirmedBefore: true, closesBeforeTheAnswer: true)
    #expect(result.kept && !result.confirmed)
  }

  @Test func theWordsClaimNoMoreThanWasSeen() throws {
    let note = try #require(ExportJobSnapshot.transferNote(.copyNotConfirmed(folder: "Incident")))
    #expect(note.contains("the folder \"Incident\""))
    #expect(note.contains("could not confirm that it is whole"))
    #expect(note.contains("keeps its own copy"))
    #expect(!note.contains("deleted when you close"))

    let picture = try #require(AppState.pictureNotice(for: .copyNotConfirmed(folder: "Incident")))
    #expect(picture.contains("could not be checked"))
    #expect(AppState.pictureNotice(for: .savedToFiles(count: 1, folder: nil)) == nil)
  }
}
