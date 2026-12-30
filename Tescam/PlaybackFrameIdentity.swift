import Foundation
import CoreMedia

/// What the preview is asked to show right now. Produced by
/// `MultiCamPlaybackController` and consumed by the renderer and frame cache.
///
/// `loadEpoch` changes whenever the controller adopts another recording (`load`,
/// `stop`), even if the new files have the same paths or durations as the old
/// ones; moving to another clip of the same recording keeps it.
/// `seekGeneration` changes on every seek and load.
/// Together with the camera's file URL they identify which decoded frames may
/// still be shown; anything decoded for another identity is stale.
nonisolated struct PlaybackSnapshot {
  var loadEpoch: Int = 0
  var seekGeneration: Int = 0
  var itemSeconds: Double = 0
  var isPlaying: Bool = false
  var files: [Camera: URL] = [:]
  var cameraDurations: [Camera: Double] = [:]
  var cameraFrameRates: [Camera: Double] = [:]
  /// Cameras whose clip failed to probe; their cells stay black with a label.
  var unreadableCameras: Set<Camera> = []
  /// Files of the clip that follows, only while playback is about to reach it.
  var upcomingFiles: [Camera: URL] = [:]
}

/// Identity of one decoded preview frame: the recording that was loaded, the
/// file, and the sample of that file. Two frames with equal keys are
/// interchangeable; frames with different keys never are.
nonisolated struct PreviewFrameKey: Hashable {
  let loadEpoch: Int
  let path: String
  let sampleIndex: Int
}

nonisolated enum PreviewFrameTiming {
  static let defaultFrameRate = 30.0
  /// Frame rates outside this range come from broken metadata.
  static let plausibleFrameRates = 1.0...240.0

  static func frameInterval(frameRate: Double?) -> Double {
    guard let frameRate, frameRate.isFinite, plausibleFrameRates.contains(frameRate) else {
      return 1.0 / defaultFrameRate
    }
    // A sparse clip's average rate can put a picture and the gap after it
    // under the same cache key. Keep the ordinary preview clock in that case.
    return 1.0 / (frameRate < 4 ? defaultFrameRate : frameRate)
  }

  /// Index of the sample whose display interval covers `seconds`.
  static func sampleIndex(at seconds: Double, interval: Double) -> Int {
    let safe = seconds.isFinite ? max(0, seconds) : 0
    // The small bias keeps times that land on a frame boundary (10.0 s at 30 fps)
    // from falling into the previous sample through floating-point error.
    return Int((safe / interval + 1e-6).rounded(.down))
  }

  /// Time to ask a decoder for so it returns the sample at `index`: the middle
  /// of its interval, which tolerates timestamp rounding in either direction.
  static func requestTime(forSample index: Int, interval: Double) -> Double {
    (Double(index) + 0.5) * interval
  }

  /// Whether the generator really returned the requested sample (it may
  /// substitute a neighbouring frame when it cannot decode the exact one).
  static func decodedFrameMatches(actual: Double, requested: Double, interval: Double) -> Bool {
    guard actual.isFinite else { return false }
    return abs(actual - requested) <= interval
  }

  /// Index of the last sample of a clip, so a time within rounding of the
  /// declared end still resolves to a sample that exists.
  static func lastSampleIndex(duration: Double, interval: Double) -> Int {
    guard duration.isFinite, duration > 0 else { return 0 }
    return max(0, Int((duration / interval - 1e-6).rounded(.up)) - 1)
  }

  /// Seconds of footage a shown frame may be behind the playback clock.
  static let catchUpLimit = 1.0

  static func isTooFarBehind(frameTime: Double, target: Double) -> Bool {
    target - frameTime >= catchUpLimit
  }

  /// During forward playback a frame that is behind the target is acceptable
  /// while the decoder catches up; one ahead of it is not.
  static func canHoldWhileCatchingUp(frameTime: Double, target: Double) -> Bool {
    frameTime <= target + 0.001 && !isTooFarBehind(frameTime: frameTime, target: target)
  }
}

