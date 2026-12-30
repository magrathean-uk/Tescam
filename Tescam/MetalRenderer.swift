import Foundation
import Metal
import MetalKit
import AVFoundation
import CoreText
#if os(iOS)
import UIKit
#endif

/// A decoded preview frame together with whatever must stay alive while the GPU
/// samples it. `owner` is the Core Video wrapper (`CVMetalTexture`) for
/// zero-copy frames; the texture is only valid while that wrapper lives.
nonisolated struct PreviewFrame {
  let texture: MTLTexture
  /// Presentation time of the sample this frame really shows. A first picture that is
  /// shown a little early has the time from which it is shown.
  let sampleTime: Double
  let sampleIndex: Int
  let owner: AnyObject?
  /// False for a reduced-size image, decoded while scrubbing or playing; the
  /// same sample is decoded again at native size once the picture is at rest.
  var isFullQuality = true
}

/// Counters for the scrub harness and tests: how much decode work is
/// outstanding, what the main thread paid for uploads, and the most memory the
/// cache held (textures plus decoded images waiting for upload).
nonisolated struct PreviewCacheStats: Equatable {
  /// Exact decodes asked for, whatever became of them.
  var requests = 0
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
  /// Playback readers with a clip open, and those opened ahead for the next clip.
  /// Cameras that are not drawn count too: they keep theirs.
  var openReaders = 0
  var preparedReaders = 0
  /// The picture each camera last showed, drawn or not. One that is cached as well
  /// is also in `retainedBytes`, so the two do not add up.
  var shownTextures = 0
  var shownBytes = 0
}

/// Size policy for decoded preview images. During playback and while a scrub is
/// in flight an image only needs to cover the tile it is drawn in; at rest the
/// sample is decoded at native size.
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

  /// Bound for the frames of a playback reader; native size until the tile is known.
  static func playbackBound(tilePixels: CGSize?) -> CGSize {
    tilePixels == nil ? .zero : interactiveBound(tilePixels: tilePixels)
  }

  /// Whether a tile has outgrown the frames its reader was asked for. A reader is
  /// started again only for a clear difference, not on every step of a resize.
  static func hasOutgrown(readerBound: CGSize, wanted: CGSize) -> Bool {
    guard readerBound != .zero else { return false }
    return wanted == .zero || wanted.width > readerBound.width * 1.25 || wanted.height > readerBound.height * 1.25
  }
}

nonisolated protocol PreviewFrameCaching: AnyObject {
  /// The frame to draw for `camera` at the snapshot's time, or nil while the
  /// right frame is not ready (draw black, never a frame from another time,
  /// file or recording). `onReady` fires when a decode finishes.
  func frame(
    for camera: Camera,
    snapshot: PlaybackSnapshot,
    onReady: @escaping @MainActor @Sendable () -> Void
  ) -> PreviewFrame?

  /// Why a camera's cell is (or is not) showing footage right now. Anything but
  /// `.live` is a black cell with a label, never a frame.
  func previewState(for camera: Camera, snapshot: PlaybackSnapshot) -> CameraPreviewState

  /// Drawable size in pixels of the tile `camera` is drawn in, used to bound
  /// the size of images decoded while scrubbing.
  func setDisplaySize(_ size: CGSize, for camera: Camera)

  /// Gives back the memory that only makes the next picture faster. Everything
  /// dropped is decoded again when it is asked for.
  /// - keepingShown: keep the one picture each camera has on screen.
  /// - keepingReaders: keep the playback readers and the decodes that are under way.
  func releaseMemory(keepingShown: Bool, keepingReaders: Bool)
}

nonisolated extension PreviewFrameCaching {
  func setDisplaySize(_ size: CGSize, for camera: Camera) {}
  func releaseMemory(keepingShown: Bool, keepingReaders: Bool) {}

  func previewState(for camera: Camera, snapshot: PlaybackSnapshot) -> CameraPreviewState {
    CameraPreviewState.resolve(
      hasFile: snapshot.files[camera] != nil,
      isUnreadable: snapshot.unreadableCameras.contains(camera),
      seconds: snapshot.itemSeconds,
      duration: snapshot.cameraDurations[camera]
    )
  }
}

/// What the exact path finds for one moment of a clip, shared by the paused preview and Save Picture.
nonisolated enum PreviewImageAnswer {
  /// `time` is the moment it is shown for and `recordedAt` where its sample starts: the
  /// first picture of a clip is also shown a little early. `reduced` is true when the
  /// image was asked for in less than the native size.
  case picture(CGImage, time: Double, recordedAt: Double, reduced: Bool)
  /// The clip has no picture for this time.
  case gap
}

