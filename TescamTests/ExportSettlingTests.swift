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
}
