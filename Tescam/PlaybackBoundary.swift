import Foundation

/// Where playback goes when a clip ends, and what Play does at the end.
///
/// Boundary ownership: a segment owns `[start, end)`. The instant a segment
/// ends belongs to the segment that starts there, so continuing playback lands
/// exactly on the next clip's first frame; nothing is added to the end time.
/// Only the last segment of the timeline owns its end point.
nonisolated enum PlaybackBoundary {
  /// What identifies a loaded segment: its clip (nil for a gap) and start.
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
  /// - gapEnd: end of the recording gap that contains the time, if any.
  /// - resolve: the segment the timeline assigns to a time.
  static func next(
    after finished: SegmentID,
    duration: Double,
    totalDuration: Double,
    gapEnd: (Double) -> Double?,
    resolve: (Double) -> SegmentID
  ) -> Next {
    var t = finished.startSeconds + duration
    var guardCount = 0
    while let end = gapEnd(t), end > t, guardCount < 10_000 {
      t = end
      guardCount += 1
    }
    guard t < totalDuration - tolerance else { return .finished }
    // The timeline's search is tolerant at segment ends. If it still maps the
    // exact end to the finished segment, step just past that tolerance; far
    // less than one frame, so no first frame is skipped.
    if resolve(t) == finished {
      t += lookupTolerance + tolerance
      while let end = gapEnd(t), end > t, guardCount < 10_000 {
        t = end
        guardCount += 1
      }
      guard t < totalDuration - tolerance else { return .finished }
    }
    return .segment(startSeconds: t)
  }

  /// Where Play begins: the current position, or the start when the position
  /// is at (or within a frame of) the end after the recording finished.
  static func playStart(currentSeconds: Double, totalDuration: Double, frameTolerance: Double = 1.0 / 30.0) -> Double {
    guard totalDuration > 0 else { return 0 }
    return currentSeconds >= totalDuration - frameTolerance - tolerance ? 0 : max(0, currentSeconds)
  }
}