/// The draw calls this class on the main thread, and only the draw touches its readers
/// and what it remembers of playback. Everything that the decode queue uses as well is
/// guarded by `cacheLock`, and the image generators by `generatorLock`.
nonisolated final class PreviewFrameCache: PreviewFrameCaching, @unchecked Sendable {
  private struct ShownFrame {
    let epoch: Int
    let path: String
    let frame: PreviewFrame
  }

  private let textureLoader: MTKTextureLoader
  // Sequential-decode path (zero-copy AVAssetReader -> CVMetalTextureCache) used
  // during linear playback; the image-generator path below serves every paused,
  // seeked or scrubbed position exactly. nil when no Metal device was supplied (tests).
  // The device itself is not stored: like the loader above, it was only kept as long as this cache.
  private let metalTextureCache: CVMetalTextureCache?
  private let makeSequentialDecoder: (() -> SequentialDecoding)?
  private var sequentialDecoders: [Camera: SequentialDecoding] = [:]
  // Readers of the clip that follows, opened shortly before this one ends so
  // that its first frame is ready at the hand-over.
  private var standbyDecoders: [Camera: SequentialDecoding] = [:]
  // The size the frames of each reader were asked for (`.zero` = native).
  private var readerBounds: [Camera: CGSize] = [:]
  private var standbyBounds: [Camera: CGSize] = [:]
  // The one exact picture asked for while a camera's reader is still starting.
  private var startupDecodes: [Camera: PreviewFrameKey] = [:]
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
  private let decodeQueue: DispatchQueue
  private let cacheLock = NSLock()
  private let generatorLock = NSLock()
  // Identity of the recording the cache currently serves. A different epoch means
  // other files (or the same paths, replaced): everything decoded so far is dropped.
  // Another clip of the same recording keeps the epoch, and so what was decoded.
  private var activeEpoch: Int?
  private var shownByCamera: [Camera: ShownFrame] = [:]
  // Per camera: at most one decode running and one newer request waiting (a
  // newer request replaces the waiting one, so superseded work is never started).
  private struct DecodeRequest {
    let key: PreviewFrameKey
    let url: URL
    let interval: Double
    let maxSize: CGSize
    let onReady: @MainActor @Sendable () -> Void
    var isFull: Bool { maxSize == .zero }
  }
  private var wantedByCamera: [Camera: DecodeRequest] = [:]
  // The request a worker has taken. One that is only waiting for a worker is not in here.
  private var runningByCamera: [Camera: (key: PreviewFrameKey, full: Bool)] = [:]
  // Cameras with a worker that is scheduled or at work.
  private var workers: Set<Camera> = []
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
  // Stretches without pictures, per file path, as met by the sequential reader, and
  // the single samples for which the exact path found none.
  private var pictureHoles: [String: [Range<Double>]] = [:]
  private var gapKeys: Set<PreviewFrameKey> = []

  /// A seek generation that changed this recently counts as a scrub in
  /// progress: the previous frame of the same file may stay up instead of black.
  static let scrubHoldWindow: TimeInterval = 0.175
  private let clock: () -> TimeInterval
  private var lastSeenGeneration: Int?
  private var generationChangedAt: TimeInterval = -.infinity
  private var settleDrawPending = false

  init(
    textureLoader: MTKTextureLoader,
    device: MTLDevice? = nil,
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    decodeQueue: DispatchQueue = DispatchQueue(
      label: "com.magrathean.Tescam.preview-cache", qos: .userInitiated, attributes: .concurrent
    ),
    makeSequentialDecoder: (() -> SequentialDecoding)? = nil
  ) {
    self.textureLoader = textureLoader
    self.decodeQueue = decodeQueue
    self.makeSequentialDecoder = makeSequentialDecoder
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
    let decoder = newDecoder()
    sequentialDecoders[camera] = decoder
    return decoder
  }

  private func newDecoder() -> SequentialDecoding? {
    if let makeSequentialDecoder { return makeSequentialDecoder() }
    return metalTextureCache.map { SequentialCameraDecoder(textureCache: $0) }
  }

  private func startReader(_ decoder: SequentialDecoding, camera: Camera, url: URL, at seconds: Double) {
    let bound = PreviewDecodeSize.playbackBound(tilePixels: displaySize(for: camera))
    readerBounds[camera] = bound
    decoder.reposition(url: url, at: seconds, maxSize: bound)
  }

  /// At a hand-over: continue with the reader that was opened for this clip.
  private func adoptStandby(camera: Camera, snapshot: PlaybackSnapshot) {
    let seconds = snapshot.itemSeconds
    guard snapshot.isPlaying, let url = snapshot.files[camera],
          let standby = standbyDecoders[camera], standby.currentURL == url, standby.tail(for: url) == nil,
          sequentialDecoders[camera]?.currentURL != url,
          seconds >= 0, seconds < PreviewFrameTiming.catchUpLimit else { return }
    let finished = sequentialDecoders[camera]
    finished?.tearDown()
    standbyDecoders[camera] = finished
    sequentialDecoders[camera] = standby
    readerBounds[camera] = standbyBounds[camera]
    lastLinearTime[camera] = seconds
    catchUps[camera] = nil
    startupDecodes[camera] = nil
  }

  /// Opens the next clip and decodes its first frame, or closes it again when
  /// playback no longer heads there.
  private func prepareUpcoming(camera: Camera, snapshot: PlaybackSnapshot) {
    guard snapshot.isPlaying, let url = snapshot.upcomingFiles[camera] else {
      if let standby = standbyDecoders[camera], standby.currentURL != nil { standby.tearDown() }
      return
    }
    guard let standby = standbyDecoders[camera] ?? newDecoder() else { return }
    standbyDecoders[camera] = standby
    if standby.currentURL != url {
      let bound = PreviewDecodeSize.playbackBound(tilePixels: displaySize(for: camera))
      standbyBounds[camera] = bound
      standby.reposition(url: url, at: 0, maxSize: bound)
    } else if standby.tail(for: url) == nil {
      let interval = PreviewFrameTiming.frameInterval(frameRate: snapshot.cameraFrameRates[camera])
      _ = standby.requestFrame(url: url, at: 0, interval: interval, onReady: {})
    }
  }

  func frame(
    for camera: Camera,
    snapshot: PlaybackSnapshot,
    onReady: @escaping @MainActor @Sendable () -> Void
  ) -> PreviewFrame? {
    adoptEpoch(snapshot.loadEpoch)
    let scrubbing = noteSeekGeneration(snapshot.seekGeneration)
    adoptStandby(camera: camera, snapshot: snapshot)
    prepareUpcoming(camera: camera, snapshot: snapshot)

    guard let url = snapshot.files[camera] else {
      retire(camera: camera)
      return nil
    }

    let seconds = max(0, snapshot.itemSeconds.isFinite ? snapshot.itemSeconds : 0)
    let interval = PreviewFrameTiming.frameInterval(frameRate: snapshot.cameraFrameRates[camera])
    // Absent, unreadable or past its end: a black, labelled cell. The last
    // frame of a clip never stands in beyond the time it covers.
    switch baseState(camera: camera, snapshot: snapshot, url: url) {
    case .live:
      break
    case .gap:
      passGap(camera: camera, snapshot: snapshot)
      return nil
    default:
      retire(camera: camera)
      return nil
    }

    let epoch = snapshot.loadEpoch
    let index = frameIndex(seconds: seconds, interval: interval, duration: heldEnd(camera: camera, snapshot: snapshot, url: url))
    let key = PreviewFrameKey(loadEpoch: epoch, path: url.path, sampleIndex: index)
    if snapshot.isPlaying { playedGeneration[camera] = snapshot.seekGeneration }
    if scrubbing, !snapshot.isPlaying { scheduleSettleDraw(onReady) }
    if isKnownGap(key) {
      passGap(camera: camera, snapshot: snapshot)
      return nil
    }

    // The frame already on screen is exactly the sample covering this time.
    let shown = shownFrame(for: camera, epoch: epoch, path: url.path)
    let decodeBound = PreviewDecodeSize.bound(scrubbing: scrubbing || snapshot.isPlaying, tilePixels: displaySize(for: camera))
    if let shown, shown.frame.sampleIndex == index {
      // At rest the covering sample is decoded again at native size if only a
      // reduced image is on hand; the same sample stays up meanwhile.
      if !shown.frame.isFullQuality, !snapshot.isPlaying {
        if let better = cachedFrame(for: key), better.isFullQuality {
          setShown(better, camera: camera, epoch: epoch, path: url.path)
          return better
        }
        if !scrubbing, mayDecode(key) {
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
    var readerIsStarting = false
    if snapshot.isPlaying, let decoder = sequentialDecoder(for: camera) {
      readerIsStarting = true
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
      if let hole = decoder.hole(for: url) {
        recordHole(hole, path: url.path)
        if hole.contains(seconds) {
          passGap(camera: camera, snapshot: snapshot)
          return nil
        }
      }
      let previousLinear = lastLinearTime[camera]
      let isLinearForward = decoder.currentURL == url
        && previousLinear != nil
        && seconds >= (previousLinear! - 0.05)
        && (seconds - previousLinear!) < 1.0
        && !(shown?.frame.isFullQuality == false && PreviewDecodeSize.hasOutgrown(
          readerBound: readerBounds[camera] ?? .zero,
          wanted: PreviewDecodeSize.playbackBound(tilePixels: displaySize(for: camera))
        ))
      lastLinearTime[camera] = seconds
      if isLinearForward {
        let end = heldEnd(camera: camera, snapshot: snapshot, url: url)
        if let decoded = decoder.requestFrame(url: url, at: seconds, interval: interval, onReady: onReady) {
          if !PreviewFrameTiming.isTooFarBehind(frameTime: decoded.sampleTime, target: seconds) || decoder.isUpToDate(at: seconds) {
            catchUps[camera]?.frameShown()
            startupDecodes[camera] = nil
            setShown(decoded, camera: camera, epoch: epoch, path: url.path)
            return decoded
          }
          // This camera decodes slower than the clock runs: show no picture from
          // another moment, and continue ahead of the clock instead.
          skipAhead(decoder, camera: camera, url: url, from: seconds, end: end)
          return nil
        }
        if decoder.lostPicture(for: url, at: seconds) {
          // Black, as in an export, rather than the picture before it.
          clearShown(camera)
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
        // New clip / seek / resume / much larger tile: position the reader here for
        // the playback that follows; this instant is served by the exact path below.
        catchUps[camera] = nil
        startupDecodes[camera] = nil
        startReader(decoder, camera: camera, url: url, at: seconds)
        holdable = shown.flatMap {
          PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: $0.frame.sampleTime, target: seconds) ? $0.frame : nil
        }
      }
    } else {
      lastLinearTime[camera] = nil
      catchUps[camera] = nil
      startupDecodes[camera] = nil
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
      if !cached.isFullQuality, !scrubbing, !snapshot.isPlaying, mayDecode(key) {
        queuePreviewDecode(camera: camera, request: DecodeRequest(key: key, url: url, interval: interval, maxSize: .zero, onReady: onReady))
      }
      return cached
    }

    // The reader has no frame yet. The clock runs on, so asking for the sample of
    // every draw would cancel each decode with the next: ask for one, and show it
    // while it is recent enough.
    if readerIsStarting {
      if let asked = startupDecodes[camera] {
        if let early = cachedFrame(for: asked),
           PreviewFrameTiming.canHoldWhileCatchingUp(frameTime: early.sampleTime, target: seconds) {
          setShown(early, camera: camera, epoch: epoch, path: url.path)
          return early
        }
        let isOld = PreviewFrameTiming.isTooFarBehind(frameTime: Double(asked.sampleIndex) * interval, target: seconds)
        guard isOld, !isDecoding(asked, camera: camera) else { return holdable ?? (scrubbing ? shown?.frame : nil) }
      }
      startupDecodes[camera] = key
      queuePreviewDecode(camera: camera, request: DecodeRequest(key: key, url: url, interval: interval, maxSize: decodeBound, onReady: onReady))
      return holdable ?? (scrubbing ? shown?.frame : nil)
    }

    // If this exact frame recently failed to decode, don't re-queue it on every
    // draw. Show black (not another time's frame) until the backoff window
    // elapses, then allow a single retry.
    // The failure stays on record (and the cell labelled) through the retry,
    // until a decode succeeds.
    if recentDecodeFailure(for: key) != nil {
      clearShown(camera)
      if mayDecode(key) {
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

  /// The clip has no picture here but goes on later. The cell is black, and a reader
  /// that plays through the gap waits at the picture behind it.
  private func passGap(camera: Camera, snapshot: PlaybackSnapshot) {
    clearShown(camera)
    catchUps[camera] = nil
    startupDecodes[camera] = nil
    let seconds = snapshot.itemSeconds
    if snapshot.isPlaying, let last = lastLinearTime[camera], seconds >= last - 0.05, seconds - last < 1 {
      lastLinearTime[camera] = seconds
    } else {
      lastLinearTime[camera] = nil
    }
  }

  /// Restarts a camera's reader ahead of the clock it could not keep up with.
  private func skipAhead(_ decoder: SequentialDecoding, camera: Camera, url: URL, from seconds: Double, end: Double?) {
    var catchUp = catchUps[camera] ?? ReaderCatchUp()
    if let position = catchUp.skip(from: seconds, end: end) {
      startReader(decoder, camera: camera, url: url, at: position)
    }
    catchUps[camera] = catchUp
  }

  /// A paused view draws only when asked to. Ask once more when the scrub window
  /// has passed: only then is the sample at rest decoded at native size.
  private func scheduleSettleDraw(_ onReady: @escaping @MainActor @Sendable () -> Void) {
    guard !settleDrawPending else { return }
    settleDrawPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrubHoldWindow + 0.01) { [weak self] in
      guard let self else { return }
      self.settleDrawPending = false
      onReady()
    }
  }

  private func isDecoding(_ key: PreviewFrameKey, camera: Camera) -> Bool {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return wantedByCamera[camera]?.key == key || runningByCamera[camera]?.key == key
  }

  func previewState(for camera: Camera, snapshot: PlaybackSnapshot) -> CameraPreviewState {
    guard let url = snapshot.files[camera] else { return .absent }
    let base = baseState(camera: camera, snapshot: snapshot, url: url)
    guard base == .live else { return base }
    if snapshot.isPlaying, catchUps[camera]?.isWaiting == true { return .catchingUp }
    let seconds = max(0, snapshot.itemSeconds.isFinite ? snapshot.itemSeconds : 0)
    if snapshot.isPlaying, sequentialDecoders[camera]?.lostPicture(for: url, at: seconds) == true { return .failed }
    let interval = PreviewFrameTiming.frameInterval(frameRate: snapshot.cameraFrameRates[camera])
    let key = PreviewFrameKey(
      loadEpoch: snapshot.loadEpoch,
      path: url.path,
      sampleIndex: frameIndex(seconds: seconds, interval: interval, duration: heldEnd(camera: camera, snapshot: snapshot, url: url))
    )
    cacheLock.lock()
    defer { cacheLock.unlock() }
    if gapKeys.contains(key) { return .gap }
    if failedFrameKeys[key] != nil { return .failed }
    if snapshot.isPlaying, let asked = startupDecodes[camera], failedFrameKeys[asked] != nil { return .failed }
    return .live
  }

  /// State knowable without decoding: file, readability, declared duration and
  /// where the stream was seen to run out, to pause or its reader to fail.
  private func baseState(camera: Camera, snapshot: PlaybackSnapshot, url: URL) -> CameraPreviewState {
    let seconds = max(0, snapshot.itemSeconds.isFinite ? snapshot.itemSeconds : 0)
    cacheLock.lock()
    let endedAt = streamEnds[url.path]
    let failure = readerFailures[camera]
    let isInHole = pictureHoles[url.path]?.contains { $0.contains(seconds) } ?? false
    cacheLock.unlock()
    let state = CameraPreviewState.resolve(
      hasFile: true,
      isUnreadable: snapshot.unreadableCameras.contains(camera),
      seconds: seconds,
      duration: snapshot.cameraDurations[camera],
      streamEnd: endedAt
    )
    if state == .live, snapshot.isPlaying, let failure, failure.path == url.path, failure.generation == snapshot.seekGeneration,
       ExportSampleHold.reaches(seconds, end: failure.at + CameraPreviewState.normalEndGrace) {
      return .failed
    }
    return state == .live && isInHole ? .gap : state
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

  private func recordHole(_ hole: Range<Double>, path: String) {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    guard pictureHoles[path]?.contains(hole) != true else { return }
    pictureHoles[path, default: []].append(hole)
  }

  private func isKnownGap(_ key: PreviewFrameKey) -> Bool {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return gapKeys.contains(key)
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
    startupDecodes[camera] = nil
    sequentialDecoders[camera]?.tearDown()
  }

  func releaseMemory(keepingShown: Bool, keepingReaders: Bool) {
    cacheLock.lock()
    cachedFrames.removeAll()
    cachedFrameOrder.removeAll()
    cachedTextureBytes = 0
    if !keepingShown { shownByCamera.removeAll() }
    if !keepingReaders {
      wantedByCamera.removeAll()
      // The worker may have finished but its draw request may still be queued.
      for camera in Camera.allCases { cancelGeneration[camera, default: 0] += 1 }
      for task in runningTasks.values { task.cancel() }
      cancelledRunning.formUnion(runningByCamera.keys)
    }
    cacheLock.unlock()
    generatorLock.lock()
    fallbackGenerators.removeAll()
    generatorOrder.removeAll()
    generatorLock.unlock()
    if !keepingReaders {
      lastLinearTime.removeAll()
      catchUps.removeAll()
      startupDecodes.removeAll()
      for decoder in Array(sequentialDecoders.values) + Array(standbyDecoders.values) { decoder.tearDown() }
    }
    if let metalTextureCache { CVMetalTextureCacheFlush(metalTextureCache, 0) }
  }

  func invalidateAll() {
    cacheLock.lock()
    activeEpoch = nil
    lastSeenGeneration = nil
    generationChangedAt = -.infinity
    shownByCamera.removeAll()
    wantedByCamera.removeAll()
    for camera in Camera.allCases {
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
    pictureHoles.removeAll()
    gapKeys.removeAll()
    cacheLock.unlock()
    // Generators hold an asset per path: a file replaced at the same path
    // must be opened afresh.
    generatorLock.lock()
    fallbackGenerators.removeAll()
    generatorOrder.removeAll()
    generatorLock.unlock()
    lastLinearTime.removeAll()
    catchUps.removeAll()
    startupDecodes.removeAll()
    playedGeneration.removeAll()
    for decoder in Array(sequentialDecoders.values) + Array(standbyDecoders.values) { decoder.tearDown() }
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

  /// Counters since creation; `pendingJobs`, `retainedBytes`, the readers and the shown
  /// pictures are current. Main thread only, like everything that touches the readers.
  @MainActor func stats() -> PreviewCacheStats {
    let open = sequentialDecoders.values.filter { $0.currentURL != nil }.count
    let prepared = standbyDecoders.values.filter { $0.currentURL != nil }.count
    cacheLock.lock(); defer { cacheLock.unlock() }
    var value = statsValue
    value.openReaders = open
    value.preparedReaders = prepared
    value.shownTextures = shownByCamera.count
    value.shownBytes = shownByCamera.values.reduce(0) { $0 + Self.textureByteSize($1.frame.texture) }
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
    statsValue.requests += 1
    // Superseded by a different target: stop the decode that is running.
    if let running = runningByCamera[camera], running.key != request.key {
      runningTasks[camera]?.cancel()
      cancelledRunning.insert(camera)
    }
    let startWorker = workers.insert(camera).inserted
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
        workers.remove(camera)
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

  /// Caller holds `cacheLock`.
  private func isCurrent(_ camera: Camera, generation: Int, key: PreviewFrameKey) -> Bool {
    cancelGeneration[camera, default: 0] == generation && activeEpoch == key.loadEpoch
  }

  private func process(camera: Camera, request: DecodeRequest, generation: Int) {
    let key = request.key
    let (answer, videoEnd) = copyPreviewImage(camera: camera, request: request, generation: generation)
    var decoded: (image: CGImage, actualTime: Double, reduced: Bool)?
    if case .picture(let image, let time, _, let reduced)? = answer { decoded = (image, time, reduced) }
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
    let obsolete = wantedByCamera[camera] != nil || !isCurrent(camera, generation: generation, key: key)
    if obsolete {
      inFlightImageBytes -= imageBytes
      if decoded != nil { statsValue.droppedBeforeUpload += 1 }
      cacheLock.unlock()
      return
    }
    var frame: PreviewFrame?
    if let decoded {
      cacheLock.unlock()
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
      if let texture {
        frame = PreviewFrame(
          texture: texture, sampleTime: decoded.actualTime, sampleIndex: key.sampleIndex,
          owner: nil, isFullQuality: request.isFull || !decoded.reduced
        )
      }
    }
    // Uploading drops the lock. Publish every outcome under the same lock that
    // retires requests, including a gap or failure that would suppress the next decode.
    guard isCurrent(camera, generation: generation, key: key), wantedByCamera[camera] == nil else {
      cacheLock.unlock()
      return
    }
    // Sound can make a file longer than its video.
    if let videoEnd, streamEnds[key.path] == nil { streamEnds[key.path] = videoEnd }
    if let frame {
      failedFrameKeys.removeValue(forKey: key)
      storeCachedFrame(frame, for: key)
    } else if case .gap? = answer {
      gapKeys.insert(key)
    } else {
      recordDecodeFailure(for: key)
    }
    cacheLock.unlock()

    let onReady = request.onReady
    DispatchQueue.main.async { [weak self] in
      guard let self, self.cacheLock.withLock({ self.isCurrent(camera, generation: generation, key: key) }) else { return }
      onReady()
    }
  }

  /// Exact decode of one sample: zero tolerance, asked for in the middle of the
  /// sample's interval. The image is accepted only if the generator reports a
  /// time within one interval of the request, or if the file has no later sample
  /// before the request and that one still lasts (recordings with a dropped or long
  /// frame). `maxSize` bounds the image (`.zero` = native size). `videoEnd` is where the
  /// file says its pictures end, unless the sample lies past the whole file.
  private func copyPreviewImage(
    camera: Camera, request: DecodeRequest, generation: Int
  ) -> (answer: PreviewImageAnswer?, videoEnd: Double?) {
    let url = request.url, interval = request.interval, maxSize = request.maxSize
    let key = request.key
    generatorLock.lock()
    // A release drops the cache lock before clearing the generators. Do not
    // reopen a retired asset if this worker arrived after that clear.
    guard cacheLock.withLock({ isCurrent(camera, generation: generation, key: key) }) else {
      generatorLock.unlock()
      return (nil, nil)
    }
    let generator: PreviewImageGeneratorBox
    if let existing = fallbackGenerators[url] {
      generator = existing
      generatorOrder.removeAll { $0 == url }
      generatorOrder.append(url)
    } else {
      let box = PreviewImageGeneratorBox(asset: SourceAsset.open(url))
      fallbackGenerators[url] = box
      generatorOrder.append(url)
      while generatorOrder.count > maxGenerators {
        let evicted = generatorOrder.removeFirst()
        fallbackGenerators.removeValue(forKey: evicted)
      }
      generator = box
    }
    generatorLock.unlock()

    let requested = PreviewFrameTiming.requestTime(forSample: key.sampleIndex, interval: interval)
    let found: (answer: PreviewImageAnswer?, videoEnd: Double?)? = BlockingLoad.value(started: { task in
      // Registered so a newer request for this camera can cancel the decode.
      cacheLock.lock()
      if isCurrent(camera, generation: generation, key: key), !cancelledRunning.contains(camera) {
        runningTasks[camera] = task
        cacheLock.unlock()
      } else {
        cacheLock.unlock()
        task.cancel()
      }
    }) {
      let answer = await generator.image(at: requested, interval: interval, maximumSize: maxSize)
      // Without a picture, and past the whole file, the clip is shorter than was said of
      // it. That stays a failure, not a clip that ended.
      let reachesTheMoment = if answer == nil { await generator.reaches(requested) } else { true }
      return (answer: answer, videoEnd: reachesTheMoment ? await generator.videoEnd() : nil)
    }
    return found ?? (answer: nil, videoEnd: nil)
  }

  private func cachedFrame(for key: PreviewFrameKey) -> PreviewFrame? {
    cacheLock.lock()
    defer { cacheLock.unlock() }
    return cachedFrames[key]
  }

  /// Caller holds `cacheLock` and has checked that the decode is still wanted.
  private func storeCachedFrame(_ frame: PreviewFrame, for key: PreviewFrameKey) {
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

  /// Caller holds `cacheLock` and has checked the generation.
  private func recordDecodeFailure(for key: PreviewFrameKey) {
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

  /// False while a failed decode of this frame is still too recent to repeat.
  private func mayDecode(_ key: PreviewFrameKey) -> Bool {
    guard let failedAt = recentDecodeFailure(for: key) else { return true }
    return Date().timeIntervalSince(failedAt) >= failedFrameRetryInterval
  }
}

/// Decides which picture a clip shows at one moment, if any.
actor PreviewImageGeneratorBox {
  /// Unsafe, because its `image(at:)` leaves the actor. Guarded by the callers: a saved
  /// picture has a generator of its own. `drainDecodes` runs one request of a camera at a
  /// time and waits for its picture, and a clip belongs to one camera. So a generator
  /// never serves two calls.
  nonisolated(unsafe) private let generator: AVAssetImageGenerator
  private let asset: AVAsset
  private var native: CGSize?
  private var known: (firstPictureStart: Double, trackEnd: Double)?
  private var measuredInterval: Double?

  init(asset: AVAsset) {
    self.asset = asset
    generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    // Exact: the sample covering the requested time, not a nearby keyframe.
    // (A half-frame tolerance let a scrub back land on a later sample.)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
  }

  /// Sound can make the file longer than its pictures.
  private func timing() async -> (firstPictureStart: Double, trackEnd: Double) {
    if let known { return known }
    let found = await ExportVideoTrack.find(in: asset)
    var trackEnd = Double.infinity
    if let track = found?.track {
      if let range = try? await track.load(.timeRange), range.end.isNumeric {
        trackEnd = range.end.seconds
      }
      if let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
        let size = PreviewOrientation.displayedSize(natural: natural, transform: transform)
        native = size
        // Image generation by preferred transform only handles quarter turns.
        if size != .zero, PreviewOrientation.isOblique(transform),
           let (step, range) = try? await track.load(.minFrameDuration, .timeRange) {
          generator.appliesPreferredTrackTransform = false
          generator.videoComposition = PreviewOrientation.composition(
            track: track, natural: natural, transform: transform, size: size, minFrameDuration: step, timeRange: range
          )
        }
      }
    }
    let timing = (found?.firstPictureStart ?? 0, trackEnd)
    known = timing
    return timing
  }

  /// Whether the file, with its sound, goes on to `seconds`.
  func reaches(_ seconds: Double) async -> Bool {
    guard let duration = try? await asset.load(.duration), duration.isNumeric else { return false }
    return seconds < duration.seconds
  }

  /// Where the pictures end, as far as the file says.
  func videoEnd() async -> Double? {
    let end = await timing().trackEnd
    return end.isFinite && end > 0 ? end : nil
  }

  /// The picture that an export shows at `seconds`: the sample covering that time, the
  /// first one a little early, or a gap where the last one has run out. Nil when it
  /// cannot be decoded.
  func image(at seconds: Double, interval: Double, maximumSize: CGSize) async -> PreviewImageAnswer? {
    let (start, trackEnd) = await timing()
    let startsLater = seconds < start
    if startsLater, start > ExportSampleHold.normalEndGrace { return .gap }
    // Within the grace after the end the last picture is held, as in an export.
    let isHeldPastTheEnd = seconds >= trackEnd
      && !ExportSampleHold.reaches(seconds, end: trackEnd + ExportSampleHold.normalEndGrace)
    let covered = isHeldPastTheEnd ? max(start, trackEnd - interval / 2) : seconds
    let time = CMTime(seconds: startsLater ? start + interval / 2 : covered, preferredTimescale: 6000)
    let bound = maximumSize == .zero
      ? CGSize.zero
      : PreviewDecodeSize.effective(bound: maximumSize, native: native)
    generator.maximumSize = bound
    guard let result = try? await generator.image(at: time), result.actualTime.isValid else { return nil }
    let actual = result.actualTime.seconds
    if time.seconds - actual > ExportSampleHold.normalEndGrace {
      if measuredInterval == nil, let track = try? await asset.loadTracks(withMediaType: .video).first {
        measuredInterval = ExportVideoTrack.pictureLength(of: track)
      }
      let length = measuredInterval ?? ExportSampleHold.fallbackInterval
      if ExportSampleHold.reaches(time.seconds, end: actual + length + ExportSampleHold.normalEndGrace) { return .gap }
    }
    if !PreviewFrameTiming.decodedFrameMatches(actual: actual, requested: time.seconds, interval: interval) {
      guard await sampleLasts(from: result.actualTime, until: time) else { return nil }
    }
    return .picture(result.image, time: startsLater ? seconds : actual, recordedAt: actual, reduced: bound != .zero)
  }

  /// Whether the sample that starts at `start` is still the current one at `time`,
  /// from the times of the samples in the file (read without decoding).
  private func sampleLasts(from start: CMTime, until time: CMTime) async -> Bool {
    guard start.isNumeric, start < time,
          let track = try? await asset.loadTracks(withMediaType: .video).first,
          let trackRange = try? await track.load(.timeRange), time < trackRange.end,
          let reader = try? AVAssetReader(asset: asset) else { return false }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    guard reader.canAdd(output) else { return false }
    reader.add(output)
    reader.timeRange = CMTimeRange(start: start, end: time)
    guard reader.startReading() else { return false }
    defer { reader.cancelReading() }
    while let buffer = output.copyNextSampleBuffer() {
      for index in 0..<CMSampleBufferGetNumSamples(buffer) {
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(buffer, at: index, timingInfoOut: &timing) == noErr else { return false }
        let sampleStart = timing.presentationTimeStamp.seconds
        if sampleStart > start.seconds + 0.001, sampleStart <= time.seconds { return false }
      }
    }
    return reader.status == .completed
  }
}

/// What `PreviewFrameCache` needs from a camera's sequential decoder.
nonisolated protocol SequentialDecoding: AnyObject {
  var currentURL: URL? { get }
  func tail(for url: URL) -> SequentialCameraDecoder.Tail?
  func requestFrame(url: URL, at target: Double, interval: Double, onReady: @escaping @MainActor @Sendable () -> Void) -> PreviewFrame?
  func isUpToDate(at target: Double) -> Bool
  /// The stretch without pictures that the reader has met after its last one.
  func hole(for url: URL) -> Range<Double>?
  /// True while the newest sample for `target` is one that could not become a picture.
  func lostPicture(for url: URL, at target: Double) -> Bool
  /// `maxSize` bounds the size of the frames (`.zero` = native size).
  func reposition(url: URL, at seconds: Double, maxSize: CGSize)
  func tearDown()
}

nonisolated extension SequentialDecoding {
  func hole(for url: URL) -> Range<Double>? { nil }
  func lostPicture(for url: URL, at target: Double) -> Bool { false }
}

/// Per-camera sequential video decoder for linear playback. Moves a
/// `ClipPictureReader` forward on a background queue and publishes the most recent
/// frame at/just-before the requested time as a zero-copy Metal texture (via
/// `CVMetalTextureCache`). Returning nil is safe: `PreviewFrameCache` falls back to
/// its image-generator path.
///
/// Every `reposition`/`tearDown` starts a new generation. Frames decoded under
/// an older generation are discarded, never published.
///
/// `lock` guards what the draw and the decode share; the reader belongs to `queue`.
nonisolated final class SequentialCameraDecoder: SequentialDecoding, @unchecked Sendable {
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
  private var pendingReposition: (url: URL, seconds: Double, maxSize: CGSize)?
  private var pendingTearDown = false
  private var _tail: (url: URL, tail: Tail)?
  /// The stretch without pictures after `current`, once the reader has seen its end.
  private var _hole: Range<Double>?
  /// Time of a sample after `current` that could not become a picture.
  private var lostAt: Double?

  // Decode-thread-only state.
  private var reader: ClipPictureReader?
  /// While catching up, frames are published at the rate a view can draw them.
  private static let publishInterval: TimeInterval = 1.0 / 60.0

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

  func hole(for url: URL) -> Range<Double>? {
    lock.lock(); defer { lock.unlock() }
    return _currentURL == url ? _hole : nil
  }

  func lostPicture(for url: URL, at target: Double) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard _currentURL == url, let lostAt else { return false }
    return lostAt <= target
  }

  /// Returns the latest decoded frame if it is at or before `target`, and
  /// schedules a forward decode toward `target`. Non-blocking; safe to call
  /// every draw. A frame after `target` is never returned, nor one that a hole follows
  /// once the hole has begun.
  func requestFrame(url: URL, at target: Double, interval: Double, onReady: @escaping @MainActor @Sendable () -> Void) -> PreviewFrame? {
    lock.lock()
    guard _currentURL == url else { lock.unlock(); return nil }
    let isOver = _hole.map { target >= $0.lowerBound } ?? false
    let frame = current.flatMap { $0.sampleTime <= target + interval * 0.05 && !isOver ? $0 : nil }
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
  func reposition(url: URL, at seconds: Double, maxSize: CGSize = .zero) {
    lock.lock()
    generation += 1
    _currentURL = url
    forgetPictures()
    pendingReposition = (url, seconds, maxSize)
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
    forgetPictures()
    _currentURL = nil
    pendingReposition = nil
    pendingTearDown = true
    let willDispatch = !decoding
    if willDispatch { decoding = true }
    lock.unlock()

    if willDispatch {
      queue.async { [weak self] in self?.drainRepositions() }
    }
  }

  /// Caller holds `lock`.
  private func forgetPictures() {
    current = nil
    nextSampleTime = nil
    _tail = nil
    _hole = nil
    lostAt = nil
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
        reader?.close()
        reader = nil
      }
      if let request {
        reader?.close()
        let next = ClipPictureReader(url: request.url, settings: ClipPictureReader.metalSettings, bound: request.maxSize)
        // Only the first picture of the clip may be shown early, not the first one after a seek.
        next.open(at: request.seconds)
        reader = next
      }
    }
  }

  private func advance(url: URL, to target: Double, interval: Double, generation startedGeneration: Int, onReady: @escaping @MainActor @Sendable () -> Void) {
    var produced = false
    if let reader, reader.url == url {
      // The newest frame at or before the target. At high speed a step passes
      // several frames; only one that can be drawn becomes a texture.
      var newest: ClipPicture?
      var publishedAt = ProcessInfo.processInfo.systemUptime
      func publishNewest() {
        guard let picture = newest else { return }
        newest = nil
        publishedAt = ProcessInfo.processInfo.systemUptime
        if publish(picture, isReduced: reader.isReduced, interval: interval, generation: startedGeneration) { produced = true }
      }
      func isSuperseded() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation != startedGeneration
      }
      while !isSuperseded(), let picture = reader.next(for: target, slack: interval * 0.25) {
        newest = picture
        if ProcessInfo.processInfo.systemUptime - publishedAt >= Self.publishInterval { publishNewest() }
      }
      publishNewest()
      lock.lock()
      if generation == startedGeneration {
        nextSampleTime = reader.hold.nextPTS
        _hole = reader.hole
        // Remember where the stream stopped, so the cache labels the cell instead of
        // holding the last frame forever.
        _tail = Self.tail(of: reader).map { (url, $0) }
      }
      lock.unlock()
    }
    lock.lock()
    let hasQueuedWork = pendingReposition != nil || pendingTearDown
    if !hasQueuedWork { decoding = false }
    lock.unlock()
    if hasQueuedWork { drainRepositions() }
    if produced { DispatchQueue.main.async { onReady() } }
  }

  /// Makes `picture` the current frame, unless the reader was repositioned meanwhile.
  /// One that cannot become a texture leaves no frame, rather than the previous one.
  private func publish(_ picture: ClipPicture, isReduced: Bool, interval: Double, generation startedGeneration: Int) -> Bool {
    let made = picture.pixels.flatMap { DecodedMetalFrame($0, cache: textureCache) }
    lock.lock()
    defer { lock.unlock() }
    guard generation == startedGeneration else { return false }
    current = made.map {
      PreviewFrame(
        texture: $0.texture,
        sampleTime: picture.shownFrom,
        sampleIndex: PreviewFrameTiming.sampleIndex(at: picture.shownFrom, interval: interval),
        owner: $0.retainedTexture,
        isFullQuality: !isReduced
      )
    }
    lostAt = made == nil ? picture.shownFrom : nil
    nextSampleTime = nil
    _hole = nil
    return true
  }

  /// Without a sample the reader was started past the real end, or could not open
  /// the clip at all.
  private static func tail(of reader: ClipPictureReader) -> Tail? {
    if reader.isUnreadable { return .failed(at: reader.position) }
    let end = reader.hold.streamEnd ?? reader.position
    switch reader.hold.ending {
    case .none: return nil
    case .ended: return .ended(at: end)
    case .failed: return .failed(at: end)
    }
  }
}

/// Adapts a Metal command buffer to `CompletionRegistering`.
nonisolated struct MetalCommandBufferCompletion: CompletionRegistering {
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
/// the tile. A planned build reserves space at once. Only a successful GPU
/// completion allows a later draw to use it without encoding another copy.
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
  /// The number of the build that made each chain, so a late failure cannot take
  /// back a newer one.
  private(set) var buildNumbers: [Camera: Int] = [:]
  private(set) var builds = 0
  private(set) var reuses = 0
  let byteLimit: Int

  init(byteLimit: Int = SmallTileMips.byteLimit) { self.byteLimit = byteLimit }

  var totalBytes: Int { keys.values.reduce(0) { $0 + SmallTileMips.chainBytes(width: $1.width, height: $1.height) } }

  /// What to do for `camera` this draw. Anything that does not want mips drops
  /// the camera's chain, so memory is held only while it is used.
  mutating func plan(camera: Camera, key: Key, paused: Bool, fullQuality: Bool, scale: Double?) -> Action {
    guard SmallTileMips.wantsMips(paused: paused, fullQuality: fullQuality, scale: scale) else {
      removeAll(for: camera)
      return .linear
    }
    if keys[camera] == key, buildNumbers[camera] == nil { reuses += 1; return .reuse }
    removeAll(for: camera)
    let bytes = SmallTileMips.chainBytes(width: key.width, height: key.height)
    guard totalBytes + bytes <= byteLimit else { return .linear }
    keys[camera] = key
    builds += 1
    buildNumbers[camera] = builds
    return .build
  }

  /// Completion of an older draw must neither approve nor undo a newer build.
  mutating func finish(_ builds: [Camera: Int], succeeded: Bool) {
    for (camera, number) in builds where buildNumbers[camera] == number {
      buildNumbers[camera] = nil
      if !succeeded { keys[camera] = nil }
    }
  }

  /// Drops chains of cameras that are no longer drawn (layout or focus change).
  mutating func retain(only cameras: Set<Camera>) {
    for camera in keys.keys where !cameras.contains(camera) { removeAll(for: camera) }
  }

  mutating func removeAll() { keys.removeAll(); buildNumbers.removeAll() }
  mutating func removeAll(for camera: Camera) { keys[camera] = nil; buildNumbers[camera] = nil }
}

/// The Metal objects that every draw of the preview needs. The system can refuse any of
/// them, above all when memory is short. Then there is no preview, and the view says so.
struct PreviewResources {
  nonisolated enum Part: CaseIterable, Sendable {
    case commandQueue, shaders, pipeline, sampler, trilinearSampler, vertexBuffer, blackTexture
  }

  let commandQueue: MTLCommandQueue
  let pipeline: MTLRenderPipelineState
  let sampler: MTLSamplerState
  let trilinearSampler: MTLSamplerState
  let vertexBuffer: MTLBuffer
  let blackTexture: MTLTexture

  /// `refused` is a part that a test takes away.
  init?(device: MTLDevice, pixelFormat: MTLPixelFormat, refused: Part? = nil) {
    func made<Value>(_ part: Part, _ make: () -> Value?) -> Value? { part == refused ? nil : make() }

    guard let commandQueue = made(.commandQueue, { device.makeCommandQueue() }),
          let library = made(.shaders, { MetalShaderLibrary.load(device: device) }),
          let vertexFunction = library.makeFunction(name: "vertex_main"),
          let fragmentFunction = library.makeFunction(name: "fragment_main") else { return nil }
    let pipelineDesc = MTLRenderPipelineDescriptor()
    pipelineDesc.vertexFunction = vertexFunction
    pipelineDesc.fragmentFunction = fragmentFunction
    pipelineDesc.colorAttachments[0].pixelFormat = pixelFormat

    let samplerDesc = MTLSamplerDescriptor()
    samplerDesc.minFilter = .linear
    samplerDesc.magFilter = .linear
    samplerDesc.sAddressMode = .clampToEdge
    samplerDesc.tAddressMode = .clampToEdge
    guard let pipeline = made(.pipeline, { try? device.makeRenderPipelineState(descriptor: pipelineDesc) }),
          let sampler = made(.sampler, { device.makeSamplerState(descriptor: samplerDesc) }) else { return nil }
    samplerDesc.mipFilter = .linear

    let quad: [Float] = [
      -1, -1, 0, 1,
       1, -1, 1, 1,
      -1,  1, 0, 0,
       1, -1, 1, 1,
       1,  1, 1, 0,
      -1,  1, 0, 0
    ]
    let blackDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
    blackDesc.usage = [.shaderRead]
    guard let trilinearSampler = made(.trilinearSampler, { device.makeSamplerState(descriptor: samplerDesc) }),
          let vertexBuffer = made(.vertexBuffer, {
            device.makeBuffer(bytes: quad, length: quad.count * MemoryLayout<Float>.size, options: [])
          }),
          let blackTexture = made(.blackTexture, { device.makeTexture(descriptor: blackDesc) }) else { return nil }
    var blackPixel: [UInt8] = [0, 0, 0, 255]
    blackTexture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &blackPixel, bytesPerRow: 4)

    self.commandQueue = commandQueue
    self.pipeline = pipeline
    self.sampler = sampler
    self.trilinearSampler = trilinearSampler
    self.vertexBuffer = vertexBuffer
    self.blackTexture = blackTexture
  }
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
  var previewLayoutMode: PreviewLayoutMode = .grid
  var focusedCamera: Camera?
  var naturalSizes: [Camera: CGSize] = [:]
  var snapshotProvider: (() -> PlaybackSnapshot)?
  /// Called outside the draw when what a camera's cell shows has changed.
  var onStatesChange: (([Camera: CameraPreviewState]) -> Void)?
  private var reportedStates: [Camera: CameraPreviewState] = [:]

  /// Bounds command buffers in flight so frame owners cannot pile up behind a slow GPU.
  private let inFlight = InFlightWorkGate(limit: 3)
  private var lastFrames: [Camera: PreviewFrame] = [:]
  /// Mip chains for paused, native-size frames in tiles under half size.
  /// Main thread only. `mipSources` keeps the source texture each chain was
  /// built from so its identity in the ledger cannot be reused by another texture.
  private(set) var mipLedger = PausedMipLedger()
  private(set) var mipTextures: [Camera: MTLTexture] = [:]
  private var mipSources: [Camera: MTLTexture] = [:]

  /// Main thread only. Decides when the view draws; see `RedrawPolicy`.
  private(set) var redrawPolicy = RedrawPolicy()
  private(set) var drawCounters = DrawCounters()
  private(set) var retries = DrawRetries()

  /// What a test makes unavailable to the next draws.
  nonisolated enum DrawFault: Sendable { case drawable, commandBuffer, renderEncoder, completion }
  var drawFault: DrawFault?
  /// Highest source frame rate on screen and the playback speed, for the draw cadence.
  var cadenceHint: (sourceFPS: Double?, speed: Double) = (nil, 1)

  /// Feeds an event to the policy, reconfigures the view's drawing mode and
  /// requests one draw when the policy asks for it. A suspended view gets no
  /// draw, so its memory is given back here.
  func handle(_ event: RedrawPolicy.Event) {
    let before = redrawPolicy
    let wantsDraw = redrawPolicy.apply(event)
    if redrawPolicy.mode == .suspended, redrawPolicy != before {
      // Behind an export nothing is kept. A view that is only hidden keeps the
      // pictures on screen, so that it does not come back black.
      releaseMemory(keepingShown: !redrawPolicy.isExporting, keepingReaders: false)
    }
    guard let view else { return }
    configure(view)
    if wantsDraw {
      retries.refresh()
      requestDraw(view)
    }
  }

  private func releaseMemory(keepingShown: Bool, keepingReaders: Bool) {
    mipLedger.removeAll()
    mipTextures.removeAll()
    mipSources.removeAll()
    if !keepingShown { lastFrames.removeAll() }
    frameCache.releaseMemory(keepingShown: keepingShown, keepingReaders: keepingReaders)
  }

  #if os(iOS)
  @objc private func didEnterBackground() {
    releaseMemory(keepingShown: false, keepingReaders: false)
  }

  @objc private func didReceiveMemoryWarning() {
    let mode = redrawPolicy.mode
    releaseMemory(keepingShown: mode != .suspended, keepingReaders: mode == .timed)
    // A decode that was cancelled is asked for again.
    handle(.contentChanged)
  }
  #endif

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

  /// A draw that could not run (GPU backlog, no drawable, no command buffer) is tried
  /// again shortly, a limited number of times (`DrawRetries`), so a change-driven view is
  /// not left showing the old image. Timed views retry on their own.
  private func deferDraw(in view: MTKView) {
    drawCounters.deferred += 1
    guard redrawPolicy.mode == .onDemand, let pause = retries.next() else { return }
    let number = retries.number
    DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self, weak view] in
      guard let self, let view, self.retries.begin(number) else { return }
      if self.redrawPolicy.mode == .onDemand { self.requestDraw(view) }
    }
  }

  /// nil when the preview cannot be set up now. A later attempt can succeed.
  init?(mtkView: MTKView, frameCache: PreviewFrameCaching? = nil, refused: PreviewResources.Part? = nil) {
    guard let device = MTLCreateSystemDefaultDevice(),
          let resources = PreviewResources(device: device, pixelFormat: .bgra8Unorm, refused: refused) else { return nil }
    self.device = device
    self.view = mtkView
    commandQueue = resources.commandQueue
    pipeline = resources.pipeline
    sampler = resources.sampler
    trilinearSampler = resources.trilinearSampler
    vertexBuffer = resources.vertexBuffer
    blackTexture = resources.blackTexture
    self.frameCache = frameCache ?? PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: device)

    mtkView.device = device
    mtkView.colorPixelFormat = .bgra8Unorm
    mtkView.framebufferOnly = false

    super.init()
    #if os(iOS)
    // The view hears of the background only as "not active", which a glance at
    // Control Center is as well.
    NotificationCenter.default.addObserver(
      self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(didReceiveMemoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    #endif
  }

  func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    // Called during layout: hop out of it before asking for the refresh.
    DispatchQueue.main.async { [weak self] in self?.handle(.resized) }
  }

  func draw(in view: MTKView) {
    if redrawPolicy.mode == .suspended {
      drawCounters.suppressed += 1
      return
    }
    guard drawFault != .drawable, let drawable = view.currentDrawable,
          let pass = view.currentRenderPassDescriptor else { deferDraw(in: view); return }
    // Skip this tick rather than block the main thread when the GPU is behind.
    guard inFlight.tryAcquire() else { deferDraw(in: view); return }
    var submitted = false
    defer { if !submitted { inFlight.release() } }

    let snapshot = snapshotProvider?() ?? PlaybackSnapshot()
    // A late valid decode: refresh a paused view once (coalesced by the view).
    let onReady: @MainActor @Sendable () -> Void = { [weak self] in self?.handle(.decoded) }
    let w = Double(view.drawableSize.width)
    let h = Double(view.drawableSize.height)
    let viewSize = CGSize(width: w, height: h)
    let pixelsPerPoint = view.bounds.width > 0 ? w / Double(view.bounds.width) : 1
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

    reportStates(states)

    guard drawFault != .commandBuffer, let commandBuffer = commandQueue.makeCommandBuffer() else { deferDraw(in: view); return }
    let (mipped, builtMips) = prepareMips(
      viewports: viewports, shownCameras: shownCameras, paused: redrawPolicy.mode == .onDemand && !snapshot.isPlaying, commandBuffer: commandBuffer
    )
    guard drawFault != .renderEncoder, let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
      // These commands never run, so the chains still hold what was in them before.
      mipLedger.finish(builtMips, succeeded: false)
      deferDraw(in: view)
      return
    }

    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)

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
         let label = stateLabels.texture(for: state, device: device, fontPixels: PreviewStateLabelLayout.fontPixels(tileHeight: tileViewport.height, pixelsPerPoint: pixelsPerPoint)) {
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
    let completion = MetalCommandBufferCompletion(commandBuffer: commandBuffer)
    retainUntilCompletion(owners, gate: inFlight, on: completion)
    if redrawPolicy.mode == .onDemand {
      let refused = drawFault == .completion
      let submission = drawCounters.submitted + 1
      commandBuffer.addCompletedHandler { [weak self] buffer in
        let succeeded = buffer.status == .completed && !refused
        guard !succeeded || !builtMips.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.mipLedger.finish(builtMips, succeeded: succeeded)
          if !succeeded, self.drawCounters.submitted == submission, let view = self.view {
            self.deferDraw(in: view)
          }
        }
      }
    }
    submitted = true
    commandBuffer.present(drawable)
    commandBuffer.commit()
    drawCounters.submitted += 1
  }

  private func reportStates(_ states: [Camera: CameraPreviewState]) {
    guard states != reportedStates else { return }
    reportedStates = states
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.onStatesChange?(self.reportedStates)
    }
  }

  /// Builds or reuses the mip chain of every paused, native-size frame drawn
  /// under half size, in the draw's own command buffer (one blit encoder, so no
  /// extra render pass). Returns the cameras that sample their chain, and the numbers
  /// of the builds that count only if `commandBuffer` runs.
  private func prepareMips(
    viewports: [(Camera, MTLViewport)], shownCameras: Set<Camera>, paused: Bool, commandBuffer: MTLCommandBuffer
  ) -> (sampling: Set<Camera>, built: [Camera: Int]) {
    mipLedger.retain(only: shownCameras)
    var sampling: Set<Camera> = []
    var built: [Camera: Int] = [:]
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
        built[camera] = mipLedger.buildNumbers[camera]
        sampling.insert(camera)
      }
    }
    blit?.endEncoding()
    // Chains the ledger dropped are released now; nothing else holds them.
    for camera in Array(mipTextures.keys) where mipLedger.keys[camera] == nil {
      mipTextures[camera] = nil
      mipSources[camera] = nil
    }
    return (sampling, built)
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
    let visible = cameraOrder.isEmpty ? Camera.hw3ClassicOrder : cameraOrder

    switch previewLayoutMode {
    case .focus:
      // Never another camera in place of the requested one: if it is not in the
      // list its cell stays empty and labelled.
      let camera = focusedCamera ?? visible[0]
      return [(camera, fullViewport(width: width, height: height))]

    case .grid:
      let detected = Set(visible)
      let layout = CameraLayoutPlan.build(
        requestedProfile: .auto,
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
  private struct Key: Hashable { let state: String; let pixels: Int }
  private var textures: [Key: MTLTexture] = [:]

  func texture(for state: CameraPreviewState, device: MTLDevice, fontPixels: Int) -> MTLTexture? {
    guard let text = state.label else { return nil }
    let key = Key(state: text, pixels: fontPixels)
    if let existing = textures[key] { return existing }
    guard let made = Self.render(text: text, fontSize: CGFloat(fontPixels), device: device) else { return nil }
    textures[key] = made
    return made
  }

  private static func render(text: String, fontSize: CGFloat, device: MTLDevice) -> MTLTexture? {
    let font = CTFontCreateUIFontForLanguage(.system, fontSize, nil) ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
    let gray = CGColor(gray: 0.82, alpha: 1)
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): gray
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    let bounds = CTLineGetBoundsWithOptions(line, [])
    let padX = (fontSize * 0.9).rounded(), padY = (fontSize * 0.5).rounded()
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
