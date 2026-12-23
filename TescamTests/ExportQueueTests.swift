import Foundation
import Testing
@testable import Tescam

/// What follows when an export settles: the next one in the queue, and whoever waits to quit.
@MainActor
struct ExportQueueTests {
  private final class Notes: @unchecked Sendable {
    var isDone = false
    var running: UUID?
    var waiting: [UUID] = []
    var phases: [ExportJobPhase?] = []
    var toldBeforeTheStop = 0
  }

  @Test func anExportQueuedDuringAnotherStartsWhenThatOneIsDone() async throws {
    let first = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? first.root.remove() }
    let second = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? second.root.remove() }
    let controller = NativeExportController()
    let notes = Notes()
    controller.exportTestHook = { stage in
      guard stage == "afterFirstFrame", !notes.isDone else { return }
      notes.isDone = true
      DispatchQueue.main.sync {
        controller.enqueue(request: second.request)
        notes.running = controller.currentJob?.request.id
        notes.waiting = controller.queuedRequests.map(\.id)
      }
    }
    controller.export(request: first.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))

    #expect(notes.running == first.request.id, "the running export goes on")
    #expect(notes.waiting == [second.request.id])
    // The first job hands over in the same step in which it ends.
    #expect(controller.currentJob?.request.id == second.request.id)
    #expect(controller.currentJob?.phase == .completed)
    #expect(controller.queuedRequests.isEmpty)
    #expect(controller.exportHistory.map(\.outputURL) == [second.outputURL, first.outputURL])
    for movie in [first.outputURL, second.outputURL] {
      let length = try await MovieReader.seconds(of: movie)
      #expect(abs(length - 1) <= 0.05, "\(length)")
    }
  }

  @Test func whoeverWaitsForAStopIsToldOnceAndAfterTheResultIsKnown() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 2)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController()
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
