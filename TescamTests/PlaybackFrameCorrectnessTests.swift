import Foundation
import AVFoundation
import Metal
import MetalKit
import Testing
@testable import Tescam

// Frame correctness for preview playback (#11 identity, #12 backward seeks,
// #14 preview texture lifetime). Pure helpers are tested directly; the frame
// cache is exercised against synthetic frame-numbered clips made with FFmpeg.

// MARK: - Pure helpers

@MainActor
struct PreviewFrameTimingTests {
  @Test func sampleIndexCoversTheRequestedTime() {
    let interval = 1.0 / 30.0
    #expect(PreviewFrameTiming.sampleIndex(at: 10.0, interval: interval) == 300)
    #expect(PreviewFrameTiming.sampleIndex(at: 10.0 - 1e-9, interval: interval) == 300)
    #expect(PreviewFrameTiming.sampleIndex(at: 10.03, interval: interval) == 300)
    #expect(PreviewFrameTiming.sampleIndex(at: 10.0334, interval: interval) == 301)
    #expect(PreviewFrameTiming.sampleIndex(at: -3, interval: interval) == 0)
    #expect(PreviewFrameTiming.sampleIndex(at: .nan, interval: interval) == 0)
  }

  @Test func twoTargetsInOnePreviewBucketGetDistinctKeys() {
    let interval = PreviewFrameTiming.frameInterval(frameRate: 30)
    let a = PreviewFrameKey(loadEpoch: 1, path: "/x.mp4", sampleIndex: PreviewFrameTiming.sampleIndex(at: 10.0, interval: interval))
    let b = PreviewFrameKey(loadEpoch: 1, path: "/x.mp4", sampleIndex: PreviewFrameTiming.sampleIndex(at: 10.05, interval: interval))
    #expect(a != b)
  }

  @Test func keysAreBoundToEpochAndPath() {
    let base = PreviewFrameKey(loadEpoch: 1, path: "/a.mp4", sampleIndex: 5)
    #expect(base != PreviewFrameKey(loadEpoch: 2, path: "/a.mp4", sampleIndex: 5))
    #expect(base != PreviewFrameKey(loadEpoch: 1, path: "/b.mp4", sampleIndex: 5))
  }

  @Test func frameIntervalFallsBackForBrokenFrameRates() {
    #expect(PreviewFrameTiming.frameInterval(frameRate: nil) == 1.0 / 30.0)
    #expect(PreviewFrameTiming.frameInterval(frameRate: 0) == 1.0 / 30.0)
    #expect(PreviewFrameTiming.frameInterval(frameRate: .infinity) == 1.0 / 30.0)
    #expect(PreviewFrameTiming.frameInterval(frameRate: 36) == 1.0 / 36.0)
  }

  @Test func requestTimeIsTheMiddleOfTheSampleInterval() {
    let interval = 1.0 / 30.0
    let t = PreviewFrameTiming.requestTime(forSample: 300, interval: interval)
    #expect(PreviewFrameTiming.sampleIndex(at: t, interval: interval) == 300)
    #expect(abs(t - 10.0 - interval / 2) < 1e-9)
  }

  @Test func decodedFrameMustBeWithinOneInterval() {
    let interval = 1.0 / 30.0
    #expect(PreviewFrameTiming.decodedFrameMatches(actual: 10.0, requested: 10.0167, interval: interval))
    #expect(!PreviewFrameTiming.decodedFrameMatches(actual: 40.0, requested: 10.0167, interval: interval))
    #expect(!PreviewFrameTiming.decodedFrameMatches(actual: .nan, requested: 10, interval: interval))
  }

  @Test func catchingUpMayHoldEarlierFramesButNeverLaterOnes() {
    #expect(PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: 9.8, target: 10.0))
    #expect(!PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: 40.0, target: 10.0))
    #expect(!PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: 10.2, target: 10.0))
    #expect(!PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: 5.0, target: 10.0))
  }
}

// MARK: - Controller identity

@MainActor
struct PlaybackIdentityTests {
  @Test func everyLoadAndStopStartsANewEpochEvenForIdenticalFiles() {
    let controller = MultiCamPlaybackController()
    let set = ClipSet(timestamp: "t", date: Date(timeIntervalSince1970: 0), duration: 60,
                      files: [.front: URL(fileURLWithPath: "/tmp/same.mp4")], cameraFrameRates: [.front: 36])
    controller.load(set: set)
    let first = controller.snapshot()
    controller.load(set: set)
    let second = controller.snapshot()
    #expect(second.loadEpoch != first.loadEpoch)
    #expect(second.files == first.files)
    #expect(second.cameraFrameRates[.front] == 36)
    // Only another clip of the same recording keeps the epoch.
    controller.load(set: set, sameRecording: true)
    #expect(controller.snapshot().loadEpoch == second.loadEpoch)
    #expect(controller.snapshot().seekGeneration != second.seekGeneration)
    let beforeStop = controller.loadEpoch
    controller.stop()
    #expect(controller.loadEpoch != beforeStop)
    #expect(controller.snapshot().files.isEmpty)
  }

  @Test func everySeekIsANewGenerationWithinTheSameEpoch() {
    let controller = MultiCamPlaybackController()
    controller.load(files: [:], duration: 60)
    let loaded = controller.snapshot()
    controller.seek(to: 40)
    let a = controller.snapshot()
    #expect(abs(a.itemSeconds - 40) < 0.001)
    controller.seek(to: 10)
    let b = controller.snapshot()
    #expect(a.loadEpoch == loaded.loadEpoch && b.loadEpoch == loaded.loadEpoch)
    #expect(loaded.seekGeneration < a.seekGeneration && a.seekGeneration < b.seekGeneration)
    #expect(abs(b.itemSeconds - 10) < 0.001)
  }
}

// MARK: - Source switching (#11)

