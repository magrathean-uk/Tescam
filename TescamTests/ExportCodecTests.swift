import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Testing
import VideoToolbox
@testable import Tescam

/// Which video encoders the computer that runs the tests has. A virtual Mac may
/// have only software ones.
nonisolated enum TestVideoEncoder {
  static func exists(_ codec: CMVideoCodecType, hardware: Bool) -> Bool {
    let specification = hardware
      ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
      : nil
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault, width: 640, height: 480, codecType: codec,
      encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &session
    )
    if let session { VTCompressionSessionInvalidate(session) }
    return status == noErr
  }

  static let hasHEVC = exists(kCMVideoCodecType_HEVC, hardware: false)
  static let hasH264 = exists(kCMVideoCodecType_H264, hardware: false)
  static let hasHardwareHEVC = exists(kCMVideoCodecType_HEVC, hardware: true)
  static let hasHardwareH264 = exists(kCMVideoCodecType_H264, hardware: true)

  /// The recordings of these tests are H.264, whichever codec the export has.
  static let needsH264: Comment = "This computer has no H.264 encoder to make the recording."
}

/// The settings themselves. No encoder is opened, so this runs on a virtual Mac as well.
struct MovieEncoderSettingsTests {
  private typealias Platform = MovieEncoderSettings.Platform

  private func settings(_ preset: ExportPreset, on platform: Platform, software: Bool) -> [String: Any] {
    MovieEncoderSettings.output(
      size: CGSize(width: 640, height: 480), preset: preset, frameRate: 24, allowSoftwareEncoder: software,
      platform: platform
    )
  }

  @Test(arguments: [ExportPreset.maxQualityHEVC, .maxQualityH264])
  func onlyAMacWithoutTheFallbackMustEncodeInHardware(preset: ExportPreset) {
    let hardware = [
      kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
    ]
    for platform in Platform.allCases {
      for software in [false, true] {
        let expected = platform == .mac && !software ? hardware : nil
        let settings = settings(preset, on: platform, software: software)
        #expect(settings["AVVideoEncoderSpecification"] == nil)
        #expect(settings[AVVideoEncoderSpecificationKey] as? [String: Bool] == expected, "\(platform), \(software)")
        #expect((settings[AVVideoEncoderSpecificationKey] == nil) == (expected == nil), "\(platform), \(software)")
        // The size check before an export opens its encoder with the same answer.
        let checked = MovieEncoderSettings.specification(on: platform, allowSoftwareEncoder: software)
        #expect(checked as? [String: Bool] == expected, "\(platform), \(software)")
        let codec: AVVideoCodecType = preset == .maxQualityH264 ? .h264 : .hevc
        #expect(settings[AVVideoCodecKey] as? String == codec.rawValue)
      }
    }
  }

  @Test func theAppItselfAsksForHardwareOnAMac() {
    #expect(Platform.current == .mac)
    #expect(!ExportFaultInjection().allowSoftwareEncoder)
  }
}

/// The two codecs the app offers, from the selection to the finished .mp4 file.
@MainActor
struct ExportCodecTests {
  private let tile = CGSize(width: 320, height: 240)
  private let greys: [Camera: UInt8] = [.back: 90, .left_repeater: 150, .right_repeater: 210]

  /// Four cameras of 2 s at 24 frames per second. The front one shows its frame number.
  private func recording(in folder: URL) async throws -> ClipSet {
    var files: [Camera: URL] = [:]
    for camera in Camera.hw3ClassicOrder {
      let url = folder.appendingPathComponent("\(camera.rawValue).mov")
      try await makeVideo(
        at: url, duration: 2, size: tile, fill: greys[camera], framesPerSecond: 24,
        paint: camera == .front ? CodedPicture.painter(clip: 1, size: tile) : nil
      )
      files[camera] = url
    }
    return ClipSet(
      timestamp: "a", date: Date(timeIntervalSince1970: 1_775_650_200), duration: 2, files: files,
      cameraDurations: files.mapValues { _ in 2 }, naturalSizes: files.mapValues { _ in tile },
      cameraFrameRates: files.mapValues { _ in 24 }
    )
  }

