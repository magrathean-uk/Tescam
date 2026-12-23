import Foundation
import Testing
import TescamTelemetry

struct TelemetryParserTests {
  /// Two frames of 100 ms, then 50 ms each. The last frame has no entry left and takes the nominal length.
  @Test(arguments: [UInt8(0), UInt8(1)])
  func timesFollowTheDurationTable(mdhdVersion: UInt8) throws {
    let clip = Clip.timed(
      timescale: 10_000,
      mdhdVersion: mdhdVersion,
      durations: [(2, 1_000), (3, 500)],
      units: (1...6).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    )

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2, 3, 4, 5, 6])
    #expect(frames.map(\.timestampMs) == [0, 100, 200, 250, 300, 350])
    #expect(frames.allSatisfy { !$0.isTimeEstimated })
  }

  @Test func framesBeyondTheDurationTableTakeTheNominalLength() throws {
    let clip = Clip.timed(
      durations: [(1, 1_000)],
      units: (1...3).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    )

    let times = try TelemetryParser.parseTimeline(data: clip).frames.map(\.timestampMs)

    #expect(times == [0, 100, 100 + 33.333])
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
    #expect(frames.map(\.timestampMs) == (0..<5).map { Double($0) * 33.333 })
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
    #expect(frames.map(\.timestampMs) == (hasIndex ? [0, 300] : [0, 33.333]))
    #expect(frames.allSatisfy { $0.isTimeEstimated == !hasIndex })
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

  /// Each of these files used to end the process. An error is as good as a timeline.
  @Test func filesThatStoppedTheParserGiveAnErrorOrATimeline() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let folder = root.appendingPathComponent("fuzz/regressions/mp4_telemetry")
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
    timescale: UInt32 = 10_000,
    mdhdVersion: UInt8 = 0,
    durations: [(count: UInt32, delta: UInt32)],
    units: [Data]
  ) -> Data {
    let sps = Data([0x67, 0x42, 0xC0, 0x1F, 0xDA, 0x01])
    let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    let avcC = box("avcC", Data([1, 0x42, 0xC0, 0x1F, 0xFF, 0xE1])
      + be(UInt16(sps.count)) + sps + Data([1]) + be(UInt16(pps.count)) + pps)
    let stsd = box("stsd", be(UInt32(0)) + be(UInt32(1)) + box("avc1", Data(count: 78) + avcC))
    let table = durations.reduce(into: Data()) { $0 += be($1.count) + be($1.delta) }
    let stts = box("stts", be(UInt32(0)) + be(UInt32(durations.count)) + table)
    let minf = box("minf", box("stbl", stsd + stts))
    let mdia = box("mdia", mdhd(timescale: timescale, version: mdhdVersion) + minf)
    return box("moov", box("trak", mdia)) + mediaData(units)
  }

  static func mediaData(_ units: [Data]) -> Data {
    box("mdat", units.reduce(into: Data()) { $0 += be(UInt32($1.count)) + $1 })
  }

  /// A telemetry unit with a sequence number and, if wanted, an unknown field of `padding` bytes.
  static func telemetry(sequence: UInt8, padding: Int = 0) -> Data {
    var message = Data([3 << 3, sequence])
    if padding > 0 {
      message += Data([0xA2, 0x01]) + varint(padding) + Data(repeating: 0x55, count: padding)
    }
    return Data([0x06, 0x05, 0x00, 0x42, 0x69]) + message + Data([0x80])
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
