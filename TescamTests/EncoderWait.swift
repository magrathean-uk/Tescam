import AVFoundation
import Foundation
@testable import Tescam

/// The waits of the helpers that write test movies. The time limit of an export starts
/// only after its movies are made, so an encoder that failed or got stuck here would hold
/// up the whole run. These waits end with a reason instead.
nonisolated enum EncoderWait {
  enum Problem: Error, Equatable {
    /// The writer stopped, with its error as text.
    case failed(String)
    /// Nothing happened for the whole limit.
    case stuck(String)
  }

  /// Much longer than a healthy encoder takes, also on a busy virtual Mac.
  static let limit: Duration = .seconds(60)

  /// Returns when `isDone`. Throws the `failure` of the writer as soon as there is one,
  /// `stuck` after `limit`, and at once when the test is cancelled.
  static func wait(
    for what: String, limit: Duration = limit, failure: () -> Problem?, until isDone: () -> Bool
  ) async throws {
    // Not a date: the clock of the computer can be set while the tests run.
    let deadline = ContinuousClock.now + limit
    while true {
      try Task.checkCancellation()
      if let failure = failure() { throw failure }
      if isDone() { return }
      guard ContinuousClock.now < deadline else { throw Problem.stuck("\(what) took longer than \(limit)") }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  /// Wait for the completion handler, with the same deadline even if it never runs.
  static func finish(
    limit: Duration = limit,
    start: (@escaping @Sendable () -> Void) -> Void,
    failure: () -> Problem?
  ) async throws {
    try Task.checkCancellation()
    let finished = LockedBox(false)
    start { finished.update { $0 = true } }
    try await wait(for: "Finishing the movie", limit: limit, failure: failure, until: { finished.value })
  }
}

nonisolated extension AVAssetWriter {
  private var failure: EncoderWait.Problem? {
    guard status == .failed || status == .cancelled else { return nil }
    return .failed(error.map { "\($0)" } ?? "The writer was cancelled.")
  }

  private func check(_ isRight: Bool, _ what: String) throws {
    guard !isRight else { return }
    throw failure ?? .failed("\(what): \(error.map { "\($0)" } ?? "no reason given")")
  }

  /// Starts writing at zero, or throws why that is impossible.
  func startTestMovie() throws {
    try check(startWriting(), "The writer did not start")
    startSession(atSourceTime: .zero)
  }

  /// Appends one picture as soon as `input` takes it. `append` says whether it was taken.
  func appendTestPicture(to input: AVAssetWriterInput, _ append: () throws -> Bool) async throws {
    try await EncoderWait.wait(for: "The encoder", failure: { failure }, until: { input.isReadyForMoreMediaData })
    try check(try append(), "The writer did not take a picture")
  }

  /// Finishes the file, or throws why it is not whole.
  func finishTestMovie() async throws {
    try await EncoderWait.finish(start: { finishWriting(completionHandler: $0) }, failure: { failure })
    try check(status == .completed, "The movie was not finished")
  }
}
