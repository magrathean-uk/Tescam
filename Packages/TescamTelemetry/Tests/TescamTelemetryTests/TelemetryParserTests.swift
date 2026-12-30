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

  /// One telemetry unit for picture 0 and one for picture 37, as in the clip of a power loss with a gap.
  /// Several slices of one picture take no more time than one.
  @Test(arguments: [1, 3])
  func picturesWithoutReadingsKeepTheirTimeWithoutAnIndex(slices: Int) throws {
    let units = (0..<40).flatMap { index in
      ([0: [Clip.telemetry(sequence: 1)], 37: [Clip.telemetry(sequence: 2)]][index] ?? [])
        + [Clip.picture()] + Array(repeating: Clip.picture(first: false), count: slices - 1)
    }

    // Without a movie box, and with one whose time scale is unusable.
    for clip in [Clip.mediaData(units), Clip.timed(timescale: 0, durations: [(40, 1_000)], units: units)] {
      for timeline in try Clip.timelines(clip) {
        #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 2])
        #expect(timeline.frames.map(\.timestampMs) == [0, 37 * nominalMs])
        let last = try #require(timeline.frames.last)
        #expect(abs(last.timestampMs - 1_027.008) < 0.001)
        #expect(timeline.frames.allSatisfy { $0.isTimeEstimated })
        #expect(timeline.isComplete)
      }
    }
  }

  @Test func anH265ClipWithoutAnIndexCountsItsPicturesToo() throws {
    let units = [
      Clip.hevcTelemetry(sequence: 1), Clip.hevcPicture(), Clip.hevcPicture(first: false),
      Clip.hevcPicture(), Clip.hevcPicture(first: false),
      Clip.hevcTelemetry(sequence: 2), Clip.otherUserData(), Clip.hevcPicture(),
    ]

    let frames = try TelemetryParser.parseTimeline(data: Clip.hevc(timescale: 0, durations: [(3, 1_000)], units: units)).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2])
    #expect(frames.map(\.timestampMs) == [0, 2 * nominalMs])
  }

  /// A clip of readings alone counts them. Once there is a picture, only the last reading before it is its own.
  @Test func readingsAreCountedOnlyInAClipWithoutPictures() throws {
    let readings = (1...3).map { Clip.telemetry(sequence: $0) }
    func frames(_ units: [Data]) throws -> [TelemetryFrame] {
      try TelemetryParser.parseTimeline(data: Clip.mediaData(units)).frames
    }

    for clip in [Clip.mediaData(readings), Clip.timed(durations: [], units: readings)] {
      let alone = try TelemetryParser.parseTimeline(data: clip).frames
      #expect(alone.map(\.sei.frameSeqNo) == [1, 2, 3])
      #expect(alone.map(\.timestampMs) == [0, nominalMs, 2 * nominalMs])
      #expect(alone.allSatisfy(\.isTimeEstimated))
    }

    let before = try frames(readings + [Clip.picture(), Clip.telemetry(sequence: 4), Clip.picture()])
    #expect(before.map(\.sei.frameSeqNo) == [3, 4])
    #expect(before.map(\.timestampMs) == [0, nominalMs])
  }

  /// The power went while the third picture was written. Its reading is whole and has the place of that picture.
  @Test func theReadingOfACutPictureIsKept() throws {
    let whole = [Clip.telemetry(sequence: 1), Clip.picture(), Clip.picture(), Clip.telemetry(sequence: 3)]
    let media = whole.reduce(into: Data()) { $0 += Clip.unit($1) } + Clip.unitHeader(length: 500) + Clip.picture()

    let timeline = try TelemetryParser.parseTimeline(data: Clip.boxedMediaData(media))

    #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 3])
    #expect(timeline.frames.map(\.timestampMs) == [0, 2 * nominalMs])
    #expect(!timeline.isComplete)
  }

  /// The good fragment is kept; the timeline says that more was lost. The second fragment claims more than the file
  /// holds, has a size below its own header, or ends inside that header.
  @Test func aFragmentThatCannotBeReadMakesTheTimelineIncomplete() throws {
    let units = (1...2).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    let broken = [
      Data(Clip.mediaData(units).dropLast(5)), Clip.be(UInt32(4)) + Data("mdat".utf8), Data([0, 0, 0, 0x60, 0x6D]),
    ]
    let fragment = Clip.timed(durations: [], units: units)
    for clip in [fragment, Clip.mediaData(units)] {
      #expect(try Clip.timelines(clip).allSatisfy { $0.isComplete })
      for tail in broken {
        for timeline in try Clip.timelines(clip + tail) {
          #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 2])
          #expect(!timeline.isComplete)
        }
      }
    }

    // With a duration table the number of pictures decides, whatever follows the last of them.
    for tail in broken {
      let found = try TelemetryParser.parseTimeline(data: Clip.timed(durations: [(2, 1_000)], units: units) + tail)
      #expect(found.frames.count == 2 && found.isComplete)
      let lost = try TelemetryParser.parseTimeline(data: Clip.timed(durations: [(3, 1_000)], units: units) + tail)
      #expect(lost.frames.count == 2 && !lost.isComplete)
    }
  }

  /// The width does not depend on the times: a clip without a time scale has it too.
  @Test(arguments: [1, 2, 4], [true, false])
  func theLengthSizeOfTheH264ConfigurationIsHonoured(lengthSize: Int, hasTimes: Bool) throws {
    let units = (1...3).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    let clip = Clip.timed(
      configuration: Clip.avcC(lengthSize: lengthSize), lengthSize: lengthSize,
      timescale: hasTimes ? 10_000 : 0, durations: [(3, 1_000)], units: units)

    for timeline in try Clip.timelines(clip) {
      #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 2, 3])
      #expect(timeline.frames.map(\.timestampMs) == (hasTimes ? [0, 100, 200] : (0..<3).map { Double($0) * nominalMs }))
      #expect(timeline.frames.allSatisfy { $0.isTimeEstimated == !hasTimes })
      #expect(timeline.isComplete)
    }
  }

  /// Without a usable configuration the usual four bytes are assumed.
  @Test func aMissingOrShortH264ConfigurationCountsAsFourByteLengths() throws {
    let units = (1...2).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }
    for configuration in [Data(), Clip.box("avcC", Data()), Clip.box("avcC", Data([1, 0x42, 0xC0, 0x1F]))] {
      let clip = Clip.timed(configuration: configuration, durations: [(2, 1_000)], units: units)

      let timeline = try TelemetryParser.parseTimeline(data: clip)

      #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 2])
      #expect(timeline.frames.allSatisfy(\.isTimeEstimated))
      #expect(timeline.isComplete)
    }
  }

  @Test(arguments: ["hvc1", "hev1"])
  func anH265ClipGivesReadingsWithTheirTimes(entry: String) throws {
    let units = (1...6).flatMap { [Clip.hevcTelemetry(sequence: $0), Clip.hevcPicture(type: $0 == 1 ? 19 : 1)] }
    let clip = Clip.hevc(entry: entry, durations: [(2, 1_000), (3, 500)], units: units)

    let timeline = try TelemetryParser.parseTimeline(data: clip)

    #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 2, 3, 4, 5, 6])
    #expect(timeline.frames.map(\.timestampMs) == [0, 100, 200, 250, 300, 350])
    #expect(timeline.frames.map(\.isTimeEstimated) == [false, false, false, false, false, true])
    #expect(timeline.isComplete)
  }

  @Test(arguments: [1, 2, 4])
  func theLengthSizeOfTheH265ConfigurationIsHonoured(lengthSize: Int) throws {
    let units = (1...3).flatMap { [Clip.hevcTelemetry(sequence: $0), Clip.hevcPicture()] }
    let clip = Clip.hevc(lengthSize: lengthSize, durations: [(3, 1_000)], units: units)

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2, 3])
    #expect(frames.map(\.timestampMs) == [0, 100, 200])
  }

  @Test func theSlicesOfOnePictureAreOnePicture() throws {
    let units = (1...3).flatMap {
      [Clip.hevcTelemetry(sequence: $0), Clip.hevcPicture(), Clip.hevcPicture(first: false), Clip.hevcPicture(first: false)]
    }

    let timeline = try TelemetryParser.parseTimeline(data: Clip.hevc(durations: [(3, 1_000)], units: units))

    #expect(timeline.frames.map(\.timestampMs) == [0, 100, 200])
    #expect(timeline.isComplete)
  }

  /// Three pictures 40 ms apart, each cut into slices. The time of a reading is that of its
  /// picture, whatever the number of slices, and nothing runs past the table.
  @Test(arguments: [1, 2, 4])
  func theSlicesOfOneH264PictureAreOnePicture(slices: Int) throws {
    let units = (1...3).flatMap { picture in
      [Clip.telemetry(sequence: picture), Clip.picture(type: picture == 1 ? 5 : 1)]
        + Array(repeating: Clip.picture(type: picture == 1 ? 5 : 1, first: false), count: slices - 1)
    }
    let clip = Clip.timed(durations: [(3, 400)], units: units)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    try clip.write(to: file)

    for timeline in [try TelemetryParser.parseTimeline(data: clip), try TelemetryParser.parseTimeline(url: file)] {
      #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 2, 3])
      #expect(timeline.frames.map(\.timestampMs) == [0, 40, 80])
      #expect(timeline.frames.allSatisfy { !$0.isTimeEstimated })
      #expect(timeline.isComplete)
    }
  }

  /// The slices of the pictures that are there do not stand in for a lost one.
  @Test func slicesDoNotHideALostH264PictureOrAMissingReading() throws {
    let units = [
      Clip.telemetry(sequence: 1), Clip.picture(), Clip.picture(first: false),
      Clip.picture(), Clip.picture(first: false),   // a picture without a reading
      Clip.telemetry(sequence: 3), Clip.picture(), Clip.picture(first: false),
    ]

    let timeline = try TelemetryParser.parseTimeline(data: Clip.timed(durations: [(4, 400)], units: units))

    #expect(timeline.frames.map(\.sei.frameSeqNo) == [1, 3])
    #expect(timeline.frames.map(\.timestampMs) == [0, 80])
    #expect(!timeline.isComplete)
  }

  @Test func otherUserDataDoesNotDiscardAnH265Reading() throws {
    let units = [
      Clip.hevcTelemetry(sequence: 1), Clip.otherUserData(), Clip.otherUserData(type: 40), Clip.hevcPicture(),
      Clip.otherUserData(), Clip.hevcPicture(),
      Clip.hevcTelemetry(sequence: 2), Clip.otherUserData(), Clip.hevcPicture(),
    ]

    let frames = try TelemetryParser.parseTimeline(data: Clip.hevc(durations: [(3, 1_000)], units: units)).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2])
    #expect(frames.map(\.timestampMs) == [0, 200])
  }

  /// Also the car's framing in a suffix unit, which is not read. A timeline without readings would look like a clip
  /// without telemetry.
  @Test(arguments: [true, false])
  func h265UserDataThatGivesNoReadingIsRefused(hasIndex: Bool) {
    var suffix = Clip.hevcTelemetry(sequence: 1)
    suffix[0] = 40 << 1
    // User data as the second message of a unit, behind one of type 1 and behind one with a long type.
    let second = Data([39 << 1, 1, 1, 1, 0, 5, 2, 0xA7, 0xA7, 0x80])
    let long = Data([39 << 1, 1, 0xFF, 1, 1, 0, 5, 2, 0xA7, 0xA7, 0x80])
    for unit in [Clip.otherUserData(), Clip.otherUserData(type: 40), suffix, second, long] {
      let clip = Clip.hevc(timescale: hasIndex ? 10_000 : 0, durations: [(1, 1_000)], units: [unit, Clip.hevcPicture()])

      #expect(throws: TelemetryParserError.unsupportedVideoFormat) {
        try TelemetryParser.parseTimeline(data: clip)
      }
    }
  }

  @Test(arguments: [true, false])
  func anH265ClipWithoutUserDataIsEmpty(hasIndex: Bool) throws {
    // An SEI of another payload type is not user data.
    let timing = Data([39 << 1, 1, 1, 1, 0, 0x80])
    let clip = Clip.hevc(timescale: hasIndex ? 10_000 : 0, durations: [(1, 1_000)], units: [timing, Clip.hevcPicture()])

    let timeline = try TelemetryParser.parseTimeline(data: clip)

    #expect(timeline.frames.isEmpty)
    #expect(timeline.isComplete)
  }

  @Test func anH265ClipWithoutATimeScaleGivesEstimatedTimes() throws {
    let units = (1...3).flatMap { [Clip.hevcTelemetry(sequence: $0), Clip.otherUserData(), Clip.hevcPicture()] }

    let frames = try TelemetryParser.parseTimeline(data: Clip.hevc(timescale: 0, durations: [(3, 1_000)], units: units)).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 2, 3])
    #expect(frames.map(\.timestampMs) == (0..<3).map { Double($0) * nominalMs })
    #expect(frames.allSatisfy { $0.isTimeEstimated })
  }

  @Test func aDamagedH265ClipSaysThatItStoppedAndAParseStopsWhenAsked() throws {
    let units = [Clip.hevcTelemetry(sequence: 1), Clip.hevcPicture()]
    let media = units.reduce(into: Data()) { $0 += Clip.unit($1) } + Clip.unitHeader(length: 1 << 30)
    let clip = Clip.hevc(durations: [(2, 1_000)], units: []) + Clip.boxedMediaData(media)

    let timeline = try TelemetryParser.parseTimeline(data: clip)
    #expect(timeline.frames.map(\.sei.frameSeqNo) == [1])
    #expect(!timeline.isComplete)

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    try clip.write(to: file)
    #expect(throws: TelemetryParserError.stopped) { try TelemetryParser.parseTimeline(url: file) { true } }
  }

  /// Without a usable box the usual four bytes are assumed, and the times still come from the tables.
  @Test func aMissingOrShortH265ConfigurationCountsAsFourByteLengths() throws {
    let units = [Clip.hevcTelemetry(sequence: 1), Clip.hevcPicture()]
    let lying = Clip.be(UInt32(1_000)) + Data("hvcC".utf8) + Data(count: 4)
    let configurations = [Data(), Clip.box("hvcC", Data()), Clip.box("hvcC", Data(count: 21)), lying, Data([0, 0, 0])]
    for configuration in configurations {
      let clip = Clip.timed(entry: "hvc1", configuration: configuration, durations: [(1, 1_000)], units: units)

      let frames = try TelemetryParser.parseTimeline(data: clip).frames

      #expect(frames.map(\.sei.frameSeqNo) == [1])
      #expect(frames.allSatisfy { !$0.isTimeEstimated })
    }
  }

  /// Only that the process survives: any result or error will do.
  @Test(arguments: [1, 2, 3, 4])
  func truncatedH265UnitsAndClipsDoNotTrap(lengthSize: Int) {
    let long = Data([39 << 1, 1, 0xFF, 1, 1, 0, 5, 2, 0xA7, 0xA7, 0x80])
    let whole = [Clip.hevcTelemetry(sequence: 1), Clip.otherUserData(), long, Clip.hevcPicture()]
    let stubs = whole.flatMap { unit in (1...min(8, unit.count)).map { Data(unit.prefix($0)) } }
    let clip = Clip.hevc(lengthSize: lengthSize, durations: [(1, 1_000)], units: stubs + whole)
    for end in 0...clip.count {
      _ = try? TelemetryParser.parseTimeline(data: clip.prefix(end))
    }
    for index in clip.indices {
      var damaged = clip
      damaged[index] = 0xFF
      _ = try? TelemetryParser.parseTimeline(data: damaged)
    }
    // An entry too short to hold a configuration.
    let short = Clip.box("moov", Clip.box("trak", Clip.box("mdia", Clip.box("minf", Clip.box("stbl",
      Clip.box("stsd", Data(count: 8) + Clip.box("hvc1", Data(count: 4))))))))
    _ = try? TelemetryParser.parseTimeline(data: short + Clip.mediaData(whole))
  }

  @Test func anH264TrackIsPreferredToAnH265Track() throws {
    let tracks = Clip.track(entry: "hvc1", configuration: Clip.hvcC(lengthSize: 2), durations: [(1, 500)])
      + Clip.track(entry: "avc1", configuration: Clip.avcC, durations: [(2, 1_000)])
    let units = (1...2).flatMap { [Clip.telemetry(sequence: $0), Clip.picture()] }

    let frames = try TelemetryParser.parseTimeline(data: Clip.box("moov", tracks) + Clip.mediaData(units)).frames

    #expect(frames.map(\.timestampMs) == [0, 100])
  }

  /// H.264 has no second kind of user data: the last telemetry unit before a picture decides.
  @Test func anUnreadableH264UnitStillReplacesTheReadingBeforeIt() throws {
    let units = [Clip.telemetry(sequence: 1), Data([0x06, 0x05, 0x01, 0x00, 0x80]), Clip.picture()]

    let timeline = try TelemetryParser.parseTimeline(data: Clip.timed(durations: [(1, 1_000)], units: units))

    #expect(timeline.frames.isEmpty)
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
    lookalike[1] = 0x85   // the first slice of a picture
    let units = [
      Clip.telemetry(sequence: 1), Clip.picture(size: 300_000),
      Clip.telemetry(sequence: 2, padding: 64 * 1024), Clip.picture(),
      lookalike,
      Clip.telemetry(sequence: 3), Clip.picture(),
    ]
    let clip = hasIndex ? Clip.timed(durations: [(4, 1_000)], units: units) : Clip.mediaData(units)

    let frames = try TelemetryParser.parseTimeline(data: clip).frames

    #expect(frames.map(\.sei.frameSeqNo) == [1, 3])
    #expect(frames.map(\.timestampMs) == (hasIndex ? [0, 300] : [0, 3 * nominalMs]))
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

    for trailer in [Clip.unitHeader(length: 1 << 30), Data([0, 1])] {
      let damaged = try TelemetryParser.parseTimeline(data: clip(after: 1...2, trailer: trailer))
      #expect(damaged.frames.map(\.sei.frameSeqNo) == [1, 2])
      #expect(!damaged.isComplete)
    }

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
    let slice = Clip.picture(size: 2)
    let before = Clip.unit(Clip.telemetry(sequence: 1)) + Clip.unitHeader(length: hole) + slice
    let after = Clip.unitHeader(length: hole) + slice
    let end = Clip.unit(Clip.telemetry(sequence: 2)) + Clip.unit(Clip.picture())
    let size = 16 + before.count + after.count + 2 * (hole - slice.count) + end.count
    #expect(FileManager.default.createFile(atPath: file.path, contents: Clip.longMediaDataHeader(size: size) + before))
    let handle = try FileHandle(forWritingTo: file)
    try handle.seek(toOffset: UInt64(16 + before.count + hole - slice.count))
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
    let incomplete = try #require(root["incomplete"] as? [String])

    #expect(clips.count >= 60)
    for (name, value) in clips {
      let file = try #require(["seeds", "regressions"].map { fuzz.appendingPathComponent("\($0)/mp4_telemetry/\(name)") }
        .first { FileManager.default.fileExists(atPath: $0.path) })
      guard let expected = value as? [[Any]] else {
        #expect(throws: (any Error).self, "\(name)") { try TelemetryParser.parseTimeline(url: file) }
        continue
      }
      let timeline = try TelemetryParser.parseTimeline(url: file)
      let frames = timeline.frames
      #expect(timeline.isComplete != incomplete.contains(name), "\(name)")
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
  static var avcC: Data { avcC(lengthSize: 4) }

  static func avcC(lengthSize: Int) -> Data {
    let sps = Data([0x67, 0x42, 0xC0, 0x1F, 0xDA, 0x01])
    let pps = Data([0x68, 0xCE, 0x3C, 0x80])
    return box("avcC", Data([1, 0x42, 0xC0, 0x1F, 0xFC | UInt8(lengthSize - 1), 0xE1])
      + be(UInt16(sps.count)) + sps + Data([1]) + be(UInt16(pps.count)) + pps)
  }

  /// Only the version and the length size are set; byte 21 also holds bits that are not the length size.
  static func hvcC(lengthSize: Int) -> Data {
    box("hvcC", Data([1]) + Data(count: 20) + Data([0x0C | UInt8(lengthSize - 1), 0]))
  }

  static func hevc(
    entry: String = "hvc1",
    lengthSize: Int = 4,
    timescale: UInt32 = 10_000,
    durations: [(count: UInt32, delta: UInt32)],
    units: [Data]
  ) -> Data {
    timed(
      entry: entry, configuration: hvcC(lengthSize: lengthSize), lengthSize: lengthSize,
      timescale: timescale, durations: durations, units: units)
  }

  static func timed(
    entry: String = "avc1",
    configuration: Data? = nil,
    lengthSize: Int = 4,
    timescale: UInt32 = 10_000,
    mdhdVersion: UInt8 = 0,
    durations: [(count: UInt32, delta: UInt32)],
    claimedEntries: Int? = nil,
    units: [Data]
  ) -> Data {
    let trak = track(
      entry: entry, configuration: configuration ?? avcC, timescale: timescale, mdhdVersion: mdhdVersion,
      durations: durations, claimedEntries: claimedEntries)
    return box("moov", trak) + mediaData(units, lengthSize: lengthSize)
  }

  static func track(
    entry: String,
    configuration: Data,
    timescale: UInt32 = 10_000,
    mdhdVersion: UInt8 = 0,
    durations: [(count: UInt32, delta: UInt32)],
    claimedEntries: Int? = nil
  ) -> Data {
    let stsd = box("stsd", be(UInt32(0)) + be(UInt32(1)) + box(entry, Data(count: 78) + configuration))
    let table = durations.reduce(into: Data()) { $0 += be($1.count) + be($1.delta) }
    let stts = box("stts", be(UInt32(0)) + be(UInt32(claimedEntries ?? durations.count)) + table)
    let minf = box("minf", box("stbl", stsd + stts))
    let mdia = box("mdia", mdhd(timescale: timescale, version: mdhdVersion) + minf)
    return box("trak", mdia)
  }

  static func mediaData(_ units: [Data], lengthSize: Int = 4) -> Data {
    boxedMediaData(units.reduce(into: Data()) { $0 += be(UInt32($1.count)).suffix(lengthSize) + $1 })
  }

  /// The clip read from memory and from a file.
  static func timelines(_ clip: Data) throws -> [TelemetryTimeline] {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: file) }
    try clip.write(to: file)
    return [try TelemetryParser.parseTimeline(data: clip), try TelemetryParser.parseTimeline(url: file)]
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

  /// One H.264 slice; `first` sets the bit that says it starts at the first macroblock.
  static func picture(size: Int = 6, type: UInt8 = 1, first: Bool = true) -> Data {
    Data([0x40 | type, first ? 0x9A : 0x1A]) + Data(repeating: 0x9A, count: size - 2)
  }

  /// An H.265 prefix SEI unit with the car's framing around a sequence number.
  static func hevcTelemetry(sequence: UInt8) -> Data {
    Data([39 << 1, 1, 0x05, 0x00, 0x42, 0x42, 0x69, 3 << 3, sequence, 0x80])
  }

  /// User data without the framing: a made-up identifier and a few bytes.
  static func otherUserData(type: UInt8 = 39) -> Data {
    Data([type << 1, 1, 0x05, 20]) + Data(repeating: 0xA7, count: 16) + Data([1, 2, 3, 4, 0x80])
  }

  /// One slice; `first` sets the bit that starts a picture.
  static func hevcPicture(type: UInt8 = 1, first: Bool = true) -> Data {
    Data([type << 1, 1, first ? 0xAF : 0x2F, 0x9A, 0x9A])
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

  static func box(_ type: String, _ payload: Data) -> Data {
    be(UInt32(8 + payload.count)) + Data(type.utf8) + payload
  }

  static func be<T: FixedWidthInteger>(_ value: T) -> Data {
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
