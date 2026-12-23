import Foundation
import Metal
import MetalKit
import AVFoundation
import CoreText

/// A decoded preview frame together with whatever must stay alive while the GPU
/// samples it. `owner` is the Core Video wrapper (`CVMetalTexture`) for
/// zero-copy frames; the texture is only valid while that wrapper lives.
struct PreviewFrame {
  let texture: MTLTexture
  /// Presentation time of the sample this frame really shows.
  let sampleTime: Double
  let sampleIndex: Int
  let owner: AnyObject?
  /// False for the reduced-size image decoded while scrubbing; the same sample
  /// is decoded again at native size once the seeks stop.
  var isFullQuality = true
}

/// Counters for the scrub harness and tests: how much decode work is
/// outstanding, what the main thread paid for uploads, and the most memory the
/// cache held (textures plus decoded images waiting for upload).
struct PreviewCacheStats: Equatable {
  var pendingJobs = 0
  var peakPendingJobs = 0
  var decodes = 0
  var uploads = 0
  var droppedBeforeUpload = 0
  var uploadSeconds = 0.0
  var mainThreadUploadSeconds = 0.0
  var retainedBytes = 0
  var peakRetainedBytes = 0
  var largestDecodedWidth = 0
  /// Widest image decoded for a scrub (reduced-size request); 0 if none.
  var largestInteractiveWidth = 0
}

/// Size policy for decoded preview images. While a scrub is in flight an image
/// only needs to cover the tile it is drawn in; at rest the sample is decoded
/// at native size.
nonisolated enum PreviewDecodeSize {
  static let fallbackInteractiveBound = CGSize(width: 960, height: 540)
  private static let step = 64.0
  private static let minimum = 128.0

  /// Bounding box for the generator (it scales to fit, keeping aspect and
  /// orientation). Rounded up to a coarse step so tiles that differ by a few
  /// pixels share one size. `.zero` means native size.
  static func interactiveBound(tilePixels: CGSize?) -> CGSize {
    guard let tile = tilePixels, tile.width.isFinite, tile.height.isFinite, tile.width > 0, tile.height > 0 else {
      return fallbackInteractiveBound
    }
    func quantize(_ v: Double) -> Double { max(minimum, (v / step).rounded(.up) * step) }
    return CGSize(width: quantize(tile.width), height: quantize(tile.height))
  }

  /// A bound at least as large as the source in both dimensions is just native
  /// size: never ask a generator to scale up.
  static func effective(bound: CGSize, native: CGSize?) -> CGSize {
    guard bound != .zero, let native, native.width > 0, native.height > 0 else { return bound }
    return bound.width >= native.width && bound.height >= native.height ? .zero : bound
  }

  static func bound(scrubbing: Bool, tilePixels: CGSize?) -> CGSize {
    scrubbing ? interactiveBound(tilePixels: tilePixels) : .zero
  }
}

protocol PreviewFrameCaching: AnyObject {
  /// The frame to draw for `camera` at the snapshot's time, or nil while the
  /// right frame is not ready (draw black, never a frame from another time,
  /// file or recording). `onReady` fires when a decode finishes.
  func frame(
    for camera: Camera,
    snapshot: PlaybackSnapshot,
    onReady: @escaping () -> Void
  ) -> PreviewFrame?

  /// Why a camera's cell is (or is not) showing footage right now. Anything but
  /// `.live` is a black cell with a label, never a frame.
  func previewState(for camera: Camera, snapshot: PlaybackSnapshot) -> CameraPreviewState

  /// Drawable size in pixels of the tile `camera` is drawn in, used to bound
  /// the size of images decoded while scrubbing.
  func setDisplaySize(_ size: CGSize, for camera: Camera)

  func invalidate(camera: Camera)
  func invalidateAll()
}

extension PreviewFrameCaching {
  func setDisplaySize(_ size: CGSize, for camera: Camera) {}

  func previewState(for camera: Camera, snapshot: PlaybackSnapshot) -> CameraPreviewState {
    CameraPreviewState.resolve(
      hasFile: snapshot.files[camera] != nil,
      isUnreadable: snapshot.unreadableCameras.contains(camera),
      seconds: snapshot.itemSeconds,
      duration: snapshot.cameraDurations[camera]
    )
  }
}

private final class PreviewImageResultBox: @unchecked Sendable {
  nonisolated(unsafe) var image: CGImage?
  nonisolated(unsafe) var actualTime: CMTime = .invalid
  /// True when the generator was asked for less than the native size.
  nonisolated(unsafe) var reduced = false
}

final class PreviewFrameCache: PreviewFrameCaching {
  private struct ShownFrame {
    let epoch: Int
    let path: String
    let frame: PreviewFrame
  }

  private let textureLoader: MTKTextureLoader
  // Sequential-decode path (zero-copy AVAssetReader -> CVMetalTextureCache) used
  // during linear playback; the image-generator path below serves every paused,
  // seeked or scrubbed position exactly. nil when no Metal device was supplied (tests).
  private let device: MTLDevice?
  private let metalTextureCache: CVMetalTextureCache?
  private let makeSequentialDecoder: (() -> SequentialDecoding)?
  private var sequentialDecoders: [Camera: SequentialDecoding] = [:]
  private var lastLinearTime: [Camera: Double] = [:]
  // The seek generation each camera last played under, and where it began.
  private var linearStart: [Camera: (generation: Int, seconds: Double)] = [:]
  // Cameras whose reader fell too far behind the clock during linear playback.
  private var catchUps: [Camera: ReaderCatchUp] = [:]
  // Seek generation each camera was last played under: until the next seek, a
  // paused view may keep the frame that playback left on screen.
  private var playedGeneration: [Camera: Int] = [:]
  private var fallbackGenerators: [URL: PreviewImageGeneratorBox] = [:]
  private var generatorOrder: [URL] = []
  // Bound the per-URL generator dictionary (previously unbounded — one
  // AVAssetImageGenerator per clip ever opened). ~2 clip-sets of 6 cameras.
  private let maxGenerators = 14
  private let decodeQueue = DispatchQueue(label: "com.magrathean.Tescam.preview-cache", qos: .userInitiated, attributes: .concurrent)
  private let cacheLock = NSLock()
  private let generatorLock = NSLock()
  // Loaded-footage identity the cache currently serves. A different epoch means
  // other files (or the same paths, replaced): everything decoded so far is dropped.
  private var activeEpoch: Int?
  private var shownByCamera: [Camera: ShownFrame] = [:]
  // Per camera: at most one decode running and one newer request waiting (a
  // newer request replaces the waiting one, so superseded work is never started).
  private struct DecodeRequest {
    let key: PreviewFrameKey
    let url: URL
    let interval: Double
    let maxSize: CGSize
    let onReady: () -> Void
    var isFull: Bool { maxSize == .zero }
  }
  private var wantedByCamera: [Camera: DecodeRequest] = [:]
  private var runningByCamera: [Camera: (key: PreviewFrameKey, full: Bool)] = [:]
  private var runningTasks: [Camera: Task<Void, Never>] = [:]
  private var cancelGeneration: [Camera: Int] = [:]
  // Cameras whose running decode was told to stop (superseded or retired).
  private var cancelledRunning: Set<Camera> = []
  private var displaySizes: [Camera: CGSize] = [:]
  private var inFlightImageBytes = 0
  private var statsValue = PreviewCacheStats()
  private var cachedFrames: [PreviewFrameKey: PreviewFrame] = [:]
  private var cachedFrameOrder: [PreviewFrameKey] = []
  private var cachedTextureBytes = 0
  private let maxCachedTextureCount = 90
  // Byte ceiling on the texture cache. 90 full-res BGRA frames can be ~1.9 GB;
  // cap total bytes so memory stays bounded regardless of frame size.
  private let maxCachedTextureBytes = 256 * 1024 * 1024
  // Frame keys whose decode failed, with the time of the last failure. A
  // corrupt/truncated clip would otherwise be re-queued on every 30 Hz draw
  // (an unbounded decode spin); this backs each failed key off to one retry
  // per interval and lets the tile fall back to black instead of a stale frame.
  private var failedFrameKeys: [PreviewFrameKey: Date] = [:]
  private let failedFrameRetryInterval: TimeInterval = 1.0
  // Where a stream really ran out (earlier than its declared duration), per
  // file path, as learned by the sequential reader: truncated clips.
  private var streamEnds: [String: Double] = [:]
  // Where the sequential reader failed, per camera. Holds only for the same
  // file and seek generation, so another clip or a seek tries again.
  private var readerFailures: [Camera: (path: String, generation: Int, at: Double)] = [:]

