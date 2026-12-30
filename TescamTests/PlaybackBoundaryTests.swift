import Foundation
import Combine
import Testing
@testable import Tescam

@MainActor
struct PlaybackBoundaryTests {
  private typealias ID = PlaybackBoundary.SegmentID

  // MARK: pure rules

  @Test func nextSegmentStartsExactlyWhereTheFinishedOneEnds() {
    // Clips A [0,60), B [60,120): B owns 60.
    let a = ID(clipIndex: 0, startSeconds: 0)
    let b = ID(clipIndex: 1, startSeconds: 60)
    let next = PlaybackBoundary.next(after: a, duration: 60, totalDuration: 120,
                                     resolve: { $0 >= 60 ? b : a })
    #expect(next == .segment(startSeconds: 60))   // not 60 + 1/30
  }

  @Test func theLastSegmentFinishesInsteadOfAdvancing() {
    let a = ID(clipIndex: 0, startSeconds: 0)
    #expect(PlaybackBoundary.next(after: a, duration: 60, totalDuration: 60, resolve: { _ in a }) == .finished)
    // Floating-point residue below the end is still the end.
    #expect(PlaybackBoundary.next(after: a, duration: 59.9999999, totalDuration: 60, resolve: { _ in a }) == .finished)
  }

  @Test func anEndThatStillResolvesToTheFinishedSegmentStepsPastTheLookupToleranceOnly() {
    // The timeline's search is tolerant: for a moment past the end it still answers "A".
    let a = ID(clipIndex: 0, startSeconds: 0)
    let b = ID(clipIndex: 1, startSeconds: 60.0005)
    let next = PlaybackBoundary.next(after: a, duration: 60, totalDuration: 120,
                                     resolve: { $0 >= 60.0005 && $0 > 60.0005 - 1e-9 ? b : a })
    guard case .segment(let start) = next else { Issue.record("expected a segment"); return }
    #expect(start > 60)
    #expect(start - 60 < 1.0 / 60.0)   // far less than any frame period
    #expect(start - 60 >= PlaybackBoundary.lookupTolerance)
  }

  @Test func playStartsOverOnlyAtTheEnd() {
    #expect(PlaybackBoundary.playStart(currentSeconds: 42, totalDuration: 120) == 42)
    #expect(PlaybackBoundary.playStart(currentSeconds: 0, totalDuration: 120) == 0)
    #expect(PlaybackBoundary.playStart(currentSeconds: 120, totalDuration: 120) == 0)
    #expect(PlaybackBoundary.playStart(currentSeconds: 120 - 1.0 / 30.0, totalDuration: 120) == 0)
    #expect(PlaybackBoundary.playStart(currentSeconds: 119, totalDuration: 120) == 119)
    #expect(PlaybackBoundary.playStart(currentSeconds: 5, totalDuration: 0) == 0)
  }

  /// The sample of one camera that a position in a clip starting at `start` shows.
  private func sample(at seconds: Double, start: Double, frameRate: Double) -> Int {
    PreviewFrameTiming.sampleIndex(at: seconds - start, interval: PreviewFrameTiming.frameInterval(frameRate: frameRate))
  }

  @Test(arguments: [(25.0, 249), (30.0, 299), (36.027, 359), (60.0, 599), (120.0, 1199)])
  func theLastSelectablePositionShowsTheLastSample(frameRate: Double, lastSample: Int) {
    for start in [0.0, 3600, 86_400] {
      let end = start + 10
      let last = PlaybackBoundary.lastSelectable(
        totalDuration: end, lastClipStart: start, cameras: [.init(duration: 10, frameRate: frameRate)]
      )
      #expect(sample(at: last, start: start, frameRate: frameRate) == lastSample)
      #expect(last < end)
      #expect(last >= end - 1.0 / 30.0)          // never earlier than before
      let cut = TrimRules.startAtPlayhead(last, totalDuration: end)
      #expect(TrimRules.validate(start: cut, end: end, totalDuration: end) == .accepted(start: cut, end: end))
      #expect(cut <= last && cut >= end - TrimRules.minimumDuration)
      #expect(PlaybackBoundary.playStart(currentSeconds: last, totalDuration: end) == 0)
    }
  }

