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
    #expect(view.detail.contains("temporary storage"))
    #expect(view.detail.contains("movie.mp4"))
    #expect(!view.detail.contains("Saved:"))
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
    #expect(confirmed.detail.contains("2 copies"))
    #expect(confirmed.detail.contains("Incident"))

    let shared = snapshot.presentation(placement: .temporaryStorage, transfer: .shared(activity: "AirDrop"))
    #expect(shared.title == "Video ready to save")
    #expect(shared.detail.contains("AirDrop"))
  }

  @Test func cancelledTransferLeavesTheResultRecoverableAndRetryable() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let snapshot = job(output: movie)

    let cancelled = snapshot.presentation(placement: .temporaryStorage, transfer: .cancelled)
    #expect(cancelled.title == "Video ready to save")
    #expect(cancelled.detail.contains("cancelled"))
    // The files are untouched, so the same result can be sent again without rendering.
    #expect(snapshot.savedOutputURLs == [movie])
    let failed = snapshot.presentation(placement: .temporaryStorage, transfer: .failed("Disk is full."))
    #expect(failed.title == "Video ready to save")
    #expect(failed.detail.contains("Disk is full."))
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
    #expect(temp.detail.contains("temporary storage"))
    #expect(partial.presentation(placement: .chosenDestination, transfer: nil).title == "Partial Video Saved")
  }

  @Test func aMovieThatTheSystemRemovedSaysSoAndOffersNoFiles() throws {
    let folder = try directory()
    let movie = try write("movie.mp4", in: folder)
    let snapshot = job(output: movie)
    try FileManager.default.removeItem(at: folder)

    let view = snapshot.presentation(placement: .temporaryStorage, transfer: nil)
    #expect(view.title == "Video Not Found")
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
    let noTrack = ExportEvidenceNotes.omissions(requested: true, files: [manifest, csv])
    #expect(noTrack.count == 1 && noTrack[0].contains("GPS position"))
    let none = ExportEvidenceNotes.omissions(requested: true, files: [manifest])
    #expect(none.count == 1 && none[0].contains("none of the selected clips has telemetry samples"))
    // No manifest means the evidence step itself failed, which has its own message.
    #expect(ExportEvidenceNotes.omissions(requested: true, files: [csv]).isEmpty)
  }

  @Test func resultShowsWhyTheCsvAndGpxAreMissingOnBothPlatforms() throws {
    let folder = try directory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let movie = try write("movie.mp4", in: folder)
    let manifest = try write("movie.manifest.json", in: folder)
    let snapshot = job(output: movie, companions: [manifest], evidence: true)

    for placement in [ExportResultPlacement.chosenDestination, .temporaryStorage] {
      let detail = snapshot.presentation(placement: placement, transfer: nil).detail
      #expect(detail.contains("No telemetry CSV or GPX"))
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
      #expect(detail.contains("in the manifest") && !detail.contains("no longer"))
    }
    try FileManager.default.moveItem(at: manifest, to: folder.appendingPathComponent("moved.json"))
    for detail in details(written) {
      #expect(detail.contains("in the manifest") && detail.contains("no longer"))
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
    let notes = all.evidenceOmissionNotes
    #expect(notes.count == 1 && notes.first?.contains("clip.mp4") == true)
    for moved in [gpx, csv, manifest] {
      try FileManager.default.removeItem(at: moved)
      #expect(all.evidenceOmissionNotes == notes, "without \(moved.lastPathComponent)")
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
      .contains("no longer"))
    #expect(again.savedOutputURLs == [movie])

    // What the export really did not write is still explained, wherever the rest is.
    let noPosition = job(output: movie, companions: [csv, manifest], evidence: true)
    #expect(noPosition.evidenceOmissionNotes.first?.contains("GPS position") == true)
    let noSamples = job(output: movie, companions: [manifest], evidence: true)
    #expect(noSamples.evidenceOmissionNotes.first?.contains("none of the selected clips has telemetry samples") == true)
    // A clip that could not be read may have had a position.
    var unread = noPosition
    unread.incompleteTelemetry = ["clip.mp4"]
    #expect(unread.evidenceOmissionNotes.first?.contains("could be read") == true)
  }
}