  /// A seek generation that changed this recently counts as a scrub in
  /// progress: the previous frame of the same file may stay up instead of black.
  static let scrubHoldWindow: TimeInterval = 0.175
  private let clock: () -> TimeInterval
  private var lastSeenGeneration: Int?
  private var generationChangedAt: TimeInterval = -.infinity

  init(
    textureLoader: MTKTextureLoader,
    device: MTLDevice? = nil,
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    makeSequentialDecoder: (() -> SequentialDecoding)? = nil
  ) {
    self.textureLoader = textureLoader
    self.makeSequentialDecoder = makeSequentialDecoder
    self.device = device
    self.clock = clock
    if let device {
      var cache: CVMetalTextureCache?
      CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
      self.metalTextureCache = cache
    } else {
      self.metalTextureCache = nil
    }
  }

  private func sequentialDecoder(for camera: Camera) -> SequentialDecoding? {
    if let existing = sequentialDecoders[camera] { return existing }
    if let makeSequentialDecoder {
      let decoder = makeSequentialDecoder()
      sequentialDecoders[camera] = decoder
      return decoder
    }
    guard let metalTextureCache else { return nil }
    let decoder = SequentialCameraDecoder(textureCache: metalTextureCache)
    sequentialDecoders[camera] = decoder
    return decoder
  }

