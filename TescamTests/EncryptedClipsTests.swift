import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// Recordings that the car encrypted: which files count as such, what is said about
/// them and what the app does with a drive that has some. All files are made up.
@MainActor
struct EncryptedClipsTests {
  /// Bytes that do not begin like an MP4, as of an encrypted recording.
  private static let scrambled = Data((0..<32).map { UInt8($0) })
  /// The first bytes of an ordinary MP4.
  private static let ordinary = Data([0, 0, 0, 24]) + Data("ftypisom".utf8)

  private nonisolated static let probe: @Sendable (URL) -> ClipAssetProbe = { _ in
    ClipAssetProbe(duration: 60, naturalSize: CGSize(width: 1280, height: 960), frameRate: 36.027)
  }

  @discardableResult
  private func write(_ path: String, in root: URL, _ data: Data) throws -> URL {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    return url
  }

  private func index(_ inputs: [URL]) throws -> ClipIndex {
    try ClipIndexer.index(inputURLs: inputs, probe: Self.probe)
  }

  /// The count in the error of a scan that found nothing but encrypted clips.
  private func encryptedOnlyCount(_ inputs: [URL]) -> Int? {
    do {
      _ = try index(inputs)
    } catch ClipIndexError.onlyEncryptedClips(let count, _) {
      return count
    } catch {
      return nil
    }
    return nil
  }

  private let clip = "2026-05-01_12-00-00-front.mp4"
  private let later = "2026-05-01_12-02-00-front.mp4"

  // MARK: Scan