  @Test func theCameraWithTheLatestLastSampleDecides() {
    func last(_ cameras: [PlaybackBoundary.CameraEnd]) -> Double {
      PlaybackBoundary.lastSelectable(totalDuration: 10, lastClipStart: 0, cameras: cameras)
    }
    let mixed = last([.init(duration: 10, frameRate: 30), .init(duration: 10, frameRate: 60), .init(duration: 10, frameRate: 25)])
    #expect(sample(at: mixed, start: 0, frameRate: 60) == 599)
    #expect(sample(at: mixed, start: 0, frameRate: 30) == 299)
    #expect(sample(at: mixed, start: 0, frameRate: 25) == 249)
    // A fast camera that ends early changes nothing, and neither does broken metadata.
    let usual = 10 - 1.0 / 30.0
    #expect(last([.init(duration: 9, frameRate: 60), .init(duration: 10, frameRate: 30)]) == usual)
    #expect(last([.init(duration: .nan, frameRate: 60), .init(duration: 0, frameRate: 60)]) == usual)
    #expect(last([.init(duration: 10, frameRate: 100_000)]) == usual)
    #expect(last([]) == usual)
    #expect(PlaybackBoundary.lastSelectable(totalDuration: 0, lastClipStart: 0, cameras: []) == 0)
  }

  @Test func presentationCadenceFollowsSourceRateAndSpeedWithinBounds() {
    #expect(PresentationCadence.preferredFPS(sourceFPS: 30, speed: 1) == 30)
    #expect(PresentationCadence.preferredFPS(sourceFPS: 30, speed: 0.25) == 15)   // floor
    #expect(PresentationCadence.preferredFPS(sourceFPS: 30, speed: 4) == 60)      // ceiling
    #expect(PresentationCadence.preferredFPS(sourceFPS: 36, speed: 1) == 36)
    #expect(PresentationCadence.preferredFPS(sourceFPS: nil, speed: 1) == 30)
    #expect(PresentationCadence.preferredFPS(sourceFPS: .nan, speed: .infinity) == 30)
    #expect(PresentationCadence.preferredFPS(sourceFPS: 60, speed: 1, displayMax: 30) == 30)
  }

  // MARK: app state

  private func makeState(clips: Int = 3, withEvents: Bool = false) -> AppState {
    let state = AppState()
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    state.clipSets = (0..<clips).map { index in
      ClipSet(timestamp: "clip-\(index)", date: base.addingTimeInterval(Double(index) * 60), duration: 60,
              files: [.front: URL(fileURLWithPath: "/tmp/tescam-boundary-\(index)-front.mp4")])
    }
    state.minDate = base
    state.maxDate = base.addingTimeInterval(Double(clips) * 60)
    state.rebuildTimelineForTesting()
    if withEvents {
      state.eventSummaries = (0..<clips).map { index in
        TescamEventSummary(id: "e\(index)", clipIndex: index, timestamp: base.addingTimeInterval(Double(index) * 60),
                           folderURL: nil, thumbnailURL: nil, city: "City\(index)", street: "Street", reason: "drive",
                           camera: Camera.front.rawValue, coordinate: nil)
      }
    }
    return state
  }

  @Test func naturalCompletionOfAClipLandsOnTheNextClipsFirstFrame() {
    let state = makeState()
    state.stepPlayback(by: 59)           // inside clip 0
    state.playback.pause()
    state.playback.onFinished?()         // clip 0 ran out
    defer { state.playback.pause() }
    #expect(state.currentIndex == 1)
    #expect(state.currentSeconds == 60)  // exact start, nothing skipped
    #expect(state.playback.isPlaying)
    #expect(state.playback.snapshot().itemSeconds < 0.05)
  }

  @Test func playAfterNaturalCompletionRestartsFromTheBeginning() {
    let state = makeState()
    state.stepPlayback(by: 179)          // clip 2
    state.playback.onFinished?()         // the last clip ran out
    #expect(!state.playback.isPlaying)
    #expect(state.currentSeconds == state.totalDuration)
    state.togglePlay()
    defer { state.playback.pause() }
    #expect(state.playback.isPlaying)
    #expect(state.currentIndex == 0)
    #expect(state.currentSeconds == 0)
    #expect(state.playback.snapshot().itemSeconds < 0.05)
  }

