import Foundation
import QuartzCore
import Testing
@testable import Tescam

@MainActor
struct PlaybackClockTests {
  private final class HostClock { var now: CFTimeInterval = 100 }

  private func makeController(_ clock: HostClock) -> MultiCamPlaybackController {
    let controller = MultiCamPlaybackController(timeProvider: { clock.now })
    controller.load(files: [:], duration: 60)
    return controller
  }

  @Test func thePositionMovesAtTheChosenSpeed() {
    for (rate, moved) in [(0.25, 0.25), (1.0, 1.0), (4.0, 4.0)] {
      let clock = HostClock()
      let controller = makeController(clock)
      controller.playbackRate = rate
      controller.play()
      clock.now += 1
      #expect(abs(controller.snapshot().itemSeconds - moved) < 1e-6, "playing at \(rate)")
      controller.pause()
      #expect(abs(controller.snapshot().itemSeconds - moved) < 1e-6, "paused after \(rate)")
    }
  }

  @Test func changingTheSpeedDuringPlaybackDoesNotMoveThePosition() {
    let clock = HostClock()
    let controller = makeController(clock)
    controller.playbackRate = 4
    controller.play()
    defer { controller.pause() }
    clock.now += 0.08                    // between two ticks
    let before = controller.snapshot().itemSeconds
    controller.playbackRate = 1
    #expect(abs(controller.snapshot().itemSeconds - before) < 1e-6)
    clock.now += 0.5
    #expect(abs(controller.snapshot().itemSeconds - (before + 0.5)) < 1e-6)
    controller.playbackRate = 4
    #expect(abs(controller.snapshot().itemSeconds - (before + 0.5)) < 1e-6)
  }

  @Test func changingTheSpeedWhilePausedDoesNotMoveThePosition() {
    let clock = HostClock()
    let controller = makeController(clock)
    controller.seek(to: 12)
    clock.now += 5
    controller.playbackRate = 4
    #expect(controller.snapshot().itemSeconds == 12)
  }

  // MARK: What a pause publishes

  @Test func pausingPublishesThePositionOnScreenOnce() {
    for rate in AppState.allowedPlaybackRates {
      let clock = HostClock()
      let controller = makeController(clock)
      controller.playbackRate = rate
      var published: [Double] = []
      controller.onTimeUpdate = { published.append($0) }
      controller.pause()
      #expect(published.isEmpty, "was not playing")
      controller.play()
      clock.now += 0.08                  // just before the next tick
      let shown = controller.snapshot().itemSeconds
      controller.pause()
      controller.pause()
      #expect(abs(shown - 0.08 * rate) < 1e-6)
      #expect(published == [shown], "at \(rate)")
      #expect(controller.snapshot().itemSeconds == shown)
    }
  }

  @Test func replacingOrClosingAPlayingClipDoesNotPublishItsOldPosition() {
    let clock = HostClock()
    let controller = makeController(clock)
    var published: [Double] = []
    controller.onTimeUpdate = { published.append($0) }
    controller.play()
    clock.now += 0.08
    controller.load(files: [:], duration: 60, startSeconds: 5)
    #expect(published == [5])
    controller.play()
    clock.now += 0.08
    controller.stop()
    #expect(published == [5])
    #expect(!controller.isPlaying)
  }

  @Test func aPauseAfterTheClipRanOutKeepsToItsLimit() {
    let clock = HostClock()
    let controller = makeController(clock)
    var published: [Double] = []
    controller.onTimeUpdate = { published.append($0) }
    controller.pauseLimit = 59.998
    controller.seek(to: 59.95)
    controller.play()
    clock.now += 0.08
    controller.pause()
    #expect(published == [59.95, 59.998])
    #expect(controller.snapshot().itemSeconds == 59.998)

    controller.load(files: [:], duration: 60, startSeconds: 59.95)
    #expect(controller.pauseLimit == nil)
    controller.play()
    clock.now += 0.08
    controller.pause()
    #expect(controller.snapshot().itemSeconds == 60)
  }

  /// The sample clips last ten seconds and start a minute apart.
  @Test func aPauseAfterAClipRanOutStaysInThatClip() {
    for clip in 0..<3 {
      let clock = HostClock()
      let state = AppState(playback: MultiCamPlaybackController(timeProvider: { clock.now }))
      state.loadDemoTimeline()
      state.stepPlayback(by: Double(clip) * 10 + 9.95)
      state.togglePlay()
      clock.now += 0.08                  // past the end, before the next tick
      state.togglePlay()

      let end = Double(clip + 1) * 10
      let shown = state.playback.snapshot().itemSeconds
      #expect(state.currentIndex == clip)
      #expect(abs(state.currentSeconds - (Double(clip) * 10 + shown)) < 1e-6)
      #expect(abs(state.telemetryReading.requestedSeconds - shown) < 1e-6)
      #expect(state.date(forGlobalSeconds: state.currentSeconds) <= state.clipSets[clip].endDate)
      if clip < 2 {
        #expect(state.currentSeconds < end && state.currentSeconds > end - 0.01)
      } else {
        #expect(state.currentSeconds == state.totalDuration)
      }
      state.playback.stop()
    }
  }

  /// The sample recording has a vehicle reading every half second. In its second
  /// clip, the clock and the position in the clip differ by ten seconds.
  @Test func theClockTelemetryAndNewTrimAgreeWithThePausedPicture() {
    for rate in AppState.allowedPlaybackRates {
      for isSeekStart in [false, true] {
        let clock = HostClock()
        let state = AppState(playback: MultiCamPlaybackController(timeProvider: { clock.now }))
        state.loadDemoTimeline()
        state.playbackRate = rate
        state.stepPlayback(by: 12.2)
        state.togglePlay()
        clock.now += 0.08
        if isSeekStart { state.beginSeek() } else { state.togglePlay() }

        let shown = state.playback.snapshot()
        #expect(!shown.isPlaying)
        #expect(abs(shown.itemSeconds - (2.2 + 0.08 * rate)) < 1e-6, "at \(rate)")
        #expect(abs(state.currentSeconds - (10 + shown.itemSeconds)) < 1e-6, "at \(rate)")
        #expect(abs(state.telemetryReading.requestedSeconds - shown.itemSeconds) < 1e-6, "at \(rate)")
        #expect(state.setTrimStartAtPlayhead())
        #expect(abs(state.trimStartSeconds - (10 + shown.itemSeconds)) < 1e-6, "at \(rate)")
        state.playback.stop()
      }
    }
  }
}
