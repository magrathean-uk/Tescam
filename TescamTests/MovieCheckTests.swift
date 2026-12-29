import Foundation
import Testing
@testable import Tescam

/// The checks of `MovieChecks.swift` accept a right movie and notice a wrong one.
struct MovieCheckTests {
  // MARK: Render path

  private func frames(metal: Int, cpu: Int) throws -> ComposedFrames {
    var stats = ExportRenderStats()
    stats.metalFrames = metal
    stats.cpuFrames = cpu
    return try #require(ComposedFrames(log: "first line\n" + stats.summary + "last line\n"))
  }

  @Test func onlyFramesOfTheIntendedPathProveIt() throws {
    #expect(try frames(metal: 30, cpu: 0).areAll(onCPU: false))
    #expect(try frames(metal: 0, cpu: 30).areAll(onCPU: true))
    // The processor stood in for the graphics, for all or for one of the frames.
    #expect(try !frames(metal: 0, cpu: 30).areAll(onCPU: false))
    #expect(try !frames(metal: 29, cpu: 1).areAll(onCPU: false))
    #expect(try !frames(metal: 1, cpu: 29).areAll(onCPU: true))
    // Nothing was drawn at all.
    #expect(try !frames(metal: 0, cpu: 0).areAll(onCPU: false))
    #expect(try !frames(metal: 0, cpu: 0).areAll(onCPU: true))
    #expect(ComposedFrames(log: "no counts") == nil)
  }

  // MARK: Pictures at a moment

  /// Three seconds of a movie whose front camera shows `front` at each time.
  private func movie(seconds: Double = 3, back: Int = 120, front: (Double) -> Int) -> [MovieCheck.Tiles] {
    (0..<Int(seconds * 36)).map { index in
      let time = Double(index) / 36
      return (time, [.front: front(time), .back: back])
    }
  }

  private func holeProblems(_ frames: [MovieCheck.Tiles]) -> [String] {
    MovieCheck.problems(in: frames, at: MovieCheck.momentsAroundAHole)
  }

  @Test func aFrozenOrWronglyBlackCameraIsNoticed() {
    #expect(holeProblems(movie { $0 < 1.25 ? 120 : $0 < 2 ? 0 : 200 }) == [])

    let frozen = holeProblems(movie { $0 < 2 ? 120 : 200 })
    #expect(frozen.count == 1 && frozen.first?.hasSuffix("at 1.6") == true)
    let noGrace = holeProblems(movie { $0 < 1 ? 120 : $0 < 2 ? 0 : 200 })
    #expect(noGrace.count == 1 && noGrace.first?.hasSuffix("at 1.2") == true)
    #expect(!holeProblems(movie { $0 < 1.25 ? 120 : 0 }).isEmpty, "no picture after the hole")
    #expect(!holeProblems(movie { $0 < 1.25 ? 120 : $0 < 2 ? 0 : 120 }).isEmpty, "the old picture after the hole")
    #expect(holeProblems(movie(back: 0) { $0 < 1.25 ? 120 : $0 < 2 ? 0 : 200 }).count == 5, "the other camera is black")
  }

  @Test func missingPicturesAreNoticed() {
    #expect(holeProblems([]).count == MovieCheck.momentsAroundAHole.count)
    let short = holeProblems(movie(seconds: 1.8) { $0 < 1.25 ? 120 : 0 })
    #expect(short == ["no picture at 2.05", "no picture at 2.9"])
  }

  // MARK: Timing

  /// The camera with 24 frames per second in a movie with 30.
  private func timing(_ frame: (Int) -> Int) -> [String] {
    MovieCheck.timingProblems((0..<60).map { (Double($0) / 30, frame($0)) }, sourceRate: 24)
  }

  @Test func aCameraThatRunsBehindOrAheadIsNoticed() {
    #expect(timing { $0 * 24 / 30 } == [])
    // As the reader does it, which takes a picture up to 1/120 s early.
    #expect(timing { Int((Double($0) * 0.8 + 0.2 + 1e-6).rounded(.down)) } == [])

    // These show every source frame, in order, in as many pictures.
    #expect(!timing { max(0, $0 - 12) }.isEmpty, "all repeats at the start")
    #expect(!timing { min(47, $0) }.isEmpty, "all repeats at the end")
    // These drift slowly, or are late by one picture all the time.
    #expect(!timing { Int(Double($0) * 0.8 * 0.95) }.isEmpty)
    #expect(!timing { min(47, Int(Double($0) * 0.8 * 1.05)) }.isEmpty)
    #expect(!timing { max(0, $0 * 24 / 30 - 1) }.isEmpty)
    #expect(!MovieCheck.timingProblems([], sourceRate: 24).isEmpty)
  }

  // MARK: Camera places

  @Test(arguments: [[Camera.left, .right], [.left_repeater, .right_repeater]])
  func anyTwoSwappedCamerasAreNoticed(sides: [Camera]) {
    let order: [Camera] = [.front, .back] + sides + [.left_pillar, .right_pillar]
    let expected = MovieCheck.signals(for: order)
    #expect(MovieCheck.placeProblems(shown: expected, expected: expected) == [])
    for (index, first) in order.enumerated() {
      for second in order[(index + 1)...] {
        var shown = expected
        shown.swapAt(first, second)
        #expect(MovieCheck.placeProblems(shown: shown, expected: expected).count == 2, "\(first) and \(second)")
      }
      // A camera without a recording is black, and no other one is.
      var missing = expected
      missing[first] = 0
      #expect(MovieCheck.placeProblems(shown: missing, expected: missing) == [])
      #expect(MovieCheck.placeProblems(shown: missing, expected: expected).count == 1)
      #expect(MovieCheck.placeProblems(shown: expected, expected: missing).count == 1)
    }
    #expect(MovieCheck.placeProblems(shown: [:], expected: expected).count == 6)
  }
}

private extension Dictionary where Key == Camera, Value == Int {
  mutating func swapAt(_ first: Camera, _ second: Camera) {
    (self[first], self[second]) = (self[second], self[first])
  }
}
