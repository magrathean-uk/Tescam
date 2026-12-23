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
