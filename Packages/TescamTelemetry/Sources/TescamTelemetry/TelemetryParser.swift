import Foundation

public nonisolated struct SeiMetadata: Hashable, Sendable {
  /// A number this app does not know is kept as `unknown`, never read as a known one.
  public enum Gear: Hashable, Sendable {
    case park
    case drive
    case reverse
    case neutral
    case unknown(UInt64)

    public init(rawValue: UInt64) {
      switch rawValue {
      case 0: self = .park
      case 1: self = .drive
      case 2: self = .reverse
      case 3: self = .neutral
      default: self = .unknown(rawValue)
      }
    }

    public var rawValue: UInt64 {
      switch self {
      case .park: return 0
      case .drive: return 1
      case .reverse: return 2
      case .neutral: return 3
      case .unknown(let value): return value
      }
    }
  }

  public enum AutopilotState: Hashable, Sendable {
    case none
    case selfDriving
    case autosteer
    case tacc
    case unknown(UInt64)

    public init(rawValue: UInt64) {
      switch rawValue {
      case 0: self = .none
      case 1: self = .selfDriving
      case 2: self = .autosteer
      case 3: self = .tacc
      default: self = .unknown(rawValue)
      }
    }

    public var rawValue: UInt64 {
      switch self {
      case .none: return 0
      case .selfDriving: return 1
      case .autosteer: return 2
      case .tacc: return 3
      case .unknown(let value): return value
      }
    }
  }

  /// The newest message version this decoder was written for.
  public static let newestKnownVersion: UInt32 = 1

  public var version: UInt32 = 0
  public var gearState: Gear = .park
  public var frameSeqNo: UInt64 = 0
  public var vehicleSpeedMps: Float = 0
  public var acceleratorPedalPosition: Float = 0
  public var steeringWheelAngle: Float = 0
  public var blinkerLeft: Bool = false
  public var blinkerRight: Bool = false
  public var brakeApplied: Bool = false
  public var autopilotState: AutopilotState = .none
  public var latitudeDeg: Double = 0
  public var longitudeDeg: Double = 0
  public var headingDeg: Double = 0
  /// Linear acceleration in metres per second squared, as the file stores it.
  public var linearAccelX: Double = 0
  public var linearAccelY: Double = 0
  public var linearAccelZ: Double = 0

  public init() {}
}

public nonisolated struct TelemetryFrame: Hashable, Sendable {
  public let timestampMs: Double
  public let sei: SeiMetadata
  /// True when the clip has no sample timing for this reading and `timestampMs`
  /// counts nominal frame intervals instead of times read from the file.
  public var isTimeEstimated = false

  public init(timestampMs: Double, sei: SeiMetadata, isTimeEstimated: Bool = false) {
    self.timestampMs = timestampMs
    self.sei = sei
    self.isTimeEstimated = isTimeEstimated
  }
}

public nonisolated struct TelemetryTimeline: Sendable {
  /// Pictures per second the car writes, used where a clip has no sample timing.
  public static let nominalFramesPerSecond = 36.027

  public let frames: [TelemetryFrame]
  /// False when reading stopped before the end of the video, at a damaged or
  /// missing part, so there can have been more readings than `frames` holds.
  public let isComplete: Bool

  public init(frames: [TelemetryFrame], isComplete: Bool = true) {
    self.frames = frames
    self.isComplete = isComplete
  }

  /// The first message version in the clip that is newer than this decoder, if any.
  public var unknownVersion: UInt32? {
    frames.first { $0.sei.version > SeiMetadata.newestKnownVersion }?.sei.version
  }

  public func closest(to timeMs: Double) -> TelemetryFrame? {
    guard !frames.isEmpty else { return nil }
    var lo = 0
    var hi = frames.count - 1
    while lo < hi {
      let mid = (lo + hi) / 2
      if frames[mid].timestampMs < timeMs {
        lo = mid + 1
      } else {
        hi = mid
      }
    }
    if lo == 0 { return frames[0] }
    let prev = frames[lo - 1]
    let curr = frames[lo]
    return (abs(prev.timestampMs - timeMs) <= abs(curr.timestampMs - timeMs)) ? prev : curr
  }
}

public nonisolated enum TelemetryParserError: Error, Equatable {
  /// The video is not H.264, the only format whose readings can be read.
  case unsupportedVideoFormat
  case boxNotFound(String)
  case missingTimeScale
  case tooManyReadings
  case tooManyUnits
  case tooManyBoxes
  /// The path is not a regular file, or it cannot be read.
  case unreadableFile
  /// `shouldStop` asked for it.
  case stopped
}