  /// Codec, colour tags and what each picture shows. The range starts at 0.5 s.
  private func check(_ movie: URL, of export: TestExport, codec: CMVideoCodecType, frames: Int) async throws {
    let track = try #require(try await AVURLAsset(url: movie).loadTracks(withMediaType: .video).first)
    let description = try #require(try await track.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(description) == codec)
    func tag(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(description, extensionKey: key) as? String }
    #expect(tag(kCMFormatDescriptionExtension_ColorPrimaries) == kCMFormatDescriptionColorPrimaries_ITU_R_709_2 as String)
    #expect(tag(kCMFormatDescriptionExtension_TransferFunction) == kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
    #expect(tag(kCMFormatDescriptionExtension_YCbCrMatrix) == kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String)

    let front = try export.cell(.front)
    let plain = try greys.map { (camera: $0.key, grey: Int($0.value), cell: try export.cell($0.key)) }
    let canvas = export.plan.canvasSize
    let shown = try await MovieReader.pictures(of: movie) { picture in
      #expect(CGSize(width: picture.width, height: picture.height) == canvas)
      for item in plain {
        let level = picture.level(Int(item.cell.midX), Int(item.cell.midY))
        #expect(abs(level - item.grey) <= 15, "\(item.camera) at \(picture.seconds): \(level)")
      }
      return CodedPicture(picture, in: front)
    }
    #expect(shown == (0..<frames).map { CodedPicture(clip: 1, frame: 12 + $0) })
    let length = try await MovieReader.seconds(of: movie)
    #expect(abs(length - Double(frames) / 24) <= 0.05)
  }

  private func assertCodec(_ preset: ExportPreset, _ codec: CMVideoCodecType) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let set = try await recording(in: root.url)
    let cameras = Set(Camera.hw3ClassicOrder)

    let output = root.url.appendingPathComponent("whole.mp4")
    let whole = try TestExport(sets: [set], cameras: cameras, from: 0.5, to: 1.5, preset: preset, output: output)
    let job = try await whole.run()
    #expect(job.phase == .completed, "\(job.failureReason ?? "")")
    #expect(job.presentation.title == "Export Complete")
    #expect(job.savedOutputURLs == [output])
    try await check(output, of: whole, codec: codec, frames: 24)

    // Stopped while the writer makes the render wait, after ten frames at the latest.
    // The partial movie can be played and holds exactly the frames it is said to have.
    let chosen = root.url.appendingPathComponent("stopped.mp4")
    let stopped = try TestExport(sets: [set], cameras: cameras, from: 0.5, to: 1.5, preset: preset, output: chosen)
    let controller = stopped.controller
    controller.exportFaults.writerNotReadyAfterFrames = 10
    controller.exportTestHook = { stage in
      if stage == "writerWaiting" { DispatchQueue.main.sync { controller.cancelExport() } }
    }
    let partialJob = try await stopped.run()
    #expect(partialJob.phase == .cancelled)
    let partial = try #require(partialJob.savedOutputURLs.first)
    #expect(partial.lastPathComponent.hasPrefix("stopped_partial_") && partial.pathExtension == "mp4")
    #expect(!FileManager.default.fileExists(atPath: chosen.path))
    let frames = try Int((#require(partialJob.savedDuration) * 24).rounded())
    #expect((1...10).contains(frames))
    try await check(partial, of: stopped, codec: codec, frames: frames)
  }

  @Test(
    .enabled(if: TestVideoEncoder.hasH264, TestVideoEncoder.needsH264),
    .enabled(if: TestVideoEncoder.hasHEVC, "This computer has no H.265 encoder.")
  )
  func anH265ExportHasTheRightCodecColoursAndPictures() async throws {
    try await assertCodec(.maxQualityHEVC, kCMVideoCodecType_HEVC)
  }

  @Test(.enabled(if: TestVideoEncoder.hasH264, "This computer has no H.264 encoder."))
  func anH264ExportHasTheRightCodecColoursAndPictures() async throws {
    try await assertCodec(.maxQualityH264, kCMVideoCodecType_H264)
  }

  // The tests above also accept a software encoder. The app does not. Each codec has a
  // test of its own, so a Mac with hardware for only one of them still checks that one.

  @Test(
    .enabled(if: TestVideoEncoder.hasH264, TestVideoEncoder.needsH264),
    .enabled(if: TestVideoEncoder.hasHardwareHEVC, "This computer has no hardware encoder for H.265.")
  )
  func anH265HardwareEncoderTakesTheSettingsOfTheApp() async throws {
    try await assertHardwareExport(.maxQualityHEVC)
  }

  @Test(
    .enabled(if: TestVideoEncoder.hasH264, TestVideoEncoder.needsH264),
    .enabled(if: TestVideoEncoder.hasHardwareH264, "This computer has no hardware encoder for H.264.")
  )
  func anH264HardwareEncoderTakesTheSettingsOfTheApp() async throws {
    try await assertHardwareExport(.maxQualityH264)
  }

  private func assertHardwareExport(_ preset: ExportPreset) async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let set = try await recording(in: root.url)
    let output = root.url.appendingPathComponent("hardware.mp4")
    let export = try TestExport(
      sets: [set], cameras: Set(Camera.hw3ClassicOrder), from: 0.5, to: 1, preset: preset, output: output
    )
    export.controller.exportFaults.allowSoftwareEncoder = false
    let job = try await export.run()
    #expect(job.phase == .completed, "\(job.failureReason ?? "")")
    let length = try await MovieReader.seconds(of: output)
    #expect(abs(length - 0.5) <= 0.05)
  }
}