  func frame(
    for camera: Camera,
    snapshot: PlaybackSnapshot,
    onReady: @escaping () -> Void
  ) -> PreviewFrame? {
    adoptEpoch(snapshot.loadEpoch)
    let scrubbing = noteSeekGeneration(snapshot.seekGeneration)

    guard let url = snapshot.files[camera] else {
      retire(camera: camera)
      return nil
    }

    let seconds = max(0, snapshot.itemSeconds.isFinite ? snapshot.itemSeconds : 0)
    let interval = PreviewFrameTiming.frameInterval(frameRate: snapshot.cameraFrameRates[camera])
    // Absent, unreadable or past its end: a black, labelled cell. The last
    // frame of a clip never stands in beyond the time it covers.
    if baseState(camera: camera, snapshot: snapshot, url: url) != .live {
      retire(camera: camera)
      return nil
    }

    let epoch = snapshot.loadEpoch
    let index = frameIndex(seconds: seconds, interval: interval, duration: heldEnd(camera: camera, snapshot: snapshot, url: url))
    let key = PreviewFrameKey(loadEpoch: epoch, path: url.path, sampleIndex: index)
    if snapshot.isPlaying { playedGeneration[camera] = snapshot.seekGeneration }

    // The frame already on screen is exactly the sample covering this time.
    let shown = shownFrame(for: camera, epoch: epoch, path: url.path)
    let decodeBound = PreviewDecodeSize.bound(scrubbing: scrubbing, tilePixels: displaySize(for: camera))
    if let shown, shown.frame.sampleIndex == index {
      // At rest the covering sample is decoded again at native size if only a
      // scrub-sized image is on hand; the same sample stays up meanwhile.
      if !shown.frame.isFullQuality {
        if let better = cachedFrame(for: key), better.isFullQuality {
          setShown(better, camera: camera, epoch: epoch, path: url.path)
          return better
        }
        if !scrubbing {
          queuePreviewDecode(camera: camera, request: DecodeRequest(key: key, url: url, interval: interval, maxSize: .zero, onReady: onReady))
        }
      }
      return shown.frame
    }

    // Sequential-decode fast path, only while playing. Paused, stepped and
    // scrubbed positions always take the exact path below so they settle on the
    // sample covering the requested time. Time moving forward by a small step
    // within one clip drives a per-camera AVAssetReader that decodes in order.
    var holdable: PreviewFrame?
    if snapshot.isPlaying, let decoder = sequentialDecoder(for: camera) {
      let generation = snapshot.seekGeneration
      let isNewSeek = linearStart[camera]?.generation != generation
      let start = isNewSeek ? seconds : (linearStart[camera]?.seconds ?? seconds)
      linearStart[camera] = (generation, start)
      if let tail = decoder.tail(for: url) {
        if case .failed(let at) = tail, isNewSeek || at < start {
          // The reader failed before the position of this seek: start it afresh.
          decoder.tearDown()
        } else {
          recordStreamTail(tail, camera: camera, path: url.path, generation: generation)
          if baseState(camera: camera, snapshot: snapshot, url: url) != .live {
            retire(camera: camera)
            return nil
          }
        }
      }
      let previousLinear = lastLinearTime[camera]
      let isLinearForward = decoder.currentURL == url
        && previousLinear != nil
        && seconds >= (previousLinear! - 0.05)
        && (seconds - previousLinear!) < 1.0
      lastLinearTime[camera] = seconds
      if isLinearForward {
        let end = heldEnd(camera: camera, snapshot: snapshot, url: url)
        if let decoded = decoder.requestFrame(url: url, at: seconds, interval: interval, onReady: onReady) {
          if !PreviewFrameTiming.isTooFarBehind(frameTime: decoded.sampleTime, target: seconds) || decoder.isUpToDate(at: seconds) {
            catchUps[camera]?.frameShown()
            setShown(decoded, camera: camera, epoch: epoch, path: url.path)
            return decoded
          }
          // This camera decodes slower than the clock runs: show no picture from
          // another moment, and continue ahead of the clock instead.
          skipAhead(decoder, camera: camera, url: url, from: seconds, end: end)
          return nil
        }
        // The decoder is still catching up: a frame behind the target may stay
        // for now, a frame ahead of it never.
        if let shown, PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: shown.frame.sampleTime, target: seconds) {
          return shown.frame
        }
        // A failed reader delivers nothing more. The exact path had its try at
        // the seek; asking it on every draw would make single pictures flash up.
        if case .failed? = decoder.tail(for: url) { return nil }
        if let catchUp = catchUps[camera], catchUp.isWaiting {
          // Exact decodes for every passing instant would only slow it further.
          guard catchUp.isOverdue(at: seconds) else { return nil }
          if catchUp.canExtendLead {
            skipAhead(decoder, camera: camera, url: url, from: seconds, end: end)
            return nil
          }
          // The reader delivers nothing: the exact path shows or labels the sample.
          catchUps[camera] = nil
        }
      } else {
        // New clip / seek / resume: position the reader here for the playback
        // that follows; this instant is served by the exact path below.
        catchUps[camera] = nil
        decoder.reposition(url: url, at: seconds)
        holdable = shown.flatMap {
          PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: $0.frame.sampleTime, target: seconds) ? $0.frame : nil
        }
      }
    } else {
      lastLinearTime[camera] = nil
      catchUps[camera] = nil
      // Playback that resumes here starts a new reader, so the failure of the
      // old one says nothing about it. At rest the exact path decides.
      linearStart[camera] = nil
      cacheLock.lock()
      readerFailures[camera] = nil
      cacheLock.unlock()
      // Just paused, no seek since: the frame playback left on screen stays up
      // while the exact sample is decoded, instead of a black flash.
      if !snapshot.isPlaying, playedGeneration[camera] == snapshot.seekGeneration {
        holdable = shown.flatMap {
          PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: $0.frame.sampleTime, target: seconds) ? $0.frame : nil
        }
      }
    }

    if let cached = cachedFrame(for: key) {
      setShown(cached, camera: camera, epoch: epoch, path: url.path)
      if !cached.isFullQuality, !scrubbing {
        queuePreviewDecode(camera: camera, request: DecodeRequest(key: key, url: url, interval: interval, maxSize: .zero, onReady: onReady))
      }
      return cached
    }

    // If this exact frame recently failed to decode, don't re-queue it on every
    // draw. Show black (not another time's frame) until the backoff window
    // elapses, then allow a single retry.
    // The failure stays on record (and the cell labelled) through the retry,
    // until a decode succeeds.
    if let failedAt = recentDecodeFailure(for: key) {
      clearShown(camera)
      if Date().timeIntervalSince(failedAt) >= failedFrameRetryInterval {
        queuePreviewDecode(camera: camera, request: DecodeRequest(key: key, url: url, interval: interval, maxSize: decodeBound, onReady: onReady))
      }
      return nil
    }

    queuePreviewDecode(camera: camera, request: DecodeRequest(key: key, url: url, interval: interval, maxSize: decodeBound, onReady: onReady))
    // Pending: nothing wrong may stand in for the requested sample, except the
    // last played frame around a pause or resume (`holdable`), and while a scrub
    // is in flight, where the last frame of this same file and recording
    // (shownFrame checks both) avoids a black flash on every step.
    // Once seeks stop the window lapses and only the covering sample is shown.
    if let holdable { return holdable }
    return scrubbing ? shown?.frame : nil
  }

  /// Restarts a camera's reader ahead of the clock it could not keep up with.
  private func skipAhead(_ decoder: SequentialDecoding, camera: Camera, url: URL, from seconds: Double, end: Double?) {
    var catchUp = catchUps[camera] ?? ReaderCatchUp()
    if let position = catchUp.skip(from: seconds, end: end) {
      decoder.reposition(url: url, at: position)
    }
    catchUps[camera] = catchUp
  }

  func previewState(for camera: Camera, snapshot: PlaybackSnapshot) -> CameraPreviewState {
    guard let url = snapshot.files[camera] else { return .absent }
    let base = baseState(camera: camera, snapshot: snapshot, url: url)
    guard base == .live else { return base }
    if snapshot.isPlaying, catchUps[camera]?.isWaiting == true { return .catchingUp }
    let seconds = max(0, snapshot.itemSeconds.isFinite ? snapshot.itemSeconds : 0)
    let interval = PreviewFrameTiming.frameInterval(frameRate: snapshot.cameraFrameRates[camera])
    let key = PreviewFrameKey(
      loadEpoch: snapshot.loadEpoch,
      path: url.path,
      sampleIndex: frameIndex(seconds: seconds, interval: interval, duration: heldEnd(camera: camera, snapshot: snapshot, url: url))
    )
    cacheLock.lock()
    defer { cacheLock.unlock() }
    if failedFrameKeys[key] != nil { return .failed }
    return .live
  }

  /// State knowable without decoding: file, readability, declared duration and
  /// where the stream was seen to run out or its reader to fail.
  private func baseState(camera: Camera, snapshot: PlaybackSnapshot, url: URL) -> CameraPreviewState {
    let seconds = max(0, snapshot.itemSeconds.isFinite ? snapshot.itemSeconds : 0)
    cacheLock.lock()
    let endedAt = streamEnds[url.path]
    let failure = readerFailures[camera]
    cacheLock.unlock()
    let state = CameraPreviewState.resolve(
      hasFile: true,
      isUnreadable: snapshot.unreadableCameras.contains(camera),
      seconds: seconds,
      duration: snapshot.cameraDurations[camera],
      streamEnd: endedAt
    )
    if state == .live, snapshot.isPlaying, let failure, failure.path == url.path, failure.generation == snapshot.seekGeneration,
       seconds >= failure.at + CameraPreviewState.normalEndGrace {
      return .failed
    }
    return state
  }

  /// Where the camera's samples stop: its declared duration, or earlier where
  /// its stream was seen to run out. Inside the end grace the last sample is held.
  private func heldEnd(camera: Camera, snapshot: PlaybackSnapshot, url: URL) -> Double? {
    cacheLock.lock()
    let endedAt = streamEnds[url.path]
    cacheLock.unlock()
    guard let declared = snapshot.cameraDurations[camera] else { return endedAt }
    return endedAt.map { min($0, declared) } ?? declared
  }

  private func frameIndex(seconds: Double, interval: Double, duration: Double?) -> Int {
    let index = PreviewFrameTiming.sampleIndex(at: seconds, interval: interval)
    guard let duration else { return index }
    return min(index, PreviewFrameTiming.lastSampleIndex(duration: duration, interval: interval))
  }

  private func recordStreamTail(_ tail: SequentialCameraDecoder.Tail, camera: Camera, path: String, generation: Int) {
    cacheLock.lock()
    switch tail {
    case .ended(let at): streamEnds[path] = at
    case .failed(let at): readerFailures[camera] = (path, generation, at)
    }
    cacheLock.unlock()
  }

  /// Drop what the camera showed or decoded, only when there is something to drop.
  private func retire(camera: Camera) {
    cacheLock.lock()
    let hasState = shownByCamera[camera] != nil || wantedByCamera[camera] != nil || runningByCamera[camera] != nil
    cacheLock.unlock()
    if hasState || sequentialDecoders[camera]?.currentURL != nil || lastLinearTime[camera] != nil {
      invalidate(camera: camera)
    }
  }

  /// Records seek generation changes; true while one happened within the hold window.
  private func noteSeekGeneration(_ generation: Int) -> Bool {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    let now = clock()
    if lastSeenGeneration != generation {
      // The first generation a cache sees is not a scrub; later ones are.
      if lastSeenGeneration != nil { generationChangedAt = now }
      lastSeenGeneration = generation
    }
    return now - generationChangedAt < Self.scrubHoldWindow
  }

  func invalidate(camera: Camera) {
    cacheLock.lock()
    shownByCamera[camera] = nil
    wantedByCamera[camera] = nil
    cancelGeneration[camera, default: 0] += 1
    runningTasks[camera]?.cancel()
    if runningByCamera[camera] != nil { cancelledRunning.insert(camera) }
    cacheLock.unlock()
    lastLinearTime[camera] = nil
    catchUps[camera] = nil
    sequentialDecoders[camera]?.tearDown()
  }

  func invalidateAll() {
    cacheLock.lock()
    activeEpoch = nil
    lastSeenGeneration = nil
    generationChangedAt = -.infinity
    shownByCamera.removeAll()
    wantedByCamera.removeAll()
    for camera in Array(cancelGeneration.keys) + Array(runningByCamera.keys) {
      cancelGeneration[camera, default: 0] += 1
    }
    for task in runningTasks.values { task.cancel() }
    cancelledRunning.formUnion(runningByCamera.keys)
    cachedFrames.removeAll()
    cachedFrameOrder.removeAll()
    cachedTextureBytes = 0
    failedFrameKeys.removeAll()
    streamEnds.removeAll()
    readerFailures.removeAll()
    cacheLock.unlock()
    // Generators hold an asset per path: a file replaced at the same path
    // must be opened afresh.
    generatorLock.lock()
    fallbackGenerators.removeAll()
    generatorOrder.removeAll()
    generatorLock.unlock()
    lastLinearTime.removeAll()
    catchUps.removeAll()
    playedGeneration.removeAll()
    for decoder in sequentialDecoders.values { decoder.tearDown() }
  }

  /// Retire every frame, pending request and reader that belongs to other footage.
  private func adoptEpoch(_ epoch: Int) {
    cacheLock.lock()
    let current = activeEpoch
    cacheLock.unlock()
    guard current != epoch else { return }
    invalidateAll()
    cacheLock.lock()
    activeEpoch = epoch
    cacheLock.unlock()
  }

  private func shownFrame(for camera: Camera, epoch: Int, path: String) -> ShownFrame? {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    guard let shown = shownByCamera[camera], shown.epoch == epoch, shown.path == path else { return nil }
    return shown
  }

  private func setShown(_ frame: PreviewFrame, camera: Camera, epoch: Int, path: String) {
    cacheLock.lock()
    shownByCamera[camera] = ShownFrame(epoch: epoch, path: path, frame: frame)
    cacheLock.unlock()
  }

  private func clearShown(_ camera: Camera) {
    cacheLock.lock()
    shownByCamera[camera] = nil
    cacheLock.unlock()
  }

  func setDisplaySize(_ size: CGSize, for camera: Camera) {
    cacheLock.lock()
    displaySizes[camera] = size
    cacheLock.unlock()
  }

  private func displaySize(for camera: Camera) -> CGSize? {
    cacheLock.lock(); defer { cacheLock.unlock() }
    return displaySizes[camera]
  }

  /// Counters since creation; `pendingJobs` and `retainedBytes` are current.
  func stats() -> PreviewCacheStats {
    cacheLock.lock(); defer { cacheLock.unlock() }
    var value = statsValue
    value.pendingJobs = wantedByCamera.count + runningByCamera.count
    value.retainedBytes = cachedTextureBytes + inFlightImageBytes
    return value
  }

  /// Caller holds `cacheLock`.
  private func notePeaks() {
    statsValue.peakPendingJobs = max(statsValue.peakPendingJobs, wantedByCamera.count + runningByCamera.count)
    statsValue.peakRetainedBytes = max(statsValue.peakRetainedBytes, cachedTextureBytes + inFlightImageBytes)
  }

  private func queuePreviewDecode(camera: Camera, request: DecodeRequest) {
    cacheLock.lock()
    if let running = runningByCamera[camera], running.key == request.key, running.full || !request.isFull,
       !cancelledRunning.contains(camera) {
      // The target is already being decoded (at least as well): anything still
      // waiting is older than it.
      wantedByCamera[camera] = nil
      cacheLock.unlock()
      return
    }
    if let wanted = wantedByCamera[camera], wanted.key == request.key, wanted.isFull || !request.isFull {
      cacheLock.unlock()
      return
    }
    if wantedByCamera[camera] != nil { statsValue.droppedBeforeUpload += 1 }
    wantedByCamera[camera] = request
    var startWorker = false
    if let running = runningByCamera[camera] {
      // Superseded by a different target: stop the decode that is running.
      if running.key != request.key {
        runningTasks[camera]?.cancel()
        cancelledRunning.insert(camera)
      }
    } else {
      runningByCamera[camera] = (request.key, request.isFull)
      startWorker = true
    }
    notePeaks()
    cacheLock.unlock()

    if startWorker {
      decodeQueue.async { [weak self] in self?.drainDecodes(camera: camera) }
    }
  }

  /// Runs this camera's requests one at a time, newest only.
  private func drainDecodes(camera: Camera) {
    while true {
      cacheLock.lock()
      guard let request = wantedByCamera.removeValue(forKey: camera) else {
        runningByCamera[camera] = nil
        runningTasks[camera] = nil
        cancelledRunning.remove(camera)
        cacheLock.unlock()
        return
      }
      runningByCamera[camera] = (request.key, request.isFull)
      cancelledRunning.remove(camera)
      let generation = cancelGeneration[camera, default: 0]
      cacheLock.unlock()
      process(camera: camera, request: request, generation: generation)
    }
  }

  private func process(camera: Camera, request: DecodeRequest, generation: Int) {
    let key = request.key
    let decoded = copyPreviewImage(camera: camera, url: request.url, sampleIndex: key.sampleIndex, interval: request.interval, maxSize: request.maxSize)
    let imageBytes = decoded.map { $0.image.width * $0.image.height * 4 } ?? 0

    cacheLock.lock()
    if decoded != nil {
      statsValue.decodes += 1
      statsValue.largestDecodedWidth = max(statsValue.largestDecodedWidth, decoded?.image.width ?? 0)
      if !request.isFull {
        statsValue.largestInteractiveWidth = max(statsValue.largestInteractiveWidth, decoded?.image.width ?? 0)
      }
      inFlightImageBytes += imageBytes
      notePeaks()
    }
    // A newer request, a seek that retired this camera, or new footage: this
    // image is obsolete, so it never reaches texture creation.
    let obsolete = wantedByCamera[camera] != nil
      || cancelGeneration[camera, default: 0] != generation
      || key.loadEpoch != activeEpoch
    if obsolete {
      inFlightImageBytes -= imageBytes
      if decoded != nil { statsValue.droppedBeforeUpload += 1 }
      cacheLock.unlock()
      return
    }
    cacheLock.unlock()

    var stored = false
    if let decoded {
      // Texture creation runs here, on the worker: MTKTextureLoader is
      // thread-safe and the main thread only has to redraw.
      let began = ProcessInfo.processInfo.systemUptime
      let texture = try? textureLoader.newTexture(cgImage: decoded.image, options: [MTKTextureLoader.Option.SRGB: false])
      let spent = ProcessInfo.processInfo.systemUptime - began
      cacheLock.lock()
      statsValue.uploads += 1
      statsValue.uploadSeconds += spent
      if Thread.isMainThread { statsValue.mainThreadUploadSeconds += spent }
      inFlightImageBytes -= imageBytes
      cacheLock.unlock()
      if let texture {
        clearDecodeFailure(for: key)
        // Stored under its own identity: a late completion can only ever be
        // found by a request for the same recording, file and sample.
        storeCachedFrame(
          PreviewFrame(texture: texture, sampleTime: decoded.actualTime, sampleIndex: key.sampleIndex, owner: nil, isFullQuality: request.isFull || !decoded.reduced),
          for: key
        )
        stored = true
      }
    }
    if !stored {
      // Decode/upload failed: record it so the draw loop backs off instead of
      // re-queuing this frame 30 times a second.
      recordDecodeFailure(for: key)
    }
    let onReady = request.onReady
    DispatchQueue.main.async { onReady() }
  }

  /// Exact decode of one sample: zero tolerance, asked for in the middle of the
  /// sample's interval. The image is accepted only if the generator reports a
  /// time within one interval of the request. `maxSize` bounds the image
  /// (`.zero` = native size).
  private func copyPreviewImage(camera: Camera, url: URL, sampleIndex: Int, interval: Double, maxSize: CGSize) -> (image: CGImage, actualTime: Double, reduced: Bool)? {
    generatorLock.lock()
    let generator: PreviewImageGeneratorBox
    if let existing = fallbackGenerators[url] {
      generator = existing
      generatorOrder.removeAll { $0 == url }
      generatorOrder.append(url)
    } else {
      let box = PreviewImageGeneratorBox(asset: AVURLAsset(url: url))
      fallbackGenerators[url] = box
      generatorOrder.append(url)
      while generatorOrder.count > maxGenerators {
        let evicted = generatorOrder.removeFirst()
        fallbackGenerators.removeValue(forKey: evicted)
      }
      generator = box
    }
    generatorLock.unlock()

    let requested = PreviewFrameTiming.requestTime(forSample: sampleIndex, interval: interval)
    let result = waitForImage(camera: camera, from: generator, at: CMTime(seconds: requested, preferredTimescale: 6000), maxSize: maxSize)
    guard let image = result.image, result.actualTime.isValid else { return nil }
    let actual = result.actualTime.seconds
    guard PreviewFrameTiming.decodedFrameMatches(actual: actual, requested: requested, interval: interval) else {
      return nil
    }
    return (image, actual, result.reduced)
  }

  private func waitForImage(camera: Camera, from generator: PreviewImageGeneratorBox, at time: CMTime, maxSize: CGSize) -> PreviewImageResultBox {
    let semaphore = DispatchSemaphore(value: 0)
    let resultBox = PreviewImageResultBox()
    let task = Task.detached(priority: .userInitiated) {
      if let generated = await generator.image(at: time, maximumSize: maxSize) {
        resultBox.image = generated.image
        resultBox.actualTime = generated.actualTime
        resultBox.reduced = generated.reduced
      }
      semaphore.signal()
    }
    // Registered so a newer request for this camera can cancel the decode.
    cacheLock.lock()
    runningTasks[camera] = task
    cacheLock.unlock()
    semaphore.wait()
    return resultBox
  }

  private func cachedFrame(for key: PreviewFrameKey) -> PreviewFrame? {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return cachedFrames[key]
  }

  private func storeCachedFrame(_ frame: PreviewFrame, for key: PreviewFrameKey) {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    // Footage was replaced while this decode ran: its identity is gone.
    guard key.loadEpoch == activeEpoch else { return }
    if let existing = cachedFrames[key] {
      // A scrub-sized image never replaces the native one of the same sample.
      if existing.isFullQuality && !frame.isFullQuality { return }
      cachedTextureBytes -= Self.textureByteSize(existing.texture)
    }
    cachedFrames[key] = frame
    cachedTextureBytes += Self.textureByteSize(frame.texture)
    cachedFrameOrder.removeAll { $0 == key }
    cachedFrameOrder.append(key)
    notePeaks()
    // Evict by count AND by total bytes — 90 full-res BGRA frames can exceed
    // 1.9 GB, so the byte ceiling is the real bound. Keep at least one frame.
    while cachedFrameOrder.count > 1,
          cachedFrameOrder.count > maxCachedTextureCount || cachedTextureBytes > maxCachedTextureBytes {
      let oldest = cachedFrameOrder.removeFirst()
      if let evicted = cachedFrames.removeValue(forKey: oldest) {
        cachedTextureBytes -= Self.textureByteSize(evicted.texture)
      }
    }
  }

  private static func textureByteSize(_ texture: MTLTexture) -> Int {
    // 4 bytes per pixel for the BGRA preview textures.
    max(0, texture.width * texture.height * 4)
  }

  private func recordDecodeFailure(for key: PreviewFrameKey) {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    guard key.loadEpoch == activeEpoch else { return }
    failedFrameKeys[key] = Date()
    // Keep the failure map bounded; drop entries already past their backoff.
    if failedFrameKeys.count > 256 {
      let now = Date()
      failedFrameKeys = failedFrameKeys.filter { now.timeIntervalSince($0.value) < failedFrameRetryInterval }
    }
  }

  private func recentDecodeFailure(for key: PreviewFrameKey) -> Date? {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return failedFrameKeys[key]
  }

  private func clearDecodeFailure(for key: PreviewFrameKey) {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    failedFrameKeys.removeValue(forKey: key)
  }
}

