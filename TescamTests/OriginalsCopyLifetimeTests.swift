import Foundation
import Testing
@testable import Tescam

/// iPhone and iPad lock and suspend the app, so a copy of the originals keeps the
/// screen awake and stops by itself before its background time runs out.
@MainActor
struct OriginalsCopyLifetimeTests {
  /// Stands for the idle timer of the device. The screen it hands out must not own it.
  @MainActor private final class Device {
    var isIdleTimerDisabled = false
    private(set) lazy var screen = ScreenAwake(
      isDisabled: { [weak self] in self?.isIdleTimerDisabled ?? false },
      setDisabled: { [weak self] in self?.isIdleTimerDisabled = $0 }
    )
  }

  /// Stands for the background time the system gives. Like the system, it lets go
  /// of the expiry handler once the time is given back.
  @MainActor private final class System {
    var secondsLeft: TimeInterval = 100
    var begun = 0
    var ended = 0
    var expire: (@MainActor @Sendable () -> Void)?
    var atEnd: () -> Void = {}
    private(set) lazy var watch = BackgroundTimeWatch(
      begin: { [weak self] expired in
        guard let self else { return false }
        self.begun += 1
        self.expire = expired
        return true
      },
      end: { [weak self] in
        guard let self else { return }
        self.ended += 1
        self.expire = nil
        self.atEnd()
      },
      remaining: { [weak self] in self?.secondsLeft ?? 0 },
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

  /// Sees whether the doubles and the state of a drive outlive its test.
  @MainActor private struct Survivors {
    private weak var device: Device?
    private weak var system: System?
    private weak var state: AppState?

    init(of drive: Drive) {
      device = drive.device
      system = drive.system
      state = drive.state
    }

    var names: [String] {
      [device.map { _ in "device" }, system.map { _ in "system" }, state.map { _ in "state" }].compactMap { $0 }
    }
  }

  /// Runs `body` with a drive of its own, and expects nothing of it to stay in memory.
  private func withDrive(_ body: @MainActor (Drive) async throws -> Void) async throws {
    let survivors = try await survivors(of: body)
    // The thread of the copy and the watch may need a moment to let go.
    let deadline = Date().addingTimeInterval(20)
    while !survivors.names.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(survivors.names.isEmpty)
  }

  /// Apart from `withDrive`, so that the drive itself is gone when this returns.
  private func survivors(of body: @MainActor (Drive) async throws -> Void) async throws -> Survivors {
    let drive = try drive()
    defer { try? drive.root.remove() }
    try await body(drive)
    return Survivors(of: drive)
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
    try await withDrive { drive in
      try await startHeldCopy(drive)
      #expect(drive.device.isIdleTimerDisabled)
      drive.release.value = true
      try await until { !drive.state.isCopyingOriginals }
      #expect(!drive.device.isIdleTimerDisabled)
      #expect(message(drive)?.isComplete == true)
    }
  }

  /// A scan can finish while the place for the copy is being chosen.
  @Test func theCopyTakesTheClipsThatWereSelectedWhenItWasAskedFor() async throws {
    let drive = try drive()
    defer { try? drive.root.remove() }
    let selected = drive.state.clipSets
    var asked = 0
    var choose: ((URL?) -> Void)?

    drive.state.clipSets = []
    drive.state.rebuildTimelineForTesting()
    drive.state.copyOriginalClips { _ in asked += 1 }
    #expect(asked == 0)                          // nothing is selected
    #expect(!drive.state.isCopyingOriginals)

    drive.state.clipSets = selected
    drive.state.rebuildTimelineForTesting()
    drive.state.copyOriginalClips { asked += 1; choose = $0 }
    drive.state.copyOriginalClips { _ in asked += 1 }
    #expect(asked == 1)                          // a place is already being chosen

    drive.state.clipSets = []
    drive.state.rebuildTimelineForTesting()
    let answer = try #require(choose)
    answer(drive.destination)
    try await until { !drive.state.isCopyingOriginals }
    #expect(message(drive)?.isComplete == true)
    let folder = drive.destination.appendingPathComponent(try #require(drive.folders.first))
    let copies = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".mp4") }
    #expect(copies.map { ($0 as NSString).lastPathComponent }.sorted() == drive.clips.map(\.lastPathComponent).sorted())

    // A second chooser returns a folder which has since become a source.
    drive.state.clipSets = selected
    drive.state.rebuildTimelineForTesting()
    choose = nil
    drive.state.copyOriginalClips { choose = $0 }
    drive.state.sourceURLs = [drive.destination]
    let second = try #require(choose)
    second(drive.destination)
    try await until { !drive.state.isCopyingOriginals }
    #expect(message(drive)?.isComplete == false)
    #expect(drive.folders == [folder.lastPathComponent])
    try expectUntouched(drive)
  }

  @Test func theScreenMaySleepAgainAfterAFailureAndAfterACancel() async throws {
    try await withDrive { failing in
      let missing = failing.clips[2]
      try await startHeldCopy(failing) { try? FileManager.default.removeItem(at: missing) }
      #expect(failing.device.isIdleTimerDisabled)
      failing.release.value = true
      try await until { !failing.state.isCopyingOriginals }
      #expect(message(failing)?.isComplete == false)
      #expect(!failing.device.isIdleTimerDisabled)
    }

    try await withDrive { cancelled in
      try await startHeldCopy(cancelled)
      #expect(cancelled.device.isIdleTimerDisabled)
      cancelled.state.cancelCopyingOriginals()
      try await until { !cancelled.state.isCopyingOriginals }
      #expect(cancelled.state.originalsCopy == nil)
      #expect(!cancelled.device.isIdleTimerDisabled)
      #expect(cancelled.folders.isEmpty)
      try expectUntouched(cancelled)
    }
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
    #expect(drive.system.ended == 1)
    #expect(!drive.device.isIdleTimerDisabled)
    try expectUntouched(drive)
  }

  @Test func theExpiredTimeIsGivenBackOnlyOnceTheFolderIsGone() async throws {
    try await withDrive { drive in
      try await startHeldCopy(drive)
      drive.state.sceneMoved(toBackground: true)
      // Not the drive itself, which holds the system that holds this closure.
      let destination = drive.destination
      var leftAtEnd: [String]?
      drive.system.atEnd = { leftAtEnd = try? FileManager.default.contentsOfDirectory(atPath: destination.path) }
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
    // Refusing creation leaves no copies. Refusing only the final rename must leave all three.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destination.path)
    drive.state.copyOriginalClips { $0(destination) }
    try await until { !drive.state.isCopyingOriginals }
    #expect(message(drive)?.isComplete == false)
    #expect(drive.folders.isEmpty)
    try expectUntouched(drive)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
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
    #expect(shown.text.contains("3 files") && shown.text.contains("checked"))
    #expect(shown.text.contains(folder))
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
