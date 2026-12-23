import Foundation
import Testing
@testable import Tescam

/// Finished movies wait in temporary storage on iPhone and iPad. Each stays
/// reachable until it is deleted, and a confirmed copy stays confirmed.
@MainActor
struct ExportResultListTests {
  private let base = Date(timeIntervalSince1970: 1_700_000_000)

  private func job(_ output: URL, phase: ExportJobPhase = .completed) -> ExportJobSnapshot {
    let request = ExportRequest(
      sets: [], outputURL: output, useSixCam: false, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: base, trimEndDate: base.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0
    )
    return ExportJobSnapshot(
      id: UUID(), request: request, phase: phase, progress: 1, phaseLabel: "Export complete", startedAt: base,
      finishedAt: base, outputURL: output, logFileURL: URL(fileURLWithPath: "/tmp/log.txt"),
      workingDirectoryURL: nil, failureCategory: nil, failureReason: nil, completedParts: 1, totalParts: 1,
      completedDuration: 10, totalDuration: 10, isIndeterminate: false, isTerminal: true, canRevealOutput: true,
      canRevealWorkingFiles: false, canRetry: true, isCancelled: phase == .cancelled
    )
  }

  private func movie(in folder: URL) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("tescam-list-\(UUID().uuidString).mp4")
    try Data("movie".utf8).write(to: url)
    return url
  }

  @Test func anOlderUnsavedMovieStaysReachableAndCanBeDeleted() throws {
    let older = job(try movie(in: NativeExportController.temporaryResultsFolder))
    let newer = job(try movie(in: NativeExportController.temporaryResultsFolder))
    defer { for item in [older, newer] { try? FileManager.default.removeItem(at: item.outputURL) } }
    let state = AppState()
    state.exporter.exportHistory = [newer, older]
    state.recordExportTransfer(.savedToFiles(count: 1, folder: "Incident"), for: newer.id)

    #expect(state.openableExports.map(\.id) == [newer.id, older.id])
    #expect(state.confirmedExportCopies[older.id] == nil)
    state.reopenExportResult(older)
    #expect(state.exporter.currentJob?.id == older.id)
    state.dismissExportStatus()

    state.deleteExportResult(older)
    #expect(state.openableExports.map(\.id) == [newer.id])
    #expect(!FileManager.default.fileExists(atPath: older.outputURL.path))
    #expect(FileManager.default.fileExists(atPath: newer.outputURL.path))
  }

  @Test func deletingAResultNeverTouchesAFileOutsideTemporaryStorage() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let elsewhere = job(try movie(in: root.url))
    let state = AppState()
    state.exporter.exportHistory = [elsewhere]
    state.deleteExportResult(elsewhere)
    #expect(FileManager.default.fileExists(atPath: elsewhere.outputURL.path))
  }

  @Test func aCancelledShareDoesNotWithdrawACopyThatFilesConfirmed() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let saved = job(try movie(in: root.url))
    let state = AppState()
    state.recordExportTransfer(.savedToFiles(count: 1, folder: "Incident"), for: saved.id)
    for later in [ExportTransferOutcome.cancelled, .failed("Disk is full."), .shared(activity: "Mail")] {
      state.recordExportTransfer(later, for: saved.id)
      let view = saved.presentation(
        placement: .temporaryStorage, transfer: state.exportTransfers[saved.id],
        confirmedCopy: state.confirmedExportCopies[saved.id]
      )
      #expect(view.title == "Saved to Files")
      #expect(view.detail.contains("Files confirmed 1 copy in the folder \"Incident\""))
      #expect(!view.detail.contains("temporary storage on this device"))
    }
  }
}
