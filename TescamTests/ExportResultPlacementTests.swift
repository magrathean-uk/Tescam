import Foundation
import Testing
@testable import Tescam

/// The result of an export on iPhone and iPad is in temporary storage until the
/// user sends it somewhere (#29). The wording must never claim a permanent
/// destination before Files or the share sheet confirms one, and the Mac's
/// save-panel flow keeps its "saved" wording.
@MainActor
struct ExportResultPlacementTests {
  private let base = Date(timeIntervalSince1970: 100)

  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("tescam-result-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func write(_ name: String, in folder: URL) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try Data(name.utf8).write(to: url)
    return url
  }

  private func job(
    output: URL,
    companions: [URL] = [],
    phase: ExportJobPhase = .completed,
    reason: String? = nil,
    evidence: Bool = false,
    savedDuration: Double? = nil
  ) -> ExportJobSnapshot {
    let request = ExportRequest(
      sets: [], outputURL: output, preset: .maxQualityHEVC, enabledCameras: [.front],
      trimStartSeconds: 0, trimEndSeconds: 10, trimStartDate: base, trimEndDate: base.addingTimeInterval(10),
      selectedRangeText: "range", partialClipCount: 0, evidenceFiles: evidence, evidenceTelemetry: evidence
    )
    var snapshot = ExportJobSnapshot(
      id: UUID(), request: request, phase: phase, progress: 1, phaseLabel: "Export complete", startedAt: base,
      finishedAt: base, outputURL: output, logFileURL: URL(fileURLWithPath: "/tmp/log.txt"),
      failureReason: reason, completedParts: 1, totalParts: 1,
      completedDuration: 10, totalDuration: 10, isTerminal: true, canRevealOutput: true
    )
    snapshot.evidenceFileURLs = companions
    snapshot.savedDuration = savedDuration
    return snapshot
  }

  // MARK: Temporary storage

  @Test func completedResultInTemporaryStorageIsReadyToSaveNotSaved() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let view = job(output: movie).presentation(placement: .temporaryStorage, transfer: nil)

