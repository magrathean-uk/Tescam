import Combine
import Foundation
import Testing
@testable import Tescam

/// A second export while one runs, and whoever waits for an export to settle.
@MainActor
struct ExportSettlingTests {
  private final class Notes: @unchecked Sendable {
    var isDone = false
    var running: UUID?
    var phases: [ExportJobPhase?] = []
    var toldBeforeTheStop = 0
  }

  @Test func anExportStartedDuringAnotherIsRefused() async throws {
    let first = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? first.root.remove() }
    let second = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? second.root.remove() }
    let controller = NativeExportController.forTests()
    let notes = Notes()
    controller.exportTestHook = { stage in
      guard stage == "afterFirstFrame", !notes.isDone else { return }
      notes.isDone = true
      DispatchQueue.main.sync {
        controller.export(request: second.request)
        notes.running = controller.currentJob?.request.id
      }
    }
    controller.export(request: first.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))

    #expect(notes.running == first.request.id, "the running export goes on")
    #expect(controller.currentJob?.request.id == first.request.id)
    #expect(controller.currentJob?.phase == .completed)
    #expect(controller.exportHistory.map(\.outputURL) == [first.outputURL])
    #expect(!FileManager.default.fileExists(atPath: second.outputURL.path))
    let length = try await MovieReader.seconds(of: first.outputURL)
    #expect(abs(length - 1) <= 0.05, "\(length)")
  }

  @Test func whoeverWaitsForAStopIsToldOnceAndAfterTheResultIsKnown() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    let notes = Notes()
    controller.exportTestHook = { stage in
      guard stage == "afterFirstFrame", !notes.isDone else { return }
      notes.isDone = true
      DispatchQueue.main.sync {
        controller.whenSettled { notes.phases.append(controller.currentJob?.phase) }
        controller.cancelExport()
        notes.toldBeforeTheStop = notes.phases.count
      }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    #expect(notes.toldBeforeTheStop == 0, "the stop was only requested")
    #expect(notes.phases == [.cancelled])

    // It belonged to that export, not to the next one.
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller))
    #expect(controller.currentJob?.phase == .completed)
    #expect(notes.phases == [.cancelled])
  }

  enum Ending: CaseIterable {
    case completed, failed, cancelled, partial
  }

  /// Every announcement of a result looks at its files and at those of all earlier
  /// ones, so there is one, and by then the export holds no access any more.
  @Test(arguments: Ending.allCases)
  func anExportAnnouncesItsResultOnceAfterGivingBackItsAccess(ending: Ending) async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let source = fixture.request
    let request = ExportRequest(
      sets: source.sets, outputURL: source.outputURL, preset: source.preset, enabledCameras: source.enabledCameras,
      trimStartSeconds: source.trimStartSeconds, trimEndSeconds: source.trimEndSeconds,
      trimStartDate: source.trimStartDate, trimEndDate: source.trimEndDate,
      selectedRangeText: source.selectedRangeText, partialClipCount: 0, evidenceSourceRoots: [fixture.root.url]
    )
    var taken = 0
    var givenBack = 0
    let controller = NativeExportController(
      beginSourceAccess: { taken += 1; return $0 },
      endSourceAccess: { _ in givenBack += 1 }
    )
    controller.exportFaults.allowSoftwareEncoder = true
    switch ending {
    case .completed: break
    case .failed: controller.exportFaults.driveFullAfterFrames = 5
    case .cancelled, .partial:
      controller.exportTestHook = { stage in
        guard stage == (ending == .partial ? "afterFirstFrame" : "afterWriter") else { return }
        DispatchQueue.main.sync { controller.cancelExport() }
      }
    }

    var results: [ExportJobPhase] = []
    var heldAtResult: [Int] = []
    var histories: [Int] = []
    let jobs = controller.$currentJob.sink { job in
      guard let job, job.isTerminal else { return }
      results.append(job.phase)
      heldAtResult.append(taken - givenBack)
    }
    let history = controller.$exportHistory.dropFirst().sink { histories.append($0.count) }
    defer {
      jobs.cancel()
      history.cancel()
    }

    controller.export(request: request)
    var told = [0, 0]
    controller.whenSettled { told[0] += 1 }
    controller.whenSettled { told[1] += 1 }
    #expect(await waitForTerminalExport(controller, timeout: 60))

    let phase: ExportJobPhase = switch ending {
    case .completed: .completed
    case .failed: .failed
    case .cancelled, .partial: .cancelled
    }
    let isKept = ending == .completed || ending == .partial
    #expect(results == [phase])
    #expect(heldAtResult == [0])
    #expect(histories == [isKept ? 1 : 0])
    #expect(told == [1, 1])
    #expect(taken == 1 && givenBack == 1)
    let job = try #require(controller.currentJob)
    #expect(job.savedOutputURLs.isEmpty != isKept)
    #expect((job.savedDuration != nil) == (ending == .partial))

    // Another try is announced once as well and takes and gives back its own access.
    controller.exportFaults.driveFullAfterFrames = nil
    controller.exportTestHook = nil
    // The first movie made room for the second, so both entries lead to the file there.
    if ending == .completed { try FileManager.default.removeItem(at: fixture.outputURL) }
    controller.retry(job)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    #expect(results == [phase, .completed])
    #expect(heldAtResult == [0, 0])
    #expect(histories == (isKept ? [1, 2] : [0, 1]))
    #expect(told == [1, 1])
    #expect(taken == 2 && givenBack == 2)
  }
}
