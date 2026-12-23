import Foundation
import Testing
@testable import Tescam

struct MacCommandAvailabilityTests {
  private func enabled(_ command: MacCommand, _ context: MacCommandContext) -> Bool {
    MacCommandAvailability.isEnabled(command, in: context)
  }

  private var loaded: MacCommandContext {
    MacCommandContext(hasClips: true, hasSource: true, canGoToPreviousEvent: true, canGoToNextEvent: true)
  }

  @Test func nothingLoadedOffersOnlyOpeningAndLogs() {
    let empty = MacCommandContext()
    for command in MacCommand.allCases {
      let expected: Bool = [.openFolder, .showLogs].contains(command)
      #expect(enabled(command, empty) == expected, "\(command)")
    }
  }

  @Test func aLoadedRecordingEnablesTheWholeWorkflow() {
    for command in [MacCommand.openFolder, .reload, .exportRange, .togglePlay, .stepBack, .stepForward,
                    .previousEvent, .nextEvent, .restart, .setRangeStart, .setRangeEnd, .chooseRange,
                    .toggleEventBrowser, .findEvents, .chooseCamera, .showLogs] {
      #expect(enabled(command, loaded), "\(command)")
    }
    #expect(!enabled(.leaveDemo, loaded))
    #expect(!enabled(.cancelExport, loaded))
    #expect(!enabled(.revealLastExport, loaded))
  }

  @Test func demoCanLeaveButNeverExportOrReload() {
    var demo = loaded
    demo.isDemo = true
    demo.hasSource = false
    #expect(enabled(.leaveDemo, demo))
    #expect(!enabled(.exportRange, demo))
    #expect(!enabled(.reload, demo))
    #expect(enabled(.openFolder, demo))
    #expect(enabled(.togglePlay, demo))
  }

  @Test func anExportBlocksSourceChangesAndAnotherExportButNotCancel() {
    var running = loaded
    running.isExporting = true
    #expect(!enabled(.openFolder, running))
    #expect(!enabled(.reload, running))
    #expect(!enabled(.exportRange, running))
    #expect(enabled(.cancelExport, running))
  }

  @Test func playbackAndTheRangeRestWhileAnExportRuns() {
    var running = loaded
    running.isExporting = true
    for command in [MacCommand.togglePlay, .stepBack, .stepForward, .previousEvent, .nextEvent, .restart,
                    .setRangeStart, .setRangeEnd, .chooseRange] {
      #expect(!enabled(command, running), "\(command)")
    }
  }

  @Test func aBlockedPlanCannotBeExportedFromTheMenu() {
    var blocked = loaded
    blocked.isExportBlocked = true
    #expect(!enabled(.exportRange, blocked))
    #expect(enabled(.togglePlay, blocked))
  }

  @Test func transportYieldsToTextEditing() {
    var editing = loaded
    editing.isTextEditing = true
    for command in [MacCommand.togglePlay, .stepBack, .stepForward, .previousEvent, .nextEvent, .restart,
                    .setRangeStart, .setRangeEnd] {
      #expect(!enabled(command, editing), "\(command)")
    }
    // Everything that is not a bare key stays available while typing.
    #expect(enabled(.openFolder, editing))
    #expect(enabled(.exportRange, editing))
    #expect(enabled(.findEvents, editing))
  }

  @Test func transportYieldsToSheetsAndOtherWindows() {
    var sheet = loaded
    sheet.isSheetPresented = true
    #expect(!enabled(.togglePlay, sheet))
    #expect(!enabled(.openFolder, sheet))
    #expect(!enabled(.exportRange, sheet))
    #expect(!enabled(.toggleEventBrowser, sheet))
    #expect(!enabled(.findEvents, sheet))
    var otherWindow = loaded
    otherWindow.isMainWindowKey = false
    #expect(!enabled(.togglePlay, otherWindow))
    #expect(!enabled(.restart, otherWindow))
    #expect(enabled(.showLogs, otherWindow))
  }

  @Test func previousAndNextFollowWhatTheVisibleListAllows() {
    var atStart = loaded
    atStart.canGoToPreviousEvent = false
    #expect(!enabled(.previousEvent, atStart))
    #expect(enabled(.nextEvent, atStart))
    var noEvents = loaded
    noEvents.canGoToPreviousEvent = false
    noEvents.canGoToNextEvent = false
    #expect(!enabled(.previousEvent, noEvents))
    #expect(!enabled(.nextEvent, noEvents))
    #expect(enabled(.togglePlay, noEvents))
  }

  @Test func revealIsEnabledOnlyWithAnExistingOutput() {
    var context = loaded
    #expect(!enabled(.revealLastExport, context))
    context.hasRevealableExport = true
    #expect(enabled(.revealLastExport, context))
  }

  @Test func theEventBrowserTitleSaysWhatTheCommandWillDo() {
    #expect(MacCommandAvailability.eventBrowserTitle(isVisible: true) == "Hide Event Browser")
    #expect(MacCommandAvailability.eventBrowserTitle(isVisible: false) == "Show Event Browser")
  }
}

struct RevealTargetTests {
  private struct Job { var name: String; var files: [URL] }

  private func temporaryFile(_ name: String, in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data("x".utf8).write(to: url)
    return url
  }

  private func existing(_ job: Job) -> [URL] {
    job.files.filter { FileManager.default.fileExists(atPath: $0.path) }
  }

  @Test func theNewestJobWithAnExistingOutputWins() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let older = Job(name: "older", files: [try temporaryFile("older.mov", in: root.url)])
    let newer = Job(name: "newer", files: [try temporaryFile("newer.mov", in: root.url)])
    #expect(RevealTarget.newest(in: [newer, older], savedFiles: existing)?.name == "newer")
  }

  @Test func aFailedJobWithoutAFileIsSkipped() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let failed = Job(name: "failed", files: [root.url.appendingPathComponent("never-written.mov")])
    let good = Job(name: "good", files: [try temporaryFile("good.mov", in: root.url)])
    #expect(RevealTarget.newest(in: [failed, good], savedFiles: existing)?.name == "good")
  }

  @Test func aRemovedOutputFallsBackToTheNextMostRecentAndThenToNothing() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let olderFile = try temporaryFile("older.mov", in: root.url)
    let newerFile = try temporaryFile("newer.mov", in: root.url)
    let history = [Job(name: "newer", files: [newerFile]), Job(name: "older", files: [olderFile])]
    try FileManager.default.removeItem(at: newerFile)
    #expect(RevealTarget.newest(in: history, savedFiles: existing)?.name == "older")
    try FileManager.default.removeItem(at: olderFile)
    #expect(RevealTarget.newest(in: history, savedFiles: existing) == nil)
    #expect(RevealTarget.newest(in: [Job](), savedFiles: existing) == nil)
  }

  @Test func evidenceFilesAloneKeepAJobRevealable() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let evidence = try temporaryFile("evidence.json", in: root.url)
    let job = Job(name: "evidence", files: [root.url.appendingPathComponent("video-gone.mov"), evidence])
    #expect(RevealTarget.newest(in: [job], savedFiles: existing)?.name == "evidence")
  }
}