public nonisolated final class TelemetryParser {
  /// Reads the clip in small pieces, so its size does not matter for memory.
  /// `shouldStop` is asked before each unit; the parse then throws `stopped`.
  public static func parseTimeline(url: URL, shouldStop: () -> Bool = { false }) throws -> TelemetryTimeline {
    try parseTimeline(bytes: ClipBytes(url: url), shouldStop: shouldStop)
  }

  /// Parses an MP4 already in memory, with the same code as `parseTimeline(url:)`.
  public static func parseTimeline(data: Data) throws -> TelemetryTimeline {
    try parseTimeline(bytes: ClipBytes(data: data), shouldStop: { false })
  }

  private static func parseTimeline(bytes: ClipBytes, shouldStop: () -> Bool) throws -> TelemetryTimeline {
    try DashcamMP4(bytes: bytes).parseTimeline(shouldStop: shouldStop)
  }
}

/// Random access to one clip. Data in memory is used as it is. A file is read
/// through one small window, because a mapped file can still end up in memory
/// as a whole, and a mapped file on a drive that is pulled out ends the process.
nonisolated final class ClipBytes {
  /// A picture is skipped by its length, so mostly its first bytes are wanted.
  private static let windowSize = 4096

  let count: Int
  private let descriptor: Int32?
  private var window: Data
  private var windowStart = 0

  init(data: Data) {
    count = data.count
    descriptor = nil
    window = data
  }

  init(url: URL) throws {
    let file = url.withUnsafeFileSystemRepresentation { path -> Int32 in
      guard let path else { return -1 }
      return open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    }
    guard file >= 0 else { throw TelemetryParserError.unreadableFile }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let size = Int(exactly: info.st_size) else {
      close(file)
      throw TelemetryParserError.unreadableFile
    }
    count = size
    descriptor = file
    window = Data()
  }

  deinit {
    if let descriptor { close(descriptor) }
  }

  /// A big-endian number of up to eight bytes.
  func integer(at offset: Int, length: Int) throws -> UInt64 {
    let start = try load(offset, length)
    var value: UInt64 = 0
    for index in start..<(start + length) { value = (value << 8) | UInt64(window[index]) }
    return value
  }

  func copy(at offset: Int, length: Int) throws -> Data {
    let start = try load(offset, length)
    return window.subdata(in: start..<(start + length))
  }

  /// Makes sure the window holds the bytes and returns their place in it.
  private func load(_ offset: Int, _ length: Int) throws -> Data.Index {
    guard offset >= 0, length >= 0, offset <= count, length <= count - offset else {
      throw SafeBinaryReaderError.outOfBounds(offset: offset, requested: length, count: count)
    }
    if offset < windowStart || offset + length > windowStart + window.count {
      try fill(from: offset, atLeast: length)
    }
    return window.startIndex + (offset - windowStart)
  }

  private func fill(from offset: Int, atLeast length: Int) throws {
    guard let descriptor else { throw TelemetryParserError.unreadableFile }
    var next = Data(count: min(max(Self.windowSize, length), count - offset))
    let wanted = next.count
    var filled = 0
    while filled < wanted {
      let got = next.withUnsafeMutableBytes { buffer in
        pread(descriptor, buffer.baseAddress! + filled, wanted - filled, off_t(offset + filled))
      }
      if got < 0, errno == EINTR { continue }
      if got <= 0 { break }
      filled += got
    }
    // The file can shrink or its drive can go away while it is read.
    guard filled >= length else { throw TelemetryParserError.unreadableFile }
    window = filled == wanted ? next : next.prefix(filled)
    windowStart = offset
  }
}

nonisolated enum SafeBinaryReaderError: Error, Equatable {
  case outOfBounds(offset: Int, requested: Int, count: Int)
  case invalidLength(Int)
  case nonAdvancingBox(offset: Int)
}