@MainActor
struct SourceSwitchPlaybackTests {
  private func index(folder: URL, files: [Camera: String], date: TimeInterval = 100, duration: Double = 60) -> ClipIndex {
    let start = Date(timeIntervalSince1970: date)
    let urls = Dictionary(uniqueKeysWithValues: files.map { ($0.key, folder.appendingPathComponent($0.value)) })
    let set = ClipSet(timestamp: folder.lastPathComponent, date: start, duration: duration, files: urls)
    return ClipIndex(sets: [set], minDate: start, maxDate: set.endDate, totalDuration: duration,
                     camerasFound: Set(urls.keys), layoutProfile: .mixedUnknown,
                     duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0))
  }

  /// The scans that were started and have no answer yet. Each callback keeps the
  /// state alive, so it is forgotten as soon as it has been called.
  private final class PendingScans {
    private var callbacks: [(Result<ClipIndex, Error>) -> Void] = []

    func add(_ callback: @escaping (Result<ClipIndex, Error>) -> Void) { callbacks.append(callback) }

    func answerOldest(_ result: Result<ClipIndex, Error>) {
      guard !callbacks.isEmpty else { Issue.record("no scan is waiting for an answer"); return }
      callbacks.removeFirst()(result)
    }

    func drain() {
      while !callbacks.isEmpty { answerOldest(.failure(CancellationError())) }
    }
  }

  /// How often access to each source was started and not yet stopped.
  private final class SourceAccess {
    private var counts: [String: Int] = [:]
    var open: [String: Int] { counts.filter { $0.value != 0 } }

    func start(_ url: URL) { counts[url.standardizedFileURL.path, default: 0] += 1 }
    func stop(_ url: URL) { counts[url.standardizedFileURL.path, default: 0] -= 1 }
    func count(_ url: URL) -> Int { counts[url.standardizedFileURL.path, default: 0] }
  }

  /// Runs `body` with a state whose scans the test answers. Whatever `body` leaves
  /// unanswered, neither the state nor any access to a source may outlive it.
  private func withState(_ body: @MainActor (AppState, PendingScans, SourceAccess) async throws -> Void) async throws {
    let suite = "TescamTests.switch.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let scans = PendingScans()
    let access = SourceAccess()
    weak var remaining: AppState?
    var failure: (any Error)?
    do {
      let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [],
                              startSecurityScopedAccess: { access.start($0); return true },
                              stopSecurityScopedAccess: { access.stop($0) })
      let state = AppState(sourceStore: store, scanRunner: { _, finish in scans.add(finish) })
      remaining = state
      do { try await body(state, scans, access) } catch { failure = error }
      state.shutdownForTermination()
      scans.drain()
    }
    // The last answers arrive on the main queue and hold the state until then.
    for _ in 0..<200 where remaining != nil { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(remaining == nil, "the state outlived its test")
    #expect(access.open.isEmpty, "\(access.open)")
    if let failure { throw failure }
  }

  private func settle() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
  }

  private func makeFolder(_ name: String, in root: TemporaryDirectory) throws -> URL {
    let folder = root.url.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("clip".utf8).write(to: folder.appendingPathComponent("front.mp4"))
    return folder
  }

  private func front(of folder: URL) -> URL { folder.appendingPathComponent("front.mp4").standardizedFileURL }

  @Test func switchingToARecordingWithEqualFirstDurationsReplacesTheLoadedFiles() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let a = try makeFolder("a", in: root), b = try makeFolder("b", in: root)
    try await withState { state, scans, access in
      state.indexSources([a])
      scans.answerOldest(.success(index(folder: a, files: [.front: "front.mp4"])))
      await settle()
      let epochA = state.playback.loadEpoch
      #expect(state.playback.files.mapValues(\.standardizedFileURL) == [.front: front(of: a)])
      #expect(access.count(a) == 1)

      // B: same first duration, same segment index and offset, different footage.
      state.indexSources([b])
      scans.answerOldest(.success(index(folder: b, files: [.front: "front.mp4"])))
      await settle()
      #expect(state.playback.files.mapValues(\.standardizedFileURL) == [.front: front(of: b)])
      #expect(state.playback.loadEpoch != epochA)
      #expect(state.clipSets.first?.files == state.playback.files)
      #expect(access.count(a) == 0 && access.count(b) == 1)
    }
  }

  @Test func reloadingReplacedFilesAtTheSamePathsRetiresTheCachedFrames() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let a = try makeFolder("a", in: root)
    try await withState { state, scans, access in
      state.indexSources([a])
      scans.answerOldest(.success(index(folder: a, files: [.front: "front.mp4"])))
      await settle()
      let before = state.playback.snapshot()

      try Data("replaced".utf8).write(to: a.appendingPathComponent("front.mp4"))
      state.reloadSources()
      scans.answerOldest(.success(index(folder: a, files: [.front: "front.mp4"])))
      await settle()
      let after = state.playback.snapshot()
      #expect(after.files == before.files)
      #expect(after.loadEpoch != before.loadEpoch)
      #expect(access.count(a) == 1)
    }
  }

  @Test func failedAndSupersededScansKeepTheLastValidRecording() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let a = try makeFolder("a", in: root), b = try makeFolder("b", in: root)
    try await withState { state, scans, access in
      state.indexSources([a])
      scans.answerOldest(.success(index(folder: a, files: [.front: "front.mp4"])))
      await settle()
      state.stepPlayback(by: 30)
      let files = state.playback.files
      let epoch = state.playback.loadEpoch
      let seconds = state.currentSeconds

      // Failed scan.
      state.indexSources([b])
      scans.answerOldest(.failure(ClipIndexError.noClipsFound))
      await settle()
      #expect(state.playback.files == files)
      #expect(state.playback.loadEpoch == epoch)
      #expect(state.currentSeconds == seconds)
      #expect(state.clipSets.count == 1 && state.clipSets[0].files == files)
      #expect(access.count(a) == 1 && access.count(b) == 0)

      // Superseded scan: the first of two finishes after the second was requested.
      state.indexSources([b])
      state.indexSources([b])
      #expect(access.count(b) == 2)
      scans.answerOldest(.success(index(folder: b, files: [.front: "front.mp4"])))
      await settle()
      #expect(state.playback.files == files)
      #expect(state.playback.loadEpoch == epoch)
      #expect(access.count(a) == 1 && access.count(b) == 1)
      // The second scan is still running when the app shuts down.
    }
  }
}

// MARK: - Texture lifetime (#14, preview)

private final class FakeCommandBuffer: CompletionRegistering {
  var handlers: [@Sendable () -> Void] = []
  func registerCompletion(_ block: @escaping @Sendable () -> Void) { handlers.append(block) }
  func complete() {
    let run = handlers
    handlers.removeAll()
    run.forEach { $0() }
  }
}

private final class FakeWrapper {}

@MainActor
struct PreviewTextureLifetimeTests {
  @Test func wrappersSurviveReplacementAndAreReleasedOnlyAfterCompletion() {
    let buffer = FakeCommandBuffer()
    let gate = InFlightWorkGate(limit: 3)
    #expect(gate.tryAcquire())
    weak var weakWrapper: FakeWrapper?
    do {
      var wrapper: FakeWrapper? = FakeWrapper()
      weakWrapper = wrapper
      retainUntilCompletion([wrapper!], gate: gate, on: buffer)
      // The decoder replaces its frame, a seek / source switch drops the cache:
      // the cache's own reference goes away.
      wrapper = nil
    }
    #expect(weakWrapper != nil, "owner must stay alive while the GPU may still sample it")
    #expect(gate.count == 1)
    buffer.complete()
    #expect(weakWrapper == nil, "owner must be released once the command buffer completed")
    #expect(gate.count == 0)
  }

  @Test func wrappersAreReleasedAtCompletionEvenIfTheSubmissionKeepsItsBlock() {
    let buffer = FakeCommandBuffer()
    weak var weakWrapper: FakeWrapper?
    do {
      let wrapper = FakeWrapper()
      weakWrapper = wrapper
      retainUntilCompletion([wrapper], on: buffer)
    }
    let kept = buffer.handlers // submission retains the block after running it
    kept.forEach { $0() }
    #expect(weakWrapper == nil)
    withExtendedLifetime(kept) {}
  }

