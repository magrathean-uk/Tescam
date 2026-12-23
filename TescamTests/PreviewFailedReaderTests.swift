import CoreGraphics
import Foundation
import Metal
import MetalKit
import Testing
@testable import Tescam

/// Stands in for a camera's reader: decodes up to `failsAt`, then reports a failure.
@MainActor
private final class ScriptedDecoder: SequentialDecoding {
  private let texture: MTLTexture
  private var failure: SequentialCameraDecoder.Tail?
  private(set) var currentURL: URL?
  private(set) var repositions: [Double] = []
  var failsAt: Double?

  init(texture: MTLTexture) { self.texture = texture }

  func tail(for url: URL) -> SequentialCameraDecoder.Tail? { url == currentURL ? failure : nil }

  func requestFrame(url: URL, at target: Double, interval: Double, onReady: @escaping () -> Void) -> PreviewFrame? {
    guard url == currentURL, let start = repositions.last else { return nil }
    var time = target
    if let failsAt, target >= failsAt {
      failure = .failed(at: max(failsAt, start))
      guard start < failsAt else { return nil }   // failed before its first sample
      time = failsAt - interval
    }
    return PreviewFrame(texture: texture, sampleTime: time,
                        sampleIndex: PreviewFrameTiming.sampleIndex(at: time, interval: interval), owner: nil)
  }

  // Never more than the end grace behind, so the frame is always recent enough.
  func isUpToDate(at target: Double) -> Bool { false }

  func reposition(url: URL, at seconds: Double, maxSize: CGSize) {
    currentURL = url
    failure = nil
    repositions.append(seconds)
  }

  func tearDown() {
    currentURL = nil
    failure = nil
  }
}

@MainActor
struct PreviewFailedReaderTests {
  // No file is there: the exact path can never supply a picture.
  private let url = URL(fileURLWithPath: "/nonexistent/front.mp4")