  @Test func stepsAndDragsToTheEndReachTheLastSampleOfAFastCamera() {
    let state = makeState()
    state.clipSets = state.clipSets.map { set in
      var set = set
      set.files[.back] = URL(fileURLWithPath: "/tmp/tescam-boundary-back.mp4")
      set.cameraFrameRates = [.front: 60, .back: 30]
      return set
    }
    state.rebuildTimelineForTesting()
    let end: [@MainActor (AppState) -> Void] = [
      { $0.stepPlayback(by: 1000) },
      { $0.beginSeek(); $0.liveSeek(to: 180); $0.endSeek() },
    ]
    for seek in end {
      state.stepPlayback(by: -90)
      seek(state)
      let shown = state.playback.snapshot().itemSeconds
      #expect(state.currentIndex == 2)
      #expect(sample(at: shown, start: 0, frameRate: 60) == 3599)
      #expect(sample(at: shown, start: 0, frameRate: 30) == 1799)
      #expect(state.setTrimStartAtPlayhead())
      #expect(state.trimEditMessage == nil)
      #expect(abs(state.trimStartSeconds - (180 - TrimRules.minimumDuration)) < 1e-6 && state.trimEndSeconds == 180)
      state.setFullRange()
    }
    state.togglePlay()
    defer { state.playback.pause() }
    #expect(state.currentSeconds == 0)   // Play at the last picture still starts over
  }

  @Test func playMidRecordingContinuesFromTheCurrentPosition() {
    let state = makeState()
    state.stepPlayback(by: 90)
    state.playback.pause()
    state.togglePlay()
    defer { state.playback.pause() }
    #expect(state.playback.isPlaying)
    #expect(state.currentIndex == 1)
    #expect(abs(state.currentSeconds - 90) < 0.05)
  }

  @Test func steppingIntoAnotherClipKeepsPlayingAndStaysPausedWhenPaused() {
    for playing in [true, false] {
      let state = makeState(withEvents: true)
      defer { state.playback.pause() }
      state.stepPlayback(by: 58)
      if playing { state.togglePlay() }
      state.stepPlayback(by: 5)          // into clip 1
      #expect(state.currentIndex == 1)
      #expect(state.playback.isPlaying == playing)
      state.jumpToEvent(state.eventSummaries[2])
      #expect(state.currentIndex == 2)
      #expect(state.playback.isPlaying == playing)
      state.restart()
      #expect(state.currentIndex == 0)
      #expect(state.playback.isPlaying == playing)
    }
  }

  @Test func everySeekShowsItsTimeOnce() {
    let state = makeState(withEvents: true)
    var shown: [Double] = []
    let watch = state.playbackUI.$currentSeconds.dropFirst().sink { shown.append($0) }
    defer {
      watch.cancel()
      state.playback.pause()
    }
    state.stepPlayback(by: 10)                   // opens clip 0
    state.stepPlayback(by: 5)                    // inside the loaded clip
    state.stepPlayback(by: 60)                   // into clip 1
    state.jumpToEvent(state.eventSummaries[2])
    state.restart()
    #expect(shown == [10, 15, 75, 120, 0])

    shown = []
    state.beginSeek()
    state.liveSeek(to: 65)
    state.liveSeek(to: 66)
    state.endSeek()
    #expect(shown == [65, 66, 66])

    shown = []
    state.playback.onFinished?()                 // clip 1 ran out
    #expect(shown == [120])
    #expect(state.currentEvent?.id == "e2")
    state.playback.onTimeUpdate?(5)              // the player is heard again
    #expect(shown == [120, 125])

    shown = []
    state.loadDemoTimeline()
    #expect(shown == [0])
  }

  @Test func anotherClipOfTheSameRecordingKeepsWhatWasDecoded() {
    let state = makeState()
    state.stepPlayback(by: 10)
    let first = state.playback.snapshot()
    state.stepPlayback(by: 60)           // clip 1
    let second = state.playback.snapshot()
    #expect(second.files != first.files)
    #expect(second.loadEpoch == first.loadEpoch)
    #expect(second.seekGeneration != first.seekGeneration)
  }

  @Test func theNextClipIsAnnouncedOnlyWhilePlaybackIsAboutToReachIt() {
    let state = makeState()
    state.stepPlayback(by: 59)
    #expect(state.playback.snapshot().upcomingFiles.isEmpty)   // paused
    state.togglePlay()
    #expect(state.playback.snapshot().upcomingFiles == state.clipSets[1].files)
    state.stepPlayback(by: -30)
    #expect(state.playback.snapshot().upcomingFiles.isEmpty)   // the end is far away
    state.stepPlayback(by: 150)
    #expect(state.currentIndex == 2)
    #expect(state.playback.snapshot().upcomingFiles.isEmpty)   // nothing follows the last clip
    state.playback.pause()
  }