  @Test func teardownBeforeCompletionDoesNotReleaseInFlightOwners() {
    let buffers = (0..<3).map { _ in FakeCommandBuffer() }
    let gate = InFlightWorkGate(limit: 3)
    var weakOwners: [WeakBox] = []
    var holder: [FakeWrapper]? = []
    for buffer in buffers {
      #expect(gate.tryAcquire())
      let w = FakeWrapper()
      holder?.append(w)
      weakOwners.append(WeakBox(w))
      retainUntilCompletion([w], gate: gate, on: buffer)
    }
    holder = nil // renderer / cache torn down
    #expect(weakOwners.allSatisfy { $0.value != nil })
    #expect(!gate.tryAcquire(), "work in flight is bounded")
    buffers[0].complete()
    #expect(weakOwners[0].value == nil && weakOwners[1].value != nil)
    #expect(gate.tryAcquire())
    buffers[1].complete(); buffers[2].complete()
    #expect(weakOwners.allSatisfy { $0.value == nil })
  }

  private final class WeakBox { weak var value: FakeWrapper?; init(_ v: FakeWrapper) { value = v } }

  @Test func gateNeverGoesNegative() {
    let gate = InFlightWorkGate(limit: 1)
    gate.release()
    #expect(gate.count == 0)
    #expect(gate.tryAcquire())
    #expect(!gate.tryAcquire())
  }
}

// MARK: - Frame cache against synthetic frame-numbered clips (#12)

/// 12 white/black 16 px blocks along the top edge encode the frame number
/// (plus `offset`) in binary, so a decoded texture says which sample it shows.
/// The next two blocks distinguish the back and left cameras from the front one.
private enum FrameNumberedClip {
  static let bits = 12

  nonisolated static func ffmpegURL() -> URL? {
    ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
      .map { URL(fileURLWithPath: $0) }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }

  // Each test needs a file of its own, but the two long clips only need encoding once.
  @MainActor private static var originals: [Camera: Data] = [:]

  @MainActor static func make(at url: URL, camera: Camera = .front, seconds: Int, offset: Int,
                              rate: Double = 30, indexFirst: Bool = false, leavingOut missing: Int? = nil) throws -> Bool {
    let shared = seconds == 45 && offset == 0 && rate == 30 && !indexFirst && missing == nil
    if shared, let bytes = originals[camera] {
      try bytes.write(to: url, options: .withoutOverwriting)
      return true
    }
    guard let ffmpeg = ffmpegURL() else { return false }
    var filters: [String] = []
    for bit in 0..<bits {
      filters.append("drawbox=x=\(bit * 16):y=0:w=16:h=16:color=white:t=fill:enable='bitand(n+\(offset)\\,\(1 << bit))'")
    }
    if camera != .front {
      let block = camera == .back ? bits : bits + 1
      filters.append("drawbox=x=\(block * 16):y=0:w=16:h=16:color=white:t=fill")
    }
    // The frame before the missing one is then shown for two intervals.
    if let missing { filters.append("select='not(eq(n\\,\(missing)))'") }
    let process = Process()
    process.executableURL = ffmpeg
    process.arguments = [
      "-v", "error", "-n", "-f", "lavfi", "-i", "color=c=black:s=256x144:r=\(rate):d=\(seconds)",
      "-vf", filters.joined(separator: ","), "-c:v", "libx264", "-preset", "ultrafast", "-crf", "8",
      "-pix_fmt", "yuv420p", "-g", "30", "-bf", "0",
      "-frames:v", String(Int((Double(seconds) * rate).rounded()))
    ] + (missing == nil ? [] : ["-fps_mode", "vfr"])
      + (indexFirst ? ["-movflags", "+faststart"] : []) + [url.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: url.path) else { return false }
    if shared { originals[camera] = try Data(contentsOf: url) }
    return true
  }

  /// Decodes the frame number from the texture's top-left blocks.
  static func number(of texture: MTLTexture) -> Int {
    let lit = litBlocks(of: texture, count: bits)
    return lit.indices.reduce(0) { lit[$1] ? $0 | 1 << $1 : $0 }
  }

  /// The frame number of a picture shown for `camera`. One of the other camera fails the test.
  static func number(of texture: MTLTexture, shownFor camera: Camera, sourceLocation: SourceLocation = #_sourceLocation) -> Int {
    #expect(self.camera(of: texture) == camera, sourceLocation: sourceLocation)
    return number(of: texture)
  }

  /// The camera whose clip the picture comes from, whatever its moment.
  static func camera(of texture: MTLTexture) -> Camera {
    let marks = litBlocks(of: texture, count: bits + 2)
    return marks[bits] ? .back : (marks[bits + 1] ? .left : .front)
  }

  private static func litBlocks(of texture: MTLTexture, count: Int) -> [Bool] {
    var pixels = [UInt8](repeating: 0, count: texture.width * 4)
    texture.getBytes(&pixels, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, 1), mipmapLevel: 0)
    return (0..<count).map { block in
      let x = (block * 16 + 8) * texture.width / 256
      return Int(pixels[x * 4]) + Int(pixels[x * 4 + 1]) + Int(pixels[x * 4 + 2]) > 3 * 128
    }
  }
}

@MainActor
@Suite(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal),
       .enabled(if: FrameNumberedClip.ffmpegURL() != nil, "FFmpeg is needed for numbered pictures."))
struct PreviewFrameCacheSettlingTests {
  private final class Fixture {
    let dir: TemporaryDirectory
    let front: URL
    /// Nil unless the test asked for a second camera.
    let back: URL?
    init(dir: TemporaryDirectory, withBack: Bool) {
      self.dir = dir
      front = dir.url.appendingPathComponent("front.mp4")
      back = withBack ? dir.url.appendingPathComponent("back.mp4") : nil
    }
  }

  private func makeFixture(withBack: Bool = false) throws -> Fixture? {
    let dir = try TemporaryDirectory.make()
    let fixture = Fixture(dir: dir, withBack: withBack)
    guard try FrameNumberedClip.make(at: fixture.front, seconds: 45, offset: 0),
          try fixture.back.map({ try FrameNumberedClip.make(at: $0, camera: .back, seconds: 45, offset: 0) }) ?? true else {
      try? dir.remove()
      return nil
    }
    return fixture
  }

  private func snapshot(epoch: Int, generation: Int, seconds: Double, files: [Camera: URL]) -> PlaybackSnapshot {
    PlaybackSnapshot(loadEpoch: epoch, seekGeneration: generation, itemSeconds: seconds, isPlaying: false,
                     files: files, cameraDurations: files.mapValues { _ in 45 }, cameraFrameRates: files.mapValues { _ in 30 })
  }

  /// Polls like the draw loop until the cache has an at-rest frame for every
  /// camera. During the scrub-hold window the cache may legitimately answer with
  /// the previous frame of the same file, so no answer counts before it lapsed.
  private func settle(_ cache: PreviewFrameCache, _ snap: PlaybackSnapshot, cameras: [Camera]) async throws -> [Camera: Int] {
    var numbers: [Camera: Int] = [:]
    let restAt = Date().addingTimeInterval(PreviewFrameCache.scrubHoldWindow + 0.05)
    for _ in 0..<400 {
      let atRest = Date() >= restAt
      numbers.removeAll()
      for camera in cameras {
        if let frame = cache.frame(for: camera, snapshot: snap, onReady: {}) {
          numbers[camera] = FrameNumberedClip.number(of: frame.texture, shownFor: camera)
        }
      }
      if atRest, numbers.count == cameras.count { return numbers }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    return numbers
  }

  private func requireCache() throws -> PreviewFrameCache {
    let device = try #require(MTLCreateSystemDefaultDevice())
    return PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil)
  }

