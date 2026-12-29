import Foundation
import Combine
import AVFoundation
import QuartzCore

final class MultiCamPlaybackController: ObservableObject {
  @Published var isPlaying: Bool = false
  /// Bumped on load, play and seek (not on playback ticks) so a paused view
  /// observing the controller refreshes; playing views draw on their own clock.
  @Published private(set) var redrawTick: Int = 0

  var onTimeUpdate: ((Double) -> Void)?
  var onFinished: (() -> Void)?

  private(set) var files: [Camera: URL] = [:]
  private(set) var cameraDurations: [Camera: Double] = [:]
  private(set) var cameraFrameRates: [Camera: Double] = [:]
  private(set) var unreadableCameras: Set<Camera> = []
  /// Files of the clip playback continues with, so the preview can open them
  /// shortly before this clip ends. Set after each load, which clears it.
  var upcomingFiles: [Camera: URL] = [:]
  /// The latest position a pause keeps in this clip, because its end belongs to
  /// the clip that follows. Set after each load, which clears it.
  var pauseLimit: Double?
  /// What each camera's cell shows, as reported by the preview when it changes.
  var onCameraStates: (([Camera: CameraPreviewState]) -> Void)?
  private(set) var currentDuration: Double = 0
  /// Changes whenever another recording is adopted (load, stop), even when the
  /// new files share paths or durations with the old ones.
  private(set) var loadEpoch: Int = 0
  /// Changes on every seek and every load. Decoded frames are bound to the
  /// request that asked for them, so late completions can be recognised.
  private(set) var seekGeneration: Int = 0
  var playbackRate: Double = 1.0 {
    // The time that has passed so far belongs to the old rate.
    willSet { rebaseClock() }
  }
  private var currentSecondsValue: Double = 0
  private var timer: Timer?
  private var lastTickHostTime: CFTimeInterval = 0
  private let timeProvider: () -> CFTimeInterval
  private let uiUpdateInterval: TimeInterval = 1.0 / 12.0
  /// How long before the end of a clip, in real time, the next one is opened.
  private let upcomingLead: TimeInterval = 1.5

  init(timeProvider: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
    self.timeProvider = timeProvider
  }

  func currentItemTime() -> CMTime {
    CMTime(seconds: projectedCurrentSeconds(), preferredTimescale: 600)
  }

  func snapshot() -> PlaybackSnapshot {
    let seconds = projectedCurrentSeconds()
    let isNearEnd = isPlaying && currentDuration - seconds <= upcomingLead * max(0.1, playbackRate)
    return PlaybackSnapshot(
      loadEpoch: loadEpoch,
      seekGeneration: seekGeneration,
      itemSeconds: seconds,
      isPlaying: isPlaying,
      files: files,
      cameraDurations: cameraDurations,
      cameraFrameRates: cameraFrameRates,
      unreadableCameras: unreadableCameras,
      upcomingFiles: isNearEnd ? upcomingFiles : [:]
    )
  }

  /// `sameRecording` is true when `set` is another clip of the recording that is
  /// already loaded: pictures decoded from its other files then stay valid.
  func load(set: ClipSet, startSeconds: Double = 0, sameRecording: Bool = false) {
    load(
      files: set.files,
      cameraDurations: set.cameraDurations,
      cameraFrameRates: set.cameraFrameRates,
      unreadableCameras: set.unreadableCameras,
      duration: max(0.1, set.duration),
      startSeconds: startSeconds,
      sameRecording: sameRecording
    )
  }

  func load(
    files: [Camera: URL],
    cameraDurations: [Camera: Double] = [:],
    cameraFrameRates: [Camera: Double] = [:],
    unreadableCameras: Set<Camera> = [],
    duration: Double,
    startSeconds: Double = 0,
    sameRecording: Bool = false
  ) {
    halt()
    if !sameRecording { loadEpoch &+= 1 }
    seekGeneration &+= 1
    self.files = files
    upcomingFiles.removeAll()
    pauseLimit = nil
    self.cameraDurations = cameraDurations
    self.cameraFrameRates = cameraFrameRates
    self.unreadableCameras = unreadableCameras
    currentDuration = max(0.1, duration)
    currentSecondsValue = min(max(0, startSeconds), currentDuration)
    lastTickHostTime = timeProvider()
    onTimeUpdate?(currentSecondsValue)
    publishRedrawTick()
  }

  func play() {
    guard currentDuration > 0, !isPlaying else { return }
    isPlaying = true
    publishRedrawTick()
    lastTickHostTime = timeProvider()
    let timer = Timer(timeInterval: uiUpdateInterval, repeats: true) { [weak self] _ in
      // The timer is on the main run loop.
      MainActor.assumeIsolated { self?.advancePlayback() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  /// Holds the picture on screen and publishes its position: the last tick is up
  /// to a twelfth of a second older, and at 4x that is several frames.
  func pause() {
    guard isPlaying else { return }
    halt()
    // The clip may have run out since the last tick.
    if let pauseLimit { currentSecondsValue = min(currentSecondsValue, pauseLimit) }
    onTimeUpdate?(currentSecondsValue)
  }

  /// Ends playback without publishing: for a caller that has just published the
  /// position, or that replaces the clip the position belongs to.
  private func halt() {
    rebaseClock()
    timer?.invalidate()
    timer = nil
    isPlaying = false
  }

  func stop() {
    halt()
    loadEpoch &+= 1
    seekGeneration &+= 1
    files.removeAll()
    upcomingFiles.removeAll()
    pauseLimit = nil
    cameraDurations.removeAll()
    cameraFrameRates.removeAll()
    unreadableCameras.removeAll()
    currentDuration = 0
    currentSecondsValue = 0
  }

  func seek(to seconds: Double, exact: Bool = true) {
    // Every seek, exact or live, is a new request: the renderer settles on the
    // sample covering the final position, so `exact` needs no separate path.
    let _ = exact
    seekGeneration &+= 1
    currentSecondsValue = min(max(0, seconds), currentDuration)
    lastTickHostTime = timeProvider()
    onTimeUpdate?(currentSecondsValue)
    publishRedrawTick()
  }

  /// Stores the time reached so far, so what follows counts from here.
  private func rebaseClock() {
    guard isPlaying else { return }
    currentSecondsValue = projectedCurrentSeconds()
    lastTickHostTime = timeProvider()
  }

  private func projectedCurrentSeconds() -> Double {
    guard isPlaying else { return currentSecondsValue }
    let elapsed = max(0, timeProvider() - lastTickHostTime)
    return min(currentDuration, currentSecondsValue + (elapsed * max(0.1, playbackRate)))
  }

  private func advancePlayback() {
    guard isPlaying else { return }
    let now = timeProvider()
    let delta = max(0, now - lastTickHostTime)
    lastTickHostTime = now
    currentSecondsValue = min(currentDuration, currentSecondsValue + (delta * max(0.1, playbackRate)))
    // Presentation does not wait for this tick: the display link draws from the
    // host-time projection. The tick only feeds the slower label publishing.
    onTimeUpdate?(currentSecondsValue)

    if currentSecondsValue >= currentDuration {
      halt()
      onFinished?()
    }
  }

  private func publishRedrawTick() {
    redrawTick = redrawTick == Int.max ? 0 : redrawTick + 1
  }
}
