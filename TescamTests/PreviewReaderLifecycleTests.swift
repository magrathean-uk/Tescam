import CoreGraphics
import Foundation
import Metal
import MetalKit
import Testing
@testable import Tescam

/// A playback reader without a file: it delivers the frame asked for, or nothing.
private final class FakeReader: SequentialDecoding {
  private let texture: MTLTexture
  private(set) var currentURL: URL?
  private(set) var starts: [(seconds: Double, maxSize: CGSize)] = []
  var delivers = true

  init(texture: MTLTexture) { self.texture = texture }

  func tail(for url: URL) -> SequentialCameraDecoder.Tail? { nil }

  func requestFrame(url: URL, at target: Double, interval: Double, onReady: @escaping @MainActor @Sendable () -> Void) -> PreviewFrame? {
    guard delivers, url == currentURL else { return nil }
    return PreviewFrame(texture: texture, sampleTime: target,
                        sampleIndex: PreviewFrameTiming.sampleIndex(at: target, interval: interval), owner: nil,
                        isFullQuality: starts.last?.maxSize == .zero)
  }

  func isUpToDate(at target: Double) -> Bool { true }

  func reposition(url: URL, at seconds: Double, maxSize: CGSize) {
    currentURL = url
    starts.append((seconds, maxSize))
  }

  func tearDown() { currentURL = nil }
}

/// Holds its first upload, with the texture already made, until the test lets it go on.
private final class HeldLoader: MTKTextureLoader, @unchecked Sendable {
  private struct UploadRefused: Swift.Error {}
  private let lock = NSLock()
  private let gate = DispatchSemaphore(value: 0)
  private var held = false
  private var refuses = false

  var isHolding: Bool { lock.withLock { held } }

  func letGo(refusing: Bool) {
    lock.withLock { refuses = refusing }
    gate.signal()
  }

  override func newTexture(cgImage: CGImage, options: [MTKTextureLoader.Option: Any]? = nil) throws -> any MTLTexture {
    let texture = try super.newTexture(cgImage: cgImage, options: options)
    let isFirst = lock.withLock {
      defer { held = true }
      return !held
    }
    guard isFirst else { return texture }
    // The limit only keeps a failed test from blocking the worker for ever.
    _ = gate.wait(timeout: .now() + 60)
    if lock.withLock({ refuses }) { throw UploadRefused() }
    return texture
  }
}

private final class RecordingCache: PreviewFrameCaching {
  struct Release: Equatable { let keepingShown: Bool; let keepingReaders: Bool }
  private(set) var releases: [Release] = []

  func frame(for camera: Camera, snapshot: PlaybackSnapshot, onReady: @escaping @MainActor @Sendable () -> Void) -> PreviewFrame? { nil }
  func releaseMemory(keepingShown: Bool, keepingReaders: Bool) {
    releases.append(Release(keepingShown: keepingShown, keepingReaders: keepingReaders))
  }
}