  /// The index of a cut clip still promises its full length, so a slow camera can be sent past the real end.
  @Test func aReaderStartedPastTheRealEndOfACutClipSaysSo() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = dir.url.appendingPathComponent("cut.mp4")
    guard try FrameNumberedClip.make(at: url, seconds: 8, offset: 0, indexFirst: true) else {
      Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return
    }
    let whole = try Data(contentsOf: url)
    let pictures = try #require(whole.range(of: Data("mdat".utf8))).upperBound
    try whole.prefix(pictures + (whole.count - pictures) / 4).write(to: url)

    let device = try #require(MTLCreateSystemDefaultDevice())
    var textureCache: CVMetalTextureCache?
    CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    let decoder = SequentialCameraDecoder(textureCache: try #require(textureCache))
    defer { decoder.tearDown() }
    decoder.reposition(url: url, at: 6)
    var tail: SequentialCameraDecoder.Tail?
    for step in 0..<200 where tail == nil {
      _ = decoder.requestFrame(url: url, at: 6 + Double(step) * 0.005, interval: 1.0 / 30.0, onReady: {})
      try await Task.sleep(nanoseconds: 20_000_000)
      tail = decoder.tail(for: url)
    }
    #expect(tail == .ended(at: 6) || tail == .failed(at: 6), "\(String(describing: tail))")
  }

