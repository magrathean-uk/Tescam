import AVFoundation
import CoreGraphics
import Foundation
import Metal
import MetalKit
import Testing
@testable import Tescam

struct PreviewOrientationTests {
  private let natural = CGSize(width: 320, height: 180)
  // Transforms as AVFoundation reports them for the display matrices ffmpeg writes
  // (-display_rotation 90, with and without -display_hflip; 180).
  private let rotate90 = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
  private let rotate90Mirrored = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0)
  private let rotate180 = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0)

  private func corners(_ t: CGAffineTransform) -> (tl: CGPoint, tr: CGPoint, bl: CGPoint, br: CGPoint) {
    (PreviewOrientation.uprightPoint(CGPoint(x: 0, y: 0), natural: natural, transform: t),
     PreviewOrientation.uprightPoint(CGPoint(x: 320, y: 0), natural: natural, transform: t),
     PreviewOrientation.uprightPoint(CGPoint(x: 0, y: 180), natural: natural, transform: t),
     PreviewOrientation.uprightPoint(CGPoint(x: 320, y: 180), natural: natural, transform: t))
  }

  @Test func uprightSizeSwapsForQuarterTurnsOnly() {
    #expect(PreviewOrientation.presentationSize(natural: natural, transform: .identity) == CGSize(width: 320, height: 180))
    #expect(PreviewOrientation.presentationSize(natural: natural, transform: rotate90) == CGSize(width: 180, height: 320))
    #expect(PreviewOrientation.presentationSize(natural: natural, transform: rotate90Mirrored) == CGSize(width: 180, height: 320))
    #expect(PreviewOrientation.presentationSize(natural: natural, transform: rotate180) == CGSize(width: 320, height: 180))
  }

  /// The index and the export plan use `displayedSize`, the decoders `presentationSize`.
  @Test func plansAndDecodersTakeTheSameWholePixels() {
    // Sample aspect ratios can leave a fraction in the natural size.
    let sizes = [natural, CGSize(width: 479.6, height: 270.4), CGSize(width: 639.5, height: 360), CGSize(width: 0.3, height: 180)]
    let transforms = [
      CGAffineTransform.identity, rotate90, rotate90Mirrored, rotate180, CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0),
      CGAffineTransform(rotationAngle: .pi / 4), CGAffineTransform(rotationAngle: 0.1).scaledBy(x: -1, y: 1)
    ]
    for size in sizes {
      for transform in transforms {
        let shown = PreviewOrientation.displayedSize(natural: size, transform: transform)
        #expect(shown == PreviewOrientation.presentationSize(natural: size, transform: transform), "\(size) \(transform)")
        #expect(shown.width == shown.width.rounded() && shown.height == shown.height.rounded())
      }
    }
    #expect(PreviewOrientation.displayedSize(natural: sizes[1], transform: rotate90) == CGSize(width: 270, height: 480))
    // The whole turned picture, not the 99 x 354 that its transformed corner alone gives.
    let turned = PreviewOrientation.displayedSize(natural: natural, transform: CGAffineTransform(rotationAngle: .pi / 4))
    #expect(turned == CGSize(width: 354, height: 354))
  }

  @Test func aFileWithoutAUsableSizeHasNone() {
    let flat = CGAffineTransform(a: 1, b: 0, c: 0, d: 0, tx: 0, ty: 0)
    #expect(PreviewOrientation.displayedSize(natural: .zero, transform: .identity) == .zero)
    #expect(PreviewOrientation.displayedSize(natural: natural, transform: flat) == .zero)
    #expect(PreviewOrientation.displayedSize(natural: CGSize(width: CGFloat.nan, height: 180), transform: .identity) == .zero)
    #expect(PreviewOrientation.displayedSize(natural: CGSize(width: CGFloat.infinity, height: 180), transform: .identity) == .zero)
  }

  @Test func storedCornersLandWhereTheSeekImageShowsThem() {
    // Stored top-left carries the red mark in the synthetic clip. Measured seek images:
    // rot90 -> red bottom-left, rot90+mirror -> red bottom-right, rot180 -> red bottom-right.
    let r90 = corners(rotate90)
    #expect(r90.tl == CGPoint(x: 0, y: 320))
    #expect(r90.tr == CGPoint(x: 0, y: 0))
    #expect(r90.bl == CGPoint(x: 180, y: 320))
    #expect(r90.br == CGPoint(x: 180, y: 0))
    let mirrored = corners(rotate90Mirrored)
    #expect(mirrored.tl == CGPoint(x: 180, y: 320))
    #expect(mirrored.tr == CGPoint(x: 180, y: 0))
    #expect(mirrored.bl == CGPoint(x: 0, y: 320))
    #expect(mirrored.br == CGPoint(x: 0, y: 0))
    let r180 = corners(rotate180)
    #expect(r180.tl == CGPoint(x: 320, y: 180))
    #expect(r180.br == CGPoint(x: 0, y: 0))
  }

  @Test func normalizedTransformFillsTheUprightImageExactly() {
    for t in [CGAffineTransform.identity, rotate90, rotate90Mirrored, rotate180] {
      let size = PreviewOrientation.presentationSize(natural: natural, transform: t)
      let rect = CGRect(origin: .zero, size: natural).applying(PreviewOrientation.normalizedTransform(natural: natural, transform: t))
      #expect(abs(rect.minX) < 1e-9 && abs(rect.minY) < 1e-9)
      #expect(abs(rect.width - size.width) < 1e-9 && abs(rect.height - size.height) < 1e-9)
    }
    #expect(PreviewOrientation.isUpright(.identity))
    #expect(!PreviewOrientation.isUpright(rotate90))
  }

  // MARK: seek image and continuous playback agree (needs ffmpeg and a Metal device)

  private func makeClip(_ url: URL, displayArgs: [String]) throws -> Bool {
    guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return false }
    let plain = url.deletingLastPathComponent().appendingPathComponent("plain-\(url.lastPathComponent)")
    let marks = "color=c=0x808080:s=320x180:r=30:d=2,drawbox=x=0:y=0:w=60:h=40:color=red:t=fill,drawbox=x=300:y=0:w=20:h=20:color=lime:t=fill,drawbox=x=0:y=160:w=30:h=20:color=blue:t=fill"
    func run(_ args: [String]) throws -> Bool {
      let p = Process(); p.executableURL = URL(fileURLWithPath: ffmpeg); p.arguments = ["-v", "error", "-y"] + args
      try p.run(); p.waitUntilExit(); return p.terminationStatus == 0
    }
    guard try run(["-f", "lavfi", "-i", marks, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "ultrafast", "-g", "30", "-bf", "0", plain.path]) else { return false }
    return try run(displayArgs + ["-i", plain.path, "-c", "copy", url.path])
  }

  private func rgb(_ texture: MTLTexture, _ x: Int, _ y: Int) -> [Int] {
    var px = [UInt8](repeating: 0, count: 4)
    texture.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return [Int(px[2]), Int(px[1]), Int(px[0])]
  }

  private func cornerColours(_ texture: MTLTexture, inset: Int = 5) -> [[Int]] {
    let w = texture.width, h = texture.height
    return [rgb(texture, inset, inset), rgb(texture, w - inset, inset), rgb(texture, inset, h - inset), rgb(texture, w - inset, h - inset)]
  }

  @Test func reducedFramesKeepTheirShapeAndNeverGrow() {
    let native = CGSize(width: 1280, height: 960)
    #expect(PreviewOrientation.reducedSize(native: native, bound: CGSize(width: 384, height: 320)) == CGSize(width: 384, height: 288))
    #expect(PreviewOrientation.reducedSize(native: native, bound: CGSize(width: 1280, height: 320)) == CGSize(width: 428, height: 320))
    #expect(PreviewOrientation.reducedSize(native: native, bound: CGSize(width: 2048, height: 1152)) == native)
    #expect(PreviewOrientation.reducedSize(native: native, bound: .zero) == native)
  }

  @Test func playbackFramesMatchSeekImagesForRotatedAndMirroredClips() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    var textureCache: CVMetalTextureCache?
    CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    let cache = try #require(textureCache)
    let dir = try TemporaryDirectory.make()
    defer { try? dir.remove() }

    let cases: [(name: String, args: [String], size: CGSize)] = [
      ("rot90.mp4", ["-display_rotation:v:0", "90"], CGSize(width: 180, height: 320)),
      ("rot90flip.mp4", ["-display_rotation:v:0", "90", "-display_hflip:v:0"], CGSize(width: 180, height: 320)),
      ("rot180.mp4", ["-display_rotation:v:0", "180"], CGSize(width: 320, height: 180)),
      ("plain.mp4", [], CGSize(width: 320, height: 180)),
    ]
    for item in cases {
      let url = dir.url.appendingPathComponent(item.name)
      guard try makeClip(url, displayArgs: item.args) else { Issue.record("ffmpeg unavailable: \(item.name) not generated"); return }

      // Seek path: the exact image-generator route, paused.
      let seeker = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil)
      let snap = PlaybackSnapshot(loadEpoch: 1, seekGeneration: 1, itemSeconds: 0.5, isPlaying: false,
                                  files: [.front: url], cameraDurations: [.front: 2], cameraFrameRates: [.front: 30])
      var seekFrame: PreviewFrame?
      for _ in 0..<200 where seekFrame == nil {
        seekFrame = seeker.frame(for: .front, snapshot: snap, onReady: {})
        if seekFrame == nil { try await Task.sleep(nanoseconds: 20_000_000) }
      }
      let seek = try #require(seekFrame).texture

      // Playback path: the sequential reader.
      let decoder = SequentialCameraDecoder(textureCache: cache)
      decoder.reposition(url: url, at: 0.4)
      var playFrame: PreviewFrame?
      for _ in 0..<300 where playFrame == nil {
        playFrame = decoder.requestFrame(url: url, at: 0.5, interval: 1.0 / 30.0, onReady: {})
        if playFrame == nil { try await Task.sleep(nanoseconds: 20_000_000) }
      }
      let play = try #require(playFrame).texture

      // The same frame for a small tile: same picture, fewer pixels.
      decoder.reposition(url: url, at: 0.4, maxSize: CGSize(width: 128, height: 128))
      var smallFrame: PreviewFrame?
      for _ in 0..<300 where smallFrame == nil {
        smallFrame = decoder.requestFrame(url: url, at: 0.5, interval: 1.0 / 30.0, onReady: {})
        if smallFrame == nil { try await Task.sleep(nanoseconds: 20_000_000) }
      }
      let small = try #require(smallFrame)
      decoder.tearDown()
      #expect(!small.isFullQuality)
      #expect(CGSize(width: small.texture.width, height: small.texture.height)
              == (item.size.width > item.size.height ? CGSize(width: 128, height: 72) : CGSize(width: 72, height: 128)), "reduced size \(item.name)")
      let full = cornerColours(play), reduced = cornerColours(small.texture, inset: 3)
      for corner in 0..<4 {
        for channel in 0..<3 {
          #expect(abs(full[corner][channel] - reduced[corner][channel]) <= 25, "\(item.name) corner \(corner) channel \(channel): native \(full[corner]) reduced \(reduced[corner])")
        }
      }

      #expect(CGSize(width: seek.width, height: seek.height) == item.size, "seek size \(item.name)")
      #expect(CGSize(width: play.width, height: play.height) == item.size, "playback size \(item.name)")
      let a = cornerColours(seek), b = cornerColours(play)
      for corner in 0..<4 {
        for channel in 0..<3 {
          #expect(abs(a[corner][channel] - b[corner][channel]) <= 6, "\(item.name) corner \(corner) channel \(channel): seek \(a[corner]) playback \(b[corner])")
        }
      }
    }
  }
}