nonisolated struct SafeBinaryReader {
  private let bytes: ClipBytes
  private(set) var offset: Int
  let end: Int

  init(bytes: ClipBytes, offset: Int = 0, end: Int? = nil) throws {
    let resolvedEnd = end ?? bytes.count
    guard offset >= 0, resolvedEnd >= offset, resolvedEnd <= bytes.count else {
      throw SafeBinaryReaderError.outOfBounds(offset: offset, requested: 0, count: bytes.count)
    }
    self.bytes = bytes
    self.offset = offset
    self.end = resolvedEnd
  }

  mutating func readUInt8() throws -> UInt8 { UInt8(try read(1)) }
  mutating func readUInt16BE() throws -> UInt16 { UInt16(try read(2)) }
  mutating func readUInt32BE() throws -> UInt32 { UInt32(try read(4)) }
  mutating func readUInt64BE() throws -> UInt64 { try read(8) }

  mutating func readBytes(_ count: Int) throws -> Data {
    try require(count)
    let value = try bytes.copy(at: offset, length: count)
    offset += count
    return value
  }

  private mutating func read(_ count: Int) throws -> UInt64 {
    try require(count)
    let value = try bytes.integer(at: offset, length: count)
    offset += count
    return value
  }

  private func require(_ count: Int) throws {
    guard count >= 0, count <= end - offset else {
      throw SafeBinaryReaderError.outOfBounds(offset: offset, requested: count, count: bytes.count)
    }
  }
}

nonisolated struct SafeMP4BoxHeader: Equatable {
  let type: String
  let contentStart: Int
  let contentEnd: Int
  let boxEnd: Int
}

nonisolated extension SafeBinaryReader {
  mutating func readMP4BoxHeader(parentEnd: Int) throws -> SafeMP4BoxHeader? {
    guard offset + 8 <= parentEnd else { return nil }
    let boxStart = offset
    let size32 = try readUInt32BE()
    let type = String(bytes: try readBytes(4), encoding: .ascii) ?? "????"

    let headerSize: Int
    let boxSize: UInt64
    if size32 == 1 {
      headerSize = 16
      boxSize = try readUInt64BE()
    } else if size32 == 0 {
      headerSize = 8
      boxSize = UInt64(parentEnd - boxStart)
    } else {
      headerSize = 8
      boxSize = UInt64(size32)
    }

    guard boxSize >= UInt64(headerSize), boxSize <= UInt64(Int.max) else {
      throw SafeBinaryReaderError.invalidLength(Int(min(boxSize, UInt64(Int.max))))
    }
    guard boxSize <= UInt64(parentEnd - boxStart) else {
      throw SafeBinaryReaderError.nonAdvancingBox(offset: boxStart)
    }
    let boxEnd = boxStart + Int(boxSize)
    guard boxEnd > boxStart, boxEnd <= parentEnd else {
      throw SafeBinaryReaderError.nonAdvancingBox(offset: boxStart)
    }
    return SafeMP4BoxHeader(
      type: type,
      contentStart: boxStart + headerSize,
      contentEnd: boxEnd,
      boxEnd: boxEnd
    )
  }
}

// MARK: - MP4 parsing and SEI extraction

