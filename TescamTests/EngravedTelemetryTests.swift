import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Testing
import TescamTelemetry
@testable import Tescam

/// A zone whose clock differs from this computer's at `date`, so that the two cannot be mixed up.
func zoneUnlikeThisComputers(at date: Date) -> TimeZone {
  let tokyo = TimeZone(identifier: "Asia/Tokyo")!
  return tokyo.secondsFromGMT(for: date) == TimeZone.current.secondsFromGMT(for: date) ? TimeZone(identifier: "UTC")! : tokyo
}

/// The engraved panel in the finished movie: there at all, with the readings and
/// the clock of its own moment, and nowhere else in the picture.
@MainActor
struct EngravedTelemetryTests {
  /// 2026-04-08 12:30:00 UTC.
  private let start = Date(timeIntervalSince1970: 1_775_651_400)
  private let size = CGSize(width: 640, height: 480)
  /// The speed in the first second of a recording, so that others can make several that differ.
  var firstSpeed: Float = 10

  private var firstSecond: SeiMetadata {
    var sei = SeiMetadata()
    sei.version = 1
    sei.gearState = .drive
    sei.vehicleSpeedMps = firstSpeed
    sei.acceleratorPedalPosition = 12
    sei.steeringWheelAngle = -12
    sei.latitudeDeg = 51.5
    sei.longitudeDeg = -0.12
    sei.headingDeg = 90
    return sei
  }

  private var secondSecond: SeiMetadata {
    var sei = SeiMetadata()
    sei.version = 1
    sei.gearState = .reverse
    sei.vehicleSpeedMps = 25
    sei.acceleratorPedalPosition = 88
    sei.steeringWheelAngle = 145
    sei.brakeApplied = true
    sei.blinkerLeft = true
    sei.latitudeDeg = 48.25
    sei.longitudeDeg = 16.37
    sei.headingDeg = 271
    return sei
  }

  // MARK: A clip with telemetry

  /// The reading as a well-formed H.264 unit: user data with its size, and the
  /// extra bytes that keep start codes out of it.
  private func telemetryUnit(_ sei: SeiMetadata) -> Data {
    let body = makeTeslaSeiNal(metadata: sei).dropFirst(3).dropLast()
    var unit = Data([0x06])
    var zeros = 0
    for byte in [0x05, UInt8(body.count)] + Array(body) + [0x80] {
      if zeros >= 2, byte <= 3 { unit.append(3); zeros = 0 }
      unit.append(byte)
      zeros = byte == 0 ? zeros + 1 : 0
    }
    return unit
  }

  /// Puts `unit` in front of the picture in one sample of length-prefixed units.
  private func insert(_ unit: Data, into sample: Data) -> Data {
    let bytes = Array(sample)
    var offset = 0
    while offset + 5 <= bytes.count {
      let type = bytes[offset + 4] & 0x1F
      if type == 1 || type == 5 { break }
      offset += 4 + bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
    }
    offset = min(offset, bytes.count)
    var result = Data(bytes[..<offset])
    withUnsafeBytes(of: UInt32(unit.count).bigEndian) { result.append(contentsOf: $0) }
    result.append(unit)
    result.append(contentsOf: bytes[offset...])
    return result
  }