private actor PreviewImageGeneratorBox {
  private let generator: AVAssetImageGenerator
  private let asset: AVAsset
  private var native: CGSize??

  /// Size of the images this asset yields (after the track transform).
  private func nativeSize() async -> CGSize? {
    if let native { return native }
    var size: CGSize?
    if let track = try? await asset.loadTracks(withMediaType: .video).first,
       let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
      size = PreviewOrientation.presentationSize(natural: natural, transform: transform)
    }
    native = .some(size)
    return size
  }

  init(asset: AVAsset) {
    self.asset = asset
    generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    // Exact: the sample covering the requested time, not a nearby keyframe.
    // (A half-frame tolerance let a scrub back land on a later sample.)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
  }

  /// The image and the time of the sample it really shows.
  func image(at time: CMTime, maximumSize: CGSize) async -> (image: CGImage, actualTime: CMTime, reduced: Bool)? {
    let bound = maximumSize == .zero
      ? CGSize.zero
      : PreviewDecodeSize.effective(bound: maximumSize, native: await nativeSize())
    generator.maximumSize = bound
    guard let result = try? await generator.image(at: time) else { return nil }
    return (result.image, result.actualTime, bound != .zero)
  }
}

/// What `PreviewFrameCache` needs from a camera's sequential decoder.
protocol SequentialDecoding: AnyObject {
  var currentURL: URL? { get }
  func tail(for url: URL) -> SequentialCameraDecoder.Tail?
  func requestFrame(url: URL, at target: Double, interval: Double, onReady: @escaping () -> Void) -> PreviewFrame?
  func isUpToDate(at target: Double) -> Bool
  func reposition(url: URL, at seconds: Double)
  func tearDown()
}

