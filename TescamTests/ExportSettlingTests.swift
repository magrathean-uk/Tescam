import Combine
import Darwin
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

  /// Holds back answers of the system until it is opened.
  nonisolated private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var answers: [@Sendable () -> Void] = []

    var heldAnswers: Int { lock.withLock { answers.count } }

    func pass() async {
      await withCheckedContinuation { continuation in
        let passes = lock.withLock {
          if !isOpen { waiting.append(continuation) }
          return isOpen
        }
        if passes { continuation.resume() }
      }
    }

    func keep(_ answer: @escaping @Sendable () -> Void) {
      lock.withLock { answers.append(answer) }
    }

    func open() {
      let held = lock.withLock {
        isOpen = true
        defer { waiting = []; answers = [] }
        return (waiting, answers)
      }
      held.0.forEach { $0.resume() }
      held.1.forEach { $0() }
    }
  }

  private static func stagingFolders(in root: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(ExportLeftovers.folderPrefix) }
  }

  @Test(arguments: [(ExportLoad.videoTrack, false), (ExportLoad.videoTrack, true), (ExportLoad.geometry, false)])
  func aLoadThatDoesNotAnswerFailsTheExportAndKeepsAPartial(load: ExportLoad, onCPU: Bool) async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 2, seconds: 1)
    defer { try? fixture.root.remove() }
    let gate = Gate()
    defer { gate.open() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.forceCPUComposite = onCPU
    controller.exportFaults.loadLimit = .seconds(1)
    controller.exportFaults.holdLoad = { kind, url in
      if kind == load, url.lastPathComponent.hasPrefix("synthetic_1-") { await gate.pass() }
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .failed)
    #expect(job.failureReason?.contains("did not respond") == true, "\(job.failureReason ?? "")")
    #expect(job.missingFootage.isEmpty, "a load that was given up is not a missing camera")
    let partial = try #require(job.savedOutputURLs.first)
    #expect(partial.lastPathComponent.contains("partial"))
    let seconds = try await MovieReader.seconds(of: partial)
    #expect(abs(seconds - 1) < 0.09)
    #expect(job.evidenceFileURLs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    #expect(try Self.stagingFolders(in: fixture.root.url).isEmpty)

    // The late answer changes nothing.
    gate.open()
    #expect(controller.currentJob?.phase == .failed)
    #expect(controller.exportHistory.count == 1)
  }

  @Test func leavingTheScreenStopsAStalledFirstLoadBeforeAnyOutput() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let gate = Gate()
    defer { gate.open() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.stopGrace = .milliseconds(200)
    controller.exportFaults.holdLoad = { [weak controller] kind, _ in
      guard kind == .videoTrack else { return }
      await controller?.stopForBackground()
      await gate.pass()
    }
    controller.export(request: fixture.request)
    try #require(await waitForTerminalExport(controller, timeout: 20))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled && job.leftScreen)
    #expect(job.savedOutputURLs.isEmpty && job.evidenceFileURLs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    #expect(try Self.stagingFolders(in: fixture.root.url).isEmpty)
  }

  @Test func aWriterThatFinishesLateWithoutStopIsWaitedFor() async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let controller = NativeExportController.forTests()
    controller.exportFaults.stopGrace = .milliseconds(50)
    controller.exportFaults.holdFinish = { answer in
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250), execute: answer)
    }
    controller.export(request: fixture.request)
    #expect(await waitForTerminalExport(controller, timeout: 60))

    #expect(controller.currentJob?.phase == .completed)
    #expect(FileManager.default.fileExists(atPath: fixture.outputURL.path))
  }

  @Test(arguments: [false, true])
  func aWriterStalledAfterStopSavesNothingAndItsStagingIsLeftAlone(whileRendering: Bool) async throws {
    let fixture = try await ExportMemoryTests.Fixture.make(sets: 1, seconds: 1)
    defer { try? fixture.root.remove() }
    let gate = Gate()
    defer { gate.open() }
    let controller = NativeExportController.forTests()
    let directory = fixture.root.url.appendingPathComponent("notes", isDirectory: true)
    controller.exportFaults.noteDirectory = directory
    controller.exportFaults.stopGrace = .milliseconds(250)
    controller.exportFaults.holdFinish = { [weak controller] answer in
      gate.keep(answer)
      DispatchQueue.main.async { [weak controller] in controller?.cancelExport() }
    }
    var request = fixture.request
    let previous = Data("existing result".utf8)
    if whileRendering {
      // A source error sends the writer down the partial path. Stop during that finish.
      controller.exportTestHook = { stage in
        if stage == "afterFirstFrame" { throw CocoaError(.fileReadUnknown) }
      }
      try previous.write(to: fixture.outputURL)
      request.replacesExistingFile = true
    }
    var told = 0
    controller.export(request: request)
    controller.whenSettled { told += 1 }
    #expect(await waitForTerminalExport(controller, timeout: 60))

    let job = try #require(controller.currentJob)
    #expect(job.phase == .cancelled)
    #expect(job.failureReason?.contains("could not be saved") == true)
    #expect(!job.canRevealOutput && job.savedOutputURLs.isEmpty)
    #expect(gate.heldAnswers == 1)
    #expect(job.evidenceFileURLs.isEmpty && controller.exportHistory.isEmpty)
    if whileRendering {
      #expect(try Data(contentsOf: fixture.outputURL) == previous)
    } else {
      #expect(!FileManager.default.fileExists(atPath: fixture.outputURL.path))
    }
    let folders = try Self.stagingFolders(in: fixture.root.url)
    let folder = try #require(folders.first)
    #expect(folders.count == 1)
    let staging = fixture.root.url.appendingPathComponent(folder)
    let files = try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted()
    #expect(!files.isEmpty)

    // The note for the next launch is there and still locked.
    let notes = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    try #require(notes.count == 1)
    let note = notes[0]
    let contents = try JSONDecoder().decode(ExportFolderNote.Contents.self, from: Data(contentsOf: note))
    #expect(URL(fileURLWithPath: contents.folder).lastPathComponent == folder && contents.isReported)
    let descriptor = open(note.path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
    #expect(descriptor < 0)
    if descriptor >= 0 { close(descriptor) }

    // A cleanup pass skips the busy folder even after the late answer.
    gate.open()
    #expect(ExportLeftovers.remove(in: directory).isEmpty)
    controller.exportFaults.holdFinish = nil
    controller.exportTestHook = nil
    controller.retry(job)
    #expect(await waitForTerminalExport(controller, timeout: 60))
    #expect(controller.currentJob?.phase == .completed)
    #expect(told == 1)
    #expect(controller.exportHistory.map(\.outputURL) == [fixture.outputURL])
    let seconds = try await MovieReader.seconds(of: fixture.outputURL)
    #expect(abs(seconds - 1) <= 0.05)
    #expect(try Self.stagingFolders(in: fixture.root.url) == [folder])
    #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() == files)
    #expect(FileManager.default.fileExists(atPath: note.path))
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

  enum Ending: CaseIterable, Sendable {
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
      endSourceAccess: { _ in givenBack += 1 },
      logFileURL: fixture.root.url.appendingPathComponent("settling.log")
    )
    controller.exportFaults.allowSoftwareEncoder = true
    let notes = Notes()
    switch ending {
    case .completed: break
    case .failed: controller.exportFaults.driveFullAfterFrames = 5
    case .cancelled, .partial:
      controller.exportTestHook = { stage in
        guard stage == (ending == .partial ? "afterFirstFrame" : "afterWriter") else { return }
        DispatchQueue.main.sync {
          controller.whenSettled { notes.phases.append(controller.currentJob?.phase) }
          controller.cancelExport()
          notes.toldBeforeTheStop = notes.phases.count
        }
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
    let afterStop: [ExportJobPhase?] = phase == .cancelled ? [.cancelled] : []
    #expect(notes.toldBeforeTheStop == 0 && notes.phases == afterStop)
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
    #expect(notes.phases == afterStop)
  }
}
