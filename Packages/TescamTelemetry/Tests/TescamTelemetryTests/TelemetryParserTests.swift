import Foundation
import Testing
import TescamTelemetry

struct TelemetryParserTests {
  /// The car writes 36.027 pictures per second.
  private let nominalMs = 1000 / 36.027

  /// Two frames of 100 ms, then 50 ms each.
  @Test(arguments: [UInt8(0), UInt8(1)])
  func timesFollowTheDurationTable(mdhdVersion: UInt8) throws {
    let clip = Clip.timed(
      timescale: 10_000,
      mdhdVersion: mdhdVersion,
      durations: [(2, 1_000), (4, 500)],
      units: (1...6).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    )

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2, 3, 4, 5, 6])
    #expect(frames.map(\.timestampMs) == [0, 100, 200, 250, 300, 350])
    #expect(frames.allSatisfy { !$0.isTimeEstimated })
  }

  @Test func framesBeyondTheDurationTableAreEstimates() throws {
    let clip = Clip.timed(
      durations: [(1, 1_000)],
      units: (1...3).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    )

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.timestampMs) == [0, 100, 100 + nominalMs])
    #expect(frames.map(\.isTimeEstimated) == [false, true, true])
  }

  /// The table claims three entries but its box holds one. What follows the box is not a duration.
  @Test func theDurationTableEndsWithItsBox() throws {
    let clip = Clip.timed(
      durations: [(1, 1_000)],
      claimedEntries: 3,
      units: (1...3).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    )

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.timestampMs) == [0, 100, 100 + nominalMs])
    #expect(frames.map(\.isTimeEstimated) == [false, true, true])
  }

  /// A file in fragments has an empty table and several media data boxes.
  @Test func everyFragmentIsReadAndItsTimesAreEstimates() throws {
    func units(_ sequences: ClosedRange<UInt8>) -> [Data] {
      sequences.flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    }
    let clip = Clip.timed(durations: [], units: units(1...2)) + Clip.mediaData(units(3...4))

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2, 3, 4])
    #expect(abs(frames[3].timestampMs - 3 * nominalMs) < 0.001)
    #expect(frames.allSatisfy { $0.isTimeEstimated })
  }

  /// The clip of a power loss: 40 seconds in, the time must be 40 seconds and not 48.
  @Test func aClipWithoutAnIndexIsSpacedAtTheRateOfTheCar() throws {
    let units = (0..<1_442).flatMap { _ in [Clip.telemetry(sequence: 1), Clip.picture()] }

    let last = try #require(TelemetryParser.parseTimeline(data: Clip.mediaData(units)).frames.last)

    #expect(abs(last.timestampMs - 40_000) < 50)
    #expect(last.isTimeEstimated)
  }

  @Test func anH265ClipIsRefusedInsteadOfLookingEmpty() {
    let clip = Clip.timed(entry: "hvc1", durations: [(1, 1_000)], units: [Clip.telemetry(sequence: 1), Clip.picture()])

    #expect(throws: TelemetryParserError.unsupportedVideoFormat) {
      try TelemetryParser.parseTimeline(data: clip)
    }
  }

  @Test func unknownNumbersStayUnknown() throws {
    let units = [
      Clip.telemetry([1 << 3, 2, 2 << 3, 4, 10 << 3, 9]), Clip.picture(),
      // Gear in an encoding that is not a number: skipped, not read as one.
      Clip.telemetry([(2 << 3) | 2, 1, 3, 3 << 3, 7]), Clip.picture(),
    ]

    let timeline = try TelemetryParser.parseTimeline(data: Clip.timed(durations: [(2, 1_000)], units: units))

    #expect(timeline.frames.map(\.sei.gearState) == [.unknown(4), .park])
    #expect(timeline.frames.map(\.sei.autopilotState) == [.unknown(9), .none])
    #expect(timeline.frames.map(\.sei.frameSeqNo) == [0, 7])
    #expect(timeline.unknownVersion == 2)
  }

  @Test(arguments: [UInt8(0), UInt8(1)])
  func aZeroTimeScaleGivesEstimatedTimes(mdhdVersion: UInt8) throws {
    let clip = Clip.timed(
      timescale: 0,
      mdhdVersion: mdhdVersion,
      durations: [(5, 1_000)],
      units: (1...5).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    )

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2, 3, 4, 5])
    #expect(frames.map(\.timestampMs) == (0..<5).map { Double($0) * nominalMs })
    #expect(frames.allSatisfy { $0.isTimeEstimated })
  }

  /// A picture may be large and may hold bytes that look like telemetry. A telemetry unit may not be large.
  @Test(arguments: [true, false])
  func onlySmallTelemetryUnitsAreRead(hasIndex: Bool) throws {
    var lookalike = Clip.telemetry(sequence: 99)
    lookalike[0] = 0x41
    let units = [
      Clip.telemetry(sequence: 1), Clip.picture(size: 300_000),
      Clip.telemetry(sequence: 2, padding: 64 * 1024), Clip.picture(),
      lookalike,
      Clip.telemetry(sequence: 3), Clip.picture(),
    ]
    let clip = hasIndex ? Clip.timed(durations: [(4, 1_000)], units: units) : Clip.mediaData(units)

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 3])
    #expect(frames.map(\.timestampMs) == (hasIndex ? [0, 300] : [0, nominalMs]))
    #expect(frames.allSatisfy { $0.isTimeEstimated == !hasIndex })
  }

  /// A damaged length ends the reading. What was found before it stays, and the timeline says that it stopped.
  @Test(arguments: [true, false])
  func aClipDamagedHalfwaySaysThatItStopped(hasIndex: Bool) throws {
    func clip(after good: ClosedRange<UInt8>, trailer: Data) -> Data {
      let media = good.reduce(into: Data()) { $0 += Clip.unit(Clip.telemetry(sequence: $1)) + Clip.unit(Clip.picture()) } + trailer
      let box = Clip.boxedMediaData(media)
      return hasIndex ? Clip.timed(durations: [(4, 1_000)], units: []) + box : box
    }

    let whole = try TelemetryParser.parseTimeline(data: clip(after: 1...4, trailer: Data()))
    #expect(whole.frames.count == 4 && whole.isComplete)

    let damaged = try TelemetryParser.parseTimeline(data: clip(after: 1...2, trailer: Clip.unitHeader(length: 1 << 30)))
    #expect(damaged.frames.map(\.sei.frameSeqNo) == [1, 2])
    #expect(!damaged.isComplete)

    // Zeros after the last picture of the table are padding. Without a table nobody can tell.
    let padded = try TelemetryParser.parseTimeline(data: clip(after: 1...4, trailer: Data(count: 64)))
    #expect(padded.frames.count == 4)
    #expect(padded.isComplete == hasIndex)
  }

  /// 200,000 readings are more than an hour and a half; more would only fill the memory.
  @Test(arguments: [true, false])
  func aClipWithTooManyReadingsIsRefused(hasIndex: Bool) throws {
    let pair = [Clip.telemetry(sequence: 1), Clip.picture()]
    func clip(readings: Int) -> Data {
      let units = Array(repeating: pair, count: readings).flatMap { $0 }
      return hasIndex ? Clip.timed(durations: [(4, 1_000)], units: units) : Clip.mediaData(units)
    }

    #expect(try TelemetryParser.parseTimeline(data: clip(readings: 200_000)).frames.count == 200_000)
    #expect(throws: (any Error).self) { try TelemetryParser.parseTimeline(data: clip(readings: 200_001)) }
  }

  /// A picture of 6 GB (no such file is written: the gap is a hole) between two readings.
  @Test func aHugeFileIsReadInSmallPieces() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    let hole = 3 << 30
    let before = Clip.unit(Clip.telemetry(sequence: 1)) + Clip.unitHeader(length: hole) + Data([0x41])
    let after = Clip.unitHeader(length: hole) + Data([0x41])
    let end = Clip.unit(Clip.telemetry(sequence: 2)) + Clip.unit(Clip.picture())
    let size = 16 + before.count + after.count + 2 * (hole - 1) + end.count
    #expect(FileManager.default.createFile(atPath: file.path, contents: Clip.longMediaDataHeader(size: size) + before))
    let handle = try FileHandle(forWritingTo: file)
    try handle.seek(toOffset: UInt64(16 + before.count + hole - 1))
    try handle.write(contentsOf: after)
    try handle.seek(toOffset: UInt64(size - end.count))
    try handle.write(contentsOf: end)
    try handle.close()

    #expect(try TelemetryParser.parseTimeline(url: file).frames.map(\.sei.frameSeqNo) == [1, 2])
  }

  @Test func aFileGivesTheSameReadingsAsItsBytes() throws {
    let units = (1...40).flatMap { [Clip.telemetry(sequence: $0, padding: 7_000), Clip.picture(size: 9_000)] }
    let clip = Clip.timed(durations: [(40, 1_000)], units: units)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    try clip.write(to: file)

    let frames = try TelemetryParser.parseTimeline(url: file).frames

    #expect(frames.count == 40)
    #expect(frames == (try TelemetryParser.parseTimeline(data: clip).frames))
  }

  @Test func aParseStopsWhenAsked() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    try Clip.mediaData(Array(repeating: Clip.picture(), count: 100)).write(to: file)
    var asked = 0

    #expect(throws: TelemetryParserError.stopped) {
      try TelemetryParser.parseTimeline(url: file) {
        asked += 1
        return asked == 3
      }
    }
    #expect(asked == 3)
  }

  @Test func aFolderIsNotAClip() {
    #expect(throws: TelemetryParserError.unreadableFile) {
      try TelemetryParser.parseTimeline(url: FileManager.default.temporaryDirectory)
    }
  }

  /// The generated clips give the values they were built from, which fuzz/seedgen.py writes beside them.
  @Test func generatedClipsGiveTheValuesTheyWereBuiltFrom() throws {
    let fuzz = Self.repository.appendingPathComponent("fuzz")
    let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: fuzz.appendingPathComponent("expected/mp4_telemetry.json")))
    let root = try #require(stored as? [String: Any])
    #expect(root["columns"] as? [String] == [
      "t", "est", "version", "gear", "seq", "speed", "accel", "steer", "blinkL", "blinkR", "brake", "ap",
      "lat", "lon", "head", "ax", "ay", "az",
    ])
    let clips = try #require(root["clips"] as? [String: Any])

    #expect(clips.count >= 60)
    for (name, value) in clips {
      let file = try #require(["seeds", "regressions"].map { fuzz.appendingPathComponent("\($0)/mp4_telemetry/\(name)") }
        .first { FileManager.default.fileExists(atPath: $0.path) })
      guard let expected = value as? [[Any]] else {
        #expect(throws: (any Error).self, "\(name)") { try TelemetryParser.parseTimeline(url: file) }
        continue
      }
      let frames = try TelemetryParser.parseTimeline(url: file).frames
      #expect(frames.count == expected.count, "\(name)")
      for (frame, row) in zip(frames, expected) {
        let time = try #require(row.first as? Double)
        #expect(abs(frame.timestampMs - time) < 0.001, "\(name)")
        #expect(Self.bits(frame) == row.dropFirst().compactMap { $0 as? String }, "\(name)")
      }
    }
  }

  private static let repository: URL = {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    return root
  }()

  private static func bits(_ frame: TelemetryFrame) -> [String] {
    let sei = frame.sei
    let values: [UInt64] = [
      frame.isTimeEstimated ? 1 : 0, UInt64(sei.version), sei.gearState.rawValue, sei.frameSeqNo,
      UInt64(sei.vehicleSpeedMps.bitPattern), UInt64(sei.acceleratorPedalPosition.bitPattern),
      UInt64(sei.steeringWheelAngle.bitPattern), sei.blinkerLeft ? 1 : 0, sei.blinkerRight ? 1 : 0,
      sei.brakeApplied ? 1 : 0, sei.autopilotState.rawValue,
      sei.latitudeDeg.bitPattern, sei.longitudeDeg.bitPattern, sei.headingDeg.bitPattern,
      sei.linearAccelX.bitPattern, sei.linearAccelY.bitPattern, sei.linearAccelZ.bitPattern,
    ]
    return values.map { String($0, radix: 16) }
  }

  /// Each of these files used to end the process. An error is as good as a timeline.
  @Test func filesThatStoppedTheParserGiveAnErrorOrATimeline() throws {
    let folder = Self.repository.appendingPathComponent("fuzz/regressions/mp4_telemetry")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)

    #expect(files.count >= 6)
    for file in files {
      let data = try Data(contentsOf: file)
      if let timeline = try? TelemetryParser.parseTimeline(data: data) {
        #expect(timeline.frames.allSatisfy { $0.timestampMs.isFinite }, "\(file.lastPathComponent)")
      }
    }
  }
}

