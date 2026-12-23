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
}
