import Foundation
import Testing
@testable import Tescam

/// Review follow-ups to the export status work (#28, #26): quitting during an
/// export, and what the export history keeps.
struct ExportFollowUpTests {
  private let base = Date(timeIntervalSince1970: 100)

  private func request(_ output: URL = URL(fileURLWithPath: "/tmp/never.mp4")) -> ExportRequest {
    ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: base, trimEndDate: base.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0
    )
  }

  private func running() -> ExportJobSnapshot {
    let output = URL(fileURLWithPath: "/tmp/never.mp4")
    return ExportJobSnapshot(
      id: UUID(), request: request(output), phase: .renderingParts, progress: 0.4, phaseLabel: "Rendering timeline",
      startedAt: base, finishedAt: nil, outputURL: output, logFileURL: URL(fileURLWithPath: "/tmp/log.txt"),
      failureReason: nil, completedParts: 0, totalParts: 1,
      completedDuration: 4, totalDuration: 10, isTerminal: false, canRevealOutput: false
    )
  }

  // MARK: (a) Quit during an export

  @Test func quitConfirmationSaysWhatAStopKeepsAndThatQuittingWaits() {
    let prompt = ExportQuitPrompt.make(phaseLabel: "Rendering timeline", progressPercent: 40)

    #expect(prompt.title == "Stop the export and quit?")
    #expect(prompt.message.contains("rendering timeline, 40%"))
    #expect(prompt.message.contains("keeps the footage rendered so far as a partial video"))
    #expect(prompt.message.contains("If nothing has been rendered yet, nothing is saved"))
    #expect(prompt.message.contains("quits once the export has stopped"))
    #expect(prompt.stopLabel == "Stop and Quit" && prompt.keepLabel == "Keep Exporting")
  }

  @Test @MainActor func settledHandlerRunsAtOnceWhenNothingIsExportingAndWaitsOtherwise() {
    let idle = NativeExportController()
    var ran = 0
    idle.whenSettled { ran += 1 }
    #expect(ran == 1)

    let busy = NativeExportController()
    busy.currentJob = running()
    var busyRan = 0
    busy.whenSettled { busyRan += 1 }
    #expect(busy.isExporting)
    #expect(busyRan == 0)
  }

  // MARK: (b) History and reveal

  private struct Entry: Identifiable, Equatable {
    let id: Int
    var files: [URL]
  }

  @Test func historyKeepsOnlyJobsWithAnOutputAndDropsOnesWhoseFileVanished() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tescam-history-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let kept = folder.appendingPathComponent("kept.mov")
    let vanishing = folder.appendingPathComponent("vanishing.mov")
    try Data("a".utf8).write(to: kept)
    try Data("b".utf8).write(to: vanishing)
    let savedFiles: (Entry) -> [URL] = { $0.files.filter { FileManager.default.fileExists(atPath: $0.path) } }

    var history = ExportHistoryPolicy.updated(history: [], adding: Entry(id: 1, files: [kept]), savedFiles: savedFiles)
    history = ExportHistoryPolicy.updated(history: history, adding: Entry(id: 2, files: [vanishing]), savedFiles: savedFiles)
    // A failed or blocked job with nothing on disk is not history.
    history = ExportHistoryPolicy.updated(history: history, adding: Entry(id: 3, files: []), savedFiles: savedFiles)
    #expect(history.map(\.id) == [2, 1])

    try FileManager.default.removeItem(at: vanishing)
    history = ExportHistoryPolicy.updated(history: history, adding: Optional<Entry>.none, savedFiles: savedFiles)
    #expect(history.map(\.id) == [1])
  }

  @Test func rerecordingAJobReplacesItsEntryAtTheFront() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tescam-history-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let one = folder.appendingPathComponent("one.mov")
    let two = folder.appendingPathComponent("two.mov")
    try Data("1".utf8).write(to: one)
    try Data("2".utf8).write(to: two)
    let savedFiles: (Entry) -> [URL] = { $0.files }

    let history = ExportHistoryPolicy.updated(
      history: [Entry(id: 1, files: [one]), Entry(id: 2, files: [two])],
      adding: Entry(id: 2, files: [two, one]),
      savedFiles: savedFiles
    )
    #expect(history.map(\.id) == [2, 1])
    #expect(history.first?.files == [two, one])
  }

  @Test func revealFallsBackToTheNewestExistingOutput() {
    let present = URL(fileURLWithPath: NSTemporaryDirectory())
    let gone = URL(fileURLWithPath: "/tmp/tescam-no-such-file-\(UUID().uuidString).mov")
    let savedFiles: (Entry) -> [URL] = { $0.files.filter { FileManager.default.fileExists(atPath: $0.path) } }
    let history = [Entry(id: 3, files: [gone]), Entry(id: 2, files: [present]), Entry(id: 1, files: [present])]

    #expect(RevealTarget.resolve(requested: Entry(id: 9, files: [present]), history: history, savedFiles: savedFiles)?.id == 9)
    #expect(RevealTarget.resolve(requested: Entry(id: 9, files: [gone]), history: history, savedFiles: savedFiles)?.id == 2)
    #expect(RevealTarget.resolve(requested: nil, history: history, savedFiles: savedFiles)?.id == 2)
    #expect(RevealTarget.resolve(requested: nil, history: [Entry(id: 4, files: [gone])], savedFiles: savedFiles) == nil)
  }
}