  @Test func playbackTicksAndSeeksDoNotInvalidateTheWholeUI() {
    let state = makeState()
    var changes = 0
    let sink = state.objectWillChange.sink { changes += 1 }
    defer { sink.cancel() }
    state.playback.seek(to: 10)
    for step in 0..<120 { state.playback.onTimeUpdate?(Double(step) * 0.05) }
    #expect(changes == 0)
    state.togglePlay()
    defer { state.playback.pause() }
    #expect(changes > 0)                 // play/pause still reaches the UI
  }

  @Test func aPlaybackTickRebuildsNoEventOrSelectionCollection() {
    let state = makeState(withEvents: true)
    _ = state.filteredEventSummaries
    _ = state.selectionSummary
    state.jumpToNextEvent(direction: 1)
    state.stepPlayback(by: 1)
    let settled = state.derivedWorkCounters
    #expect(settled.eventFilters == 1)
    #expect(settled.selectionSummaries >= 1)

    for step in 0..<600 {
      state.playback.onTimeUpdate?(Double(step % 50) * 0.1)
      _ = state.filteredEventSummaries
      _ = state.selectionSummary
      _ = state.partialSelectedSetCount
    }
    let after = state.derivedWorkCounters
    #expect(after.eventFilters == settled.eventFilters)
    #expect(after.selectionSummaries == settled.selectionSummaries)
    #expect(after.eventOffsetBuilds == settled.eventOffsetBuilds)
  }

  @Test func derivedCollectionsRecomputeWhenTheirInputsChange() {
    let state = makeState(withEvents: true)
    _ = state.filteredEventSummaries
    let first = state.derivedWorkCounters
    state.eventSortMode = .newestFirst
    #expect(state.filteredEventSummaries.map(\.id) == ["e2", "e1", "e0"])
    #expect(state.derivedWorkCounters.eventFilters == first.eventFilters + 1)
    state.eventSearchText = "city1"
    #expect(state.filteredEventSummaries.map(\.id) == ["e1"])
    #expect(state.derivedWorkCounters.eventFilters == first.eventFilters + 2)

    // The back camera is missing from the second of the three clips.
    state.camerasDetected = [.front, .back]
    state.selectedExportCameras = [.front, .back]
    state.clipSets = state.clipSets.enumerated().map { index, set in
      var set = set
      if index != 1 { set.files[.back] = URL(fileURLWithPath: "/tmp/tescam-boundary-\(index)-back.mp4") }
      return set
    }
    state.rebuildTimelineForTesting()
    #expect(state.selectionSummary.partialSetCount == 1)
    #expect(state.selectionSummary.hiddenCameraCount == 0)
    let selections = state.derivedWorkCounters.selectionSummaries
    state.toggleExportCamera(.back, isEnabled: false)
    #expect(state.selectionSummary.partialSetCount == 0)
    #expect(state.selectionSummary.hiddenCameraCount == 1)
    #expect(state.derivedWorkCounters.selectionSummaries == selections + 1)
    #expect(state.applyTrimStartInput("00:01:30"))
    // Derived values are lazy: the recompute happens on the next read.
    #expect(state.selectionSummary.selectedSpanCount == 2)
    #expect(state.derivedWorkCounters.selectionSummaries == selections + 2)
  }

  @Test func currentEventStillFollowsThePlayheadAndPublishesOnlyWhenItChanges() {
    let state = makeState(withEvents: true)
    var published: [String?] = []
    let sink = state.$currentEvent.dropFirst().sink { published.append($0?.id) }
    defer { sink.cancel() }
    // The second event is at 60 s and counts as reached half a second before.
    for step in 0..<100 { state.playback.onTimeUpdate?(10 + Double(step) * 0.1) }
    state.playback.onTimeUpdate?(0)
    state.playback.onTimeUpdate?(59.4)
    #expect(state.currentEvent?.id == "e0")
    #expect(published == ["e0"])         // same event: no republish
    for seconds in [59.5, 59.5, 59.9] { state.playback.onTimeUpdate?(seconds) }
    #expect(state.currentEvent?.id == "e1")
    #expect(published == ["e0", "e1"])
    state.stepPlayback(by: 5)            // into the second clip
    #expect(state.currentIndex == 1)
    for seconds in [5.0, 5.0, 20] { state.playback.onTimeUpdate?(seconds) }
    #expect(state.currentEvent?.id == "e1")
    #expect(published == ["e0", "e1"])
    state.stepPlayback(by: -20.6)        // back to 59.4 s
    for seconds in [59.4, 59.4, 30] { state.playback.onTimeUpdate?(seconds) }
    #expect(state.currentIndex == 0)
    #expect(state.currentEvent?.id == "e0")
    #expect(published == ["e0", "e1", "e0"])
  }
}
