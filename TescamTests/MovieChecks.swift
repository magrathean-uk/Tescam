import Foundation
@testable import Tescam

/// What the export tests expect of a finished movie, apart from reading it. Every check
/// lists what is wrong, so `MovieCheckTests` can show that a wrong movie is noticed.
enum MovieCheck {
  /// One picture of the movie: its time and the brightness at the centre of each cell.
  typealias Tiles = (time: Double, tiles: [Camera: Int])
  /// What the cells must show at a moment.
  typealias Moment = (time: Double, tiles: [Camera: ClosedRange<Int>])

  static let black = 0...30

  /// A grey picture as an encoder may change it.
  static func grey(_ level: Int) -> ClosedRange<Int> { (level - 25)...(level + 25) }

  // MARK: Pictures at a moment

  /// The front camera has no pictures from 1 s to 2 s, and brighter ones after that.
  static let levelBeforeHole = 120, levelAfterHole = 200, healthyLevel = 120
  static let momentsAroundAHole: [Moment] = [
    (0.5, [.front: grey(levelBeforeHole), .back: grey(healthyLevel)]),
    // The last picture lasts until 1 s and is held for 0.25 s more.
    (1.2, [.front: grey(levelBeforeHole), .back: grey(healthyLevel)]),
    (1.6, [.front: black, .back: grey(healthyLevel)]),
    (2.05, [.front: grey(levelAfterHole), .back: grey(healthyLevel)]),
    (2.9, [.front: grey(levelAfterHole), .back: grey(healthyLevel)])
  ]

  /// Looks at the picture on screen at each moment. No picture there is a fault too.
  static func problems(in frames: [Tiles], at moments: [Moment]) -> [String] {
    var problems: [String] = []
    for moment in moments {
      guard let frame = frames.last(where: { $0.time <= moment.time + 0.001 }), moment.time - frame.time < 0.1 else {
        problems.append("no picture at \(moment.time)")
        continue
      }
      for (camera, wanted) in moment.tiles.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
        let level = frame.tiles[camera] ?? -1
        if !wanted.contains(level) { problems.append("\(camera) shows \(level), not \(wanted), at \(moment.time)") }
      }
    }
    return problems
  }

  // MARK: Timing

  /// How much before its time a reader may take a picture (`ClipPictureReader.next`).
  static let readerSlack = 1.0 / 120.0

  /// Every picture is on screen from its own time in the clip until the next one is due.
  static func timingProblems(_ shown: [(seconds: Double, frame: Int)], sourceRate: Double) -> [String] {
    if shown.isEmpty { return ["no pictures"] }
    let rounding = 0.002
    return shown.compactMap { picture in
      let age = picture.seconds - Double(picture.frame) / sourceRate
      if age >= -readerSlack - rounding, age <= 1 / sourceRate + rounding { return nil }
      return "source frame \(picture.frame) is \(age) s old at \(picture.seconds)"
    }
  }

  // MARK: Camera places

  /// A grey of its own for each camera, none of them near black.
  static func signals(for cameras: [Camera]) -> [Camera: Int] {
    Dictionary(uniqueKeysWithValues: cameras.enumerated().map { ($0.element, 60 + 35 * $0.offset) })
  }

  /// `shown` and `expected` are the brightness of each camera's cell; 0 is a black placeholder.
  static func placeProblems(shown: [Camera: Int], expected: [Camera: Int]) -> [String] {
    expected.sorted { $0.key.rawValue < $1.key.rawValue }.compactMap { camera, level in
      let got = shown[camera] ?? -1
      return got >= 0 && abs(got - level) <= 15 ? nil : "the cell of \(camera) shows \(got), not \(level)"
    }
  }

  // MARK: Range

  /// `range` is what the stream says of itself ("tv" is limited) and `luma` the stored
  /// brightness of patches of the grey `levels`. A player that trusts a full-range file
  /// shows the right colours too, so decoded colours cannot tell the two apart.
  static func rangeProblems(range: String?, luma: [Int], levels: [Int]) -> [String] {
    var problems = range == "tv" ? [] : ["the stream says its range is \(range ?? "unknown")"]
    if luma.count != levels.count { problems.append("\(luma.count) patches, not \(levels.count)") }
    for (stored, level) in zip(luma, levels) {
      let limited = Int((16 + 219 * Double(level) / 255).rounded())
      if abs(stored - limited) > 5 { problems.append("grey \(level) is stored as \(stored), not \(limited)") }
    }
    return problems
  }
}

/// How many frames each path drew, as the export log says.
struct ComposedFrames: Equatable {
  let metal: Int
  let cpu: Int

  init?(log: String) {
    guard let counts = log.firstMatch(of: #/metal_frames=(\d+) cpu_frames=(\d+)/#),
          let metal = Int(counts.1), let cpu = Int(counts.2) else { return nil }
    self.metal = metal
    self.cpu = cpu
  }

  /// The path drew at least one frame, and the other path none.
  func areAll(onCPU: Bool) -> Bool {
    onCPU ? cpu > 0 && metal == 0 : metal > 0 && cpu == 0
  }
}