nonisolated private final class DashcamMP4 {
  private static let maxDurationSamples = 1_000_000
  /// H.264 unit type that carries the telemetry (SEI).
  private static let telemetryUnitType: UInt8 = 6
  /// A telemetry unit is a few hundred bytes. A larger one is refused before it is copied.
  private static let maxTelemetryUnitBytes = 64 * 1024
  /// A one-minute clip has about 2,200 readings. A file with this many is refused.
  private static let maxFrames = 200_000
  /// Bounds the time a file of nothing but tiny units or boxes can take.
  private static let maxUnits = 1_000_000
  private static let maxBoxes = 100_000
  private static let nominalFrameMs = 1000 / TelemetryTimeline.nominalFramesPerSecond

  private struct Box {
    let start: Int
    let end: Int
  }

  private let bytes: ClipBytes

  init(bytes: ClipBytes) {
    self.bytes = bytes
  }

  func parseTimeline(shouldStop: () -> Bool) throws -> TelemetryTimeline {
    let mediaData = try findMediaData()
    let video = findVideoTrack()
    if case .unsupported = video { throw TelemetryParserError.unsupportedVideoFormat }
    guard case .h264(let media, let samples, let entry) = video,
          let durations = try? readDurations(media: media, samples: samples, entry: entry) else {
      return try parseUntimedTimeline(in: mediaData, shouldStop: shouldStop)
    }
    var frames: [TelemetryFrame] = []
    frames.reserveCapacity(1024)

    var pendingSei: SeiMetadata? = nil
    var currentTime: Double = 0
    var frameIndex = 0

    let reachedEnd = try forEachUnit(in: mediaData, shouldStop: shouldStop) { offset, length, type in
      if type == Self.telemetryUnitType {
        pendingSei = try decodeSei(at: offset, length: length)
      } else if type == 5 || type == 1 {
        if let sei = pendingSei, currentTime.isFinite {
          try requireRoom(for: frames)
          // A picture the table does not list has no time of its own in the file.
          let isEstimated = frameIndex >= durations.count
          frames.append(TelemetryFrame(timestampMs: currentTime, sei: sei, isTimeEstimated: isEstimated))
        }
        currentTime += frameIndex < durations.count ? durations[frameIndex] : Self.nominalFrameMs
        frameIndex += 1
        pendingSei = nil
      }
    }

    // The table says how many pictures there are. Fewer were lost with a damaged
    // part; what follows the last of them can be padding, which is no loss.
    let isComplete = reachedEnd
      ? frameIndex >= durations.count
      : !durations.isEmpty && frameIndex == durations.count
    return TelemetryTimeline(frames: frames, isComplete: isComplete)
  }

  private func requireRoom(for frames: [TelemetryFrame]) throws {
    guard frames.count < Self.maxFrames else { throw TelemetryParserError.tooManyReadings }
  }

  private func parseUntimedTimeline(in mediaData: [Box], shouldStop: () -> Bool) throws -> TelemetryTimeline {
    var frames: [TelemetryFrame] = []
    let reachedEnd = try forEachUnit(in: mediaData, shouldStop: shouldStop) { offset, length, type in
      guard type == Self.telemetryUnitType, let sei = try decodeSei(at: offset, length: length) else { return }
      try requireRoom(for: frames)
      let timestampMs = Double(frames.count) * Self.nominalFrameMs
      frames.append(TelemetryFrame(timestampMs: timestampMs, sei: sei, isTimeEstimated: true))
    }
    return TelemetryTimeline(frames: frames, isComplete: reachedEnd)
  }

  /// Calls `body` with the place, length and type of every unit. Only the header
  /// is read here, so pictures cost nothing. A length that cannot be right ends
  /// the walk, and the result is false: the pictures after it could no longer be counted.
  private func forEachUnit(
    in mediaData: [Box],
    shouldStop: () -> Bool,
    _ body: (_ offset: Int, _ length: Int, _ type: UInt8) throws -> Void
  ) throws -> Bool {
    var count = 0
    for box in mediaData {
      var reader = try SafeBinaryReader(bytes: bytes, offset: box.start, end: box.end)
      while reader.end - reader.offset >= 4 {
        if shouldStop() { throw TelemetryParserError.stopped }
        let length = Int(try reader.readUInt32BE())
        let offset = reader.offset
        guard length >= 1, length <= reader.end - offset else { return false }
        count += 1
        guard count <= Self.maxUnits else { throw TelemetryParserError.tooManyUnits }
        try body(offset, length, try reader.readUInt8() & 0x1F)
        reader = try SafeBinaryReader(bytes: bytes, offset: offset + length, end: box.end)
      }
    }
    return true
  }

  private enum VideoTrack {
    case h264(media: Box, samples: Box, entry: Box)
    /// H.265, whose units are built differently.
    case unsupported
    case none
  }

  private func findVideoTrack() -> VideoTrack {
    guard let movie = try? findBox(in: Box(start: 0, end: bytes.count), name: "moov"),
          let tracks = try? findBoxes(in: movie, name: "trak") else { return .none }
    var hasUnsupported = false
    for track in tracks {
      guard let media = try? findBox(in: track, name: "mdia"),
            let information = try? findBox(in: media, name: "minf"),
            let samples = try? findBox(in: information, name: "stbl"),
            let descriptions = try? findBox(in: samples, name: "stsd"),
            descriptions.end - descriptions.start >= 8 else { continue }
      let entries = Box(start: descriptions.start + 8, end: descriptions.end)
      if let entry = try? findBox(in: entries, name: "avc1") {
        return .h264(media: media, samples: samples, entry: entry)
      }
      if ["hvc1", "hev1"].contains(where: { (try? findBox(in: entries, name: $0)) != nil }) {
        hasUnsupported = true
      }
    }
    return hasUnsupported ? .unsupported : .none
  }

  /// The duration of each picture in milliseconds. The list can be shorter than
  /// the clip has pictures, and is empty in a file whose times are in fragments.
  private func readDurations(media: Box, samples: Box, entry: Box) throws -> [Double] {
    let avcC = try findBox(in: Box(start: entry.start + 78, end: entry.end), name: "avcC")

    let o = avcC.start
    _ = try readUInt8(at: o + 1) // profile

    // Extract SPS/PPS length (unused but matches JS config layout)
    var p = o + 6
    let spsLen = Int(try readUInt16BE(at: p))
    p += 2 + spsLen + 1
    let _ = Int(try readUInt16BE(at: p))

    let mdhd = try findBox(in: media, name: "mdhd")
    let mdhdVersion = try readUInt8(at: mdhd.start)
    let timescale: UInt32
    if mdhdVersion == 1 {
      timescale = try readUInt32BE(at: mdhd.start + 20)
    } else {
      timescale = try readUInt32BE(at: mdhd.start + 12)
    }

    // Without a time scale the durations mean nothing, so the clip counts as one without timing.
    guard timescale > 0 else { throw TelemetryParserError.missingTimeScale }

    let stts = try findBox(in: samples, name: "stts")
    var table = try SafeBinaryReader(bytes: bytes, offset: stts.start, end: stts.end)
    _ = try table.readUInt32BE() // version and flags
    // The count is only a claim: entries stop where the table's own box stops.
    let entryCount = min(Int(try table.readUInt32BE()), (table.end - table.offset) / 8)
    var durations: [Double] = []
    durations.reserveCapacity(2048)

    for _ in 0..<entryCount {
      let count = Int(try table.readUInt32BE())
      let delta = try table.readUInt32BE()
      let ms = (Double(delta) / Double(timescale)) * 1000.0
      durations.append(contentsOf: repeatElement(ms, count: min(count, Self.maxDurationSamples - durations.count)))
      if durations.count >= Self.maxDurationSamples { break }
    }

    return durations
  }

  /// Every media data box: a file recorded in fragments has one for each of them.
  private func findMediaData() throws -> [Box] {
    let boxes = try findBoxes(in: Box(start: 0, end: bytes.count), name: "mdat")
    guard !boxes.isEmpty else { throw TelemetryParserError.boxNotFound("mdat") }
    return boxes
  }

  private func findBox(in parent: Box, name: String) throws -> Box {
    guard let box = try findBoxes(in: parent, name: name, limit: 1).first else {
      throw TelemetryParserError.boxNotFound(name)
    }
    return box
  }

  /// Boxes after a damaged one cannot be found; those before it still count.
  private func findBoxes(in parent: Box, name: String, limit: Int = .max) throws -> [Box] {
    var found: [Box] = []
    var walked = 0
    var reader = try SafeBinaryReader(bytes: bytes, offset: parent.start, end: parent.end)
    while found.count < limit {
      let header: SafeMP4BoxHeader?
      do {
        header = try reader.readMP4BoxHeader(parentEnd: parent.end)
      } catch {
        if found.isEmpty { throw error }
        break
      }
      guard let header else { break }
      walked += 1
      guard walked <= Self.maxBoxes else { throw TelemetryParserError.tooManyBoxes }
      if header.type == name { found.append(Box(start: header.contentStart, end: header.contentEnd)) }
      reader = try SafeBinaryReader(bytes: bytes, offset: header.boxEnd, end: parent.end)
    }
    return found
  }

  private func decodeSei(at start: Int, length: Int) throws -> SeiMetadata? {
    guard length <= Self.maxTelemetryUnitBytes else { return nil }
    return decodeSei(nal: try bytes.copy(at: start, length: length))
  }

  private func decodeSei(nal: Data) -> SeiMetadata? {
    if nal.count < 4 { return nil }
    var i = 3
    while i < nal.count && nal[i] == 0x42 { i += 1 }
    if i <= 3 || i + 1 >= nal.count { return nil }
    if nal[i] != 0x69 { return nil }
    let payload = nal.subdata(in: (i + 1)..<(nal.count - 1))
    let stripped = stripEmulationBytes(data: payload)
    return ProtoSeiDecoder.decode(stripped)
  }

  private func stripEmulationBytes(data: Data) -> Data {
    var out = [UInt8]()
    out.reserveCapacity(data.count)
    var zeros = 0
    for byte in data {
      if zeros >= 2 && byte == 0x03 {
        zeros = 0
        continue
      }
      out.append(byte)
      zeros = (byte == 0) ? (zeros + 1) : 0
    }
    return Data(out)
  }

  private func readUInt8(at offset: Int) throws -> UInt8 {
    var reader = try SafeBinaryReader(bytes: bytes, offset: offset)
    return try reader.readUInt8()
  }

  private func readUInt16BE(at offset: Int) throws -> UInt16 {
    var reader = try SafeBinaryReader(bytes: bytes, offset: offset)
    return try reader.readUInt16BE()
  }

  private func readUInt32BE(at offset: Int) throws -> UInt32 {
    var reader = try SafeBinaryReader(bytes: bytes, offset: offset)
    return try reader.readUInt32BE()
  }

}

