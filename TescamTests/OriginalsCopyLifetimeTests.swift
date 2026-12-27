import Foundation
import Testing
@testable import Tescam

/// iPhone and iPad lock and suspend the app, so a copy of the originals keeps the
/// screen awake and stops by itself before its background time runs out.
@MainActor
struct OriginalsCopyLifetimeTests {
  /// Stands for the idle timer of the device.
  @MainActor private final class Device {
    var isIdleTimerDisabled = false
    private(set) lazy var screen = ScreenAwake(
      isDisabled: { self.isIdleTimerDisabled }, setDisabled: { self.isIdleTimerDisabled = $0 }
    )
  }

  /// Stands for the background time the system gives.
  @MainActor private final class System {
    var secondsLeft: TimeInterval = 100
    var begun = 0
    var ended = 0
    var expire: (@MainActor @Sendable () -> Void)?
    var atEnd: () -> Void = {}
    private(set) lazy var watch = BackgroundTimeWatch(
      begin: { self.begun += 1; self.expire = $0; return true },
      end: { self.ended += 1; self.atEnd() },
      remaining: { self.secondsLeft },
      interval: .milliseconds(5)
    )
  }

  @MainActor private struct Drive {
    let root: TemporaryDirectory
    let source: URL
    let destination: URL
    let clips: [URL]
    let state: AppState
    let device = Device()
    let system = System()
    /// Set by the thread of the copy once the first file is in the new folder.
    let isHeld = AtomicFlag()
    let release = AtomicFlag()

    var folders: [String] {
      (try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []
    }
  }

  private func drive() throws -> Drive {
    let root = try TemporaryDirectory.make()
    let source = root.url.appendingPathComponent("drive", isDirectory: true)
    let destination = root.url.appendingPathComponent("destination", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let clips = try ["front", "back", "left_repeater"].map { camera in
      let url = source.appendingPathComponent("minute-\(camera).mp4")
      try Data("recording of \(camera)".utf8).write(to: url)
      return url
    }
    let state = AppState()
    state.sourceURLs = [source]
    state.clipSets = [ClipSet(
      timestamp: "minute", date: Date(timeIntervalSince1970: 1_700_000_000), duration: 60,
      files: [.front: clips[0], .back: clips[1], .left_repeater: clips[2]]
    )]
    state.rebuildTimelineForTesting()
    let drive = Drive(root: root, source: source, destination: destination, clips: clips, state: state)
    state.screenAwake = drive.device.screen
    state.copyBackgroundWatch = drive.system.watch
    return drive
  }

  /// Starts a copy that waits after its first file until it is released or told to stop.
  private func startHeldCopy(_ drive: Drive, afterFirstFile: @escaping @Sendable () -> Void = {}) async throws {
    let isHeld = drive.isHeld
    let release = drive.release
    drive.state.originalsCopySeam = { done, cancel in
      guard done == 1 else { return }
      afterFirstFile()
      isHeld.value = true
      let deadline = Date().addingTimeInterval(20)
      while !release.value, !cancel.value, Date() < deadline { usleep(1000) }
    }
    drive.state.copyOriginalClips { $0(drive.destination) }
    try await until { isHeld.value }
  }

  private func until(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(20)
    while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition())
  }

  private func expectUntouched(_ drive: Drive) throws {
    for (clip, camera) in zip(drive.clips, ["front", "back", "left_repeater"]) {
      #expect(try Data(contentsOf: clip) == Data("recording of \(camera)".utf8))
    }
  }

  private func message(_ drive: Drive) -> (text: String, isComplete: Bool)? {
    guard case .finished(let text, let isComplete)? = drive.state.originalsCopy else { return nil }
    return (text, isComplete)
  }

  @Test func twoHoldersDoNotSwitchEachOtherOff() {
    let device = Device()
    let first = device.screen.hold()
    let second = device.screen.hold()
    first.release()
    first.release()
    #expect(device.isIdleTimerDisabled)
    second.release()
    #expect(!device.isIdleTimerDisabled)

    // What was set before stays set.
    device.isIdleTimerDisabled = true
    device.screen.hold().release()
    #expect(device.isIdleTimerDisabled)
  }

  @Test func theScreenStaysAwakeUntilTheCopyIsDone() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    try await startHeldCopy(drive)
    #expect(drive.device.isIdleTimerDisabled)
    drive.release.value = true
    try await until { !drive.state.isCopyingOriginals }
    #expect(!drive.device.isIdleTimerDisabled)
    #expect(message(drive)?.isComplete == true)
  }

  @Test func theScreenMaySleepAgainAfterAFailureAndAfterACancel() async throws {
    let failing = try drive()
    defer { try? failing.root.remove() }
    let missing = failing.clips[2]
    try await startHeldCopy(failing) { try? FileManager.default.removeItem(at: missing) }
    #expect(failing.device.isIdleTimerDisabled)
    failing.release.value = true
    try await until { !failing.state.isCopyingOriginals }
    #expect(message(failing)?.isComplete == false)
    #expect(!failing.device.isIdleTimerDisabled)

    let cancelled = try drive()
    defer { try? cancelled.root.remove() }
    try await startHeldCopy(cancelled)
    #expect(cancelled.device.isIdleTimerDisabled)
    cancelled.state.cancelCopyingOriginals()
    try await until { !cancelled.state.isCopyingOriginals }
    #expect(cancelled.state.originalsCopy == nil)
    #expect(!cancelled.device.isIdleTimerDisabled)
  }