  @Test func backwardSeekSettlesOnTheSampleCoveringTheTargetForEveryCamera() async throws {
    guard let fixture = try makeFixture(withBack: true) else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let backClip = try #require(fixture.back)
    let cache = try requireCache()
    let files: [Camera: URL] = [.front: fixture.front, .back: backClip]
    let cameras: [Camera] = [.front, .back]

    let initial = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 20, files: files), cameras: cameras)
    #expect(initial == [.front: 600, .back: 600])

    // 40 s is requested, then the scrub goes back to 10 s before it can finish.
    for camera in cameras { _ = cache.frame(for: camera, snapshot: snapshot(epoch: 1, generation: 2, seconds: 40, files: files), onReady: {}) }
    let settled = try await settle(cache, snapshot(epoch: 1, generation: 3, seconds: 10, files: files), cameras: cameras)
    #expect(settled == [.front: 300, .back: 300])

    // Late completions of the 40 s decode must not replace the settled frame.
    try await Task.sleep(nanoseconds: 600_000_000)
    for camera in cameras {
      let frame = cache.frame(for: camera, snapshot: snapshot(epoch: 1, generation: 3, seconds: 10, files: files), onReady: {})
      #expect(frame.map { FrameNumberedClip.number(of: $0.texture, shownFor: camera) } == 300)
    }
  }

  /// Read the actual last picture, including when the two cameras have different rates.
  @Test func theLastPictureCanBeSeenAndSavedAtEachCameraRate() async throws {
    for rates: [Camera: Double] in [[.front: 25], [.front: 30], [.front: 36.027], [.front: 60], [.front: 25, .back: 60]] {
      let dir = try TemporaryDirectory.make()
      defer { try? dir.remove() }
      var files: [Camera: URL] = [:]
      for (camera, rate) in rates {
        let file = dir.url.appendingPathComponent("\(camera.rawValue).mp4")
        try #require(try FrameNumberedClip.make(at: file, camera: camera, seconds: 2, offset: 0, rate: rate))
        files[camera] = file
      }
      let state = AppState()
      defer { state.shutdownForTermination() }
      let start = Date(timeIntervalSince1970: 1_700_000_000)
      let durations = rates.mapValues { ($0 * 2).rounded() / $0 }
      let length = try #require(durations.values.max())
      state.clipSets = [ClipSet(timestamp: "last", date: start, duration: length, files: files,
                               cameraDurations: durations, cameraFrameRates: rates)]
      state.minDate = start
      state.maxDate = start.addingTimeInterval(length)
      state.rebuildTimelineForTesting()
      let event = TescamEventSummary(id: "e", clipIndex: 0, timestamp: start.addingTimeInterval(1),
                                     folderURL: nil, thumbnailURL: nil, city: "", street: "", reason: "",
                                     camera: "front", coordinate: nil)
      state.eventSummaries = [event]
      state.jumpToEvent(event)
      let cache = try requireCache()
      let cameras = Array(rates.keys)
      let middle = try await settle(cache, state.playback.snapshot(), cameras: cameras)
      #expect(middle == rates.mapValues { Int($0) })
      state.stepPlayback(by: 5)
      let step = state.playback.snapshot().itemSeconds
      state.beginSeek()
      state.liveSeek(to: 2)
      state.endSeek()
      let end = state.playback.snapshot()
      #expect(end.itemSeconds == step)
      let expected = rates.mapValues { Int(($0 * 2).rounded()) - 1 }
      let shown = try await settle(cache, end, cameras: cameras)
      #expect(shown == expected)
      for (camera, url) in files {
        let rate = try #require(end.cameraFrameRates[camera])
        let saved = try await CameraPicture.read(from: url, at: end.itemSeconds, frameRate: rate,
                                                 duration: end.cameraDurations[camera])
        #expect(Int((saved.seconds * rate).rounded()) == expected[camera])
      }
    }
  }

  @Test func reverseDirectionAndTargetsInOnePreviewBucketResolveToTheirOwnSamples() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let cache = try requireCache()
    let files: [Camera: URL] = [.front: fixture.front]
    var generation = 0
    func at(_ seconds: Double) async throws -> Int? {
      generation += 1
      return try await settle(cache, snapshot(epoch: 1, generation: generation, seconds: seconds, files: files), cameras: [.front])[.front]
    }
    #expect(try await at(10.0) == 300)
    #expect(try await at(10.05) == 301)   // same 1/12 s bucket as 10.0
    #expect(try await at(10.0) == 300)    // paused step back
    #expect(try await at(10.0 + 1.0 / 30.0 + 0.001) == 301)
    #expect(try await at(30.0) == 900)
    #expect(try await at(29.9) == 897)
    // Direction changes while decodes are pending: only the last request counts.
    for seconds in [20.0, 5.0, 25.0, 12.0] {
      generation += 1
      _ = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: generation, seconds: seconds, files: files), onReady: {})
    }
    let final = try await settle(cache, snapshot(epoch: 1, generation: generation, seconds: 12.0, files: files), cameras: [.front])
    #expect(final[.front] == 360)
  }

  @Test func lastSeekAfterRapidDirectionChangesArrivesOnItsOwnAfterTheHoldWindow() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let cache = try requireCache()
    let files: [Camera: URL] = [.front: fixture.front]
    // Establish a shown frame, then scrub without polling again.
    _ = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 10, files: files), cameras: [.front])
    var generation = 1
    for seconds in [20.0, 5.0, 25.0, 12.0] {
      generation += 1
      _ = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: generation, seconds: seconds, files: files), onReady: {})
    }
    // No polling: the decode for the last target must run on its own, and the
    // hold window must lapse, before anything is asked again.
    try await Task.sleep(nanoseconds: UInt64((PreviewFrameCache.scrubHoldWindow + 0.6) * 1_000_000_000))
    // Window lapsed: the first answer is the covering sample, never the held one.
    let frame = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: generation, seconds: 12.0, files: files), onReady: {})
    #expect(frame.map { FrameNumberedClip.number(of: $0.texture) } == 360)
  }

  @Test func replacedFileAtTheSamePathNeverReturnsCachedFramesOfTheOldFile() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let cache = try requireCache()
    let files: [Camera: URL] = [.front: fixture.front]
    let old = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 10, files: files), cameras: [.front])
    #expect(old[.front] == 300)

    // Same path, different footage (numbering offset 1000), same duration.
    try FileManager.default.removeItem(at: fixture.front)
    #expect(try FrameNumberedClip.make(at: fixture.front, seconds: 45, offset: 1000))

    // New load epoch: the very first answer is either pending or the new file, never 300.
    let first = cache.frame(for: .front, snapshot: snapshot(epoch: 2, generation: 2, seconds: 10, files: files), onReady: {})
    #expect(first == nil)
    let new = try await settle(cache, snapshot(epoch: 2, generation: 2, seconds: 10, files: files), cameras: [.front])
    #expect(new[.front] == 1300)
  }

  private final class TestClock: @unchecked Sendable {
    var now: TimeInterval = 100
  }

  @Test func scrubHoldsTheSameFilesLastFrameAndAtRestShowsOnlyTheCoveringSample() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let device = try #require(MTLCreateSystemDefaultDevice())
    let clock = TestClock()
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil, clock: { clock.now })
    let files: [Camera: URL] = [.front: fixture.front]

    let first = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 40, files: files), cameras: [.front])
    #expect(first[.front] == 1200)

    // Backward scrub steps with no cached frame: the previous frame of the same
    // file stays up (no nil / black) while the generation keeps changing.
    for (step, seconds) in [30.0, 20.0, 10.0].enumerated() {
      clock.now += 0.05
      let held = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: 2 + step, seconds: seconds, files: files), onReady: {})
      #expect(held != nil)
      if let held, held.sampleIndex != Int(seconds * 30) {
        #expect(held.sampleIndex == 1200)
      }
    }

    // Seeks stop: after the window only the sample covering 10 s may be shown.
    clock.now += PreviewFrameCache.scrubHoldWindow + 0.05
    let atRest = snapshot(epoch: 1, generation: 4, seconds: 10, files: files)
    for _ in 0..<400 {
      if let frame = cache.frame(for: .front, snapshot: atRest, onReady: {}) {
        #expect(FrameNumberedClip.number(of: frame.texture) == 300)
        break
      }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    // Late completions of the scrub's earlier targets never replace it.
    try await Task.sleep(nanoseconds: 500_000_000)
    let late = cache.frame(for: .front, snapshot: atRest, onReady: {})
    #expect(late.map { FrameNumberedClip.number(of: $0.texture) } == 300)
  }

  @Test func scrubNeverHoldsAFrameOfAnotherFileOrRecording() async throws {
    guard let fixture = try makeFixture(withBack: true) else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let backClip = try #require(fixture.back)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let clock = TestClock()
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil, clock: { clock.now })
    _ = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 40, files: [.front: fixture.front]), cameras: [.front])

    // Other file, same epoch: nothing to hold.
    let otherFile = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: 2, seconds: 5, files: [.front: backClip]), onReady: {})
    #expect(otherFile == nil)
    // New recording: nothing to hold either.
    let otherEpoch = cache.frame(for: .front, snapshot: snapshot(epoch: 2, generation: 3, seconds: 5, files: [.front: fixture.front]), onReady: {})
    #expect(otherEpoch == nil)
  }

  // MARK: A request that waits for its worker (#154)

  @MainActor private final class ReadyCount {
    var value = 0
  }

  /// Draws `snapshots` while no worker can start yet, lets the worker go and waits for the
  /// request to redraw, as a paused view does: nothing asks the cache again meanwhile.
  private func drawBeforeTheWorkerStarts(
    _ snapshots: [PlaybackSnapshot], clock: TestClock = TestClock(), stepping: TimeInterval = 0, invalidating: Bool = false
  ) async throws -> (cache: PreviewFrameCache, redraws: Int) {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let queue = DispatchQueue(label: "TescamTests.decode", attributes: .concurrent)
    let cache = PreviewFrameCache(
      textureLoader: MTKTextureLoader(device: device), device: nil, clock: { clock.now }, decodeQueue: queue
    )
    cache.setDisplaySize(CGSize(width: 128, height: 72), for: .front)
    let ready = ReadyCount()
    queue.suspend()
    for (index, snapshot) in snapshots.enumerated() {
      if index > 0 { clock.now += stepping }
      if invalidating, index == snapshots.count - 1 { cache.invalidate(camera: .front) }
      let shown = cache.frame(for: .front, snapshot: snapshot, onReady: { ready.value += 1 })
      #expect(shown == nil)
      #expect(cache.stats().pendingJobs == 1)
    }
    queue.resume()
    for _ in 0..<400 where ready.value == 0 || cache.stats().pendingJobs > 0 { try await Task.sleep(nanoseconds: 25_000_000) }
    // Drain the redraws already posted by the worker.
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      DispatchQueue.main.async { done.resume() }
    }
    return (cache, ready.value)
  }

  @Test func aSecondDrawBeforeTheWorkerStartsKeepsTheRequest() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let files: [Camera: URL] = [.front: fixture.front]
    let a = snapshot(epoch: 1, generation: 1, seconds: 10, files: files)
    let b = snapshot(epoch: 1, generation: 1, seconds: 20, files: files)
    let replaced = snapshot(epoch: 2, generation: 1, seconds: 10, files: files)
    for (name, draws, invalidating) in [
      ("A A", [a, a], false), ("A B A", [a, b, a], false), ("retired, then A again", [a, a], true),
      ("another recording", [a, replaced, replaced], false)
    ] {
      let (cache, redraws) = try await drawBeforeTheWorkerStarts(draws, invalidating: invalidating)
      #expect(redraws == 1, "\(name)")
      #expect(cache.stats().decodes == 1, "\(name)")
      #expect(cache.stats().pendingJobs == 0, "\(name)")
      let last = try #require(draws.last)
      let shown = cache.frame(for: .front, snapshot: last, onReady: {})
      let frame = try #require(shown, "\(name)")
      #expect(FrameNumberedClip.number(of: frame.texture) == 300, "\(name)")
    }
  }

  @Test func aWaitingScrubRequestIsRaisedToTheNativeSizeAtRest() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let files: [Camera: URL] = [.front: fixture.front]
    // The new seek generation makes the second draw a scrub; the third comes at rest.
    let (cache, redraws) = try await drawBeforeTheWorkerStarts([
      snapshot(epoch: 1, generation: 1, seconds: 40, files: files),
      snapshot(epoch: 1, generation: 2, seconds: 10, files: files),
      snapshot(epoch: 1, generation: 2, seconds: 10, files: files)
    ], stepping: PreviewFrameCache.scrubHoldWindow + 0.05)
    #expect(redraws >= 1)
    #expect(cache.stats().decodes == 1)
    let shown = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: 2, seconds: 10, files: files), onReady: {})
    let frame = try #require(shown)
    #expect(frame.isFullQuality)
    #expect(FrameNumberedClip.number(of: frame.texture) == 300)
  }

  // MARK: Scrub decoding (#34)

  @Test func scrubDecodesAtTileSizeAndRestResolvesTheSameSampleAtFullQuality() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let device = try #require(MTLCreateSystemDefaultDevice())
    let clock = TestClock()
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil, clock: { clock.now })
    let files: [Camera: URL] = [.front: fixture.front]
    cache.setDisplaySize(CGSize(width: 128, height: 72), for: .front)

    _ = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 40, files: files), cameras: [.front])
    clock.now += 0.05
    let scrub = snapshot(epoch: 1, generation: 2, seconds: 10, files: files)
    var scrubFrame: PreviewFrame?
    for _ in 0..<400 {
      if let frame = cache.frame(for: .front, snapshot: scrub, onReady: {}), frame.sampleIndex == 300 { scrubFrame = frame; break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    let reduced = try #require(scrubFrame)
    #expect(!reduced.isFullQuality)
    #expect(reduced.texture.width <= 128)
    #expect(FrameNumberedClip.number(of: reduced.texture, shownFor: .front) == 300)

    // Seeks stop: same sample, native size, same camera and orientation.
    clock.now += PreviewFrameCache.scrubHoldWindow + 0.05
    var final: PreviewFrame?
    for _ in 0..<400 {
      if let frame = cache.frame(for: .front, snapshot: scrub, onReady: {}) {
        #expect(frame.sampleIndex == 300)
        if frame.isFullQuality { final = frame; break }
      }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    let full = try #require(final)
    #expect(full.texture.width == 256 && full.texture.height == 144)
    #expect(FrameNumberedClip.number(of: full.texture) == 300)
    try await Task.sleep(nanoseconds: 300_000_000)
    #expect(cache.stats().pendingJobs == 0)
  }

  @Test func aScrubKeepsAtMostOneRunningAndOneWaitingDecodePerCameraAndSettlesOnTheLastSeek() async throws {
    guard let fixture = try makeFixture() else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let device = try #require(MTLCreateSystemDefaultDevice())
    let clock = TestClock()
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil, clock: { clock.now })
    let files: [Camera: URL] = [.front: fixture.front]
    _ = try await settle(cache, snapshot(epoch: 1, generation: 1, seconds: 40, files: files), cameras: [.front])

    for step in 0..<80 {
      clock.now += 0.01
      let seconds = Double((step * 7) % 44)
      _ = cache.frame(for: .front, snapshot: snapshot(epoch: 1, generation: 2 + step, seconds: seconds, files: files), onReady: {})
      #expect(cache.stats().pendingJobs <= 2)
    }
    #expect(cache.stats().peakPendingJobs <= 2)

    clock.now += PreviewFrameCache.scrubHoldWindow + 0.05
    let last = snapshot(epoch: 1, generation: 200, seconds: 12, files: files)
    var final: PreviewFrame?
    for _ in 0..<400 {
      if let frame = cache.frame(for: .front, snapshot: last, onReady: {}), frame.isFullQuality, frame.sampleIndex == 360 { final = frame; break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    let frame = try #require(final)
    #expect(FrameNumberedClip.number(of: frame.texture) == 360)
    try await Task.sleep(nanoseconds: 300_000_000)
    let stats = cache.stats()
    #expect(stats.pendingJobs == 0)
    // Nothing decoded for an earlier target took the place of the selected image.
    #expect(cache.frame(for: .front, snapshot: last, onReady: {}).map { FrameNumberedClip.number(of: $0.texture) } == 360)
    // Decoded images waiting for upload are gone; what is left is cached textures.
    #expect(stats.retainedBytes <= 90 * 256 * 144 * 4)
  }

  // MARK: Camera states (#13)

  @Test func absentEndedAndUnreadableCamerasShowNoFrameWhileHealthyOnesKeepTheirs() async throws {
    guard let fixture = try makeFixture(withBack: true) else { Issue.record("ffmpeg unavailable: frame-numbered fixture not generated"); return }
    defer { try? fixture.dir.remove() }
    let backClip = try #require(fixture.back)
    let cache = try requireCache()
    let left = fixture.dir.url.appendingPathComponent("left.mp4")
    try #require(try FrameNumberedClip.make(at: left, camera: .left, seconds: 45, offset: 0))
    var snap = snapshot(epoch: 1, generation: 1, seconds: 30, files: [.front: fixture.front, .back: backClip, .left: left])
    snap.cameraDurations[.back] = 20          // shorter than the set
    snap.unreadableCameras = [.left]
    let cameras: [Camera] = [.front, .back, .left, .right]

    let healthy = try await settle(cache, snap, cameras: [.front])
    #expect(healthy[.front] == 900)
    for camera in cameras where camera != .front {
      #expect(cache.frame(for: camera, snapshot: snap, onReady: {}) == nil)
    }
    #expect(cache.previewState(for: .front, snapshot: snap) == .live)
    #expect(cache.previewState(for: .back, snapshot: snap) == .ended)
    #expect(cache.previewState(for: .left, snapshot: snap) == .unreadable)
    #expect(cache.previewState(for: .right, snapshot: snap) == .absent)

    // The ended camera showed a frame earlier in its life; it must not linger.
    var earlier = snap; earlier.seekGeneration = 2; earlier.itemSeconds = 10
    let back = try await settle(cache, earlier, cameras: [.back])
    #expect(back[.back] == 300)
    var later = snap; later.seekGeneration = 3; later.itemSeconds = 20.5
    #expect(cache.frame(for: .back, snapshot: later, onReady: {}) == nil)
    #expect(cache.previewState(for: .back, snapshot: later) == .ended)
    // 0.2 s past its own end is inside the end grace: still live, black only after 0.25 s.
    var grace = snap; grace.seekGeneration = 4; grace.itemSeconds = 20.2
    #expect(cache.previewState(for: .back, snapshot: grace) == .live)
    // Seeking back brings it back: states are per instant, not sticky.
    let again = try await settle(cache, earlier, cameras: [.back])
    #expect(again[.back] == 300)
    // The clip of the unreadable camera is whole, so it returns with the mark gone.
    var unmarked = snap; unmarked.seekGeneration = 5; unmarked.unreadableCameras = []
    let returned = try await settle(cache, unmarked, cameras: [.left])
    #expect(returned[.left] == 900)
    #expect(cache.previewState(for: .left, snapshot: unmarked) == .live)
  }

  @Test func aMomentInsideALongFrameShowsThatFrameInsteadOfAFailure() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = dir.url.appendingPathComponent("uneven.mp4")
    guard try FrameNumberedClip.make(at: url, seconds: 3, offset: 0, leavingOut: 40) else {
      Issue.record("ffmpeg unavailable: fixture not generated"); return
    }
    let cache = try requireCache()
    let files: [Camera: URL] = [.front: url]
    for (step, moment) in [(seconds: 1.32, number: 39), (seconds: 1.35, number: 39), (seconds: 1.38, number: 41)].enumerated() {
      let snap = snapshot(epoch: 1, generation: step + 1, seconds: moment.seconds, files: files)
      let settled = try await settle(cache, snap, cameras: [.front])
      #expect(settled[.front] == moment.number, "at \(moment.seconds)")
      #expect(cache.previewState(for: .front, snapshot: snap) == .live, "at \(moment.seconds)")
    }
  }

  @Test func aPausedViewPastTheRealEndOfAClipIsFailedNotFrozen() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let short = dir.url.appendingPathComponent("short.mp4")
    guard try FrameNumberedClip.make(at: short, seconds: 5, offset: 0) else { Issue.record("ffmpeg unavailable: fixture not generated"); return }
    let cache = try requireCache()
    // The set declares 45 s for a file that really holds 5 s.
    let snap = snapshot(epoch: 1, generation: 1, seconds: 30, files: [.front: short])
    var state = CameraPreviewState.live
    for _ in 0..<400 {
      #expect(cache.frame(for: .front, snapshot: snap, onReady: {}) == nil)
      state = cache.previewState(for: .front, snapshot: snap)
      if state == .failed { break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    #expect(state == .failed)
  }
}

// MARK: - Frames while playing

/// The same clips through the playback readers: `isPlaying` is true and a Metal
/// device is supplied, so every draw after the first is served by a reader.
@MainActor
@Suite(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal),
       .enabled(if: FrameNumberedClip.ffmpegURL() != nil, "FFmpeg is needed for numbered pictures."))
struct PreviewFramesDuringPlaybackTests {
  private final class ManualClock { var now: TimeInterval = 100 }
  private let interval = 1.0 / 30.0

  private func makeCache(clock: ManualClock) throws -> PreviewFrameCache {
    let device = try #require(MTLCreateSystemDefaultDevice())
    return PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: device, clock: { clock.now })
  }

  private func snapshot(_ seconds: Double, generation: Int = 1, files: [Camera: URL], durations: [Camera: Double]) -> PlaybackSnapshot {
    PlaybackSnapshot(loadEpoch: 1, seekGeneration: generation, itemSeconds: seconds, isPlaying: true,
                     files: files, cameraDurations: durations, cameraFrameRates: files.mapValues { _ in 30 })
  }

  /// Draws at one moment until the camera shows frame `number`. A picture on the
  /// way there may be an earlier frame, never a later one, and is always the
  /// frame it says it is.
  private func draw(_ cache: PreviewFrameCache, _ camera: Camera, _ snap: PlaybackSnapshot, until number: Int) async throws -> PreviewFrame? {
    for _ in 0..<400 {
      if let frame = cache.frame(for: camera, snapshot: snap, onReady: {}) {
        let shown = FrameNumberedClip.number(of: frame.texture, shownFor: camera)
        #expect(shown == frame.sampleIndex)
        #expect(shown <= number, "at \(snap.itemSeconds)")
        if shown == number { return frame }
      }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    return nil
  }

  @Test func playbackShowsTheFrameOfEachMomentAndASeekStartsOverThere() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let front = dir.url.appendingPathComponent("front.mp4")
    guard try FrameNumberedClip.make(at: front, seconds: 4, offset: 0) else { Issue.record("ffmpeg unavailable: fixture not generated"); return }
    let clock = ManualClock()
    let cache = try makeCache(clock: clock)
    let files: [Camera: URL] = [.front: front]

    let first = try await draw(cache, .front, snapshot(2.0, files: files, durations: [.front: 4]), until: 60)
    #expect(first != nil)
    for number in [61, 62, 63, 66, 72, 80, 90] {
      let moment = snapshot(Double(number) * interval + 0.01, files: files, durations: [.front: 4])
      let frame = try await draw(cache, .front, moment, until: number)
      #expect(frame?.owner != nil, "frame \(number) comes from the reader")
    }

    // Back to an earlier moment while playing.
    _ = cache.frame(for: .front, snapshot: snapshot(0.51, generation: 2, files: files, durations: [.front: 4]), onReady: {})
    clock.now += 1
    let sought = try await draw(cache, .front, snapshot(0.51, generation: 2, files: files, durations: [.front: 4]), until: 15)
    #expect(sought != nil)
    let after = try await draw(cache, .front, snapshot(0.61, generation: 2, files: files, durations: [.front: 4]), until: 18)
    #expect(after?.owner != nil)
  }

  @Test func aShortCameraHoldsItsLastFrameForTheGraceWhileTheOtherPlaysOn() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let front = dir.url.appendingPathComponent("front.mp4"), back = dir.url.appendingPathComponent("back.mp4")
    guard try FrameNumberedClip.make(at: front, seconds: 4, offset: 0),
          try FrameNumberedClip.make(at: back, camera: .back, seconds: 2, offset: 0) else { Issue.record("ffmpeg unavailable: fixture not generated"); return }
    let cache = try makeCache(clock: ManualClock())
    let files: [Camera: URL] = [.front: front, .back: back]
    let durations: [Camera: Double] = [.front: 4, .back: 2]

    for (seconds, frontNumber, backNumber) in [(1.51, 45, 45), (1.81, 54, 54), (2.11, 63, 59)] {
      let moment = snapshot(seconds, files: files, durations: durations)
      let frontFrame = try await draw(cache, .front, moment, until: frontNumber)
      #expect(frontFrame != nil, "front at \(seconds)")
      let backFrame = try await draw(cache, .back, moment, until: backNumber)
      #expect(backFrame != nil, "back at \(seconds)")
    }
    let past = snapshot(2.41, files: files, durations: durations)
    let playingOn = try await draw(cache, .front, past, until: 72)
    #expect(playingOn != nil)
    #expect(cache.frame(for: .back, snapshot: past, onReady: {}) == nil)
    #expect(cache.previewState(for: .back, snapshot: past) == .ended)
  }

  @Test func aClipWhosePicturesStopInTheMiddleTurnsBlackWithALabel() async throws {
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }
    let url = dir.url.appendingPathComponent("cut.mp4")
    guard try FrameNumberedClip.make(at: url, seconds: 8, offset: 0, indexFirst: true) else { Issue.record("ffmpeg unavailable: fixture not generated"); return }
    // The index still promises 8 s; about half of the pictures are gone.
    let whole = try Data(contentsOf: url)
    let pictures = try #require(whole.range(of: Data("mdat".utf8))).upperBound
    try whole.prefix(pictures + (whole.count - pictures) / 2).write(to: url)
    let cache = try makeCache(clock: ManualClock())

    var last = -1
    for step in 1...35 {
      let moment = snapshot(Double(step) * 0.2 + 0.01, files: [.front: url], durations: [.front: 8])
      let wanted = PreviewFrameTiming.sampleIndex(at: moment.itemSeconds, interval: interval)
      for _ in 0..<60 {
        if let frame = cache.frame(for: .front, snapshot: moment, onReady: {}) {
          let shown = FrameNumberedClip.number(of: frame.texture)
          #expect(shown <= wanted)
          #expect(moment.itemSeconds - frame.sampleTime <= PreviewFrameTiming.catchUpLimit)
          last = max(last, shown)
          if shown == wanted { break }
        } else if cache.previewState(for: .front, snapshot: moment) != .live {
          break
        }
        try await Task.sleep(nanoseconds: 10_000_000)
      }
    }
    #expect(last > 0 && last < 200)
    let end = snapshot(7.01, files: [.front: url], durations: [.front: 8])
    #expect(cache.frame(for: .front, snapshot: end, onReady: {}) == nil)
    let state = cache.previewState(for: .front, snapshot: end)
    #expect(state == .ended || state == .failed, "\(state)")
  }
}

