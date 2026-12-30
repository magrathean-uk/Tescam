import AVFoundation
import Foundation
import CoreGraphics

/// Presentation orientation of a camera's preview, defined once.
///
/// A video track stores pixels in sensor orientation and carries a
/// `preferredTransform` (rotation and/or mirroring). What the viewer shows is
/// the stored frame with that transform applied exactly once, scaled to fit its
/// cell without cropping. The seek generator applies whole quarter turns.
/// For other angles it uses the same composition as playback and export.
///
/// Colour: both paths hand the renderer 8-bit BGRA with the file's own matrix
/// and range already resolved by AVFoundation (measured identical on BT.709,
/// BT.601, full-range and untagged synthetic clips); the shader samples them
/// unchanged. Pixel aspect: AVFoundation's natural size already has the sample
/// aspect ratio applied (a stored 240x270 clip with a 2:1 ratio reports 480x270, and
/// the seek image is 480x270) while a plain reader still returns the stored 240x270;
/// reading through a video composition closes that gap (`pixelAspectScale` says when).
nonisolated enum PreviewOrientation {
  /// Bound the whole turned picture. Keep the fractional natural size (including
  /// pixel aspect) up to this point. The CLI also rounds a half to the even pixel.
  static func displayedSize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
    guard natural.width.isFinite, natural.height.isFinite, natural.width > 0, natural.height > 0,
          [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite)
    else { return .zero }
    let bounds = CGRect(origin: .zero, size: natural).applying(transform)
    guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return .zero }
    return CGSize(
      width: max(1, bounds.width.rounded(.toNearestOrEven)),
      height: max(1, bounds.height.rounded(.toNearestOrEven))
    )
  }

  /// A decoder needs at least one pixel, even when the index has no usable size.
  static func presentationSize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
    let size = displayedSize(natural: natural, transform: transform)
    return size == .zero ? CGSize(width: 1, height: 1) : size
  }

  static func isOblique(_ transform: CGAffineTransform) -> Bool {
    !(transform.b == 0 && transform.c == 0 || transform.a == 0 && transform.d == 0)
  }

  /// The track transform moved so the upright image's top-left is the origin
  /// (a rotation alone leaves it at negative coordinates).
  static func normalizedTransform(natural: CGSize, transform: CGAffineTransform) -> CGAffineTransform {
    let rect = CGRect(origin: .zero, size: natural).applying(transform)
    return transform.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
  }

  /// True when stored pixels are already upright and need no composition.
  static func isUpright(_ transform: CGAffineTransform) -> Bool {
    transform.isIdentity
  }

  /// Where a stored pixel position ends up in the upright image.
  static func uprightPoint(_ point: CGPoint, natural: CGSize, transform: CGAffineTransform) -> CGPoint {
    point.applying(normalizedTransform(natural: natural, transform: transform))
  }

  /// Stretch from stored pixels to AVFoundation's natural size (which includes the
  /// sample aspect ratio); identity for square pixels. Only its being the identity
  /// matters to `makeReaderOutput`: a non-square clip must go through a composition. Within half a pixel counts
  /// as equal, so odd-sized clips are not resampled for nothing.
  static func pixelAspectScale(stored: CGSize, natural: CGSize) -> CGAffineTransform {
    guard stored.width > 0, stored.height > 0, natural.width > 0, natural.height > 0,
          abs(stored.width - natural.width) > 0.5 || abs(stored.height - natural.height) > 0.5 else {
      return .identity
    }
    return CGAffineTransform(scaleX: natural.width / stored.width, y: natural.height / stored.height)
  }

  /// A reader output for `track` that delivers upright, square-pixel frames: the
  /// stored-to-natural stretch and the track's own transform are applied once,
  /// through a video composition, when the stored pixels are not already in the
  /// presented form (the preview playback reader and both export decoders use
  /// this, so every consumer of decoded frames sees the same picture as the seek
  /// image). Plain tracks keep the plain, cheaper output. Frame size is the
  /// presentation size; BGRA values are whatever AVFoundation resolves from the
  /// file's own matrix and range.
  ///
  /// `bound` reduces the frames to cover no more than that size (`.zero` keeps the
  /// native one); `reduced` tells whether they are smaller than the presentation size.
  ///
  /// Blocks while the track properties load: call it from a decode thread.
  static func makeReaderOutput(
    track: AVAssetTrack,
    settings: [String: Any],
    bound: CGSize = .zero
  ) -> (output: AVAssetReaderOutput, reduced: Bool) {
    let geometry = BlockingLoad.value(from: track) { await readGeometry($0) }
    return makeReaderOutput(track: track, geometry: geometry, settings: settings, bound: bound)
  }

  /// The same for an export, which gives up on a track that does not answer.
  static func makeReaderOutput(
    track: AVAssetTrack,
    settings: [String: Any],
    bound: CGSize,
    url: URL,
    wait: ExportWait?
  ) throws -> (output: AVAssetReaderOutput, reduced: Bool) {
    let geometry = try BlockingLoad.value(from: track, .geometry, of: url, within: wait) { await readGeometry($0) }
    return makeReaderOutput(track: track, geometry: geometry, settings: settings, bound: bound)
  }

  private typealias Geometry = (
    stored: CGSize, natural: CGSize, transform: CGAffineTransform, minFrameDuration: CMTime, timeRange: CMTimeRange
  )

  private static func makeReaderOutput(
    track: AVAssetTrack,
    geometry: Geometry?,
    settings: [String: Any],
    bound: CGSize
  ) -> (output: AVAssetReaderOutput, reduced: Bool) {
    guard let geometry else {
      return (AVAssetReaderTrackOutput(track: track, outputSettings: settings), false)
    }
    let native = presentationSize(natural: geometry.natural, transform: geometry.transform)
    let size = reducedSize(native: native, bound: bound)
    let reduced = size != native
    let stretch = pixelAspectScale(stored: geometry.stored, natural: geometry.natural)
    guard !isUpright(geometry.transform) || !stretch.isIdentity else {
      var settings = settings
      if reduced {
        settings[kCVPixelBufferWidthKey as String] = Int(size.width)
        settings[kCVPixelBufferHeightKey as String] = Int(size.height)
      }
      return (AVAssetReaderTrackOutput(track: track, outputSettings: settings), reduced)
    }
    let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: settings)
    output.videoComposition = composition(
      track: track, natural: geometry.natural, transform: geometry.transform, size: size,
      minFrameDuration: geometry.minFrameDuration, timeRange: geometry.timeRange
    )
    return (output, reduced)
  }

  /// Seek and continuous playback need the same canvas for an oblique transform.
  static func composition(
    track: AVAssetTrack, natural: CGSize, transform: CGAffineTransform, size: CGSize,
    minFrameDuration: CMTime, timeRange: CMTimeRange
  ) -> AVVideoComposition {
    let native = presentationSize(natural: natural, transform: transform)
    var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
    // The compositor already works in natural-size space (pixel aspect applied;
    // measured: scaling by the stretch here as well doubled the width), so only the
    // track transform is needed; the composition is what squares the pixels.
    let upright = normalizedTransform(natural: natural, transform: transform)
    let scale = CGAffineTransform(scaleX: size.width / native.width, y: size.height / native.height)
    layer.setTransform(size == native ? upright : upright.concatenating(scale), at: .zero)
    let instruction = AVVideoCompositionInstruction.Configuration(
      layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
      timeRange: timeRange
    )
    let composition = AVVideoComposition.Configuration(
      frameDuration: minFrameDuration.isValid && minFrameDuration.seconds > 0
        ? minFrameDuration
        : CMTime(value: 1, timescale: 30),
      instructions: [AVVideoCompositionInstruction(configuration: instruction)],
      renderSize: size
    )
    return AVVideoComposition(configuration: composition)
  }

  /// Largest size with the shape of `native` that fits `bound`, in whole even
  /// pixels and never above `native`; `.zero` means no bound.
  static func reducedSize(native: CGSize, bound: CGSize) -> CGSize {
    guard bound.width > 0, bound.height > 0, native.width > 0, native.height > 0 else { return native }
    let scale = min(bound.width / native.width, bound.height / native.height)
    guard scale < 1 else { return native }
    func even(_ value: Double, _ limit: Double) -> Double { min(limit, max(2, (value / 2 - 1e-6).rounded(.up) * 2)) }
    return CGSize(
      width: even(native.width * scale, native.width),
      height: even(native.height * scale, native.height)
    )
  }

  private static func readGeometry(_ track: AVAssetTrack) async -> Geometry? {
    guard let loaded = try? await track.load(.naturalSize, .preferredTransform, .minFrameDuration, .timeRange, .formatDescriptions) else { return nil }
    var stored = loaded.0
    if let description = loaded.4.first {
      let dimensions = CMVideoFormatDescriptionGetDimensions(description)
      if dimensions.width > 0, dimensions.height > 0 {
        stored = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
      }
    }
    return (stored, loaded.0, loaded.1, loaded.2, loaded.3)
  }
}
