import Foundation

/// Where playback goes when a clip ends, and what Play does at the end.
///
/// Boundary ownership: a segment owns `[start, end)`. The instant a segment
/// ends belongs to the segment that starts there, so continuing playback lands
/// exactly on the next clip's first frame; nothing is added to the end time.
/// Only the last segment of the timeline owns its end point.
nonisolated enum PlaybackBoundary {
  /// What identifies a loaded segment: its clip (nil before one is loaded) and start.
  struct SegmentID: Equatable {
    var clipIndex: Int?
    var startSeconds: Double
  }

  enum Next: Equatable {
    case segment(startSeconds: Double)
    case finished
  }

  static let tolerance = 1e-6
  /// Lookup tolerance of the timeline's segment search (`TimelineCoverageMap`).
  static let lookupTolerance = 0.001

  /// The place playback continues from after `finished` ended naturally.
  /// - resolve: the segment the timeline assigns to a time.
  static func next(
    after finished: SegmentID,
    duration: Double,
    totalDuration: Double,
    resolve: (Double) -> SegmentID
  ) -> Next {
    var t = finished.startSeconds + duration
    guard t < totalDuration - tolerance else { return .finished }
    // The timeline's search is tolerant at segment ends. If it still maps the
    // exact end to the finished segment, step just past that tolerance; far
    // less than one frame, so no first frame is skipped.
    if resolve(t) == finished {
      t += lookupTolerance + tolerance
      guard t < totalDuration - tolerance else { return .finished }
    }
    return .segment(startSeconds: t)
  }

  /// A camera of the last clip, for `lastSelectable`. Its own end can lie before the clip's.
  struct CameraEnd {
    var duration: Double
    var frameRate: Double?
  }

  /// The furthest position that can be chosen: the end belongs to no picture, so it
  /// stays before it by 1/30 s, or by less when a camera has a later last sample. As
  /// everywhere, a remainder of less than half a sample is rounding and not a sample.
  /// - lastClipStart: where the last clip begins on the timeline.
  static func lastSelectable(totalDuration: Double, lastClipStart: Double, cameras: [CameraEnd]) -> Double {
    let lastSamples = cameras.compactMap { camera -> Double? in
      guard camera.duration.isFinite, camera.duration > 0 else { return nil }
      let interval = PreviewFrameTiming.frameInterval(frameRate: camera.frameRate)
      let samples = (camera.duration / interval).rounded()
      return lastClipStart + max(0, samples - 1) * interval
    }
    let usual = totalDuration - 1.0 / PreviewFrameTiming.defaultFrameRate
    return max(0, min(totalDuration, max(usual, lastSamples.max() ?? usual)))
  }

  /// The latest position a pause keeps in a segment, or nil for the last one,
  /// which owns its end. Its last picture is still shown there, and the
  /// timeline's tolerant search still finds this segment.
  static func pauseLimit(segmentDuration: Double, next: Next) -> Double? {
    guard case .segment = next else { return nil }
    return max(0, segmentDuration - 2 * lookupTolerance)
  }

  /// Where Play begins: the current position, or the start when the position
  /// is at (or within a frame of) the end after the recording finished.
  static func playStart(currentSeconds: Double, totalDuration: Double, frameTolerance: Double = 1.0 / 30.0) -> Double {
    guard totalDuration > 0 else { return 0 }
    return currentSeconds >= totalDuration - frameTolerance - tolerance ? 0 : max(0, currentSeconds)
  }
}
