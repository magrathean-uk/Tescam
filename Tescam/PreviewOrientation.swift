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
/// unchanged. Pixel aspect other than 1:1 is not corrected in the preview.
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
}
