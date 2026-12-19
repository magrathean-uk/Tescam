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
    let controller = NativeExportController()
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
    #expect(FileManager.default.fileExists(atPath: fixture.outputURL.path))
    #expect(job.canRevealOutput)
    #expect(job.savedOutputURLs == [fixture.outputURL])
    #expect(job.failureReason == "Export cancelled. A partial video was saved.")
    #expect(job.presentation.title == "Partial Movie Saved")
    #expect(try #require(job.savedDuration) > 0)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
  }

  @Test func cancelWhileWaitingForAFrameBufferStopsPromptly() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController()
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
    let controller = NativeExportController()
    controller.exportTestHook = { stage in
      if stage == "afterFirstFrame" { DispatchQueue.main.sync { controller.cancelExport() } }
      if stage == "beforePublish" { throw NSError(domain: "TescamTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "disk full"]) }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(job.failureCategory == .cancelled)
    #expect(job.failureReason?.contains("could not be saved") == true)
    #expect(job.failureReason?.contains("disk full") == true)
    #expect(!job.canRevealOutput)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.root.url.path)
    #expect(!leftovers.contains { $0.hasPrefix(".tescam-export-") })
  }
}