@MainActor
@Suite(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
struct PreviewReaderLifecycleTests {
  private final class Readers { var all: [FakeReader] = []; var deliver = true }
  private final class ManualClock { var now: TimeInterval = 100 }

  // No file is there: only the reader can supply a picture.
  private let first = URL(fileURLWithPath: "/nonexistent/first-front.mp4")
  private let second = URL(fileURLWithPath: "/nonexistent/second-front.mp4")

  private func makeCache(_ readers: Readers) throws -> PreviewFrameCache {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 4, height: 4, mipmapped: false)
    let texture = try #require(device.makeTexture(descriptor: descriptor))
    return PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), makeSequentialDecoder: {
      let reader = FakeReader(texture: texture)
      reader.delivers = readers.deliver
      readers.all.append(reader)
      return reader
    })
  }

  private func snapshot(_ seconds: Double, _ url: URL, generation: Int = 1, playing: Bool = true, duration: Double = 60,
                        frameRate: Double = 30, upcoming: [Camera: URL] = [:]) -> PlaybackSnapshot {
    PlaybackSnapshot(loadEpoch: 1, seekGeneration: generation, itemSeconds: seconds, isPlaying: playing,
                     files: [.front: url], cameraDurations: [.front: duration], cameraFrameRates: [.front: frameRate],
                     upcomingFiles: upcoming)
  }

  private func makeClip(in dir: TemporaryDirectory, named name: String = "front.mov") async throws -> URL {
    let url = dir.url.appendingPathComponent(name)
    try await TestVideoCopies.write(at: url, duration: 2, size: CGSize(width: 320, height: 240))   // 10 fps
    return url
  }

  /// Draws until a picture that satisfies `isWanted` is shown.
  private func settle(_ cache: PreviewFrameCache, _ snap: PlaybackSnapshot, where isWanted: (PreviewFrame) -> Bool) async throws -> PreviewFrame? {
    for _ in 0..<400 {
      if let frame = cache.frame(for: .front, snapshot: snap, onReady: {}), isWanted(frame) { return frame }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    return nil
  }

  // MARK: hand-over to the next clip

  @Test func theNextClipShowsItsFirstFrameOnTheFirstDraw() throws {
    let readers = Readers()
    let cache = try makeCache(readers)
    _ = cache.frame(for: .front, snapshot: snapshot(58.9, first, upcoming: [.front: second]), onReady: {})
    _ = cache.frame(for: .front, snapshot: snapshot(59.0, first, upcoming: [.front: second]), onReady: {})
    let next = try #require(readers.all.first { $0.currentURL == second })
    #expect(next.starts.map(\.seconds) == [0])

    let frame = cache.frame(for: .front, snapshot: snapshot(0.01, second, generation: 2), onReady: {})
    #expect(frame?.sampleIndex == 0)
    #expect(next.starts.count == 1)                                  // the prepared reader goes on
    #expect(readers.all.filter { $0.currentURL != nil }.count == 1)  // the finished one is closed
    #expect(cache.frame(for: .front, snapshot: snapshot(0.11, second, generation: 2), onReady: {})?.sampleIndex == 3)
  }

  @Test func aPreparedClipIsClosedWhenPlaybackNoLongerHeadsThere() throws {
    let readers = Readers()
    let cache = try makeCache(readers)
    _ = cache.frame(for: .front, snapshot: snapshot(59, first, upcoming: [.front: second]), onReady: {})
    #expect(readers.all.contains { $0.currentURL == second })
    _ = cache.frame(for: .front, snapshot: snapshot(20, first, generation: 2), onReady: {})
    #expect(!readers.all.contains { $0.currentURL == second })
    #expect(readers.all.contains { $0.currentURL == first })
  }

  // MARK: a reader that has not delivered yet

  @Test func aStartingReaderGetsOneExactDecodeNotOnePerDraw() throws {
    let readers = Readers()
    readers.deliver = false
    let cache = try makeCache(readers)
    for step in 0..<27 {
      _ = cache.frame(for: .front, snapshot: snapshot(10 + Double(step) / 30, first), onReady: {})
    }
    #expect(cache.stats().requests == 1)
  }

  @Test func theExactPictureStandsInUntilTheReaderDelivers() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = try await makeClip(in: dir)
    let readers = Readers()
    readers.deliver = false
    let cache = try makeCache(readers)
    _ = cache.frame(for: .front, snapshot: snapshot(0.55, url, duration: 2, frameRate: 10), onReady: {})
    let early = try await settle(cache, snapshot(0.75, url, duration: 2, frameRate: 10)) { _ in true }
    #expect(early?.sampleIndex == 5)
    #expect(cache.stats().requests == 1)
    readers.all.first?.delivers = true
    #expect(cache.frame(for: .front, snapshot: snapshot(0.85, url, duration: 2, frameRate: 10), onReady: {})?.sampleIndex == 8)
  }

  // MARK: size of playback frames

  @Test func aReaderIsAskedForTheTileAndStartedAgainOnlyWhenTheTileGrowsALot() throws {
    let readers = Readers()
    let cache = try makeCache(readers)
    cache.setDisplaySize(CGSize(width: 360, height: 270), for: .front)
    _ = cache.frame(for: .front, snapshot: snapshot(1.0, first), onReady: {})
    #expect(cache.frame(for: .front, snapshot: snapshot(1.1, first), onReady: {})?.isFullQuality == false)
    let reader = try #require(readers.all.first)
    #expect(reader.starts.map(\.maxSize) == [CGSize(width: 384, height: 320)])

    cache.setDisplaySize(CGSize(width: 400, height: 300), for: .front)
    _ = cache.frame(for: .front, snapshot: snapshot(1.2, first), onReady: {})
    #expect(reader.starts.count == 1)

    // Expanded: a larger reader, and the last picture stays until it delivers.
    cache.setDisplaySize(CGSize(width: 1280, height: 960), for: .front)
    #expect(cache.frame(for: .front, snapshot: snapshot(1.3, first), onReady: {}) != nil)
    #expect(reader.starts.map(\.maxSize).last == CGSize(width: 1280, height: 960))
    _ = cache.frame(for: .front, snapshot: snapshot(1.4, first), onReady: {})
    #expect(reader.starts.count == 2)
  }

  // MARK: dragging and coming to rest

  @Test func draggingIntoAnotherClipAsksForTileSizeAndTheClipJustLeftIsStillThere() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let a = try await makeClip(in: dir, named: "a.mov"), b = try await makeClip(in: dir, named: "b.mov")
    let device = try #require(MTLCreateSystemDefaultDevice())
    let clock = ManualClock()
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), clock: { clock.now })
    cache.setDisplaySize(CGSize(width: 100, height: 75), for: .front)
    func moment(_ url: URL, generation: Int) -> PlaybackSnapshot {
      snapshot(0.55, url, generation: generation, playing: false, duration: 2, frameRate: 10)
    }
    let started = try await settle(cache, moment(a, generation: 1)) { _ in true }
    #expect(started != nil)

    // The clock stands still: the drag is still going on when `b` arrives.
    #expect(cache.frame(for: .front, snapshot: moment(b, generation: 2), onReady: {}) == nil)
    let entered = try await settle(cache, moment(b, generation: 2)) { _ in true }
    #expect(entered?.isFullQuality == false)
    #expect(cache.stats().largestInteractiveWidth > 0 && cache.stats().largestInteractiveWidth <= 128)

    #expect(cache.frame(for: .front, snapshot: moment(a, generation: 3), onReady: {}) != nil)
  }

  @Test func aPausedPictureReachesFullSizeWithOnlyTheDrawsTheCacheAsksFor() async throws {
    final class Drawing { var isRequested = true; var count = 0; var shown: PreviewFrame? }
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = try await makeClip(in: dir)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device))
    cache.setDisplaySize(CGSize(width: 100, height: 75), for: .front)
    let drawing = Drawing()
    for (generation, seconds, index) in [(1, 0.55, 5), (2, 1.25, 12)] {
      let snap = snapshot(seconds, url, generation: generation, playing: false, duration: 2, frameRate: 10)
      drawing.isRequested = true
      drawing.count = 0
      for _ in 0..<150 {
        if drawing.isRequested {
          drawing.isRequested = false
          drawing.count += 1
          drawing.shown = cache.frame(for: .front, snapshot: snap, onReady: { drawing.isRequested = true })
        }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      #expect(drawing.shown?.sampleIndex == index)
      #expect(drawing.shown?.isFullQuality == true)
      #expect(drawing.count <= 5)        // a still picture does not keep the view drawing
    }
  }

  // MARK: cameras hidden behind a single one

  private let clip: [Camera: URL] = [
    .front: URL(fileURLWithPath: "/nonexistent/first-front.mp4"), .back: URL(fileURLWithPath: "/nonexistent/first-back.mp4"),
  ]
  private let nextClip: [Camera: URL] = [
    .front: URL(fileURLWithPath: "/nonexistent/second-front.mp4"), .back: URL(fileURLWithPath: "/nonexistent/second-back.mp4"),
  ]

  /// One draw of the cameras on screen; the others are not asked for, as in the renderer.
  private func draw(_ cameras: [Camera], _ cache: PreviewFrameCache, _ seconds: Double, _ files: [Camera: URL],
                    generation: Int = 1, upcoming: [Camera: URL] = [:]) -> [Camera: Int] {
    let snap = PlaybackSnapshot(loadEpoch: 1, seekGeneration: generation, itemSeconds: seconds, isPlaying: true, files: files,
                                cameraDurations: files.mapValues { _ in 60 }, cameraFrameRates: files.mapValues { _ in 30 },
                                upcomingFiles: upcoming)
    var shown: [Camera: Int] = [:]
    for camera in cameras { shown[camera] = cache.frame(for: camera, snapshot: snap, onReady: {})?.sampleIndex }
    return shown
  }

  /// Both cameras play towards the next clip. Then only the front one is drawn, and
  /// playback passes into that clip.
  private func hideTheBackCameraAcrossAHandOver(_ cache: PreviewFrameCache) {
    _ = draw([.front, .back], cache, 58.9, clip, upcoming: nextClip)
    #expect(draw([.front, .back], cache, 59.0, clip, upcoming: nextClip) == [.front: 1770, .back: 1770])
    #expect(cache.stats().openReaders == 2)
    #expect(cache.stats().preparedReaders == 2)
    #expect(cache.stats().shownTextures == 2)
    #expect(draw([.front], cache, 0.01, nextClip, generation: 2) == [.front: 0])
    #expect(draw([.front], cache, 0.11, nextClip, generation: 2) == [.front: 3])
  }

  /// What a hidden camera holds today (#187). If it is to give this up, the numbers change
  /// here; what it shows when it comes back must not.
  @Test func aHiddenCameraHoldsItsReadersAndItsPictureUntilItComesBack() throws {
    let readers = Readers()
    let cache = try makeCache(readers)
    hideTheBackCameraAcrossAHandOver(cache)
    #expect(cache.stats().openReaders == 2)
    #expect(cache.stats().preparedReaders == 1)      // the front one has moved on to its own
    #expect(cache.stats().shownTextures == 2)
    #expect(cache.stats().shownBytes == 2 * 4 * 4 * 4)
    // A memory warning during playback spares all of it.
    cache.releaseMemory(keepingShown: true, keepingReaders: true)
    #expect(cache.stats().openReaders == 2)
    #expect(cache.stats().preparedReaders == 1)
    #expect(cache.stats().shownTextures == 2)

    // Black rather than the picture it left with, then the picture of this moment.
    #expect(draw([.front, .back], cache, 30.0, nextClip, generation: 2)[.back] == nil)
    #expect(cache.stats().openReaders == 2)
    #expect(cache.stats().preparedReaders == 0)
    #expect(!readers.all.contains { $0.currentURL == clip[.back] })
    let back = try #require(readers.all.first { $0.currentURL == nextClip[.back] })
    #expect(back.starts.last?.seconds == 30.0)
    #expect(draw([.front, .back], cache, 30.1, nextClip, generation: 2) == [.front: 903, .back: 903])
  }

  @Test func aCameraThatComesBackRightAfterAHandOverUsesItsPreparedReader() throws {
    let readers = Readers()
    let cache = try makeCache(readers)
    hideTheBackCameraAcrossAHandOver(cache)
    #expect(draw([.front, .back], cache, 0.21, nextClip, generation: 2) == [.front: 6, .back: 6])
    #expect(cache.stats().openReaders == 2)
    #expect(cache.stats().preparedReaders == 0)
  }

  @Test func aCameraThatComesBackInTheSameClipDoesNotShowThePictureItLeftWith() throws {
    let cache = try makeCache(Readers())
    _ = draw([.front, .back], cache, 10.0, clip)
    #expect(draw([.front, .back], cache, 10.1, clip) == [.front: 303, .back: 303])
    for step in 2...20 { _ = draw([.front], cache, 10 + Double(step) / 10, clip) }
    #expect(draw([.front, .back], cache, 12.1, clip) == [.front: 363])
    #expect(draw([.front, .back], cache, 12.2, clip) == [.front: 366, .back: 366])
  }

  @Test func releasingTheReadersReachesHiddenCamerasAndPreparedClips() throws {
    let readers = Readers()
    let cache = try makeCache(readers)
    hideTheBackCameraAcrossAHandOver(cache)
    cache.releaseMemory(keepingShown: true, keepingReaders: false)
    #expect(cache.stats().openReaders == 0)
    #expect(cache.stats().preparedReaders == 0)
    #expect(!readers.all.contains { $0.currentURL != nil })
    #expect(cache.stats().shownTextures == 2)
    cache.releaseMemory(keepingShown: false, keepingReaders: false)
    #expect(cache.stats().shownTextures == 0)
    #expect(cache.stats().shownBytes == 0)
  }

  // MARK: memory

  @Test func releasedMemoryIsGoneAndThePictureOnScreenStaysOnlyWhenAsked() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = try await makeClip(in: dir)
    let readers = Readers()
    let cache = try makeCache(readers)
    _ = cache.frame(for: .front, snapshot: snapshot(0.45, url, duration: 2, frameRate: 10), onReady: {})
    let atRest = snapshot(0.55, url, playing: false, duration: 2, frameRate: 10)
    let resting = try await settle(cache, atRest) { $0.texture.width == 320 }
    #expect(resting != nil)
    #expect(cache.stats().retainedBytes > 0)
    #expect(readers.all.first?.currentURL != nil)

    cache.releaseMemory(keepingShown: true, keepingReaders: false)
    #expect(cache.stats().retainedBytes == 0)
    #expect(readers.all.first?.currentURL == nil)
    #expect(cache.frame(for: .front, snapshot: atRest, onReady: {}) != nil)

    cache.releaseMemory(keepingShown: false, keepingReaders: false)
    #expect(cache.frame(for: .front, snapshot: atRest, onReady: {}) == nil)
    let again = try await settle(cache, atRest) { _ in true }
    #expect(again != nil)                                            // decoded again
  }

  enum Suspension: CaseIterable { case export, background, hidden }

  /// Neither the bytes nor the outcome of an upload may arrive after the memory was given
  /// back: behind an export or in the background nothing would drop them again.
  @Test(arguments: Suspension.allCases, [false, true])
  func anUploadThatEndsAfterTheReleaseLeavesNothing(_ suspension: Suspension, refused: Bool) async throws {
    @MainActor final class Calls { var ready = 0 }
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = try await makeClip(in: dir)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let loader = HeldLoader(device: device)
    defer { loader.letGo(refusing: false) }
    let cache = PreviewFrameCache(textureLoader: loader)
    let renderer = try #require(MetalRenderer(mtkView: MTKView(), frameCache: cache))
    let atRest = snapshot(0.55, url, playing: false, duration: 2, frameRate: 10)
    let calls = Calls()
    #expect(cache.frame(for: .front, snapshot: atRest, onReady: { calls.ready += 1 }) == nil)
    for _ in 0..<400 where !loader.isHolding { try await Task.sleep(nanoseconds: 25_000_000) }
    try #require(loader.isHolding)
    #expect(cache.frame(for: .front, snapshot: atRest, onReady: { calls.ready += 1 }) == nil)
    #expect(cache.stats().requests == 1 && cache.stats().pendingJobs == 1)
    #expect(cache.stats().retainedBytes > 0)                         // the image being uploaded

    switch suspension {
    case .export: renderer.handle(.exporting(true))
    case .hidden: renderer.handle(.visible(false))
    // What the renderer does when an iPhone or iPad app enters the background.
    case .background: cache.releaseMemory(keepingShown: false, keepingReaders: false)
    }
    loader.letGo(refusing: refused)
    for _ in 0..<400 where cache.stats().pendingJobs > 0 { try await Task.sleep(nanoseconds: 25_000_000) }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }

    #expect(cache.stats().pendingJobs == 0)
    #expect(cache.stats().uploads == 1)                              // the upload did run to its end
    #expect(cache.stats().retainedBytes == 0)
    #expect(calls.ready == 0)
    #expect(cache.previewState(for: .front, snapshot: atRest) == .live)   // no failure on record
    #expect(cache.frame(for: .front, snapshot: atRest, onReady: {}) == nil)
    let again = try await settle(cache, atRest) { _ in true }
    #expect(again?.sampleIndex == 5)                                 // decoded again
  }

  @Test func hidingAndExportingReleaseTheMemoryWithoutADraw() throws {
    let cache = RecordingCache()
    let renderer = try #require(MetalRenderer(mtkView: MTKView(), frameCache: cache))
    renderer.handle(.contentChanged)
    #expect(cache.releases.isEmpty)
    renderer.handle(.visible(false))
    #expect(cache.releases == [RecordingCache.Release(keepingShown: true, keepingReaders: false)])
    renderer.handle(.exporting(true))
    #expect(cache.releases.last == RecordingCache.Release(keepingShown: false, keepingReaders: false))
    renderer.handle(.exporting(true))
    renderer.handle(.contentChanged)
    #expect(cache.releases.count == 2)
  }
}