struct CameraPreviewStateTests {
  @Test func resolveDistinguishesAbsentUnreadableEndedAndLive() {
    typealias S = CameraPreviewState
    #expect(S.resolve(hasFile: false, isUnreadable: false, seconds: 1, duration: nil) == .absent)
    #expect(S.resolve(hasFile: false, isUnreadable: true, seconds: 1, duration: 5) == .absent)
    #expect(S.resolve(hasFile: true, isUnreadable: true, seconds: 1, duration: 5) == .unreadable)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 4.99, duration: 5) == .live)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 5.0, duration: 5) == .live)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 5.02, duration: 5) == .live)   // inside the end grace
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 99, duration: nil) == .live)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 3.3, duration: 5, streamEnd: 3) == .ended)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 2.9, duration: 5, streamEnd: 3) == .live)
  }

  @Test func aCameraShortOfItsSetHoldsItsLastSampleForTheEndGraceThenGoesBlack() {
    typealias S = CameraPreviewState
    #expect(S.normalEndGrace == 0.25)
    // The set is 10 s; this camera's clip ends at 9.95 (0.05 s short): held through the grace.
    for t in [9.95, 9.99, 10.0, 10.1] {
      #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: t, duration: 9.95) == .live)
    }
    // 1.0 s short (9.0): held until 0.25 s past its end, black from that moment on.
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 9.2, duration: 9.0) == .live)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 9.249, duration: 9.0) == .live)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 9.25, duration: 9.0) == .ended)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 10.0, duration: 9.0) == .ended)
    // A stream that was seen to run out there has the same boundary, and so has the export.
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 9.249, duration: 10, streamEnd: 9) == .live)
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 9.25, duration: 10, streamEnd: 9) == .ended)
    var hold = ExportSampleHold()
    hold.recordSample(pts: 8.875, duration: 0.125)
    hold.markEnded(failed: false)
    #expect(hold.covers(9.249))
    #expect(!hold.covers(9.25))
    // A stream that ran out early gets the same grace.
    #expect(S.resolve(hasFile: true, isUnreadable: false, seconds: 3.2, duration: 5, streamEnd: 3) == .live)
  }

  @Test func onlyLiveHasNoLabel() {
    #expect(CameraPreviewState.live.label == nil)
    for state in [CameraPreviewState.absent, .ended, .gap, .unreadable, .failed] {
      #expect(state.label?.isEmpty == false)
    }
  }

  @Test func lastSampleIndexStaysInsideTheClip() {
    let interval = 1.0 / 30.0
    #expect(PreviewFrameTiming.lastSampleIndex(duration: 10, interval: interval) == 299)
    #expect(PreviewFrameTiming.lastSampleIndex(duration: 10.01, interval: interval) == 300)
    #expect(PreviewFrameTiming.lastSampleIndex(duration: 0, interval: interval) == 0)
  }

  @Test func stateLabelsAreSizedInPointsWhateverTheDisplayDensity() {
    // A six-camera tile on a phone: 123 x 92 points at three pixels each.
    #expect(PreviewStateLabelLayout.fontPixels(tileHeight: 276, pixelsPerPoint: 3) == 33)
    #expect(PreviewStateLabelLayout.fontPixels(tileHeight: 800, pixelsPerPoint: 2) == 40)
    #expect(PreviewStateLabelLayout.fontPixels(tileHeight: 2000, pixelsPerPoint: 1) == 26)
    #expect(PreviewStateLabelLayout.fontPixels(tileHeight: 100, pixelsPerPoint: 0) == 11)
  }

  @Test func stateLabelIsCentredInItsCellAndShrinksInTinyCells() {
    let big = PreviewStateLabelLayout.rect(tileX: 100, tileY: 50, tileWidth: 400, tileHeight: 300, labelWidth: 100, labelHeight: 20)
    #expect(big.x == 250 && big.y == 190 && big.width == 100 && big.height == 20)
    let tiny = PreviewStateLabelLayout.rect(tileX: 0, tileY: 0, tileWidth: 50, tileHeight: 50, labelWidth: 100, labelHeight: 20)
    #expect(tiny.width <= 45 && tiny.x >= 0 && tiny.x + tiny.width <= 50)
  }
}