  private func sampleBuffer(_ data: Data, like sample: CMSampleBuffer) throws -> CMSampleBuffer {
    var block: CMBlockBuffer?
    #expect(CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
      blockBufferOut: &block
    ) == kCMBlockBufferNoErr)
    let buffer = try #require(block)
    let copied = data.withUnsafeBytes {
      CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: data.count)
    }
    #expect(copied == kCMBlockBufferNoErr)
    var timing = CMSampleTimingInfo()
    #expect(CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr)
    var length = data.count
    var result: CMSampleBuffer?
    #expect(CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: CMSampleBufferGetFormatDescription(sample),
      sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
      sampleSizeEntryCount: 1, sampleSizeArray: &length, sampleBufferOut: &result
    ) == noErr)
    return try #require(result)
  }

  /// Two grey seconds at 10 frames per second. Every picture carries the reading of its second.
  func makeRecording(at url: URL, in folder: URL) async throws {
    let silent = folder.appendingPathComponent("silent.mov")
    try await TestVideoCopies.write(at: silent, duration: 2, size: size, fill: 90, everyFrameIsKey: true)
    let asset = AVURLAsset(url: silent)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let format = try #require(try await track.load(.formatDescriptions).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
    input.expectsMediaDataInRealTime = false
    writer.add(input)
    try #require(reader.startReading(), "\(String(describing: reader.error))")
    try writer.startTestMovie()
    while let sample = output.copyNextSampleBuffer() {
      guard CMSampleBufferGetNumSamples(sample) == 1, let data = try CMSampleBufferGetDataBuffer(sample)?.dataBytes() else { continue }
      let isFirst = CMSampleBufferGetPresentationTimeStamp(sample).seconds < 0.95
      let unit = telemetryUnit(isFirst ? firstSecond : secondSecond)
      let picture = try sampleBuffer(insert(unit, into: data), like: sample)
      try await writer.appendTestPicture(to: input) { input.append(picture) }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
    try await writer.finishTestMovie()

    let telemetry = try TelemetryParser.parseTimeline(url: url)
    try #require(telemetry.frames.count == 20, "every picture has its reading: \(telemetry.frames.count)")
    #expect(telemetry.frames.allSatisfy { !$0.isTimeEstimated })
    #expect(telemetry.frames.first?.sei == firstSecond && telemetry.frames.last?.sei == secondSecond)
  }

  // MARK: The panel that should be there

  private func rows(_ sei: SeiMetadata, at seconds: Double, timeZone: TimeZone) -> [TelemetryPanelRow] {
    let timeline = TelemetryTimeline(frames: [TelemetryFrame(timestampMs: seconds * 1000, sei: sei)])
    return TelemetryPanelRow.rows(
      reading: .resolve(timeline: timeline, source: nil, localSeconds: seconds),
      timestampText: EngravedClock(timeZone: timeZone).text(start.addingTimeInterval(seconds)),
      mode: .detailed, speedUnit: .kilometersPerHour
    )
  }

  /// The panel on a plain picture of `level`, and its place with a top-left origin.
  private func drawn(_ rows: [TelemetryPanelRow], on level: Int, like picture: MoviePicture) throws -> (picture: MoviePicture, panel: CGRect) {
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(
      data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: picture.width * 4,
      space: sRGB,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ))
    let count = picture.width * picture.height
    let grey = UInt32(level)
    let pixels = try #require(context.data).bindMemory(to: UInt32.self, capacity: count)
    pixels.update(repeating: 0xFF00_0000 | grey << 16 | grey << 8 | grey, count: count)
    let canvas = CGSize(width: picture.width, height: picture.height)
    let panel = TelemetryPanelRenderer().draw(rows: rows, canvas: canvas, in: context).panel
    let bytes = UnsafeRawBufferPointer(start: pixels, count: count * 4)
    return (
      MoviePicture(width: picture.width, height: picture.height, seconds: picture.seconds, bgra: Array(bytes)),
      CGRect(x: panel.minX, y: canvas.height - panel.maxY, width: panel.width, height: panel.height)
    )
  }

  /// Pixels of `area` that clearly differ between the two pictures.
  private func differences(_ a: MoviePicture, _ b: MoviePicture, in area: CGRect) -> Int {
    var count = 0
    for y in Int(area.minY)..<Int(area.maxY) {
      for x in Int(area.minX)..<Int(area.maxX) where abs(a.level(x, y) - b.level(x, y)) > 60 { count += 1 }
    }
    return count
  }

  private func assertPanel(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let clip = root.url.appendingPathComponent("front.mov")
    try await makeRecording(at: clip, in: root.url)
    let zone = zoneUnlikeThisComputers(at: start)
    let set = ClipSet(
      timestamp: "a", date: start, duration: 2, files: [.front: clip], cameraDurations: [.front: 2], naturalSizes: [.front: size]
    )
    let output = root.url.appendingPathComponent("out.mp4")
    let export = try TestExport(
      sets: [set], cameras: [.front], from: 0, to: 2, output: output,
      overlay: ExportOverlayOptions(telemetryHUD: true, telemetryHUDMode: .detailed, speedUnit: .kilometersPerHour),
      timeZone: zone
    )
    export.controller.exportFaults.forceCPUComposite = forceCPU
    #expect(try await export.run().phase == .completed)
    export.expectPath(forceCPU: forceCPU)

    let moments = [0.5, 1.5]
    let pictures = try await MovieReader.pictures(of: output) { picture in
      moments.contains { abs($0 - picture.seconds) <= 0.5 / ExportFrameRate.defaultFPS } ? picture : nil
    }.compactMap { $0 }
    try #require(pictures.count == 2)
    let tile = try export.cell(.front)

    for (index, picture) in pictures.enumerated() {
      let level = picture.level(Int(tile.maxX) - 20, Int(tile.maxY) - 20)
      #expect(abs(level - 90) <= 10)
      let readings = [firstSecond, secondSecond]
      let right = try drawn(rows(readings[index], at: moments[index], timeZone: zone), on: level, like: picture)
      let wrongs = [
        "the other moment": rows(readings[1 - index], at: moments[1 - index], timeZone: zone),
        "this computer's clock": rows(readings[index], at: moments[index], timeZone: .current)
      ]
      let error = differences(picture, right.picture, in: right.panel)
      #expect(Double(error) < 0.005 * right.panel.width * right.panel.height, "\(error) pixels of the panel differ at \(picture.seconds)")
      for (name, wrongRows) in wrongs {
        let wrong = try drawn(wrongRows, on: level, like: picture)
        #expect(differences(picture, wrong.picture, in: right.panel) > 40 + 2 * error, "the panel is not that of \(name)")
      }

      // The rest of the picture is as it was recorded.
      let panel = right.panel.insetBy(dx: -4, dy: -4)
      var changed = 0
      for y in stride(from: Int(tile.minY) + 2, to: Int(tile.maxY) - 2, by: 3) {
        for x in stride(from: Int(tile.minX) + 2, to: Int(tile.maxX) - 2, by: 3)
        where !panel.contains(CGPoint(x: x, y: y)) && abs(picture.level(x, y) - level) > 8 { changed += 1 }
      }
      #expect(changed == 0, "\(changed) pixels outside the panel changed at \(picture.seconds)")
    }
  }

  @Test(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
  func theMovieCarriesThePanelOfEachMomentWithMetal() async throws {
    try await assertPanel(forceCPU: false)
  }

  @Test func theMovieCarriesThePanelOfEachMomentOnTheCPU() async throws {
    try await assertPanel(forceCPU: true)
  }

  // MARK: Stopping while the telemetry is read

  /// `forceCPU` for each path that this computer has.
  nonisolated private static let paths = TestHardware.hasMetal ? [false, true] : [true]

  /// Two clips of one second. The export is stopped just before the telemetry of clip
  /// `number` is read, which on a slow drive can take long.
  private func stoppedExport(in root: URL, beforeReading number: Int, forceCPU: Bool) async throws -> TestExport {
    var sets: [ClipSet] = []
    let source = root.appendingPathComponent("recordings", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    for index in 0..<2 {
      let url = source.appendingPathComponent("front-\(index).mov")
      try await TestVideoCopies.write(at: url, duration: 1, size: size, fill: 90, framesPerSecond: 20)
      sets.append(ClipSet(
        timestamp: "\(index)", date: start.addingTimeInterval(Double(index)), duration: 1, files: [.front: url],
        cameraDurations: [.front: 1], naturalSizes: [.front: size], cameraFrameRates: [.front: 20]
      ))
    }
    let export = try TestExport(
      sets: sets, cameras: [.front], from: 0, to: 2, output: root.appendingPathComponent("out.mp4"),
      overlay: ExportOverlayOptions(telemetryHUD: true), evidenceRoots: [source]
    )
    let controller = export.controller
    controller.exportFaults.forceCPUComposite = forceCPU
    let clip = "front-\(number).mov"
    controller.exportFaults.onTelemetryRead = { [weak controller] url in
      guard let controller, url.lastPathComponent == clip else { return }
      DispatchQueue.main.sync { controller.cancelExport() }
    }
    let stopped = LockedBox<[String]>([])
    controller.exportFaults.onTelemetryReadStopped = { url in stopped.update { $0.append(url.lastPathComponent) } }
    #expect(try await export.run().phase == .cancelled)
    // The read itself ended; the export did not only stop after the whole of it.
    #expect(stopped.value == [clip])
    let manifest = EvidenceExporter.manifestURL(for: export.request.outputURL)
    #expect(!FileManager.default.fileExists(atPath: manifest.path))
    #expect(!FileManager.default.fileExists(atPath: export.request.outputURL.path))
    #expect(!controller.log.contains("telemetry_incomplete"), "a stopped read says nothing about the clip")
    return export
  }

  @Test(arguments: paths)
  func stoppingInTheFirstReadLeavesNoVideoAndTheExportCanBeRepeated(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let export = try await stoppedExport(in: root.url, beforeReading: 0, forceCPU: forceCPU)
    // The frame whose telemetry was being read is not in a partial video.
    #expect(export.controller.currentJob?.savedOutputURLs.isEmpty == true)
    #expect(export.controller.currentJob?.savedDuration == nil)

    export.controller.exportFaults.onTelemetryRead = nil
    #expect(try await export.run().phase == .completed)
    export.expectPath(forceCPU: forceCPU)
    #expect(FileManager.default.fileExists(atPath: EvidenceExporter.manifestURL(for: export.request.outputURL).path))
  }

  @Test(arguments: paths)
  func stoppingInALaterReadKeepsTheFramesBeforeIt(forceCPU: Bool) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let export = try await stoppedExport(in: root.url, beforeReading: 1, forceCPU: forceCPU)
    let job = try #require(export.controller.currentJob)
    let partial = try #require(job.savedOutputURLs.first)
    let times = try await MovieReader.pictures(of: partial) { $0.seconds }
    // At most the last prepared frame can still be waiting to be written.
    #expect((19...20).contains(times.count))
    #expect(times.enumerated().allSatisfy { abs($0.element - Double($0.offset) / 20) < 0.002 })
    let length = try await MovieReader.seconds(of: partial)
    #expect(abs(length - 1) < 0.06, "the first clip and nothing of the second: \(length)")
  }
}