/// Builds small clips with the boxes the parser reads; fuzz/seedgen.py writes the same layout.
private enum Clip {
  static func timed(
    entry: String = "avc1",
    timescale: UInt32 = 10_000,
    mdhdVersion: UInt8 = 0,
    durations: [(count: UInt32, delta: UInt32)],
    claimedEntries: Int? = nil,
    units: [Data]
  ) -> Data {
    let sps = Data([0x67, 0x42, 0xC0, 0x1F, 0xDA, 0x01])
    let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    let avcC = box("avcC", Data([1, 0x42, 0xC0, 0x1F, 0xFF, 0xE1])
      + be(UInt16(sps.count)) + sps + Data([1]) + be(UInt16(pps.count)) + pps)
    let stsd = box("stsd", be(UInt32(0)) + be(UInt32(1)) + box(entry, Data(count: 78) + avcC))
    let table = durations.reduce(into: Data()) { $0 += be($1.count) + be($1.delta) }
    let stts = box("stts", be(UInt32(0)) + be(UInt32(claimedEntries ?? durations.count)) + table)
    let minf = box("minf", box("stbl", stsd + stts))
    let mdia = box("mdia", mdhd(timescale: timescale, version: mdhdVersion) + minf)
    return box("moov", box("trak", mdia)) + mediaData(units)
  }