struct PreviewDecodeSizeTests {
  @Test func interactiveBoundFollowsTheTileInCoarseSteps() {
    #expect(PreviewDecodeSize.interactiveBound(tilePixels: CGSize(width: 640, height: 540)) == CGSize(width: 640, height: 576))
    #expect(PreviewDecodeSize.interactiveBound(tilePixels: CGSize(width: 641, height: 361)) == CGSize(width: 704, height: 384))
    #expect(PreviewDecodeSize.interactiveBound(tilePixels: CGSize(width: 20, height: 10)) == CGSize(width: 128, height: 128))
    #expect(PreviewDecodeSize.interactiveBound(tilePixels: nil) == PreviewDecodeSize.fallbackInteractiveBound)
    #expect(PreviewDecodeSize.interactiveBound(tilePixels: CGSize(width: 0, height: 100)) == PreviewDecodeSize.fallbackInteractiveBound)
  }

  @Test func restAlwaysMeansNativeSizeAndNeverScalesUp() {
    let tile = CGSize(width: 640, height: 540)
    #expect(PreviewDecodeSize.bound(scrubbing: false, tilePixels: tile) == .zero)
    #expect(PreviewDecodeSize.bound(scrubbing: true, tilePixels: tile) != .zero)
    let native = CGSize(width: 1920, height: 1080)
    #expect(PreviewDecodeSize.effective(bound: CGSize(width: 640, height: 576), native: native) == CGSize(width: 640, height: 576))
    #expect(PreviewDecodeSize.effective(bound: CGSize(width: 2048, height: 1152), native: native) == .zero)
    #expect(PreviewDecodeSize.effective(bound: CGSize(width: 640, height: 576), native: nil) == CGSize(width: 640, height: 576))
  }
}
