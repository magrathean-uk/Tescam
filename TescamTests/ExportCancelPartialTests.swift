import AVFoundation
import Foundation
import Testing
@testable import Tescam

/// Cancel and publication honesty in the render loop (#28).
@MainActor
struct ExportCancelPartialTests {
  @Test func cancelWhileTheWriterIsBusyKeepsThePartialLikeACancelAtTheLoopTop() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    // The writer stops accepting frames after the first one; the cancel lands
    // while append is waiting for it.
    controller.exportFaults.writerNotReadyAfterFrames = 1
    controller.exportTestHook = { stage in
      if stage == "writerWaiting" { DispatchQueue.main.sync { controller.cancelExport() } }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    #expect(job.canRevealOutput)
    #expect(job.savedOutputURLs.map(\.lastPathComponent).allSatisfy { $0.hasPrefix("out_partial_") })
    #expect(job.savedOutputURLs.count == 1)
    #expect(job.failureReason == "Export cancelled. A partial video was saved.")
    #expect(job.presentation.title == "Partial Video Saved")
    #expect(try #require(job.savedDuration) > 0)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
  }

  @Test func cancelWhileWaitingForAFrameBufferStopsPromptly() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.withholdPoolBuffers = true
    controller.exportFaults.onPoolWait = { DispatchQueue.main.sync { controller.cancelExport() } }
    let started = ContinuousClock.now
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    #expect(started.duration(to: .now) < .seconds(20), "must not sit out the 60 s buffer wait")

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(job.failureReason == "Export cancelled. No partial video was saved.")
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
  }

  @Test func aPartialThatCannotBeSavedIsReportedAsACancelWithoutAPartial() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "afterFirstFrame" { DispatchQueue.main.sync { controller.cancelExport() } }
      if stage == "beforePublish" { throw NSError(domain: "TescamTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "rename refused"]) }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(job.failureReason?.contains("could not be saved") == true)
    #expect(job.failureReason?.contains("rename refused") == true)
    #expect(!job.canRevealOutput)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
  }

  @Test func anErrorWhileRenderingKeepsWhatWasRendered() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "afterFirstFrame" {
        throw NSError(domain: "TescamTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "no frame buffer"])
      }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed && job.canRetry)
    let partial = try #require(job.savedOutputURLs.first)
    #expect(partial.lastPathComponent.contains("partial"))
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    #expect(job.presentation.title == "Export Failed, Partial Video Kept")
    #expect(job.presentation.detail.contains("no frame buffer"))
    #expect(job.presentation.detail.contains("saved as a partial video"))
  }

  @Test func aFailureThatSavesNothingSaysSo() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      if stage == "afterWriter" { throw NSError(domain: "TescamTests", code: 5) }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    let job = try #require(controller.currentJob)
    #expect(job.presentation.title == "Export Failed")
    #expect(job.presentation.detail.hasSuffix("No video was saved."))
  }

  @Test func recordingsThatDisappearStopTheExportInsteadOfTurningItBlack() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 2, seconds: 1)
    defer { try? fixture.root.remove() }
    let removed = ExportMemoryTests.Fixture.cameras.map {
      fixture.root.url.appendingPathComponent("synthetic_1-\($0.rawValue).mov")
    }
    let controller = NativeExportController.forTests()
    controller.exportTestHook = { stage in
      guard stage == "afterFirstFrame" else { return }
      for file in removed { try FileManager.default.removeItem(at: file) }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed)
    #expect(job.failureReason?.contains("can no longer be found") == true)
    let saved = try #require(job.savedDuration)
    #expect(saved > 0.8 && saved < 1.1, "the first recording is kept, no black minute follows: \(saved)")
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
  }

  // MARK: Name of a partial movie

  @Test func aPartialMovieIsNamedAfterTheRangeItCovers() throws {
    let utc = try #require(TimeZone(identifier: "UTC"))
    let start = Date(timeIntervalSince1970: 1_700_000_000)   // 2023-11-14 22:13:20 UTC
    func name(_ chosen: String) -> String {
      PartialMovieName.make(
        for: URL(fileURLWithPath: "/tmp/\(chosen)"), start: start, plannedEnd: start.addingTimeInterval(1800),
        end: start.addingTimeInterval(720), timeZone: utc
      )
    }
    #expect(name("tescam_2023-11-14_22-13-20_to_2023-11-14_22-43-20_evidence_hevc.mp4")
      == "tescam_2023-11-14_22-13-20_to_2023-11-14_22-25-20_evidence_hevc_partial.mp4")
    #expect(name("crash.mp4") == "crash_partial_2023-11-14_22-13-20_to_2023-11-14_22-25-20.mp4")
  }

  @Test func aFolderThatTakesOnlyTheChosenNameKeepsThePartialThere() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let chosen = root.url.appendingPathComponent("chosen.mp4")
    let staging = try NativeMovieStaging(destination: chosen, exclusiveRename: { source, target in
      URL(fileURLWithPath: target).lastPathComponent == "chosen.mp4" ? ExclusiveMove.kernelRename(source, target) : EPERM
    })
    try Data("movie".utf8).write(to: staging.movieURL)
    let result = staging.publishPartial(named: "chosen_partial.mp4")
    staging.cleanup()
    #expect(result.url == chosen)
    #expect(!result.isNamed)
    #expect(try Data(contentsOf: chosen) == Data("movie".utf8))
  }

  @Test func aPartialNeverReplacesTheChosenFileAndIsNotLost() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let chosen = root.url.appendingPathComponent("chosen.mp4")
    try Data("old movie".utf8).write(to: chosen)
    let staging = try NativeMovieStaging(destination: chosen, exclusiveRename: { source, target in
      URL(fileURLWithPath: target).lastPathComponent == "chosen.mp4" ? ExclusiveMove.kernelRename(source, target) : EPERM
    })
    try Data("movie".utf8).write(to: staging.movieURL)
    let result = staging.publishPartial(named: "chosen_partial.mp4")
    staging.cleanup()
    #expect(!result.isNamed)
    #expect(try Data(contentsOf: result.url) == Data("movie".utf8))
    #expect(try Data(contentsOf: chosen) == Data("old movie".utf8))
  }
}