  static func mediaData(_ units: [Data]) -> Data {
    boxedMediaData(units.reduce(into: Data()) { $0 += unit($1) })
  }

  static func boxedMediaData(_ payload: Data) -> Data { box("mdat", payload) }

  static func unit(_ bytes: Data) -> Data { unitHeader(length: bytes.count) + bytes }

  static func unitHeader(length: Int) -> Data { be(UInt32(length)) }

  /// The header of a media data box with a 64-bit size.
  static func longMediaDataHeader(size: Int) -> Data {
    be(UInt32(1)) + Data("mdat".utf8) + be(UInt64(size))
  }

  /// A telemetry unit with a sequence number and, if wanted, an unknown field of `padding` bytes.
  static func telemetry(sequence: UInt8, padding: Int = 0) -> Data {
    var message = Data([3 << 3, sequence])
    if padding > 0 {
      message += Data([0xA2, 0x01]) + varint(padding) + Data(repeating: 0x55, count: padding)
    }
    return telemetry(Array(message))
  }

  static func telemetry(_ message: [UInt8]) -> Data {
    Data([0x06, 0x05, 0x00, 0x42, 0x69]) + message + Data([0x80])
  }

  static func picture(size: Int = 6) -> Data {
    Data([0x41]) + Data(repeating: 0x9A, count: size - 1)
  }

  /// The creation, modification and duration values differ from the time scale, so a wrong offset shows.
  private static func mdhd(timescale: UInt32, version: UInt8) -> Data {
    let head = Data([version, 0, 0, 0])
    let language = Data([0x55, 0xC4, 0, 0])
    if version == 1 {
      return box("mdhd", head + be(UInt64(0x0000_0007_0000_0007)) + be(UInt64(0x0000_0009_0000_0009))
        + be(timescale) + be(UInt64(77)) + language)
    }
    return box("mdhd", head + be(UInt32(7)) + be(UInt32(9)) + be(timescale) + be(UInt32(77)) + language)
  }

  private static func box(_ type: String, _ payload: Data) -> Data {
    be(UInt32(8 + payload.count)) + Data(type.utf8) + payload
  }

  private static func be<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
  }

  private static func varint(_ value: Int) -> Data {
    var rest = value
    var out = Data()
    while rest >= 0x80 {
      out.append(UInt8(rest & 0x7F) | 0x80)
      rest >>= 7
    }
    out.append(UInt8(rest))
    return out
  }
}
