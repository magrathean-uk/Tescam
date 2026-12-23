import AVFoundation
import Foundation
import Testing
@testable import Tescam

/// Blocked, stopping, partially saved and completed native exports (#28): what
/// the controller publishes and what the sheet shows for each, checked against
/// the destination on disk.
@MainActor
struct ExportCancellationTests {
  /// Values captured from the export thread's hooks.
  private final class Capture: @unchecked Sendable {
    var pending: ExportJobSnapshot?
    var pendingAgain: ExportJobSnapshot?
  }

  private func snapshot(
    phase: ExportJobPhase = .renderingParts,
    terminal: Bool = false,
    cancelRequested: Bool = false,
    output: URL = URL(fileURLWithPath: "/tmp/never.mp4"),
    canReveal: Bool = false,
    reason: String? = nil
  ) -> ExportJobSnapshot {
    let base = Date(timeIntervalSince1970: 100)
    let request = ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: base, trimEndDate: base.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0
    )
    return ExportJobSnapshot(
      id: UUID(), request: request, phase: phase, progress: 0.4, phaseLabel: "Rendering timeline", startedAt: base,
      finishedAt: terminal ? base : nil, outputURL: output, logFileURL: URL(fileURLWithPath: "/tmp/log.txt"),
      failureReason: reason, completedParts: 0, totalParts: 1,
      completedDuration: 4, totalDuration: 10, isTerminal: terminal, canRevealOutput: canReveal, cancelRequested: cancelRequested
    )
  }

  // MARK: Presentation

  @Test func runningJobShowsPhaseDurationAndWhatStoppingKeeps() {
    let view = snapshot().presentation
    #expect(view.title == "Exporting Video")
    #expect(view.bar == .determinate(0.4))
    #expect(view.detail.contains("0:04 / 0:10"))
    #expect(view.detail.contains("partial video"))
    #expect(view.showsCancel && view.cancelEnabled)
  }

  @Test func stopRequestShowsPendingStateNotATerminalTitle() {
    let view = snapshot(cancelRequested: true).presentation
    #expect(view.title == "Stopping Export")
    #expect(view.bar == .indeterminate)
    #expect(view.showsCancel && !view.cancelEnabled)
    #expect(!view.title.contains("Cancelled"))
    #expect(!view.detail.contains("partial video was saved"))
  }

  @Test func blockedJobHasNoBarReasonAndWayBack() {
    var job = snapshot(phase: .failed, terminal: true, reason: "Select at least one camera to export.")
    job.isBlocked = true
    job.progress = 0
    let view = job.presentation
    #expect(view.title == "Export Blocked")
    #expect(view.bar == .none)
    #expect(view.detail.contains("Select at least one camera to export."))
    #expect(view.detail.contains("No video was created."))
    #expect(!view.showsCancel)
    #expect(job.statusDismissLabel == "Back to export settings")
    #expect(job.savedOutputURLs.isEmpty)
  }

  @Test func onlyAFailureThatLeavesTheChosenNameFreeCanBeTriedAgain() {
    let output = URL(fileURLWithPath: "/tmp/never.mp4")
    #expect(snapshot(phase: .failed, terminal: true).canRetry)
    #expect(!snapshot(phase: .cancelled, terminal: true).canRetry)
    #expect(!snapshot(phase: .completed, terminal: true, canReveal: true).canRetry)
    // The whole movie was finished and kept somewhere else.
    var kept = snapshot(phase: .failed, terminal: true, output: output, canReveal: true)
    kept.outputURL = URL(fileURLWithPath: "/tmp/never-2.mp4")
    #expect(!kept.canRetry)
    // A partial movie has a name of its own, or the one that a new attempt needs.
    kept.savedDuration = 3
    #expect(kept.canRetry)
    kept.outputURL = output
    #expect(!kept.canRetry)
  }

  @Test func savedPartialIsNamedWithItsActualDurationAndOnlyWhileTheFileExists() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let movie = root.url.appendingPathComponent("partial.mov")
    try Data("movie".utf8).write(to: movie)
    var job = snapshot(phase: .cancelled, terminal: true, cancelRequested: true, output: movie, canReveal: true,
                       reason: "Export cancelled. A partial video was saved.")
    job.savedDuration = 3
    let view = job.presentation
    #expect(view.title == "Partial Video Saved")
    #expect(view.detail.contains("3 s long"))
    #expect(view.detail.contains("the selection was 10 s."))
    #expect(view.detail.contains("Saved: partial.mov"))
    #expect(view.bar == .none)
    #expect(job.savedOutputURLs == [movie])
    #expect(job.statusDismissLabel == "Done")

    try FileManager.default.removeItem(at: movie)
    let gone = job.presentation
    #expect(gone.title == "Export Cancelled")
    #expect(gone.detail.contains("no longer"))
    #expect(job.savedOutputURLs.isEmpty)
  }

  @Test func completeIsOnlyShownForAFileThatExists() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let movie = root.url.appendingPathComponent("done.mov")
    try Data("movie".utf8).write(to: movie)
    let job = snapshot(phase: .completed, terminal: true, output: movie, canReveal: true)
    #expect(job.presentation.title == "Export Complete")
    #expect(job.presentation.bar == .determinate(1))
    try FileManager.default.removeItem(at: movie)
    #expect(job.presentation.title == "Video Not Found")
    #expect(job.presentation.bar == .none)
  }

  // MARK: Driven exports

  private func request(_ fixture: ExportMemoryTests.Fixture) -> ExportRequest { fixture.request }

  private func duration(of url: URL) async throws -> Double {
    try await AVURLAsset(url: url).load(.duration).seconds
  }

  @Test func blockedExportLeavesNoMovieAndNoCompletedBar() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let base = Date(timeIntervalSince1970: 100)
    let output = root.url.appendingPathComponent("blocked.mp4")
    let controller = NativeExportController.forTests()
    controller.export(request: ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [],
      trimStartSeconds: 0, trimEndSeconds: 2, trimStartDate: base, trimEndDate: base.addingTimeInterval(2),
      selectedRangeText: "blocked", partialClipCount: 0
    ))
    let job = try #require(controller.currentJob)
    #expect(job.isTerminal && job.isBlocked)
    #expect(job.progress == 0)
    #expect(job.completedDuration == 0)
    #expect(job.presentation.bar == .none)
    #expect(job.presentation.title == "Export Blocked")
    #expect(!job.canRetry)
    #expect(job.savedOutputURLs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(controller.exportHistory.isEmpty)
    // Stopping a job that is not running changes nothing.
    controller.cancelExport()
    #expect(controller.currentJob?.presentation.title == "Export Blocked")
    #expect(controller.currentJob?.cancelRequested == false)
  }

  @Test func cancelBeforeTheFirstFrameSavesNothingAndShowsPendingFirst() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    let capture = Capture()
    controller.exportTestHook = { stage in
      guard stage == "afterWriter" else { return }
      DispatchQueue.main.sync {
        controller.cancelExport()
        capture.pending = controller.currentJob
        controller.cancelExport()   // repeated request
        capture.pendingAgain = controller.currentJob
      }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let pending = try #require(capture.pending)
    #expect(!pending.isTerminal && pending.cancelRequested)
    #expect(pending.phase != .cancelled && pending.phase != .completed)
    #expect(pending.presentation.title == "Stopping Export")
    #expect(capture.pendingAgain?.phase == pending.phase)
    #expect(capture.pendingAgain?.presentation == pending.presentation)

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled && job.isTerminal)
    #expect(job.presentation.title == "Export Cancelled")
    #expect(job.savedDuration == nil)
    #expect(!job.canRevealOutput && job.savedOutputURLs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    #expect(try !FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path).contains { $0.hasPrefix(".tescam-export-") })
  }

  @Test func cancelMidRenderPublishesAPartialWithItsRealDuration() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 3)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    let capture = Capture()
    controller.exportTestHook = { stage in
      guard stage == "afterFirstFrame" else { return }
      DispatchQueue.main.sync {
        controller.cancelExport()
        capture.pending = controller.currentJob
      }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let pending = try #require(capture.pending)
    #expect(pending.presentation.title == "Stopping Export")
    #expect(!pending.isTerminal)

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path), "the chosen name promises the whole range")
    #expect(job.canRevealOutput)
    let partial = try #require(job.savedOutputURLs.first)
    #expect(partial.lastPathComponent.contains("partial"))
    #expect(job.presentation.title == "Partial Video Saved")
    let saved = try #require(job.savedDuration)
    let onDisk = try await duration(of: partial)
    #expect(abs(saved - onDisk) < 0.05, "published duration \(saved) against the file's \(onDisk)")
    #expect(onDisk > 0 && onDisk < 3, "a partial, not the whole three seconds")
    #expect(abs(job.completedDuration - saved) < 0.001)
    // Reveal and share act on the partial file only.
    #expect(job.savedOutputURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }

  @Test func cancelDuringFinalisationKeepsTheWholeMovieAndSaysSo() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    let capture = Capture()
    controller.exportTestHook = { stage in
      guard stage == "beforePublish" else { return }
      DispatchQueue.main.sync {
        controller.cancelExport()
        capture.pending = controller.currentJob
      }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let pending = try #require(capture.pending)
    #expect(pending.presentation.title == "Stopping Export")
    #expect(pending.phase == .finishing, "the real phase stays visible while the stop settles")

    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.presentation.title == "Export Complete")
    #expect(job.presentation.detail.contains("stop request arrived after the video was finished"))
    #expect(job.savedOutputURLs == [fixture.outputURL])
    let onDisk = try await duration(of: fixture.outputURL)
    #expect(onDisk > 0.9, "the whole second, not a partial: \(onDisk)")
    #expect(job.savedDuration == nil)
  }

  @Test func repeatedCancelAfterTheJobSettledNeverRewritesIt() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    let before = try #require(controller.currentJob)
    #expect(before.phase == .completed)
    controller.cancelExport()
    controller.cancelExport()
    let after = try #require(controller.currentJob)
    #expect(after.phase == .completed && !after.cancelRequested)
    #expect(after.presentation == before.presentation)
    #expect(FileManager.default.fileExists(atPath: fixture.outputURL.path))
  }

  private func evidenceRequest(root: URL, output: URL) async throws -> ExportRequest {
    let recordings = root.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let stamp = "2026-07-29_17-00-00"
    let date = try #require(teslaTimestampDate(stamp))
    let size = CGSize(width: 160, height: 120)
    let clip = recordings.appendingPathComponent("\(stamp)-front.mov")
    try await makeVideo(at: clip, duration: 1, size: size, fill: 90)
    return ExportRequest(
      sets: [ClipSet(timestamp: stamp, date: date, duration: 1, files: [.front: clip],
                     cameraDurations: [.front: 1], naturalSizes: [.front: size])],
      outputURL: output, preset: .maxQualityH264, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 1, trimStartDate: date, trimEndDate: date.addingTimeInterval(1),
      selectedRangeText: "evidence", partialClipCount: 0, evidenceFiles: true, evidenceSourceRoots: [recordings]
    )
  }

  @Test func cancelWhileWritingEvidenceKeepsTheVideoAndReportsTheEvidenceStop() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("evidence.mp4")
    let request = try await evidenceRequest(root: root.url, output: output)
    let controller = NativeExportController.forTests()
    let capture = Capture()
    controller.exportTestHook = { stage in
      guard stage == "beforeEvidenceWrite" else { return }
      DispatchQueue.main.sync {
        controller.cancelExport()
        capture.pending = controller.currentJob
      }
    }
    controller.export(request: request)
    #expect(await waitForTerminalExport(controller, timeout: 90))

    let pending = try #require(capture.pending)
    #expect(pending.presentation.title == "Stopping Export")
    #expect(pending.phaseLabel == "Writing evidence files")

    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.presentation.title == "Video saved")
    #expect(job.failureReason?.contains("Evidence files were cancelled.") == true)
    #expect(job.savedOutputURLs == [output])
    #expect(FileManager.default.fileExists(atPath: output.path))
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: output).path))
    #expect(job.evidenceFileURLs.isEmpty)
  }

  @Test func evidenceFailureLeavesTheCompletedVideoAvailable() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let output = root.url.appendingPathComponent("evidence-fails.mp4")
    let request = try await evidenceRequest(root: root.url, output: output)
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "beforeEvidenceWrite" { throw NSError(domain: "TescamTests", code: 7, userInfo: [NSLocalizedDescriptionKey: "evidence refused"]) }
    }
    controller.export(request: request)
    #expect(await waitForTerminalExport(controller, timeout: 90))
    let job = try #require(controller.currentJob)
    #expect(job.phase == .completed)
    #expect(job.presentation.title == "Video saved")
    #expect(job.failureReason?.contains("Evidence files failed") == true)
    #expect(job.canRevealOutput && job.savedOutputURLs == [output])
    #expect(!job.presentation.title.contains("Complete"))
    #expect(!FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: output).path))
  }
}
