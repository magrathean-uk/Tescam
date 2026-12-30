import Foundation
import Testing
@testable import Tescam

/// What an export leaves behind when the app ends before it, and what happens to a
/// folder or a movie that nobody needs any more.
@MainActor
struct ExportLeftoverTests {
  private let movie = Data("movie".utf8)

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  private func folder(_ name: String, in root: TemporaryDirectory) throws -> URL {
    let url = root.url.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  // MARK: After a crash

  @Test func theNextLaunchRemovesWhatAnInterruptedExportLeftAndNothingElse() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    let exports = try folder("exports", in: root)
    try movie.write(to: exports.appendingPathComponent("earlier.mov"))
    // Looks like one of ours, but nobody noted it.
    let stranger = try folder("exports/\(ExportLeftovers.folderPrefix)\(UUID().uuidString)", in: root)

    var staging: NativeMovieStaging? = try NativeMovieStaging(
      destination: exports.appendingPathComponent("drive.mov"), noteDirectory: notes
    )
    let unfinished = try #require(staging?.movieURL)
    try movie.write(to: unfinished)
    var evidence: EvidenceWorkFolder? = try EvidenceWorkFolder(
      beside: exports.appendingPathComponent("earlier.mov"), noteDirectory: notes
    )
    let route = try #require(evidence?.url.appendingPathComponent("earlier.mov.gpx"))
    try Data("route".utf8).write(to: route)

    // As long as the exports run, no other launch touches their files.
    #expect(ExportLeftovers.remove(in: notes).isEmpty)
    #expect(exists(unfinished) && exists(route))

    // Letting go without a cleanup is what the end of the process does.
    staging = nil
    evidence = nil
    let interrupted = ExportLeftovers.remove(in: notes)
    #expect(Set(interrupted.map(\.movieName)) == ["drive.mov", "earlier.mov"])
    #expect(interrupted.first { $0.isEvidence }?.movieName == "earlier.mov")
    #expect(try names(in: exports) == [stranger.lastPathComponent, "earlier.mov"].sorted())
    #expect(try names(in: notes).isEmpty)
    #expect(ExportLeftovers.message(for: interrupted)?.contains("drive.mov") == true)
    #expect(ExportLeftovers.message(for: []) == nil)
  }

  @Test func aFinishedMovieThatCouldNotBePublishedIsNoLeftover() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    var staging: NativeMovieStaging? = try NativeMovieStaging(
      destination: root.url.appendingPathComponent("movie.mov"), noteDirectory: notes, exclusiveRename: { _, _ in EPERM }
    )
    let kept = try #require(staging?.movieURL)
    try movie.write(to: kept)
    #expect(throws: (any Error).self) { try staging?.publish() }
    staging?.cleanup()
    staging = nil