/// Per-camera sequential video decoder for linear playback. Runs an
/// `AVAssetReader` that decodes BGRA frames in order on a background queue and
/// publishes the most recent frame at/just-before the requested time as a
/// zero-copy Metal texture (via `CVMetalTextureCache`). Returning nil is safe —
/// `PreviewFrameCache` falls back to its image-generator path.
///
/// Every `reposition`/`tearDown` starts a new generation. Frames decoded under
/// an older generation are discarded, never published.
final class SequentialCameraDecoder: SequentialDecoding {
  /// Where the reader's stream stopped before the caller's target: it ran out
  /// of samples (`ended`) or the reader failed (`failed`). Times are the end of
  /// the last sample that was decoded; a reader that failed before its first
  /// sample reports the position it was started at.
  enum Tail: Equatable {
    case ended(at: Double)
    case failed(at: Double)
  }

  private let textureCache: CVMetalTextureCache
  private let queue = DispatchQueue(label: "com.magrathean.Tescam.seq-decoder", qos: .userInitiated)
  private let lock = NSLock()

  // Lock-guarded state shared with the main (draw) thread.
  private var _currentURL: URL?
  private var current: PreviewFrame?
  /// Start of the sample after `current`, once the reader has seen it.
  private var nextSampleTime: Double?
  private var decoding = false
  private var generation = 0
  private var pendingReposition: (url: URL, seconds: Double)?
  private var pendingTearDown = false
  private var _tail: (url: URL, tail: Tail)?

  // Decode-thread-only state.
  private var reader: AVAssetReader?
  private var output: AVAssetReaderOutput?
  private var readerURL: URL?
  private var pending: CMSampleBuffer?
  private var lastPTS: Double?
  private var startSeconds = 0.0

  init(textureCache: CVMetalTextureCache) {
    self.textureCache = textureCache
  }

  var currentURL: URL? {
    lock.lock(); defer { lock.unlock() }
    return _currentURL
  }

  func tail(for url: URL) -> Tail? {
    lock.lock(); defer { lock.unlock() }
    guard let _tail, _tail.url == url else { return nil }
    return _tail.tail
  }

  /// Returns the latest decoded frame if it is at or before `target`, and
  /// schedules a forward decode toward `target`. Non-blocking; safe to call
  /// every draw. A frame after `target` is never returned.
  func requestFrame(url: URL, at target: Double, interval: Double, onReady: @escaping () -> Void) -> PreviewFrame? {
    lock.lock()
    guard _currentURL == url else { lock.unlock(); return nil }
    let frame = current.flatMap { $0.sampleTime <= target + interval * 0.05 ? $0 : nil }
    let needAdvance = current == nil || current!.sampleTime < target - 0.001
    let willDispatch = needAdvance && !decoding
    let startedGeneration = generation
    if willDispatch { decoding = true }
    lock.unlock()

    if willDispatch {
      queue.async { [weak self] in
        self?.advance(url: url, to: target, interval: interval, generation: startedGeneration, onReady: onReady)
      }
    }
    return frame
  }

  /// True when the stream has no newer sample for `target` than the published
  /// one, or the reader already holds that sample: the published frame is then
  /// right or about to be replaced, however long ago it began.
  func isUpToDate(at target: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard current != nil, let nextSampleTime else { return false }
    return !PreviewFrameTiming.isTooFarBehind(frameTime: nextSampleTime, target: target)
  }

  /// Point the reader at `seconds` in `url` for the playback that follows a
  /// seek / clip change. Always takes effect: if the reader is busy the request
  /// is applied as soon as its current step ends, and any frame it produced for
  /// the old position is discarded.
  func reposition(url: URL, at seconds: Double) {
    lock.lock()
    generation += 1
    _currentURL = url
    current = nil
    _tail = nil
    pendingReposition = (url, seconds)
    let willDispatch = !decoding
    if willDispatch { decoding = true }
    lock.unlock()

    if willDispatch {
      queue.async { [weak self] in self?.drainRepositions() }
    }
  }

  func tearDown() {
    lock.lock()
    generation += 1
    current = nil
    _currentURL = nil
    _tail = nil
    pendingReposition = nil
    pendingTearDown = true
    let willDispatch = !decoding
    if willDispatch { decoding = true }
    lock.unlock()

    if willDispatch {
      queue.async { [weak self] in self?.drainRepositions() }
    }
  }

  // MARK: - Decode thread

  /// Runs with `decoding == true`; applies queued repositions/teardowns until
  /// none are left, then clears the flag.
  private func drainRepositions() {
    while true {
      lock.lock()
      let request = pendingReposition
      let tearDown = pendingTearDown
      pendingReposition = nil
      pendingTearDown = false
      if request == nil && !tearDown {
        decoding = false
        lock.unlock()
        return
      }
      lock.unlock()
      if tearDown {
        reader?.cancelReading()
        reader = nil; output = nil; readerURL = nil; pending = nil; lastPTS = nil
      }
      if let request {
        recreateReader(url: request.url, at: request.seconds)
      }
    }
  }

