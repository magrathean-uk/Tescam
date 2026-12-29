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
      camera: .front, clip: try #require(first.files[.front]), seconds: 2, frameRate: 30, duration: 60,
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

  @Test(arguments: [false, true])
  func aPictureOfARecordingThatWasLeftIsDropped(theReadFails: Bool) async throws {
    let fixture = try fixture()
    try await ask(fixture)
    openAnotherSource(fixture.state)
    fixture.read.end(failing: theReadFails)
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.offers.names.isEmpty)
    #expect(!fixture.state.showError)
    #expect(fixture.access.open.isEmpty)
  }

  @Test func aReloadOfTheSameRecordingKeepsThePicture() async throws {
    let fixture = try fixture()
    try await ask(fixture)
    fixture.state.clipSets = [clip("first")]
    fixture.read.end()
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.offers.names.count == 1)
    fixture.offers.done.first?()
    #expect(fixture.access.open.isEmpty)
  }

  @Test func aFailedReadOfTheOpenRecordingIsReported() async throws {
    let fixture = try fixture()
    try await ask(fixture)
    fixture.read.end(failing: true)
    try await until { !fixture.state.isSavingPicture }
    #expect(fixture.state.showError)
    #expect(fixture.state.errorMessage.contains("could not be read"))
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
    #expect(fixture.state.errorMessage.contains("could not be written"))
    #expect(fixture.access.open.isEmpty)
  }
}