    #expect(ExportLeftovers.remove(in: notes).isEmpty)
    #expect(try Data(contentsOf: kept) == movie)
  }

  @Test func aNotedFolderThatNoLongerLooksLikeOursIsLeftAlone() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    let holiday = try folder("Holiday", in: root)
    let photo = holiday.appendingPathComponent("photo.jpg")
    try Data("photo".utf8).write(to: photo)
    var note = ExportFolderNote(folder: holiday, movieName: "a.mov", isEvidence: false, in: notes)
    #expect(note != nil)
    note = nil

    let interrupted = ExportLeftovers.remove(in: notes)
    #expect(exists(photo))
    #expect(interrupted.map(\.isRemoved) == [false])
    #expect(ExportLeftovers.message(for: interrupted)?.contains("removed") == false)
  }

  @Test func aFolderThatCannotBeOpenedKeepsItsNoteAndIsNotCalledRemoved() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    var staging: NativeMovieStaging? = try NativeMovieStaging(
      destination: root.url.appendingPathComponent("drive.mov"), noteDirectory: notes
    )
    let unfinished = try #require(staging?.movieURL)
    try movie.write(to: unfinished)
    staging = nil
    let place = unfinished.deletingLastPathComponent().path

    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: place)
    #expect(ExportLeftovers.remove(in: notes).isEmpty)
    #expect(try names(in: notes).count == 1)

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place)
    #expect(ExportLeftovers.remove(in: notes).map(\.movieName) == ["drive.mov"])
    #expect(!exists(unfinished))
    #expect(try names(in: notes).isEmpty)
  }

  @Test func aFolderThatAFailedExportCouldNotRemoveGoesWithoutAWord() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    var staging: NativeMovieStaging? = try NativeMovieStaging(
      destination: root.url.appendingPathComponent("drive.mov"), noteDirectory: notes
    )
    let work = try #require(staging?.movieURL.deletingLastPathComponent())
    // Stands for a drive that went away: the folder is not empty, so it stays.
    try movie.write(to: work.appendingPathComponent("other"))
    staging?.cleanup()
    staging = nil
    #expect(exists(work))

    #expect(ExportLeftovers.remove(in: notes).isEmpty)
    #expect(!exists(work))
    #expect(try names(in: notes).isEmpty)
  }

  @Test func aFolderMadeForAnInterruptedExportGoesWithIt() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    for (name, isMade) in [("made", true), ("chosen", false)] {
      let place = try folder(name, in: root)
      var staging: NativeMovieStaging? = try NativeMovieStaging(
        destination: place.appendingPathComponent("drive.mov"), madeParent: isMade, noteDirectory: notes
      )
      #expect(staging != nil)
      staging = nil
      #expect(ExportLeftovers.remove(in: notes).count == 1)
      #expect(exists(place) == !isMade)
    }
  }

  @Test func aDriveThatIsAwayIsTriedAgainButNotForever() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let notes = try folder("notes", in: root)
    let away = root.url.appendingPathComponent("drive/\(ExportLeftovers.folderPrefix)\(UUID().uuidString)", isDirectory: true)
    var note = ExportFolderNote(folder: away, movieName: "a.mov", isEvidence: false, in: notes)
    #expect(note != nil)
    note = nil

    #expect(ExportLeftovers.remove(in: notes).isEmpty)
    #expect(try names(in: notes).count == 1)
    #expect(ExportLeftovers.remove(in: notes, now: Date().addingTimeInterval(91 * 24 * 60 * 60)).isEmpty)
    #expect(try names(in: notes).isEmpty)
  }

  // MARK: The export folder

  @Test func aFolderMadeForAnExportGoesWhenNothingWasSavedInIt() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    // A request of its own, because the same one asked for twice is left alone.
    let other = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? other.root.remove() }
    let controller = NativeExportController.forTests()

    func request(in name: String, made: Bool, from source: ExportMemoryTests.Fixture? = nil) throws -> ExportRequest {
      let place = try folder(name, in: fixture.root)
      var request = (source ?? fixture).request
      request.outputURL = place.appendingPathComponent("movie.mp4")
      request.createdOutputFolder = made
      return request
    }

    let stopped = try request(in: "stopped", made: true)
    let refused = try request(in: "refused", made: true, from: other)
    controller.exportTestHook = { stage in
      if stage == "afterWriter" { DispatchQueue.main.sync { controller.cancelExport() } }
    }
    controller.export(request: stopped)
    controller.export(request: refused)
    #expect(await waitForTerminalExport(controller))
    #expect(!exists(stopped.outputURL.deletingLastPathComponent()))
    #expect(!exists(refused.outputURL.deletingLastPathComponent()))

    // The user's own folder stays, empty or not.
    let chosen = try request(in: "chosen", made: false)
    controller.export(request: chosen)
    #expect(await waitForTerminalExport(controller))
    #expect(exists(chosen.outputURL.deletingLastPathComponent()))

    controller.exportTestHook = nil
    let finished = try request(in: "finished", made: true)
    controller.export(request: finished)
    #expect(await waitForTerminalExport(controller))
    #expect(exists(finished.outputURL))
  }

  // MARK: Movies in temporary storage

  /// The warnings of an export end with the launch. The result must say so and not look clean.
  @Test func aMovieOfAnEarlierLaunchSaysWhatIsNoLongerKnown() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let results = try folder("results", in: root)
    for name in [
      "plain.mp4", "cut.mp4", "cut.mp4.telemetry.csv", "whole.mp4", "whole.mp4.telemetry.csv", "whole.mp4.manifest.json",
      "stopped_partial.mp4"
    ] { try movie.write(to: results.appendingPathComponent(name)) }
    let controller = NativeExportController.forTests()
    controller.restoreTemporaryResults(in: results)

    func detail(_ name: String, confirmed: ExportTransferOutcome? = nil) throws -> String {
      let job = try #require(controller.exportHistory.first { $0.outputURL.lastPathComponent == name })
      return job.presentation(placement: .temporaryStorage, transfer: confirmed, confirmedCopy: confirmed).detail
    }
    let unknown = "warnings were not kept"
    let shorter = "shorter"
    let plain = try detail("plain.mp4")
    #expect(plain.contains(unknown) && plain.contains(shorter))
    #expect(plain.contains("may be missing") && plain.contains("No evidence files"))
    let cut = try detail("cut.mp4")
    #expect(cut.contains(unknown) && cut.contains("manifest is missing"))
    let whole = try detail("whole.mp4")
    #expect(whole.contains(unknown) && whole.contains("manifest lists"))
    #expect(!whole.contains("may be incomplete") && !whole.contains(shorter))
    let stopped = try detail("stopped_partial.mp4")
    #expect(stopped.contains("partial") && stopped.contains(unknown) && !stopped.contains(shorter))
    // A confirmed copy does not make the video any better known.
    #expect(try detail("plain.mp4", confirmed: .savedToFiles(count: 1, folder: "Films")).contains(unknown))

    // A manifest that has gone since then settles nothing.
    try FileManager.default.removeItem(at: results.appendingPathComponent("whole.mp4.manifest.json"))
    #expect(try detail("whole.mp4").contains("manifest is missing"))
  }

  /// Names that begin alike must neither lend nor lose a companion file: what a result
  /// lists is shared with it and deleted with it.
  @Test func everyMovieOfAnEarlierLaunchGetsExactlyItsOwnCompanionFiles() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let results = try folder("results", in: root)
    // Newest first, with the companion files in the order they are listed in.
    let expected: [(movie: String, companions: [String])] = [
      ("a.mp4", ["a.mp4.gpx", "a.mp4.manifest.json", "a.mp4.telemetry.csv"]),
      ("a.mp4.mov", ["a.mp4.mov.manifest.json"]),
      ("a_partial.mp4", ["a_partial.mp4.manifest.json"]),
      ("a 10.30.mp4", ["a 10.30.mp4.manifest.json"]),
      ("B.MOV", ["B.MOV.manifest.json"]),
      ("alone.mov", []),
    ]
    let strangers = [
      "a.mp4x.manifest.json", "a.mp4-manifest.json", "a.manifest.json", "xa.mp4.manifest.json", "a.mp4.notes",
      "a.mp4.route.gpx", "notes"
    ]
    for name in Set(expected.flatMap { [$0.movie] + $0.companions } + strangers) {
      try movie.write(to: results.appendingPathComponent(name))
    }
    let hidden = "\(ExportLeftovers.folderPrefix)\(UUID().uuidString)"
    let unfinished = try folder("results/\(hidden)", in: root).appendingPathComponent("movie.mp4")
    try movie.write(to: unfinished)
    let directories = ["folder.mp4", "alone.mov.manifest.json"]
    for name in directories { _ = try folder("results/\(name)", in: root) }
    let links = ["linked.mp4", "B.MOV.gpx"]
    for name in links {
      try FileManager.default.createSymbolicLink(at: results.appendingPathComponent(name), withDestinationURL: unfinished)
    }
    for (age, entry) in expected.enumerated() {
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-3600 * Double(age + 1))],
        ofItemAtPath: results.appendingPathComponent(entry.movie).path
      )
    }

    let controller = NativeExportController.forTests()
    controller.restoreTemporaryResults(in: results)
    controller.restoreTemporaryResults(in: results)
    #expect(controller.exportHistory.map(\.outputURL.lastPathComponent) == expected.map(\.movie))
    for (job, entry) in zip(controller.exportHistory, expected) {
      #expect(job.evidenceFileURLs.map(\.lastPathComponent) == entry.companions, "\(entry.movie)")
      #expect(job.savedOutputURLs.map(\.lastPathComponent) == [entry.movie] + entry.companions, "\(entry.movie)")
    }

    let first = try #require(controller.exportHistory.first)
    let partial = try #require(controller.exportHistory.first { $0.outputURL.lastPathComponent == "a_partial.mp4" })
    #expect(first.phase == .completed && partial.phase == .cancelled)
    controller.deleteTemporaryResult(first, in: root.url)
    #expect(first.savedOutputURLs.count == 4)
    #expect(controller.deleteTemporaryResult(first, in: results))
    let left = Set(try FileManager.default.contentsOfDirectory(atPath: results.path))
    let others = expected.dropFirst().flatMap { [$0.movie] + $0.companions }
    #expect(left == Set(others + strangers + directories + links + [hidden]))
    #expect(try Data(contentsOf: unfinished) == movie)
    #expect(controller.exportHistory.map(\.outputURL.lastPathComponent) == expected.dropFirst().map(\.movie))
  }
}
