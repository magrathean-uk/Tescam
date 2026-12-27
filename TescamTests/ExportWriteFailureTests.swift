import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Tescam

/// A drive that fills up while the movie is written, and the checks before it.
@MainActor
struct ExportWriteFailureTests {
  enum Moment: CaseIterable {
    case duringTheRender, whileClosingTheFile
  }

  @Test(arguments: Moment.allCases)
  func aFullDriveFailsTheExportAndLeavesNothingBehind(moment: Moment) async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    func files() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)) }
    let before = try files()
    let controller = NativeExportController.forTests()
    switch moment {
    case .duringTheRender: controller.exportFaults.driveFullAfterFrames = 5
    case .whileClosingTheFile: controller.exportFaults.driveFullAtFinish = true
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed && job.canRetry)
    let reason = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)).localizedDescription
    #expect(job.failureReason == reason)
    #expect(job.presentation.title == "Export Failed")
    #expect(job.presentation.detail.contains(reason))
    #expect(job.presentation.detail.hasSuffix("No video was saved."))
    #expect(!job.canRevealOutput && job.savedOutputURLs.isEmpty)
    #expect(try files() == before, "neither a movie nor a staging folder is left")

    // With room again the same export goes through.
    controller.exportFaults.driveFullAfterFrames = nil
    controller.exportFaults.driveFullAtFinish = false
    controller.retry(job)
    #expect(await waitForTerminalExport(controller))
    #expect(controller.currentJob?.phase == .completed)
    #expect(fixture.outputSize > 0)
  }

  /// The movie is written in pieces. What was whole when the drive filled up stays.
  @Test(arguments: Moment.allCases)
  func aDriveThatFillsUpLateLeavesWhatWasWritten(moment: Moment) async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 6)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    switch moment {
    // At 36.027 frames a second, 5 s into the movie.
    case .duringTheRender: controller.exportFaults.driveFullAfterFrames = 180
    case .whileClosingTheFile: controller.exportFaults.driveFullAtFinish = true
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed && job.canRetry)
    #expect(job.failureReason == NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)).localizedDescription)
    #expect(job.presentation.title == "Export Failed, Partial Video Kept")
    #expect(job.savedOutputURLs.count == 1)
    let partial = try #require(job.savedOutputURLs.first)
    #expect(partial.lastPathComponent.hasPrefix("out_partial_"))
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path), "it never looks finished")
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })

    // Every picture of the length it names can be decoded.
    let saved = try #require(job.savedDuration)
    #expect(saved > 1.9 && saved <= 6.1)
    let pictures = try await decodedPictures(in: partial)
    #expect(abs(Double(pictures) - saved * 36.027) <= 2, "\(pictures) pictures in \(saved) s")
  }

  /// A stop closes the file. When even that fails, the whole pieces are still kept.
  @Test func aStopWhoseFileCannotBeClosedKeepsWhatWasWritten() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 6)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.writerNotReadyAfterFrames = 180
    controller.exportFaults.driveFullAtFinish = true
    controller.exportTestHook = { stage in
      // Not at an earlier wait for a busy encoder, when no piece is written yet.
      if stage == "writerHeld" { DispatchQueue.main.sync { controller.cancelExport() } }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(job.presentation.title == "Partial Video Saved")
    let partial = try #require(job.savedOutputURLs.first)
    #expect(partial.lastPathComponent.hasPrefix("out_partial_"))
    #expect(try await decodedPictures(in: partial) > 60)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
  }

  /// Players and editors get an ordinary movie, not one in pieces.
  @Test func aFinishedMovieIsInOnePiece() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 3)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    #expect(controller.currentJob?.phase == .completed)
    let boxes = try topLevelBoxes(of: fixture.outputURL)
    #expect(boxes.filter { $0 == "moov" }.count == 1)
    #expect(!boxes.contains("moof"), "\(boxes)")
    #expect(try await decodedPictures(in: fixture.outputURL) == ExportFrameCount.frames(seconds: 3, fps: 36.027))
  }

  private func decodedPictures(in url: URL) async throws -> Int {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    )
    reader.add(output)
    #expect(reader.startReading())
    var count = 0
    while let sample = output.copyNextSampleBuffer() {
      if CMSampleBufferGetImageBuffer(sample) != nil { count += 1 }
    }
    #expect(reader.status == .completed)
    return count
  }

  private func topLevelBoxes(of url: URL) throws -> [String] {
    let data = try Data(contentsOf: url)
    func number(at offset: Int, bytes: Int) -> Int {
      data[offset..<offset + bytes].reduce(0) { $0 << 8 | Int($1) }
    }
    var names: [String] = []
    var offset = 0
    while offset + 16 <= data.count {
      names.append(String(decoding: data[offset + 4..<offset + 8], as: UTF8.self))
      let short = number(at: offset, bytes: 4)
      let length = short == 1 ? number(at: offset + 8, bytes: 8) : short
      guard length >= 8 else { break }
      offset += length
    }
    return names
  }

  // MARK: The real checks of the destination

  private let access = FileManagerExportPreflightFileAccess()

  @Test(.enabled(if: geteuid() != 0, "The administrator may write anywhere."))
  func aFolderWithoutWritePermissionIsRefusedAndLeftAlone() throws {
    let root = try TemporaryDirectory.make()
    let folder = root.url.appendingPathComponent("locked", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
      try? root.remove()
    }
    #expect(!access.canWrite(to: folder.appendingPathComponent("movie.mp4")))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    // Its free space can still be told.
    #expect(try #require(access.availableCapacity(forWritingTo: folder.appendingPathComponent("movie.mp4"))) > 0)
  }

  @Test func freeSpaceIsKnownForAFolderThatExistsOnly() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    #expect(try #require(access.availableCapacity(forWritingTo: root.url.appendingPathComponent("movie.mp4"))) > 0)
    let missing = root.url.appendingPathComponent("missing", isDirectory: true).appendingPathComponent("movie.mp4")
    #expect(access.availableCapacity(forWritingTo: missing) == nil)
  }
}