    #expect(view.title == "Video ready to save")
    #expect(view.detail.contains("temporary storage on this device"))
    #expect(view.detail.contains("Save to Files or Share"))
    #expect(view.detail.contains("Ready to save: movie.mp4"))
    #expect(!view.detail.contains("Saved:"))
    #expect(!view.title.contains("Saved") && !view.title.contains("Complete"))
  }

  @Test func onlyAFilesConfirmationCallsTheVideoSaved() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let manifest = try write("movie.manifest.json", in: folder)
    let snapshot = job(output: movie, companions: [manifest])

    let confirmed = snapshot.presentation(
      placement: .temporaryStorage, transfer: .savedToFiles(count: 2, folder: "Incident")
    )
    #expect(confirmed.title == "Saved to Files")
    #expect(confirmed.detail.contains("Files confirmed 2 copies in the folder \"Incident\""))

    let shared = snapshot.presentation(placement: .temporaryStorage, transfer: .shared(activity: "AirDrop"))
    #expect(shared.title == "Video ready to save")
    #expect(shared.detail.contains("Shared with AirDrop"))
    #expect(shared.detail.contains("does not say where it was kept"))
  }

  @Test func cancelledTransferLeavesTheResultRecoverableAndRetryable() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let snapshot = job(output: movie)

    let cancelled = snapshot.presentation(placement: .temporaryStorage, transfer: .cancelled)
    #expect(cancelled.title == "Video ready to save")
    #expect(cancelled.detail.contains("The transfer was cancelled. The video is still here; try again."))
    // The files are untouched, so the same result can be sent again without rendering.
    #expect(snapshot.savedOutputURLs == [movie])
    let failed = snapshot.presentation(placement: .temporaryStorage, transfer: .failed("Disk is full."))
    #expect(failed.title == "Video ready to save")
    #expect(failed.detail.contains("Disk is full. The video is still here; try again."))
  }

  @Test func evidenceWarningAndPartialMovieAreNotCalledSavedInTemporaryStorage() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let reason = "Video exported. Evidence files failed. Could not write movie.manifest.json."

    let warned = job(output: movie, reason: reason, evidence: true)
    #expect(warned.presentation(placement: .temporaryStorage, transfer: nil).title == "Video ready to save")
    #expect(warned.presentation(placement: .temporaryStorage, transfer: nil).detail.contains(reason))
    #expect(warned.presentation(placement: .chosenDestination, transfer: nil).title == "Video saved")

    let partial = job(output: movie, phase: .cancelled, savedDuration: 4)
    let temp = partial.presentation(placement: .temporaryStorage, transfer: nil)
    #expect(temp.title == "Partial video ready to save")
    #expect(temp.detail.contains("kept in temporary storage"))
    #expect(partial.presentation(placement: .chosenDestination, transfer: nil).title == "Partial Video Saved")
  }

  @Test func aMovieThatTheSystemRemovedSaysSoAndOffersNoFiles() throws {
    let folder = try directory()
    let movie = try write("movie.mp4", in: folder)
    let snapshot = job(output: movie)
    try FileManager.default.removeItem(at: folder)

    let view = snapshot.presentation(placement: .temporaryStorage, transfer: nil)
    #expect(view.title == "Video Not Found")
    #expect(view.detail.contains("no longer in temporary storage"))
    #expect(snapshot.savedOutputURLs.isEmpty)
  }

  @Test func longFileNamesAppearInFullAndCanBeLeftOutOfTheTextWhenListedSeparately() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let longName = String(repeating: "front-back-left-right-", count: 6) + "movie.mp4"
    let movie = try write(longName, in: folder)
    let snapshot = job(output: movie)

    #expect(snapshot.presentation(placement: .temporaryStorage, transfer: nil).detail.contains(longName))
    let listed = snapshot.presentation(placement: .temporaryStorage, transfer: nil, listsFiles: false)
    #expect(!listed.detail.contains(longName))
    #expect(!listed.detail.contains("Ready to save:"))
  }

  // MARK: Mac keeps its wording

  @Test func macResultStillSaysSavedAtTheChosenDestination() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mov", in: folder)
    let view = job(output: movie).presentation(placement: .chosenDestination, transfer: nil)

    #expect(view.title == "Export Complete")
    #expect(view.detail.contains("Saved: movie.mov"))
    #expect(!view.detail.contains("temporary"))
  }

  // MARK: Missing telemetry companions

  @Test func missingTelemetryCompanionsAreExplained() {
    func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name)") }
    let manifest = url("m.manifest.json")
    let csv = url("m.telemetry.csv")
    let gpx = url("m.gpx")

    #expect(ExportEvidenceNotes.omissions(requested: false, files: []).isEmpty)
    #expect(ExportEvidenceNotes.omissions(requested: true, files: [manifest, csv, gpx]).isEmpty)
    #expect(ExportEvidenceNotes.omissions(requested: true, files: [manifest, csv])
      == ["No GPX track was written: the telemetry in this range has no GPS position."])
    let none = ExportEvidenceNotes.omissions(requested: true, files: [manifest])
    #expect(none.count == 1 && none[0].contains("none of the selected clips has telemetry samples"))
    // No manifest means the evidence step itself failed, which has its own message.
    #expect(ExportEvidenceNotes.omissions(requested: true, files: []).isEmpty)
  }

  @Test func resultShowsWhyTheCsvAndGpxAreMissingOnBothPlatforms() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let manifest = try write("movie.manifest.json", in: folder)
    let snapshot = job(output: movie, companions: [manifest], evidence: true)

    for placement in [ExportResultPlacement.chosenDestination, .temporaryStorage] {
      let detail = snapshot.presentation(placement: placement, transfer: nil).detail
      #expect(detail.contains("No telemetry CSV or GPX track was written"))
    }
    // A failed evidence step explains itself instead.
    let failed = job(output: movie, companions: [], reason: "Video exported. Evidence files failed.", evidence: true)
    #expect(failed.evidenceOmissionNotes.isEmpty)
  }

  @Test func onlyAWrittenManifestIsSaidToListTheMissingFootage() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let manifest = try write("movie.mp4.manifest.json", in: folder)
    let losses = (1...7).map { "Front: black from 0:0\($0).0 to 0:0\($0).5, its recording has a gap." }
    func details(_ job: ExportJobSnapshot) -> [String] {
      var job = job
      job.missingFootage = losses
      return [ExportResultPlacement.chosenDestination, .temporaryStorage].map { job.presentation(placement: $0, transfer: nil).detail }
    }

    for reason in ["Video exported. Evidence files failed.", "Video exported. Evidence files were cancelled."] {
      for detail in details(job(output: movie, reason: reason, evidence: true)) {
        #expect(detail.contains(losses[5]) && !detail.contains(losses[6]))
        #expect(detail.contains("1 more."))
        #expect(!detail.contains("manifest"))
      }
    }
    let written = job(output: movie, companions: [manifest], evidence: true)
    for detail in details(written) {
      #expect(detail.contains("1 more, all listed in the manifest."))
    }
    try FileManager.default.moveItem(at: manifest, to: folder.appendingPathComponent("moved.json"))
    for detail in details(written) {
      #expect(detail.contains("1 more, all listed in the manifest, which is no longer beside the video."))
    }
  }

  @Test func aMovedCompanionIsNotTakenForMissingTelemetry() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let manifest = try write("movie.mp4.manifest.json", in: folder)
    let csv = try write("movie.mp4.telemetry.csv", in: folder)
    let gpx = try write("movie.mp4.gpx", in: folder)
    var all = job(output: movie, companions: [csv, gpx, manifest], evidence: true)
    all.evidenceUnreadableClips = ["clip.mp4"]
    let noHash = "Could not be read to the end, so the manifest lists no hash for: clip.mp4."
    #expect(all.evidenceOmissionNotes == [noHash])
    for moved in [gpx, csv, manifest] {
      try FileManager.default.removeItem(at: moved)
      #expect(all.evidenceOmissionNotes == [noHash], "without \(moved.lastPathComponent)")
    }

    // The same when the result is read from its session again, for example after a save.
    let session = MutableExportSession(
      id: UUID(), request: all.request, phase: .completed, progress: 1, phaseLabel: "Export complete", startedAt: base,
      finishedAt: base, outputURL: movie, logFileURL: all.logFileURL, failureReason: nil, completedParts: 1, totalParts: 1,
      completedDuration: 10, totalDuration: 10, isTerminal: true, canRevealOutput: true,
      evidenceFileURLs: [csv, gpx, manifest], missingFootage: (1...7).map { "loss \($0)" }
    )
    let again = session.snapshot(fileManager: .default)
    #expect(again.evidenceOmissionNotes.isEmpty)
    #expect(again.presentation(placement: .chosenDestination, transfer: nil).detail
      .contains("1 more, all listed in the manifest, which is no longer beside the video."))
    #expect(again.savedOutputURLs == [movie])

    // What the export really did not write is still explained, wherever the rest is.
    let noPosition = job(output: movie, companions: [csv, manifest], evidence: true)
    #expect(noPosition.evidenceOmissionNotes == ["No GPX track was written: the telemetry in this range has no GPS position."])
    let noSamples = job(output: movie, companions: [manifest], evidence: true)
    #expect(noSamples.evidenceOmissionNotes.first?.contains("none of the selected clips has telemetry samples") == true)
    // A clip that could not be read may have had a position.
    var unread = noPosition
    unread.incompleteTelemetry = ["clip.mp4"]
    #expect(unread.evidenceOmissionNotes == ["No GPX track was written: the telemetry that could be read has no GPS position."])
  }

  @Test func resultFilesAreNamedByRole() throws {
    let movie = URL(fileURLWithPath: "/tmp/movie.mp4")
    let snapshot = job(output: movie)
    #expect(snapshot.role(of: movie) == "Video")
    #expect(snapshot.role(of: URL(fileURLWithPath: "/tmp/movie.manifest.json")) == "Manifest")
    #expect(snapshot.role(of: URL(fileURLWithPath: "/tmp/movie.telemetry.csv")) == "Telemetry CSV")
    #expect(snapshot.role(of: URL(fileURLWithPath: "/tmp/movie.gpx")) == "GPS track")
  }
}