// MARK: - Minimal protobuf decoder for SeiMetadata

nonisolated private enum ProtoSeiDecoder {
  static func decode(_ data: Data) -> SeiMetadata? {
    var reader = ProtoReader(data: data)
    var msg = SeiMetadata()

    while !reader.isAtEnd {
      guard let key = reader.readVarint() else { break }
      let field = Int(key >> 3)
      let wire = Int(key & 0x7)

      // A known field in an unexpected encoding is skipped like an unknown one.
      switch (field, wire) {
      case (1, 0):
        if let v = reader.readVarint() { msg.version = UInt32(truncatingIfNeeded: v) } else { return nil }
      case (2, 0):
        if let v = reader.readVarint() { msg.gearState = SeiMetadata.Gear(rawValue: v) } else { return nil }
      case (3, 0):
        if let v = reader.readVarint() { msg.frameSeqNo = v } else { return nil }
      case (4, 5):
        if let v = reader.readFixed32() { msg.vehicleSpeedMps = Float(bitPattern: v) } else { return nil }
      case (5, 5):
        if let v = reader.readFixed32() { msg.acceleratorPedalPosition = Float(bitPattern: v) } else { return nil }
      case (6, 5):
        if let v = reader.readFixed32() { msg.steeringWheelAngle = Float(bitPattern: v) } else { return nil }
      case (7, 0):
        if let v = reader.readVarint() { msg.blinkerLeft = v != 0 } else { return nil }
      case (8, 0):
        if let v = reader.readVarint() { msg.blinkerRight = v != 0 } else { return nil }
      case (9, 0):
        if let v = reader.readVarint() { msg.brakeApplied = v != 0 } else { return nil }
      case (10, 0):
        if let v = reader.readVarint() { msg.autopilotState = SeiMetadata.AutopilotState(rawValue: v) } else { return nil }
      case (11, 1):
        if let v = reader.readFixed64() { msg.latitudeDeg = Double(bitPattern: v) } else { return nil }
      case (12, 1):
        if let v = reader.readFixed64() { msg.longitudeDeg = Double(bitPattern: v) } else { return nil }
      case (13, 1):
        if let v = reader.readFixed64() { msg.headingDeg = Double(bitPattern: v) } else { return nil }
      case (14, 1):
        if let v = reader.readFixed64() { msg.linearAccelX = Double(bitPattern: v) } else { return nil }
      case (15, 1):
        if let v = reader.readFixed64() { msg.linearAccelY = Double(bitPattern: v) } else { return nil }
      case (16, 1):
        if let v = reader.readFixed64() { msg.linearAccelZ = Double(bitPattern: v) } else { return nil }
      default:
        if !reader.skipField(wireType: wire) { return nil }
      }
    }

    return msg
  }
}