  private func advance(url: URL, to target: Double, interval: Double, generation startedGeneration: Int, onReady: @escaping () -> Void) {
    if readerURL != url {
      recreateReader(url: url, at: target)
    }
    var produced = false
    if let output, let reader, reader.status == .reading {
      let epsilon = interval * 0.25
      while true {
        lock.lock(); let superseded = generation != startedGeneration; lock.unlock()
        if superseded { break }
        let sample = pending ?? output.copyNextSampleBuffer()
        pending = nil
        guard let sample else {
          // EOF or a read error: remember where the stream stopped so the
          // cache labels the cell instead of holding this frame forever.
          // Without a sample the reader was started past the real end.
          if reader.status == .completed {
            setTail(.ended(at: lastPTS.map { $0 + interval } ?? startSeconds), url: url, generation: startedGeneration)
          } else if reader.status == .failed {
            setTail(.failed(at: lastPTS.map { $0 + interval } ?? startSeconds), url: url, generation: startedGeneration)
          }
          break
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard pts.isFinite else { continue }
        lastPTS = max(lastPTS ?? pts, pts)
        if pts <= target + epsilon {
          if let imageBuffer = CMSampleBufferGetImageBuffer(sample),
             let made = makeTexture(from: imageBuffer) {
            lock.lock()
            if generation == startedGeneration {
              current = PreviewFrame(
                texture: made.texture,
                sampleTime: pts,
                sampleIndex: PreviewFrameTiming.sampleIndex(at: pts, interval: interval),
                owner: made.retain
              )
              nextSampleTime = nil
              produced = true
            }
            lock.unlock()
          }
        } else {
          pending = sample // future frame; consume on the next advance
          lock.lock()
          if generation == startedGeneration { nextSampleTime = pts }
          lock.unlock()
          break
        }
      }
    } else if reader?.status == .failed {
      // Failed between two advances.
      setTail(.failed(at: lastPTS.map { $0 + interval } ?? startSeconds), url: url, generation: startedGeneration)
    }
    lock.lock()
    let hasQueuedWork = pendingReposition != nil || pendingTearDown
    if !hasQueuedWork { decoding = false }
    lock.unlock()
    if hasQueuedWork { drainRepositions() }
    if produced { DispatchQueue.main.async { onReady() } }
  }

  private func setTail(_ tail: Tail, url: URL, generation startedGeneration: Int) {
    lock.lock()
    if generation == startedGeneration { _tail = (url, tail) }
    lock.unlock()
  }

  private func recreateReader(url: URL, at seconds: Double) {
    reader?.cancelReading()
    reader = nil; output = nil; pending = nil; readerURL = nil; lastPTS = nil
    startSeconds = seconds

    let asset = AVURLAsset(url: url)
    guard let track = loadFirstVideoTrack(asset),
          let newReader = try? AVAssetReader(asset: asset) else { return }
    let settings: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
      kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    // Upright frames whatever the track's transform (see PreviewOrientation).
    let newOutput = PreviewOrientation.makeReaderOutput(track: track, settings: settings)
    newOutput.alwaysCopiesSampleData = false
    guard newReader.canAdd(newOutput) else { return }
    newReader.add(newOutput)
    if seconds > 0.05 {
      newReader.timeRange = CMTimeRange(
        start: CMTime(seconds: seconds, preferredTimescale: 600),
        duration: .positiveInfinity
      )
    }
    guard newReader.startReading() else { return }
    reader = newReader
    output = newOutput
    readerURL = url
  }

  private func loadFirstVideoTrack(_ asset: AVURLAsset) -> AVAssetTrack? {
    let semaphore = DispatchSemaphore(value: 0)
    var result: AVAssetTrack?
    Task.detached(priority: .userInitiated) {
      result = try? await asset.loadTracks(withMediaType: .video).first
      semaphore.signal()
    }
    semaphore.wait()
    return result
  }

  private func makeTexture(from pixelBuffer: CVPixelBuffer) -> (texture: MTLTexture, retain: CVMetalTexture)? {
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    guard width > 0, height > 0 else { return nil }
    var cvTexture: CVMetalTexture?
    let status = CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, textureCache, pixelBuffer, nil,
      .bgra8Unorm, width, height, 0, &cvTexture
    )
    guard status == kCVReturnSuccess,
          let cvTexture,
          let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
    return (texture, cvTexture)
  }
}

/// Adapts a Metal command buffer to `CompletionRegistering`.
struct MetalCommandBufferCompletion: CompletionRegistering {
  let commandBuffer: MTLCommandBuffer

  func registerCompletion(_ block: @escaping @Sendable () -> Void) {
    commandBuffer.addCompletedHandler { _ in block() }
  }
}

/// Paused inspection of a tile drawn under half its source size: linear
/// sampling skips source texels and fine marks shimmer or vanish (measured in
/// docs/architecture/small-tile-scaling-report.md). Those tiles sample a mip
/// chain built once from the paused, native-size frame. Playback, scrubbing,
/// reduced scrub images and tiles at or above half size keep the single linear
/// pass. No sharpening; the chain is a plain box reduction.
nonisolated enum SmallTileMips {
  /// Mips only help below this tile scale; at and above it they blur (measured).
  static let scaleThreshold = 0.5
  /// Extra memory the chains may hold in total. A tile that would exceed it
  /// keeps the linear route.
  static let byteLimit = 192 * 1024 * 1024

  /// Tile pixels over source pixels for an aspect-fit draw.
  static func tileScale(tileWidth: Double, tileHeight: Double, textureWidth: Int, textureHeight: Int) -> Double? {
    guard textureWidth > 0, textureHeight > 0, tileWidth.isFinite, tileHeight.isFinite, tileWidth > 0, tileHeight > 0 else { return nil }
    return min(tileWidth / Double(textureWidth), tileHeight / Double(textureHeight))
  }

  static func wantsMips(paused: Bool, fullQuality: Bool, scale: Double?) -> Bool {
    guard paused, fullQuality, let scale, scale > 0 else { return false }
    return scale < scaleThreshold
  }

  static func levelCount(width: Int, height: Int) -> Int {
    var levels = 1
    var side = max(width, height)
    while side > 1 { side /= 2; levels += 1 }
    return levels
  }

  /// A full chain is the base level plus a third.
  static func chainBytes(width: Int, height: Int, bytesPerPixel: Int = 4) -> Int {
    width * height * bytesPerPixel * 4 / 3
  }
}

/// Which frame each camera's mip chain was built from. Pure bookkeeping: the
/// renderer owns the textures. A chain is valid only for the exact texture,
/// size and sample it was built from, so a new frame, a seek, a source or
/// profile change (different texture or size) always rebuilds, and a resize,
/// focus or grid change needs no rebuild because the chain does not depend on
/// the tile.
nonisolated struct PausedMipLedger {
  struct Key: Equatable {
    let textureID: ObjectIdentifier
    let width: Int
    let height: Int
    let sampleIndex: Int
    let sampleTime: Double
  }
  enum Action: Equatable { case reuse, build, linear }

  private(set) var keys: [Camera: Key] = [:]
  private(set) var builds = 0
  private(set) var reuses = 0
  let byteLimit: Int

  init(byteLimit: Int = SmallTileMips.byteLimit) { self.byteLimit = byteLimit }

  var totalBytes: Int { keys.values.reduce(0) { $0 + SmallTileMips.chainBytes(width: $1.width, height: $1.height) } }

  /// What to do for `camera` this draw. Anything that does not want mips drops
  /// the camera's chain, so memory is held only while it is used.
  mutating func plan(camera: Camera, key: Key, paused: Bool, fullQuality: Bool, scale: Double?) -> Action {
    guard SmallTileMips.wantsMips(paused: paused, fullQuality: fullQuality, scale: scale) else {
      keys[camera] = nil
      return .linear
    }
    if keys[camera] == key { reuses += 1; return .reuse }
    keys[camera] = nil
    let bytes = SmallTileMips.chainBytes(width: key.width, height: key.height)
    guard totalBytes + bytes <= byteLimit else { return .linear }
    keys[camera] = key
    builds += 1
    return .build
  }

  /// Drops chains of cameras that are no longer drawn (layout or focus change).
  mutating func retain(only cameras: Set<Camera>) {
    for camera in keys.keys where !cameras.contains(camera) { keys[camera] = nil }
  }

  mutating func removeAll() { keys.removeAll() }
  mutating func removeAll(for camera: Camera) { keys[camera] = nil }
}

final class MetalRenderer: NSObject, MTKViewDelegate {
  private let device: MTLDevice
  private let commandQueue: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let sampler: MTLSamplerState
  private let trilinearSampler: MTLSamplerState
  private let vertexBuffer: MTLBuffer
  private let blackTexture: MTLTexture
  private let stateLabels = StateLabelTextures()
  private weak var view: MTKView?
  private let frameCache: PreviewFrameCaching

  var cameraOrder: [Camera] = []
  var layoutRequest: CameraLayoutRequest = .auto
  var previewLayoutMode: PreviewLayoutMode = .grid
  var focusedCamera: Camera?
  var naturalSizes: [Camera: CGSize] = [:]
  var snapshotProvider: (() -> PlaybackSnapshot)?

