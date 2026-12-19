import Testing
@testable import Tescam

struct RedrawPolicyTests {
  /// Drives the policy and counts the draws a view would submit: timed mode
  /// draws `ticks` times per second of simulated time, other modes only on request.
  private struct Harness {
    var policy = RedrawPolicy()
    var onDemandDraws = 0
    var timedDraws = 0
    mutating func send(_ event: RedrawPolicy.Event) { if policy.apply(event) { onDemandDraws += 1 } }
    mutating func idle(seconds: Int, ticksPerSecond: Int = 30) {
      if policy.mode == .timed { timedDraws += seconds * ticksPerSecond }
    }
    var total: Int { onDemandDraws + timedDraws }
  }

  @Test func modeFollowsPlaybackVisibilityForegroundAndExport() {
    var p = RedrawPolicy()
    #expect(p.mode == .onDemand)
    _ = p.apply(.playing(true));      #expect(p.mode == .timed)
    _ = p.apply(.visible(false));     #expect(p.mode == .suspended)
    _ = p.apply(.visible(true));      #expect(p.mode == .timed)
    _ = p.apply(.foreground(false));  #expect(p.mode == .suspended)
    _ = p.apply(.foreground(true))
    _ = p.apply(.exporting(true));    #expect(p.mode == .suspended)
    _ = p.apply(.exporting(false));   #expect(p.mode == .timed)
    _ = p.apply(.playing(false));     #expect(p.mode == .onDemand)
  }

  @Test func settledPausedViewProducesNoRecurringDraws() {
    var h = Harness()
    h.send(.contentChanged)            // initial image
    h.idle(seconds: 600)
    #expect(h.total == 1)
  }

  @Test func playbackDrawsOnTheTimerAndPausingRefreshesOnceToTheSettledTime() {
    var h = Harness()
    h.send(.playing(true))
    h.idle(seconds: 10)
    #expect(h.timedDraws == 300)
    h.send(.playing(false))
    #expect(h.onDemandDraws == 1)      // one refresh on the paused time
    h.idle(seconds: 60)
    #expect(h.total == 301)
  }

  @Test func seekResizeAndLateDecodeRefreshAPausedViewOnceEachWithoutPlaying() {
    var h = Harness()
    for event in [RedrawPolicy.Event.seeked, .resized, .decoded] { h.send(event) }
    #expect(h.onDemandDraws == 3)
    #expect(h.policy.mode == .onDemand)
    #expect(!h.policy.isPlaying)
  }

  @Test func suspendedViewNeverDrawsAndRefreshesOnReturnPreservingPlayState() {
    for playing in [false, true] {
      var h = Harness()
      h.send(.playing(playing))
      let before = h.total
      h.send(.visible(false))                       // minimised / occluded
      for event in [RedrawPolicy.Event.seeked, .resized, .decoded, .contentChanged] { h.send(event) }
      h.send(.foreground(false))                    // and backgrounded
      h.idle(seconds: 300)
      #expect(h.total == before)                    // nothing while suspended
      h.send(.foreground(true))
      #expect(h.onDemandDraws == 0)                 // still hidden
      h.send(.visible(true))
      #expect(h.onDemandDraws == 1)                 // returns with one refresh
      #expect(h.policy.isPlaying == playing)
      #expect(h.policy.mode == (playing ? .timed : .onDemand))
    }
  }

  @Test func modalExportSuspendsDrawingAndEndingItRefreshesOnce() {
    var h = Harness()
    h.send(.contentChanged)
    h.send(.exporting(true))
    h.send(.decoded); h.send(.seeked)
    h.idle(seconds: 120)
    #expect(h.total == 1)
    h.send(.exporting(false))
    #expect(h.total == 2)
  }

  private func draws(_ p: inout RedrawPolicy, _ event: RedrawPolicy.Event) -> Bool { p.apply(event) }

  @Test func repeatedIdenticalStateChangesRequestNothing() {
    var p = RedrawPolicy()
    #expect(!draws(&p, .playing(false)))
    #expect(!draws(&p, .visible(true)))
    #expect(!draws(&p, .foreground(true)))
    #expect(!draws(&p, .exporting(false)))
    _ = p.apply(.playing(true))
    #expect(!draws(&p, .playing(true)))
  }
}
