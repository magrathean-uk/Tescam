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
  /// Draw callbacks that found the GPU or drawable busy and retried later:
  /// presentations skipped for lack of capacity.
  var deferred = 0
  /// Cameras that had footage to show but no decoded frame yet at draw time:
  /// missing input, counted apart from skipped presentations.
  var missingInput = 0
}

/// When a draw that failed is tried again in a paused view, which gets no other tick.
/// The pauses grow and the attempts end, so a GPU that stays unavailable costs nothing;
/// the next real refresh starts afresh.
nonisolated struct DrawRetries: Equatable {
  /// About four seconds in all.
  static let limit = 8

  private(set) var isPending = false
  /// Names the attempt that is on its way; an older one that arrives late is ignored.
  private(set) var number = 0
  private var used = 0

  /// The pause before the next attempt, or nil when one is already on its way or no more are left.
  mutating func next() -> TimeInterval? {
    guard !isPending, used < Self.limit else { return nil }
    isPending = true
    number += 1
    used += 1
    return min(1, 0.03 * pow(2, Double(used - 1)))
  }

  /// The pause of attempt `number` is over. False when a refresh came in between.
  mutating func begin(_ number: Int) -> Bool {
    guard isPending, number == self.number else { return false }
    isPending = false
    return true
  }

  /// Something new is to be shown: it is drawn now, and does not wait for the long
  /// pause of an older failure.
  mutating func refresh() {
    isPending = false
    used = 0
  }
}

/// How often a playing view asks to draw. No rate is promised: the display and
/// the decoders decide what is achieved, and `DrawCounters` records the shortfall.
nonisolated enum PresentationCadence {
  static let floor = 15
  static let ceiling = 60

  /// New source frames arrive at `sourceFPS * speed` per second of wall time;
  /// drawing faster shows nothing new and slower drops source frames. Clamped
  /// to what a 60 Hz class display and the decoders can reasonably deliver.
  static func preferredFPS(sourceFPS: Double?, speed: Double, displayMax: Int = ceiling) -> Int {
    let source = (sourceFPS ?? 30).isFinite && (sourceFPS ?? 30) > 0 ? (sourceFPS ?? 30) : 30
    let rate = speed.isFinite && speed > 0 ? speed : 1
    let wanted = Int((source * rate).rounded(.up))
    return max(floor, min(wanted, min(ceiling, max(floor, displayMax))))
  }
}
