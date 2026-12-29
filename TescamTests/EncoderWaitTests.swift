import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import Tescam

struct EncoderWaitTests {
  private let failed = EncoderWait.Problem.failed("no encoder")

  @Test func aWriterThatFailedBeforeTheFirstPictureEndsTheWaitWithItsError() async {
    await #expect(throws: failed) {
      try await EncoderWait.wait(for: "The encoder", failure: { failed }, until: { false })
    }
    // Also when the input claims to be ready.
    await #expect(throws: failed) {
      try await EncoderWait.wait(for: "The encoder", failure: { failed }, until: { true })
    }
  }

  @Test func aFailureWhileWaitingEndsTheWait() async {
    var asked = 0
    await #expect(throws: failed) {
      try await EncoderWait.wait(for: "The encoder", failure: { asked += 1; return asked > 5 ? failed : nil }, until: { false })
    }
    #expect(asked == 6)
  }

  @Test(.timeLimit(.minutes(1))) func anInputThatNeverGetsReadyEndsTheWaitAtTheLimit() async {
    let start = ContinuousClock.now
    await #expect(throws: EncoderWait.Problem.stuck("The encoder took longer than 0.05 seconds")) {
      try await EncoderWait.wait(for: "The encoder", limit: .milliseconds(50), failure: { nil }, until: { false })
    }
    #expect(ContinuousClock.now - start >= .milliseconds(50))
  }

  @Test func aLateInputIsWaitedFor() async throws {
    var asked = 0
    try await EncoderWait.wait(for: "The encoder", failure: { nil }, until: { asked += 1; return asked == 20 })
    #expect(asked == 20)
  }

  @Test(.timeLimit(.minutes(1))) func aCancelledTestDoesNotWaitOn() async {
    let waiting = Task { try await EncoderWait.wait(for: "The encoder", failure: { nil }, until: { false }) }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
  }

  @Test func aNormalMovieIsWhole() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("movie.mov")
    try await makeVideo(at: url, duration: 1, size: CGSize(width: 160, height: 120), fill: 90)
    let seconds = try await MovieReader.seconds(of: url)
    #expect(abs(seconds - 1) < 0.01)
  }

  @Test func aMovieThatCannotBeWrittenEndsAtOnce() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let url = root.url.appendingPathComponent("missing", isDirectory: true).appendingPathComponent("movie.mov")
    await #expect(throws: (any Error).self) {
      try await makeVideo(at: url, duration: 1, size: CGSize(width: 160, height: 120), fill: 90)
    }
  }
}