nonisolated private struct ProtoReader {
  private let data: Data
  private var offset: Int = 0

  init(data: Data) {
    self.data = data
  }

  var isAtEnd: Bool { offset >= data.count }

  mutating func readVarint() -> UInt64? {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while offset < data.count {
      let byte = data[offset]
      offset += 1
      result |= UInt64(byte & 0x7F) << shift
      if (byte & 0x80) == 0 { return result }
      shift += 7
      if shift > 63 { return nil }
    }
    return nil
  }

  mutating func readFixed32() -> UInt32? {
    guard offset + 4 <= data.count else { return nil }
    let b0 = UInt32(data[offset])
    let b1 = UInt32(data[offset + 1]) << 8
    let b2 = UInt32(data[offset + 2]) << 16
    let b3 = UInt32(data[offset + 3]) << 24
    offset += 4
    return b0 | b1 | b2 | b3
  }

  mutating func readFixed64() -> UInt64? {
    guard offset + 8 <= data.count else { return nil }
    var value: UInt64 = 0
    for i in 0..<8 {
      value |= UInt64(data[offset + i]) << (UInt64(i) * 8)
    }
    offset += 8
    return value
  }

  mutating func skipField(wireType: Int) -> Bool {
    switch wireType {
    case 0:
      return readVarint() != nil
    case 1:
      guard offset + 8 <= data.count else { return false }
      offset += 8
      return true
    case 2:
      guard let len = readVarint() else { return false }
      guard let l = Int(exactly: len), l <= data.count - offset else { return false }
      offset += l
      return true
    case 5:
      guard offset + 4 <= data.count else { return false }
      offset += 4
      return true
    default:
      return false
    }
  }
}
