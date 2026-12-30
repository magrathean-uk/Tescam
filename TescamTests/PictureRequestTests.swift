import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// Reading a frame from a slow drive takes a while. The picture belongs to the
/// recording it was asked from, also when another one is opened meanwhile.
@MainActor
struct PictureRequestTests {
  /// A read that waits until the test lets it end.
  @MainActor private final class SlowRead {
    private var waiting: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiting != nil }
    var fails = false

    func wait() async throws {
      await withCheckedContinuation { waiting = $0 }
      if fails { throw CameraPicture.Problem.unreadable }
    }

    func end(failing: Bool = false) {
      fails = failing
      waiting?.resume()
      waiting = nil
    }
  }

  @MainActor private final class Access {
    var open: [String] = []
  }

  @MainActor private final class Offers {
    var names: [String] = []
    var done: [() -> Void] = []
  }

  @MainActor private struct Fixture {
    let state: AppState
    let request: AppState.PictureRequest
    let access: Access
    let read = SlowRead()
    let offers = Offers()
  }

  private let start = Date(timeIntervalSince1970: 1_700_000_000)   // 2023-11-14 22:13:20 UTC

  private func clip(_ folder: String) -> ClipSet {
    let url = URL(fileURLWithPath: "/synthetic/\(folder)/minute-front.mp4")
    return ClipSet(timestamp: "minute", date: start, duration: 60, files: [.front: url])
  }

  private func fixture() throws -> Fixture {
    let access = Access()
    let store = SourceStore(
      startSecurityScopedAccess: { access.open.append($0.lastPathComponent); return true },
      stopSecurityScopedAccess: { url in
        if let index = access.open.firstIndex(of: url.lastPathComponent) { access.open.remove(at: index) }
      }
    )
    let state = AppState(sourceStore: store)
    let first = clip("first")
    state.sourceURLs = [URL(fileURLWithPath: "/synthetic/first")]
    state.clipSets = [first]
    let request = AppState.PictureRequest(
      camera: .front, clip: try #require(first.files[.front]), seconds: 1.99, frameRate: 30, duration: 60,
      clipStart: start, timeZone: try #require(TimeZone(identifier: "UTC")), sources: state.sourceURLs
    )
    return Fixture(state: state, request: request, access: access)
  }

  private func picture() throws -> (image: CGImage, seconds: Double) {
    let context = try #require(CGContext(
      data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    return (try #require(context.makeImage()), 2)
  }

  private func until(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(20)
    while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition())
  }

  /// Asks for the picture and waits until it is being read.
  private func ask(_ fixture: Fixture) async throws {
    let read = fixture.read
    let offers = fixture.offers
    let picture = try picture()
    fixture.state.savePicture(fixture.request, reading: { _ in
      try await read.wait()
      return picture
    }) { _, name, _, done in
      offers.names.append(name)
      offers.done.append(done)
    }
    try await until { read.isWaiting }
    #expect(fixture.state.isSavingPicture)
    #expect(fixture.access.open == ["first"])
  }

  private func openAnotherSource(_ state: AppState) {
    state.sourceURLs = [URL(fileURLWithPath: "/synthetic/second")]
    state.clipSets = [clip("second")]
  }

  @Test func theRecordingsStayAccessibleUntilTheOfferIsOver() async throws {
    let fixture = try fixture()
    try await ask(fixture)
    fixture.state.clipSets = [clip("first")]
    fixture.read.end()
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.offers.names.count == 1)
    #expect(fixture.offers.names.first?.contains("22-13-22") == true)   // the clip's start and the frame's 2 s
    #expect(fixture.access.open == ["first"])

    // Another source behind the open panel takes nothing away; its cancel or save ends the access.
    openAnotherSource(fixture.state)
    #expect(fixture.access.open == ["first"])
    fixture.offers.done.first?()
    #expect(fixture.access.open.isEmpty)
    #expect(!fixture.state.showError)
  }

  @Test func aFailedReadOfARecordingThatWasLeftIsDropped() async throws {
    let fixture = try fixture()
    try await ask(fixture)
    openAnotherSource(fixture.state)
    fixture.read.end(failing: true)
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.offers.names.isEmpty)
    #expect(!fixture.state.showError)
    #expect(fixture.access.open.isEmpty)
  }

  /// Restoring a bookmark can lead to the same clip by another path.
  @Test func aReloadThatNamesTheClipByAnotherPathKeepsThePicture() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let folder = root.url.appendingPathComponent("first", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let link = root.url.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    let name = "minute-front.mp4"
    try Data("clip".utf8).write(to: folder.appendingPathComponent(name))
    var offered = 0
    let state = AppState(sourceStore: SourceStore(startSecurityScopedAccess: { _ in true }, stopSecurityScopedAccess: { _ in }))
    let request = AppState.PictureRequest(
      camera: .front, clip: folder.appendingPathComponent(name), seconds: 2, frameRate: 30, duration: 60,
      clipStart: start, timeZone: .gmt, sources: [folder]
    )
    state.clipSets = [ClipSet(timestamp: "minute", date: start, duration: 60, files: [.front: link.appendingPathComponent(name)])]
    let picture = try picture()
    state.savePicture(request, reading: { _ in picture }) { _, _, _, done in offered += 1; done() }
    try await until { !state.isSavingPicture }
    #expect(offered == 1)
  }

  /// A scan replaces the recording only when it succeeds. Until then the old one is
  /// open and its picture is still offered; afterwards it is dropped.
  @Test(arguments: [false, true])
  func aReadBesideARunningScanFollowsTheRecordingThatIsOpen(theScanLandsFirst: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let suite = "TescamTests.picture.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let access = Access()
    let store = SourceStore(
      userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
      startSecurityScopedAccess: { access.open.append($0.lastPathComponent); return true },
      stopSecurityScopedAccess: { url in
        if let index = access.open.firstIndex(of: url.lastPathComponent) { access.open.remove(at: index) }
      }
    )
    var scans: [(Result<ClipIndex, Error>) -> Void] = []
    let state = AppState(sourceStore: store, scanRunner: { _, finish in scans.append(finish) })
    defer { state.playback.stop() }
    func open(_ name: String) throws -> (folder: URL, index: ClipIndex) {
      let folder = root.url.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let clip = folder.appendingPathComponent("minute-front.mp4")
      try Data("clip".utf8).write(to: clip)
      let set = ClipSet(timestamp: name, date: start, duration: 60, files: [.front: clip])
      return (folder, ClipIndex(
        sets: [set], minDate: start, maxDate: set.endDate, totalDuration: 60, camerasFound: [.front],
        layoutProfile: .mixedUnknown,
        duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0)
      ))
    }
    let first = try open("first")
    let second = try open("second")
    state.indexSources([first.folder])
    try #require(scans.count == 1)
    scans[0](.success(first.index))
    try await until { !state.isIndexing }
    #expect(access.open == ["first"])

    let read = SlowRead()
    let offers = Offers()
    let picture = try picture()
    let request = AppState.PictureRequest(
      camera: .front, clip: try #require(state.clipSets.first?.files[.front]), seconds: 2, frameRate: 30, duration: 60,
      clipStart: start, timeZone: .gmt, sources: state.sourceURLs
    )
    state.savePicture(request, reading: { _ in
      try await read.wait()
      return picture
    }) { _, name, _, done in
      offers.names.append(name)
      offers.done.append(done)
    }
    try await until { read.isWaiting }
    state.indexSources([second.folder])
    try #require(scans.count == 2)
    #expect(access.open.sorted() == ["first", "first", "second"])   // the open recording, the picture, the scan

    let firstPicture = first.folder.appendingPathComponent("event.png")
    let secondPicture = second.folder.appendingPathComponent("event.png")
    let otherPicture = root.url.appendingPathComponent("other.png")
    for file in [firstPicture, secondPicture, otherPicture] { try Data("picture".utf8).write(to: file) }
    #expect(state.wouldReplaceRecordingPicture(at: secondPicture, request: request))
    #expect(!state.wouldReplaceRecordingPicture(at: otherPicture, request: request))

    if theScanLandsFirst {
      scans[1](.success(second.index))
      try await until { !state.isIndexing }
      #expect(access.open.sorted() == ["first", "second"])          // the read keeps its own access
      read.end()
      try await until { !state.isSavingPicture }
      #expect(offers.names.isEmpty)
    } else {
      read.end()
      try await until { !state.isSavingPicture }
      #expect(offers.names.count == 1)
      scans[1](.success(second.index))
      try await until { !state.isIndexing }
      #expect(access.open.sorted() == ["first", "second"])          // the panel is still open
      #expect(state.wouldReplaceRecordingPicture(at: firstPicture, request: request))
      #expect(state.wouldReplaceRecordingPicture(at: secondPicture, request: request))
      offers.done.first?()
    }
    #expect(access.open == ["second"])
    #expect(!state.showError)
  }

  @Test func aFailedReadOfTheOpenRecordingIsReported() async throws {
    let fixture = try fixture()
    try await ask(fixture)
    fixture.read.end(failing: true)
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.state.showError)
    #expect(!fixture.state.errorMessage.isEmpty)
    #expect(fixture.offers.names.isEmpty)
    #expect(fixture.access.open.isEmpty)
  }

  @Test func anOfferThatFailsEndsTheAccessAndIsReported() async throws {
    let fixture = try fixture()
    let picture = try picture()
    fixture.state.savePicture(fixture.request, reading: { _ in picture }) { _, _, _, _ in
      throw CameraPicture.Problem.notWritten
    }
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.state.showError)
    #expect(!fixture.state.errorMessage.isEmpty)
    #expect(fixture.access.open.isEmpty)
  }
}