  @Test func littleBackgroundTimeStopsTheCopyAndSaysWhy() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    try await startHeldCopy(drive)
    #expect(drive.folders.contains { $0.hasSuffix(OriginalClips.incompleteMark) })
    drive.state.sceneMoved(toBackground: true)
    #expect(drive.system.begun == 1)
    drive.system.secondsLeft = 7
    try await until { !drive.state.isCopyingOriginals }

    #expect(drive.folders.isEmpty)
    let shown = try #require(message(drive))
    #expect(!shown.isComplete)
    #expect(shown.text.contains("Tescam was not on the screen"))
    #expect(shown.text.contains("Nothing was kept"))
    #expect(shown.text.contains("Keep Tescam open"))
    #expect(drive.system.ended == 1)
    #expect(!drive.device.isIdleTimerDisabled)
    try expectUntouched(drive)
  }

  @Test func theExpiredTimeIsGivenBackOnlyOnceTheFolderIsGone() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    try await startHeldCopy(drive)
    drive.state.sceneMoved(toBackground: true)
    var leftAtEnd: [String]?
    drive.system.atEnd = { leftAtEnd = drive.folders }
    // On a busy computer the thread of the copy may get its turn late.
    drive.state.copySettleLimit = 20
    let expire = try #require(drive.system.expire)
    expire()
    // Already at the return of the handler, after which the app may be suspended.
    #expect(drive.system.ended == 1)
    #expect(leftAtEnd == [])
    try await until { !drive.state.isCopyingOriginals }
    #expect(message(drive)?.text.contains("Tescam was not on the screen") == true)
    #expect(drive.system.ended == 1)
    try expectUntouched(drive)
  }

  @Test func comingBackInTimeLetsTheCopyFinish() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    try await startHeldCopy(drive)
    drive.state.sceneMoved(toBackground: true)
    drive.state.sceneMoved(toBackground: false)
    #expect(drive.system.begun == 1)
    #expect(drive.system.ended == 1)
    // The watch is over, so what the system says now stops nothing.
    drive.system.secondsLeft = 0
    drive.release.value = true
    try await until { !drive.state.isCopyingOriginals }
    #expect(message(drive)?.isComplete == true)
    #expect(drive.system.ended == 1)
  }

  @Test func aCancelByTheUserStaysWithoutAMessage() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    try await startHeldCopy(drive)
    drive.state.cancelCopyingOriginals()
    drive.system.secondsLeft = 0
    drive.state.sceneMoved(toBackground: true)
    try await until { !drive.state.isCopyingOriginals }
    #expect(drive.state.originalsCopy == nil)
    #expect(drive.system.begun == drive.system.ended)
    #expect(drive.folders.isEmpty)
  }

  /// Every file is copied and checked, and then the folder cannot get its final name.
  @Test func checkedCopiesAreNamedWhenTheFolderCannotBeRenamed() async throws {
    let drive = try drive()
    let destination = drive.destination
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
      try? drive.root.remove()
    }
    drive.state.originalsCopySeam = { done, _ in
      guard done == 3 else { return }
      try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
    }
    drive.state.copyOriginalClips { $0(destination) }
    try await until { !drive.state.isCopyingOriginals }

    let folder = try #require(drive.folders.first)
    #expect(drive.folders.count == 1 && folder.hasSuffix(OriginalClips.incompleteMark))
    let shown = try #require(message(drive))
    #expect(!shown.isComplete)
    #expect(shown.text.contains("All 3 files were copied and checked"))
    #expect(shown.text.contains("“\(folder)”"))
    #expect(!shown.text.contains("Nothing was copied"))
    let copies = destination.appendingPathComponent(folder).appendingPathComponent("drive")
    for (clip, camera) in zip(drive.clips, ["front", "back", "left_repeater"]) {
      #expect(try Data(contentsOf: copies.appendingPathComponent(clip.lastPathComponent)) == Data("recording of \(camera)".utf8))
    }
    try expectUntouched(drive)
  }

  @Test func copiesThatWentAwayWithTheirDriveAreNotPromised() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    let destination = drive.destination
    drive.state.originalsCopySeam = { done, _ in
      if done == 3 { try? FileManager.default.removeItem(at: destination) }
    }
    drive.state.copyOriginalClips { $0(destination) }
    try await until { !drive.state.isCopyingOriginals }
    let shown = try #require(message(drive))
    #expect(!shown.isComplete)
    #expect(shown.text.contains("can no longer be reached"))
    #expect(!shown.text.contains("Look in"))
    try expectUntouched(drive)
  }

  @Test func aFolderThatCannotBeMadeMeansThatNothingWasCopied() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    let destination = drive.destination
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path) }
    drive.state.copyOriginalClips { $0(destination) }
    try await until { !drive.state.isCopyingOriginals }
    #expect(message(drive)?.text.hasPrefix("Nothing was copied.") == true)
    #expect(drive.folders.isEmpty)
  }

  @Test func aFolderThatCannotBeRemovedIsNamedWithTheReason() async throws {
    let drive = try drive()
    let destination = drive.destination
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
      try? drive.root.remove()
    }
    try await startHeldCopy(drive) {
      try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
    }
    drive.system.secondsLeft = 0
    drive.state.sceneMoved(toBackground: true)
    try await until { !drive.state.isCopyingOriginals }
    let shown = try #require(message(drive))
    #expect(shown.text.contains("could not be removed"))
    #expect(shown.text.contains("Tescam was not on the screen"))
    try expectUntouched(drive)
  }
}