  /// Bounds command buffers in flight so frame owners cannot pile up behind a slow GPU.
  private let inFlight = InFlightWorkGate(limit: 3)
  private var lastFrames: [Camera: PreviewFrame] = [:]
  /// Mip chains for paused, native-size frames in tiles under half size.
  /// Main thread only. `mipSources` keeps the source texture each chain was
  /// built from so its identity in the ledger cannot be reused by another texture.
  private var mipLedger = PausedMipLedger()
  private var mipTextures: [Camera: MTLTexture] = [:]
  private var mipSources: [Camera: MTLTexture] = [:]

  /// Main thread only. Decides when the view draws; see `RedrawPolicy`.
  private(set) var redrawPolicy = RedrawPolicy()
  private(set) var drawCounters = DrawCounters()
  private var retryPending = false
  /// Highest source frame rate on screen and the playback speed, for the draw cadence.
  var cadenceHint: (sourceFPS: Double?, speed: Double) = (nil, 1)

  /// Feeds an event to the policy, reconfigures the view's drawing mode and
  /// requests one draw when the policy asks for it.
  func handle(_ event: RedrawPolicy.Event) {
    let wantsDraw = redrawPolicy.apply(event)
    guard let view else { return }
    configure(view)
    if wantsDraw { requestDraw(view) }
  }

  private func configure(_ view: MTKView) {
    switch redrawPolicy.mode {
    case .timed:
      view.enableSetNeedsDisplay = false
      view.isPaused = false
      view.preferredFramesPerSecond = PresentationCadence.preferredFPS(sourceFPS: cadenceHint.sourceFPS, speed: cadenceHint.speed)
    case .onDemand, .suspended:
      view.enableSetNeedsDisplay = true
      view.isPaused = true
    }
  }

  private func requestDraw(_ view: MTKView) {
    #if os(macOS)
    view.needsDisplay = true
    #else
    view.setNeedsDisplay()
    #endif
  }

  /// A draw that could not run (GPU backlog, no drawable) is retried once shortly,
  /// so a change-driven view is not left showing the old image. Timed views retry on their own.
  private func deferDraw(in view: MTKView) {
    drawCounters.deferred += 1
    guard redrawPolicy.mode == .onDemand, !retryPending else { return }
    retryPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak view] in
      guard let self, let view else { return }
      self.retryPending = false
      if self.redrawPolicy.mode == .onDemand { self.requestDraw(view) }
    }
  }

  init?(mtkView: MTKView) {
    guard let device = MTLCreateSystemDefaultDevice() else { return nil }
    self.device = device
    self.view = mtkView
    guard let queue = device.makeCommandQueue() else { return nil }
    self.commandQueue = queue
    self.frameCache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: device)

    mtkView.device = device
    mtkView.colorPixelFormat = .bgra8Unorm
    mtkView.framebufferOnly = false

    guard let lib = MetalShaderLibrary.load(device: device),
          let vertexFunc = lib.makeFunction(name: "vertex_main"),
          let fragFunc = lib.makeFunction(name: "fragment_main") else { return nil }

    let pipelineDesc = MTLRenderPipelineDescriptor()
    pipelineDesc.vertexFunction = vertexFunc
    pipelineDesc.fragmentFunction = fragFunc
    pipelineDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat

    do {
      pipeline = try device.makeRenderPipelineState(descriptor: pipelineDesc)
    } catch {
      return nil
    }

    let samplerDesc = MTLSamplerDescriptor()
    samplerDesc.minFilter = .linear
    samplerDesc.magFilter = .linear
    samplerDesc.sAddressMode = .clampToEdge
    samplerDesc.tAddressMode = .clampToEdge
    sampler = device.makeSamplerState(descriptor: samplerDesc)!
    samplerDesc.mipFilter = .linear
    trilinearSampler = device.makeSamplerState(descriptor: samplerDesc)!

    let quad: [Float] = [
      -1, -1, 0, 1,
       1, -1, 1, 1,
      -1,  1, 0, 0,
       1, -1, 1, 1,
       1,  1, 1, 0,
      -1,  1, 0, 0
    ]
    vertexBuffer = device.makeBuffer(bytes: quad, length: quad.count * MemoryLayout<Float>.size, options: [])!

    let blackDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
    blackDesc.usage = [.shaderRead]
    blackTexture = device.makeTexture(descriptor: blackDesc)!
    var blackPixel: [UInt8] = [0, 0, 0, 255]
    blackTexture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &blackPixel, bytesPerRow: 4)

    super.init()
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    // Called during layout: hop out of it before asking for the refresh.
    DispatchQueue.main.async { [weak self] in self?.handle(.resized) }
  }

  func draw(in view: MTKView) {
    if redrawPolicy.mode == .suspended {
      drawCounters.suppressed += 1
      // Hidden or exporting: hold no mip memory; a return redraws and rebuilds.
      if !mipTextures.isEmpty { mipLedger.removeAll(); mipTextures.removeAll(); mipSources.removeAll() }
      return
    }
    guard let drawable = view.currentDrawable,
          let pass = view.currentRenderPassDescriptor else { deferDraw(in: view); return }
    // Skip this tick rather than block the main thread when the GPU is behind.
    guard inFlight.tryAcquire() else { deferDraw(in: view); return }
    var submitted = false
    defer { if !submitted { inFlight.release() } }

    let snapshot = snapshotProvider?() ?? PlaybackSnapshot()
    // A late valid decode: refresh a paused view once (coalesced by the view).
    let onReady: () -> Void = { [weak self] in self?.handle(.decoded) }
    let w = Double(view.drawableSize.width)
    let h = Double(view.drawableSize.height)
    let viewSize = CGSize(width: w, height: h)
    let viewports = previewViewports(in: viewSize)
    for (camera, tile) in viewports {
      frameCache.setDisplaySize(CGSize(width: tile.width, height: tile.height), for: camera)
    }

    // Only cameras on screen are decoded; pictures of hidden ones are let go.
    let shownCameras = Set(viewports.map { $0.0 })
    lastFrames = lastFrames.filter { shownCameras.contains($0.key) }
    var states: [Camera: CameraPreviewState] = [:]
    for (camera, _) in viewports {
      guard cameraOrder.contains(camera) else {
        lastFrames[camera] = nil
        if previewLayoutMode == .focus, camera == focusedCamera { states[camera] = .absent }
        continue
      }
      if let frame = frameCache.frame(for: camera, snapshot: snapshot, onReady: onReady) {
        lastFrames[camera] = frame
        states[camera] = .live
      } else {
        lastFrames[camera] = nil
        // Black either way; the state says whether that is "still decoding"
        // (live, no label) or a camera that has nothing to show.
        states[camera] = frameCache.previewState(for: camera, snapshot: snapshot)
        if states[camera] == .live || states[camera] == .catchingUp { drawCounters.missingInput += 1 }
      }
    }

    guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
    let mipped = prepareMips(viewports: viewports, paused: redrawPolicy.mode == .onDemand && !snapshot.isPlaying, commandBuffer: commandBuffer)
    guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
    encoder.setFragmentSamplerState(sampler, index: 0)

    for (camera, tileViewport) in viewports {
      let mipTexture = mipped.contains(camera) ? mipTextures[camera] : nil
      let texture = mipTexture ?? lastFrames[camera]?.texture ?? blackTexture
      encoder.setFragmentSamplerState(mipTexture != nil ? trilinearSampler : sampler, index: 0)
      let viewport = aspectFitViewport(
        tile: tileViewport,
        textureWidth: texture.width,
        textureHeight: texture.height
      )
      encoder.setViewport(viewport)
      encoder.setFragmentTexture(texture, index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)

      if lastFrames[camera] == nil, let state = states[camera], state != .live,
         let label = stateLabels.texture(for: state, device: device, tileHeight: tileViewport.height) {
        let rect = PreviewStateLabelLayout.rect(
          tileX: tileViewport.originX, tileY: tileViewport.originY,
          tileWidth: tileViewport.width, tileHeight: tileViewport.height,
          labelWidth: Double(label.width), labelHeight: Double(label.height)
        )
        encoder.setViewport(MTLViewport(originX: rect.x, originY: rect.y, width: rect.width, height: rect.height, znear: 0, zfar: 1))
        encoder.setFragmentTexture(label, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
      }
    }

    encoder.endEncoding()
    // Every frame this command buffer samples keeps its Core Video wrapper
    // alive until the GPU has finished with it, however the cache, a seek, a
    // source switch or view teardown replaces it in the meantime.
    let owners: [AnyObject] = viewports.compactMap { lastFrames[$0.0]?.owner }
    retainUntilCompletion(owners, gate: inFlight, on: MetalCommandBufferCompletion(commandBuffer: commandBuffer))
    submitted = true
    commandBuffer.present(drawable)
    commandBuffer.commit()
    drawCounters.submitted += 1
  }

  /// Builds or reuses the mip chain of every paused, native-size frame drawn
  /// under half size, in the draw's own command buffer (one blit encoder, so no
  /// extra render pass). Returns the cameras that sample their chain.
  private func prepareMips(viewports: [(Camera, MTLViewport)], paused: Bool, commandBuffer: MTLCommandBuffer) -> Set<Camera> {
    mipLedger.retain(only: Set(viewports.map { $0.0 }))
    var sampling: Set<Camera> = []
    var blit: MTLBlitCommandEncoder?
    for (camera, tile) in viewports {
      guard let frame = lastFrames[camera] else { mipLedger.removeAll(for: camera); continue }
      let source = frame.texture
      let aspectFit = aspectFitViewport(tile: tile, textureWidth: source.width, textureHeight: source.height)
      let key = PausedMipLedger.Key(
        textureID: ObjectIdentifier(source), width: source.width, height: source.height,
        sampleIndex: frame.sampleIndex, sampleTime: frame.sampleTime
      )
      let scale = SmallTileMips.tileScale(
        tileWidth: aspectFit.width, tileHeight: aspectFit.height, textureWidth: source.width, textureHeight: source.height
      )
      switch mipLedger.plan(camera: camera, key: key, paused: paused, fullQuality: frame.isFullQuality, scale: scale) {
      case .linear:
        break
      case .reuse:
        if mipTextures[camera] != nil { sampling.insert(camera) }
      case .build:
        let target = reusableMipTexture(for: camera, like: source)
        guard let target, let encoder = blit ?? commandBuffer.makeBlitCommandEncoder() else {
          mipLedger.removeAll(for: camera)
          continue
        }
        blit = encoder
        encoder.copy(
          from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
          sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
          to: target, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        encoder.generateMipmaps(for: target)
        mipTextures[camera] = target
        mipSources[camera] = source
        sampling.insert(camera)
      }
    }
    blit?.endEncoding()
    // Chains the ledger dropped are released now; nothing else holds them.
    for camera in Array(mipTextures.keys) where mipLedger.keys[camera] == nil {
      mipTextures[camera] = nil
      mipSources[camera] = nil
    }
    return sampling
  }

  private func reusableMipTexture(for camera: Camera, like source: MTLTexture) -> MTLTexture? {
    if let existing = mipTextures[camera], existing.width == source.width, existing.height == source.height,
       existing.pixelFormat == source.pixelFormat {
      return existing
    }
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: source.pixelFormat, width: source.width, height: source.height, mipmapped: true
    )
    desc.usage = [.shaderRead]
    desc.storageMode = .private
    return device.makeTexture(descriptor: desc)
  }

  func previewViewports(in size: CGSize) -> [(Camera, MTLViewport)] {
    let width = max(1, Double(size.width))
    let height = max(1, Double(size.height))
    let cameras = cameraOrder.filter { camera in
      cameraOrder.contains(camera)
    }
    let visible = cameras.isEmpty ? Camera.hw3ClassicOrder : cameras

    switch previewLayoutMode {
    case .focus:
      // Never another camera in place of the requested one: if it is not in the
      // list its cell stays empty and labelled.
      let camera = focusedCamera ?? visible[0]
      return [(camera, fullViewport(width: width, height: height))]

    case .frontRear:
      let pair = [.front, .back].filter { visible.contains($0) }
      let shown = pair.isEmpty ? Array(visible.prefix(2)) : pair
      guard shown.count > 1 else {
        return [(shown.first ?? visible[0], fullViewport(width: width, height: height))]
      }
      return [
        (shown[0], MTLViewport(originX: 0, originY: 0, width: width / 2, height: height, znear: 0, zfar: 1)),
        (shown[1], MTLViewport(originX: width / 2, originY: 0, width: width / 2, height: height, znear: 0, zfar: 1))
      ]

    case .horizontal:
      let tileWidth = width / Double(max(1, visible.count))
      return visible.enumerated().map { index, camera in
        (
          camera,
          MTLViewport(
            originX: Double(index) * tileWidth,
            originY: 0,
            width: tileWidth,
            height: height,
            znear: 0,
            zfar: 1
          )
        )
      }

    case .pictureInPicture:
      let main = focusedCamera.flatMap { visible.contains($0) ? $0 : nil } ?? visible.first ?? .front
      var result: [(Camera, MTLViewport)] = [(main, fullViewport(width: width, height: height))]
      let extras = visible.filter { $0 != main }
      let pipWidth = width * 0.22
      let pipHeight = height * 0.22
      let gap = max(8, min(width, height) * 0.012)
      for (index, camera) in extras.prefix(4).enumerated() {
        let x = width - pipWidth - gap
        let y = gap + Double(index) * (pipHeight + gap)
        result.append(
          (
            camera,
            MTLViewport(originX: x, originY: y, width: pipWidth, height: pipHeight, znear: 0, zfar: 1)
          )
        )
      }
      return result

    case .grid:
      let detected = Set(visible)
      let layout = CameraLayoutPlan.build(
        requestedProfile: layoutRequest,
        detectedCameras: detected,
        enabledCameras: detected,
        naturalSizes: naturalSizes
      )
      let scaleX = width / max(1, Double(layout.canvasSize.width))
      let scaleY = height / max(1, Double(layout.canvasSize.height))
      return layout.renderOrder.compactMap { camera in
        guard detected.contains(camera), let cell = layout.cellByCamera[camera] else { return nil }
        return (
          camera,
          MTLViewport(
            originX: Double(cell.minX) * scaleX,
            originY: Double(cell.minY) * scaleY,
            width: Double(cell.width) * scaleX,
            height: Double(cell.height) * scaleY,
            znear: 0,
            zfar: 1
          )
        )
      }
    }
  }

  private func fullViewport(width: Double, height: Double) -> MTLViewport {
    MTLViewport(originX: 0, originY: 0, width: width, height: height, znear: 0, zfar: 1)
  }

  private func aspectFitViewport(tile: MTLViewport, textureWidth: Int, textureHeight: Int) -> MTLViewport {
    CameraFitting.aspectFit(tile: tile, textureWidth: textureWidth, textureHeight: textureHeight)
  }
}