/// Where to restart the reader of a camera that decodes too slowly. The clock
/// keeps running while a reader restarts, so it restarts ahead of the clock. If
/// it is still too late there, the next lead doubles; the lead that worked is
/// kept for the rest of the clip.
nonisolated struct ReaderCatchUp: Equatable {
  static let initialLead = 0.5
  static let maximumLead = 4.0

  private(set) var lead = ReaderCatchUp.initialLead
  /// Where the camera is expected to show pictures again; nil while it keeps up.
  private(set) var resumeAt: Double?

  var isWaiting: Bool { resumeAt != nil }
  var canExtendLead: Bool { lead < Self.maximumLead }

  /// The position to restart the reader at, or nil when the footage ends
  /// before it (the reader is then left alone).
  mutating func skip(from target: Double, end: Double?) -> Double? {
    let nextLead = isWaiting ? min(Self.maximumLead, lead * 2) : lead
    let position = target + nextLead
    if let end, position >= end {
      resumeAt = resumeAt ?? end
      return nil
    }
    lead = nextLead
    resumeAt = position
    return position
  }

  /// The restarted reader has still not delivered a frame well after `resumeAt`.
  func isOverdue(at target: Double) -> Bool {
    guard let resumeAt else { return false }
    return PreviewFrameTiming.isTooFarBehind(frameTime: resumeAt, target: target)
  }

  mutating func frameShown() { resumeAt = nil }
}

/// Counts how many command buffers are in flight and refuses new work beyond a
/// bound, so frame owners cannot pile up behind a slow GPU.
nonisolated final class InFlightWorkGate: @unchecked Sendable {
  private let lock = NSLock()
  private let limit: Int
  private var inFlight = 0

  init(limit: Int) { self.limit = max(1, limit) }

  var count: Int { lock.lock(); defer { lock.unlock() }; return inFlight }

  func tryAcquire() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard inFlight < limit else { return false }
    inFlight += 1
    return true
  }

  func release() {
    lock.lock(); defer { lock.unlock() }
    inFlight = max(0, inFlight - 1)
  }
}

/// Something that runs a block once the GPU has finished a submission
/// (`MTLCommandBuffer.addCompletedHandler`).
nonisolated protocol CompletionRegistering {
  func registerCompletion(_ block: @escaping @Sendable () -> Void)
}

/// Keeps `owners` (Core Video texture wrappers and the like) alive until the
/// submission completes. The wrappers are captured by the completion block and
/// released only when it has run, whatever the renderer or cache did in between
/// (source switch, seek, view teardown).
nonisolated func retainUntilCompletion(
  _ owners: [AnyObject],
  gate: InFlightWorkGate? = nil,
  on submission: CompletionRegistering
) {
  let box = OwnerBox(owners)
  submission.registerCompletion {
    // Drop the owners explicitly so they go away at completion even if the
    // submission object keeps the block around a little longer.
    box.releaseOwners()
    gate?.release()
  }
}

nonisolated private final class OwnerBox: @unchecked Sendable {
  private let lock = NSLock()
  private var owners: [AnyObject]?
  init(_ owners: [AnyObject]) { self.owners = owners }
  func releaseOwners() { lock.lock(); owners = nil; lock.unlock() }
}

/// Where a cell's state label goes: centred in the camera's fixed cell, at its
/// natural pixel size, shrunk only if the cell is smaller. Pure so layout can be tested.
nonisolated enum PreviewStateLabelLayout {
  /// Font size in pixels: a twentieth of the tile's height, 11 to 26 points,
  /// at `pixelsPerPoint` pixels to the point.
  static func fontPixels(tileHeight: Double, pixelsPerPoint: Double) -> Int {
    let density = pixelsPerPoint.isFinite && pixelsPerPoint > 0 ? pixelsPerPoint : 1
    let points = min(26, max(11, (tileHeight / density * 0.05).rounded()))
    return Int((points * density).rounded())
  }

  static func rect(tileX: Double, tileY: Double, tileWidth: Double, tileHeight: Double,
                   labelWidth: Double, labelHeight: Double) -> (x: Double, y: Double, width: Double, height: Double) {
    guard tileWidth > 0, tileHeight > 0, labelWidth > 0, labelHeight > 0 else {
      return (tileX, tileY, 0, 0)
    }
    let scale = min(1, (tileWidth * 0.9) / labelWidth, (tileHeight * 0.9) / labelHeight)
    let w = (labelWidth * scale).rounded(), h = (labelHeight * scale).rounded()
    return (tileX + ((tileWidth - w) / 2).rounded(), tileY + ((tileHeight - h) / 2).rounded(), w, h)
  }
}
