import AVFoundation
import Foundation
import CoreGraphics

/// Presentation orientation of a camera's preview, defined once.
///
/// A video track stores pixels in sensor orientation and carries a
/// `preferredTransform` (rotation and/or mirroring). What the viewer shows is
/// the stored frame with that transform applied exactly once, scaled to fit its
/// cell without cropping. The seek path (`AVAssetImageGenerator`, which applies
/// the transform itself) and the playback path (`AVAssetReader`, which does
/// not) must produce the same upright image of the same size; this type holds
/// the geometry both rely on so they cannot drift apart.
///
/// Colour: both paths hand the renderer 8-bit BGRA with the file's own matrix
/// and range already resolved by AVFoundation (measured identical on BT.709,
/// BT.601, full-range and untagged synthetic clips); the shader samples them
/// unchanged. Pixel aspect: AVFoundation's natural size already has the sample
/// aspect ratio applied (a stored 240x270 clip with a 2:1 ratio reports 480x270, and
/// the seek image is 480x270) while a plain reader still returns the stored 240x270;
/// reading through a video composition closes that gap (`pixelAspectScale` says when).
nonisolated enum PreviewOrientation {
  /// Size of the upright image: the transformed natural size, at least 1x1.
  static func presentationSize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
    let rect = CGRect(origin: .zero, size: natural).applying(transform)
    return CGSize(width: max(1, abs(rect.width).rounded()), height: max(1, abs(rect.height).rounded()))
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
  /// Blocks while the track properties load: call it from a decode thread.
  static func makeReaderOutput(track: AVAssetTrack, settings: [String: Any]) -> AVAssetReaderOutput {
    guard let geometry = loadGeometry(track) else {
      return AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    }
    let stretch = pixelAspectScale(stored: geometry.stored, natural: geometry.natural)
    guard !isUpright(geometry.transform) || !stretch.isIdentity else {
      return AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    }
    let composition = AVMutableVideoComposition()
    composition.renderSize = presentationSize(natural: geometry.natural, transform: geometry.transform)
    composition.frameDuration = geometry.minFrameDuration.isValid && geometry.minFrameDuration.seconds > 0
      ? geometry.minFrameDuration
      : CMTime(value: 1, timescale: 30)
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    // The compositor already works in natural-size space (pixel aspect applied;
    // measured: scaling by the stretch here as well doubled the width), so only the
    // track transform is needed; the composition is what squares the pixels.
    layer.setTransform(normalizedTransform(natural: geometry.natural, transform: geometry.transform), at: .zero)
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = geometry.timeRange
    instruction.layerInstructions = [layer]
    composition.instructions = [instruction]
    let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: settings)
    output.videoComposition = composition
    return output
  }

  private static func loadGeometry(_ track: AVAssetTrack) -> (stored: CGSize, natural: CGSize, transform: CGAffineTransform, minFrameDuration: CMTime, timeRange: CMTimeRange)? {
    let semaphore = DispatchSemaphore(value: 0)
    var result: (stored: CGSize, natural: CGSize, transform: CGAffineTransform, minFrameDuration: CMTime, timeRange: CMTimeRange)?
    Task.detached(priority: .userInitiated) {
      if let loaded = try? await track.load(.naturalSize, .preferredTransform, .minFrameDuration, .timeRange, .formatDescriptions) {
        var stored = loaded.0
        if let description = loaded.4.first {
          let dimensions = CMVideoFormatDescriptionGetDimensions(description)
          if dimensions.width > 0, dimensions.height > 0 {
            stored = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
          }
        }
        result = (stored, loaded.0, loaded.1, loaded.2, loaded.3)
      }
      semaphore.signal()
    }
    semaphore.wait()
    return result
  }
}
