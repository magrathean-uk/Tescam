import CoreGraphics
import Foundation
import Metal
import MetalKit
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

  @Test func failedDrawsAreTriedAgainMoreAndMoreSeldomAndThenNotAtAll() {
    var retries = DrawRetries()
    var pauses: [TimeInterval] = []
    while let pause = retries.next(), pauses.count < 100 {
      #expect(retries.isPending && retries.next() == nil, "one at a time")
      pauses.append(pause)
      let began = retries.begin(retries.number)
      #expect(began)
    }
    #expect(pauses.count == DrawRetries.limit)
    #expect(pauses.first == 0.03 && pauses == pauses.sorted() && pauses.last == 1)
    #expect(pauses.reduce(0, +) < 5)
    #expect(retries.next() == nil && !retries.isPending)

    retries.refresh()
    #expect(retries.next() == 0.03, "a new picture is worth new attempts")
  }

  @Test func aNewPictureDoesNotWaitForTheLongPauseOfAnOlderFailure() {
    var retries = DrawRetries()
    for _ in 1..<DrawRetries.limit { _ = retries.next(); _ = retries.begin(retries.number) }
    #expect(retries.next() == 1)
    let old = retries.number
    retries.refresh()
    #expect(retries.next() == 0.03)
    // The old pause ends while the new one runs: it draws nothing and frees no place.
    let oldBegan = retries.begin(old)
    #expect(!oldBegan && retries.isPending)
    let newBegan = retries.begin(retries.number)
    #expect(newBegan && !retries.isPending)
  }
}

/// What the one draw requested by a pause shows.
@MainActor
struct PausedFrameHoldTests {
  @Test func pausingKeepsThePlayedFrameUntilTheExactSampleIsDecoded() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("front.mov")
    try await makeVideo(at: url, duration: 2, size: CGSize(width: 160, height: 120))   // 10 fps
    let device = try #require(MTLCreateSystemDefaultDevice())
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil)
    func draw(at seconds: Double, playing: Bool) -> PreviewFrame? {
      let snapshot = PlaybackSnapshot(
        loadEpoch: 1, seekGeneration: 1, itemSeconds: seconds, isPlaying: playing,
        files: [.front: url], cameraDurations: [.front: 2], cameraFrameRates: [.front: 10]
      )
      return cache.frame(for: .front, snapshot: snapshot, onReady: {})
    }

    var played: PreviewFrame?
    for _ in 0..<400 {
      played = draw(at: 0.55, playing: true)
      if played != nil { break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    #expect(played?.sampleIndex == 5)

    // Paused one sample later, without a seek: never black on the way there.
    var paused = draw(at: 0.65, playing: false)
    #expect(paused?.sampleIndex == 5)
    for _ in 0..<400 where paused?.sampleIndex != 6 {
      try await Task.sleep(nanoseconds: 25_000_000)
      paused = draw(at: 0.65, playing: false)
      #expect(paused != nil)
    }
    #expect(paused?.sampleIndex == 6)
  }
}

/// A camera that decodes slower than the playback clock runs.
struct ReaderCatchUpTests {
  @Test func aFrameIsTooFarBehindFromOneSecondOn() {
    #expect(!PreviewFrameTiming.isTooFarBehind(frameTime: 9.5, target: 10))
    #expect(!PreviewFrameTiming.isTooFarBehind(frameTime: 10.001, target: 10))
    #expect(PreviewFrameTiming.isTooFarBehind(frameTime: 9, target: 10))
    #expect(PreviewFrameTiming.isTooFarBehind(frameTime: 2, target: 10))
    #expect(CameraPreviewState.catchingUp.label?.isEmpty == false)
  }

  @Test func theReaderRestartsAheadOfTheClockAndFurtherAheadEachTimeItIsStillLate() {
    var catchUp = ReaderCatchUp()
    #expect(!catchUp.isWaiting)
    let first = catchUp.skip(from: 10, end: 60)
    #expect(first == 10.5)
    #expect(catchUp.isWaiting)
    #expect(!catchUp.isOverdue(at: 11.25))
    #expect(catchUp.isOverdue(at: 11.5))

    var stillLate: [Double?] = []
    for target in [12.0, 15.0, 19.0] { stillLate.append(catchUp.skip(from: target, end: 60)) }
    #expect(stillLate == [13, 17, 23])
    #expect(!catchUp.canExtendLead)
    let bounded = catchUp.skip(from: 25, end: 60)
    #expect(bounded == 29)

    // The lead that worked is kept for the next time.
    catchUp.frameShown()
    #expect(!catchUp.isWaiting)
    let next = catchUp.skip(from: 40, end: 60)
    #expect(next == 44)
  }

  @Test func theReaderIsNeverSentPastTheEndOfTheFootage() {
    var catchUp = ReaderCatchUp()
    let position = catchUp.skip(from: 59.75, end: 60)
    #expect(position == nil)
    #expect(catchUp.isWaiting)
    #expect(catchUp.lead == ReaderCatchUp.initialLead)
    #expect(!catchUp.isOverdue(at: 60))
  }
}

struct FrameBufferWaitTests {
  @Test func aSleepDuringTheWaitCountsAsOnePauseOnly() {
    var wait = FrameBufferWait()
    wait.record(8 * 3600)                            // lid closed overnight
    #expect(!wait.isExhausted)
    #expect(wait.waited == FrameBufferWait.longestPause)
    wait.record(-5)
    #expect(wait.waited == FrameBufferWait.longestPause)
  }

  @Test func pollingForTheWholeLimitStillGivesUp() {
    var wait = FrameBufferWait()
    for _ in 0..<119 { wait.record(0.5) }
    #expect(!wait.isExhausted)
    wait.record(0.5)
    #expect(wait.isExhausted)
  }
}

/// Canvas of a 4-camera export with a large front camera and three small ones.
@MainActor
struct SwitchedOffCameraCanvasTests {
  private func canvas(exporting enabled: Set<Camera>) throws -> CGSize {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let cameras = Camera.hw3ClassicOrder
    var sizes = Dictionary(uniqueKeysWithValues: cameras.map { ($0, CGSize(width: 1448, height: 938)) })
    sizes[.front] = CGSize(width: 2896, height: 1876)
    let set = ClipSet(
      timestamp: "mixed", date: start, duration: 10,
      files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) }),
      cameraDurations: Dictionary(uniqueKeysWithValues: cameras.map { ($0, 10.0) }),
      naturalSizes: sizes
    )
    return try ExportPlan(request: ExportRequest(
      sets: [set], outputURL: URL(fileURLWithPath: "/tmp/mixed.mp4"), preset: .maxQualityHEVC,
      enabledCameras: enabled, trimStartSeconds: 0, trimEndSeconds: 10,
      trimStartDate: start, trimEndDate: start.addingTimeInterval(10),
      selectedRangeText: "mixed", partialClipCount: 0
    )).canvasSize
  }

  @Test func switchingCamerasOffNeverEnlargesTheCanvas() throws {
    let full = CGSize(width: 4344, height: 2814)
    #expect(try canvas(exporting: Set(Camera.hw3ClassicOrder)) == full)
    #expect(try canvas(exporting: [.front, .back, .left_repeater]) == full)
    #expect(try canvas(exporting: [.front]) == full)
    // Without the large camera the canvas follows the small ones.
    #expect(try canvas(exporting: [.back, .left_repeater, .right_repeater]) == CGSize(width: 2896, height: 1876))
  }
}