/// Small system-styled state labels ("Clip ended"...) rendered once per state
/// and size with Core Text, drawn into a camera's cell in place of footage.
private final class StateLabelTextures {
  private struct Key: Hashable { let state: String; let points: Int }
  private var textures: [Key: MTLTexture] = [:]

  func texture(for state: CameraPreviewState, device: MTLDevice, tileHeight: Double) -> MTLTexture? {
    guard let text = state.label else { return nil }
    let points = Int(min(26, max(11, (tileHeight * 0.05).rounded())))
    let key = Key(state: text, points: points)
    if let existing = textures[key] { return existing }
    guard let made = Self.render(text: text, points: CGFloat(points), device: device) else { return nil }
    textures[key] = made
    return made
  }

  private static func render(text: String, points: CGFloat, device: MTLDevice) -> MTLTexture? {
    let font = CTFontCreateUIFontForLanguage(.system, points, nil) ?? CTFontCreateWithName("Helvetica" as CFString, points, nil)
    let gray = CGColor(gray: 0.82, alpha: 1)
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): gray
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    let bounds = CTLineGetBoundsWithOptions(line, [])
    let padX = (points * 0.9).rounded(), padY = (points * 0.5).rounded()
    let width = Int((bounds.width + padX * 2).rounded(.up))
    let height = Int((bounds.height + padY * 2).rounded(.up))
    guard width > 0, height > 0,
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ),
          let data = context.data else { return nil }
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let capsule = CGPath(
      roundedRect: CGRect(x: 0.5, y: 0.5, width: CGFloat(width) - 1, height: CGFloat(height) - 1),
      cornerWidth: CGFloat(height) / 2, cornerHeight: CGFloat(height) / 2, transform: nil
    )
    context.addPath(capsule)
    context.setFillColor(CGColor(gray: 0.16, alpha: 1))
    context.fillPath()
    context.textPosition = CGPoint(x: padX - bounds.minX, y: padY - bounds.minY)
    CTLineDraw(line, context)

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = [.shaderRead]
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
    return texture
  }
}
