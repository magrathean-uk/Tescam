import Foundation

/// When the preview's Metal view draws. Pure so the policy is testable without a GPU.
///
/// - `timed`: visible and playing; the view's display link drives drawing.
/// - `onDemand`: visible but paused; the view draws only when asked to.
/// - `suspended`: hidden, minimised, in the background or behind a modal export;
///   nothing draws, and one refresh is owed when it ends.
nonisolated struct RedrawPolicy: Equatable {
  enum Mode: Equatable { case timed, onDemand, suspended }

  enum Event: Equatable {
    case playing(Bool)
    case visible(Bool)
    case foreground(Bool)
    case exporting(Bool)
    /// A seek, resize, layout/source change or late valid decode: the image may differ.
    case seeked
    case resized
    case decoded
    case contentChanged
  }

  private(set) var isPlaying = false
  private(set) var isVisible = true
  private(set) var isForeground = true
  private(set) var isExporting = false

  var mode: Mode {
    if !isVisible || !isForeground || isExporting { return .suspended }
    return isPlaying ? .timed : .onDemand
  }

  /// Applies an event and returns true when a single draw should be requested now.
  mutating func apply(_ event: Event) -> Bool {
    let before = mode
    switch event {
    case .playing(let value): isPlaying = value
    case .visible(let value): isVisible = value
    case .foreground(let value): isForeground = value
    case .exporting(let value): isExporting = value
    case .seeked, .resized, .decoded, .contentChanged:
      // Paused: the image changed, draw once. Timed: the next tick shows it.
      // Suspended: nothing draws; coming back always refreshes.
      return mode == .onDemand
    }
    let after = mode
    guard after != before else { return false }
    switch (before, after) {
    case (.suspended, _): return true            // returning: show the correct frame at once
    case (.timed, .onDemand): return true        // paused: land on the settled time
    default: return false
    }
  }
}

/// Counts what the renderer did, for tests and for measuring idle behaviour.
nonisolated struct DrawCounters: Equatable {
  /// Command buffers committed.
  var submitted = 0
  /// Draw callbacks that did nothing because the policy was suspended.
  var suppressed = 0
  /// Draw callbacks that found the GPU or drawable busy and retried later.
  var deferred = 0
}