  @Test func aDriveWithOnlyEncryptedClipsSaysHowMany() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write("TeslaCam/EncryptedClips/\(clip)", in: root.url, Self.scrambled)
    // Any base name and either extension in any case. Such a name is not a rejected one.
    try write("TeslaCam/EncryptedClips/a/anything.MOV", in: root.url, Self.scrambled)
    try write("TeslaCam/EncryptedClips/a/2026-13-99_99-99-99-front.Mp4", in: root.url, Self.scrambled)
    try write("TeslaCam/EncryptedClips/notes.txt", in: root.url, Self.scrambled)
    #expect(encryptedOnlyCount([root.url]) == 3)
  }

  @Test func aMixedDriveOpensAndCountsEachEncryptedClipOnce() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write("TeslaCam/RecentClips/\(clip)", in: root.url, Self.scrambled)
    let hidden = try write("TeslaCam/EncryptedClips/\(clip)", in: root.url, Self.scrambled)
    try write("TeslaCam/EncryptedClips/.\(clip)", in: root.url, Self.scrambled)
    try FileManager.default.createSymbolicLink(
      at: root.url.appendingPathComponent("TeslaCam/EncryptedClips/link.mp4"), withDestinationURL: hidden
    )
    // The folder is chosen twice over: by itself and through the drive.
    let found = try index([root.url, hidden.deletingLastPathComponent()])
    #expect(found.sets.count == 1)
    #expect(found.notes.encryptedClipCount == 1)
    #expect(found.notes.rejectedNameCount == 0)
    #expect(found.duplicateSummary.duplicateFileCount == 0)
  }

  @Test func filesOutsideSuchAFolderFollowTheNormalRules() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write("TeslaCam/RecentClips/\(clip)", in: root.url, Self.scrambled)
    try write("TeslaCam/EncryptedClipsOld/\(later)", in: root.url, Data())
    let found = try index([root.url])
    #expect(found.sets.count == 2)
    #expect(found.notes.encryptedClipCount == 0)
  }

  @Test func theFolderCountsWhereverItIsInThePath() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = try write("encryptedCLIPS/inside/\(clip)", in: root.url, Self.scrambled)
    let top = root.url.appendingPathComponent("encryptedCLIPS", isDirectory: true)
    #expect(encryptedOnlyCount([top]) == 1)
    #expect(encryptedOnlyCount([file.deletingLastPathComponent()]) == 1)
    #expect(encryptedOnlyCount([file]) == 1)
    let odd = try write("EncryptedClips/holiday.mov", in: root.url.appendingPathComponent("b"), Self.scrambled)
    #expect(encryptedOnlyCount([odd]) == 1)
  }

  @Test func theRealFolderNameCountsBehindALinkAndHiddenFilesDoNot() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let locked = try write("EncryptedClips/\(clip)", in: root.url, Self.scrambled)
    let plain = try write("RecentClips/\(clip)", in: root.url, Self.scrambled)
    let toLocked = root.url.appendingPathComponent("link", isDirectory: true)
    let toPlain = root.url.appendingPathComponent("other/EncryptedClips", isDirectory: true)
    try FileManager.default.createDirectory(at: toPlain.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: toLocked, withDestinationURL: locked.deletingLastPathComponent())
    try FileManager.default.createSymbolicLink(at: toPlain, withDestinationURL: plain.deletingLastPathComponent())
    #expect(ClipIndexer.isEncryptedClip(toLocked.appendingPathComponent(clip)))
    #expect(!ClipIndexer.isEncryptedClip(toPlain.appendingPathComponent(clip)))
    #expect(!ClipIndexer.isEncryptedClip(try write("EncryptedClips/._\(clip)", in: root.url, Self.scrambled)))
  }

  @Test func aDecryptedClipInTheFolderIsAnOrdinaryOne() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = try write("EncryptedClips/\(clip)", in: root.url, Self.ordinary)
    for inputs in [[root.url], [file]] {
      let found = try index(inputs)
      #expect(found.sets.count == 1)
      #expect(found.notes.encryptedClipCount == 0)
    }
  }

  @Test func shortAndEmptyFilesAreEncrypted() throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    try write("EncryptedClips/empty.mp4", in: root.url, Data())
    try write("EncryptedClips/short.mp4", in: root.url, Data([0, 0, 0, 24]) + Data("fty".utf8))
    #expect(encryptedOnlyCount([root.url]) == 2)
    let whole = try write("EncryptedClips/eight.mp4", in: root.url, Data([0, 0, 0, 24]) + Data("ftyp".utf8))
    #expect(!ClipIndexer.isEncryptedClip(whole))
  }

  @Test func aFileThatCannotBeOpenedIsNotCounted() throws {
    let root = try TemporaryDirectory.make()
    let file = try write("EncryptedClips/\(clip)", in: root.url, Self.scrambled)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
      try? root.remove()
    }
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    let found = try index([root.url])
    #expect(found.sets.count == 1)
    #expect(found.notes.encryptedClipCount == 0)
  }

  // MARK: Words

  @Test func theFailureNamesTheSourceAndBothWaysOut() {
    let failure = SourceFailure(ClipIndexError.onlyEncryptedClips(count: 4, isPartial: false))
    #expect(failure == .onlyEncryptedClips(count: 4, isPartial: false))
    let one = failure.message(names: ["Drive"])
    #expect(one.hasPrefix("“Drive” holds only encrypted recordings (4 clips) that"))
    #expect(one.contains("dashcam.tesla.com"))
    #expect(one.contains("Tesla account that was linked to the car"))
    #expect(one.contains("Controls > Safety > Encrypt Dashcam Recordings"))
    #expect(one.hasSuffix(EncryptedClipsText.waysOut(count: 4)))
    let single = SourceFailure.onlyEncryptedClips(count: 1, isPartial: false).message(names: ["Drive"])
    #expect(single.contains("(1 clip)"))
    #expect(single.hasSuffix(EncryptedClipsText.waysOut(count: 1)))
    #expect(failure.message(names: ["A", "B"]).hasPrefix("“A”, “B” hold only"))
    let partial = SourceFailure(ClipIndexError.onlyEncryptedClips(count: 4, isPartial: true)).message(names: ["Drive"])
    #expect(!partial.contains("holds only"))
    #expect(partial.contains("(4 clips)"))
    #expect(partial.contains("could not be read and may hold others"))
    #expect(partial.contains("dashcam.tesla.com"))
  }

  @Test func theNoticeHasSingularAndPluralForms() {
    #expect(EncryptedClipsText.noticeTitle(count: 1) == "1 encrypted clip is not shown")
    #expect(EncryptedClipsText.noticeTitle(count: 12) == "12 encrypted clips are not shown")
    #expect(EncryptedClipsText.waysOut(count: 1).hasPrefix("To watch it, decrypt it"))
    #expect(EncryptedClipsText.waysOut(count: 12).hasPrefix("To watch them, decrypt them"))
  }

  @Test func coverageCountsThemAndDoesNotCallTheTimeUnrecorded() {
    var notes = ScanNotes()
    notes.encryptedClipCount = 1
    let jump = CoverageReport.make(
      gapCount: 1, skippedSeconds: 60, incompleteSpanCount: 0, excludedCameraCount: 0, notes: notes
    )
    #expect(jump.warningLine == "1 encrypted clip left out · 1 clock jump · 1 min without clips")
    notes.encryptedClipCount = 3
    let gaps = CoverageReport.make(gapCount: 2, incompleteSpanCount: 0, excludedCameraCount: 0, notes: notes)
    #expect(gaps.warningLine == "3 encrypted clips left out · 2 gaps without clips")
  }

  // MARK: App

  /// An app that scans for real, without reading any media.
  @MainActor
  private struct Harness {
    let state: AppState
    let store: SourceStore
    let defaults: UserDefaults
    let suite: String

    func remove() {
      state.shutdownForTermination()
      state.playback.stop()
      defaults.removePersistentDomain(forName: suite)
    }
  }

  private func makeApp() throws -> Harness {
    let suite = "TescamTests.encrypted.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    let probe = Self.probe
    let state = AppState(sourceStore: store, scanRunner: { urls, finish in
      finish(Result { try ClipIndexer.index(inputURLs: urls, probe: probe) })
    })
    return Harness(state: state, store: store, defaults: defaults, suite: suite)
  }

  private func settle() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
  }

  private struct Drives {
    let root: TemporaryDirectory
    let mixed: URL
    let encrypted: URL
    let ordinary: URL
  }

  private func makeDrives() throws -> Drives {
    let root = try TemporaryDirectory.make()
    let drives = Drives(
      root: root,
      mixed: root.url.appendingPathComponent("mixed", isDirectory: true),
      encrypted: root.url.appendingPathComponent("locked", isDirectory: true),
      ordinary: root.url.appendingPathComponent("plain", isDirectory: true)
    )
    try write("RecentClips/\(clip)", in: drives.mixed, Self.ordinary)
    try write("EncryptedClips/\(later)", in: drives.mixed, Self.scrambled)
    try write("EncryptedClips/\(clip)", in: drives.encrypted, Self.scrambled)
    try write("RecentClips/\(clip)", in: drives.ordinary, Self.ordinary)
    return drives
  }

  @Test func theNoticeFollowsTheOpenedSourceAndCanBeDismissed() async throws {
    let drives = try makeDrives()
    defer { try? drives.root.remove() }
    let app = try makeApp()
    defer { app.remove() }
    let state = app.state

    state.indexSources([drives.mixed])
    await settle()
    #expect(state.clipSets.count == 1)
    #expect(state.encryptedClipNotice == 1)
    #expect(state.scanNotes.encryptedClipCount == 1)

    state.dismissEncryptedClipNotice()
    #expect(state.encryptedClipNotice == nil)
    #expect(state.scanNotes.encryptedClipCount == 1)
    state.reloadSources()
    await settle()
    #expect(state.encryptedClipNotice == 1)

    state.indexSources([drives.ordinary])
    await settle()
    #expect(state.encryptedClipNotice == nil)

    state.indexSources([drives.mixed])
    await settle()
    state.loadDemoTimeline()
    #expect(state.encryptedClipNotice == nil)
  }

  @Test func anEncryptedDriveLeavesTheTimelineAndSaysWhy() async throws {
    let drives = try makeDrives()
    defer { try? drives.root.remove() }
    let app = try makeApp()
    defer { app.remove() }
    let state = app.state

    state.indexSources([drives.mixed])
    await settle()
    state.indexSources([drives.encrypted])
    await settle()
    #expect(state.rootURL?.lastPathComponent == "mixed")
    #expect(state.encryptedClipNotice == 1)
    #expect(state.showError)
    #expect(state.errorMessage.hasPrefix("“locked” holds only encrypted recordings"))

    // A single file with a name that no recording has still gets the reason.
    let file = try write("EncryptedClips/holiday.mp4", in: drives.root.url, Self.scrambled)
    state.indexSources([file])
    await settle()
    #expect(state.errorMessage.hasPrefix("“holiday.mp4” holds only encrypted recordings"))
  }

  @Test func aRestorationShowsNoNoticeForAMixedDrive() async throws {
    let drives = try makeDrives()
    defer { try? drives.root.remove() }
    let app = try makeApp()
    defer { app.remove() }
    app.store.rememberBookmarks(for: [drives.mixed])

    app.state.restoreLastSourcesAtLaunch()
    await settle()
    #expect(app.state.clipSets.count == 1)
    #expect(app.state.scanNotes.encryptedClipCount == 1)
    #expect(app.state.encryptedClipNotice == nil)
  }

  @Test func aRestorationOfAnEncryptedDriveDoesNotBlameTheDrive() async throws {
    let drives = try makeDrives()
    defer { try? drives.root.remove() }
    let app = try makeApp()
    defer { app.remove() }
    app.store.rememberBookmarks(for: [drives.encrypted])

    app.state.restoreLastSourcesAtLaunch()
    await settle()
    let report = try #require(app.state.restorationReport)
    #expect(report.encryptedFailure == .onlyEncryptedClips(count: 1, isPartial: false))
    #expect(report.title == "The previous folder has encrypted recordings")
    #expect(report.message.contains("dashcam.tesla.com"))
    #expect(!report.message.contains("the drive and try again"))
    #expect(!app.state.showError)
  }

  @Test func aRestorationOfALockedDriveSaysWhatCouldNotBeRead() async throws {
    let drives = try makeDrives()
    let locked = drives.ordinary.appendingPathComponent("RecentClips", isDirectory: true)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
      try? drives.root.remove()
    }
    let app = try makeApp()
    defer { app.remove() }
    app.store.rememberBookmarks(for: [drives.ordinary])
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

    app.state.restoreLastSourcesAtLaunch()
    await settle()
    let report = try #require(app.state.restorationReport)
    #expect(report.encryptedFailure == nil)
    #expect(report.unreadableItems.map(\.url.lastPathComponent) == ["RecentClips"])
    #expect(report.message.contains("1 folder could not be read: RecentClips."))
  }
}