  private func makeCache() throws -> (PreviewFrameCache, ScriptedDecoder) {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 4, height: 4, mipmapped: false)
    let decoder = ScriptedDecoder(texture: try #require(device.makeTexture(descriptor: descriptor)))
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), makeSequentialDecoder: { decoder })
    return (cache, decoder)
  }

  private func snapshot(_ seconds: Double, generation: Int = 1, epoch: Int = 1, playing: Bool = true) -> PlaybackSnapshot {
    PlaybackSnapshot(loadEpoch: epoch, seekGeneration: generation, itemSeconds: seconds, isPlaying: playing,
                     files: [.front: url], cameraDurations: [.front: 60], cameraFrameRates: [.front: 30])
  }

  /// Plays from 1 s into a failure at 2 s and returns once the cell has gone black.
  private func playIntoFailure(_ cache: PreviewFrameCache, _ decoder: ScriptedDecoder) {
    decoder.failsAt = 2
    for step in 0...13 { _ = cache.frame(for: .front, snapshot: snapshot(1 + Double(step) * 0.1), onReady: {}) }
  }

  @Test func aFailedReaderHoldsItsLastPictureForTheGraceThenTheCameraIsFailed() throws {
    let (cache, decoder) = try makeCache()
    decoder.failsAt = 2
    _ = cache.frame(for: .front, snapshot: snapshot(1), onReady: {})
    for seconds in [1.5, 1.9, 2.0, 2.1, 2.2] {
      #expect(cache.frame(for: .front, snapshot: snapshot(seconds), onReady: {}) != nil, "at \(seconds)")
      #expect(cache.previewState(for: .front, snapshot: snapshot(seconds)) == .live, "at \(seconds)")
    }
    for seconds in [2.0 + CameraPreviewState.normalEndGrace, 2.3, 3, 10, 50] {
      #expect(cache.frame(for: .front, snapshot: snapshot(seconds), onReady: {}) == nil, "at \(seconds)")
      #expect(cache.previewState(for: .front, snapshot: snapshot(seconds)) == .failed, "at \(seconds)")
    }
    // The reader is not started again without a seek.
    #expect(decoder.repositions == [1])
  }

  @Test func aSeekPastTheDamageTriesAgain() throws {
    let (cache, decoder) = try makeCache()
    playIntoFailure(cache, decoder)
    #expect(cache.previewState(for: .front, snapshot: snapshot(2.3)) == .failed)

    // Less than a second ahead: must not count as playback simply moving on.
    decoder.failsAt = nil
    _ = cache.frame(for: .front, snapshot: snapshot(2.8, generation: 2), onReady: {})
    #expect(decoder.repositions == [1, 2.8])
    #expect(cache.frame(for: .front, snapshot: snapshot(2.9, generation: 2), onReady: {}) != nil)
    #expect(cache.previewState(for: .front, snapshot: snapshot(2.9, generation: 2)) == .live)
  }

  @Test func aSeekInsideTheGraceAlsoStartsTheReaderAfresh() throws {
    let (cache, decoder) = try makeCache()
    decoder.failsAt = 2
    for seconds in [1, 1.5, 2.0, 2.1] { _ = cache.frame(for: .front, snapshot: snapshot(seconds), onReady: {}) }
    decoder.failsAt = nil
    _ = cache.frame(for: .front, snapshot: snapshot(2.6, generation: 2), onReady: {})
    #expect(decoder.repositions == [1, 2.6])
    #expect(cache.frame(for: .front, snapshot: snapshot(2.7, generation: 2), onReady: {}) != nil)
  }

  @Test func aReaderThatFailsAgainAfterASeekIsTriedOnceNotOnEveryDraw() throws {
    let (cache, decoder) = try makeCache()
    playIntoFailure(cache, decoder)
    for step in 0..<30 {
      _ = cache.frame(for: .front, snapshot: snapshot(5 + Double(step) / 30, generation: 2), onReady: {})
    }
    #expect(decoder.repositions == [1, 5])
    #expect(cache.frame(for: .front, snapshot: snapshot(6, generation: 2), onReady: {}) == nil)
    #expect(cache.previewState(for: .front, snapshot: snapshot(6, generation: 2)) == .failed)
  }

  @Test func pausingAndResumingTriesAgainWithoutASeek() throws {
    let (cache, decoder) = try makeCache()
    playIntoFailure(cache, decoder)
    #expect(cache.previewState(for: .front, snapshot: snapshot(2.3)) == .failed)

    decoder.failsAt = nil
    _ = cache.frame(for: .front, snapshot: snapshot(2.3, playing: false), onReady: {})
    _ = cache.frame(for: .front, snapshot: snapshot(2.4), onReady: {})
    #expect(decoder.repositions == [1, 2.4])
    // Well past the grace of the old failure.
    for seconds in [2.5, 2.9, 3.3] {
      #expect(cache.frame(for: .front, snapshot: snapshot(seconds), onReady: {}) != nil, "at \(seconds)")
      #expect(cache.previewState(for: .front, snapshot: snapshot(seconds)) == .live, "at \(seconds)")
    }
  }

  @Test func otherFootageClearsTheFailure() throws {
    let (cache, decoder) = try makeCache()
    playIntoFailure(cache, decoder)
    decoder.failsAt = nil
    _ = cache.frame(for: .front, snapshot: snapshot(3, generation: 2, epoch: 2), onReady: {})
    #expect(cache.frame(for: .front, snapshot: snapshot(3.1, generation: 2, epoch: 2), onReady: {}) != nil)
    #expect(cache.previewState(for: .front, snapshot: snapshot(3.1, generation: 2, epoch: 2)) == .live)
  }

  // MARK: single-camera view

  @Test func anExpandedCameraThatIsNotInTheListIsNeverReplacedByAnother() throws {
    let renderer = try #require(MetalRenderer(mtkView: MTKView()))
    let size = CGSize(width: 1280, height: 960)
    renderer.previewLayoutMode = .focus
    renderer.cameraOrder = Camera.hw4SixCamOrder

    renderer.focusedCamera = .left_repeater
    #expect(renderer.previewViewports(in: size).map { $0.0 } == [.left_repeater])
    renderer.focusedCamera = .back
    #expect(renderer.previewViewports(in: size).map { $0.0 } == [.back])
    renderer.focusedCamera = nil
    #expect(renderer.previewViewports(in: size).map { $0.0 } == [.front])
  }
}
