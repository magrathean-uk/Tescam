import Foundation
import TescamTelemetry
import CoreGraphics
import Combine
import OSLog
import AVFoundation

nonisolated enum Camera: String, CaseIterable, Hashable, Codable {
  case front
  case back
  case left_repeater
  case right_repeater
  case left
  case right
  case left_pillar
  case right_pillar

  static let hw3ClassicOrder: [Camera] = [
    .front,
    .back,
    .left_repeater,
    .right_repeater
  ]

  static let hw4SixCamOrder: [Camera] = [
    .front,
    .back,
    .left_repeater,
    .right_repeater,
    .left_pillar,
    .right_pillar
  ]

  /// The cameras of the six-camera grid in cell order. Six-camera cars write
  /// repeater files; Left and Right take the side cells only where the footage
  /// has them and not the repeater.
  static func sixCamOrder(present: Set<Camera>) -> [Camera] {
    let withoutRepeaters = present.isDisjoint(with: [.left_repeater, .right_repeater])
    let hasPlainSide = !present.isDisjoint(with: [.left, .right])
    func side(_ repeater: Camera, _ plain: Camera) -> Camera {
      let takesPlain = present.contains(plain) || (hasPlainSide && withoutRepeaters)
      return !present.contains(repeater) && takesPlain ? plain : repeater
    }
    return hw4SixCamOrder.map { camera in
      switch camera {
      case .left_repeater: return side(.left_repeater, .left)
      case .right_repeater: return side(.right_repeater, .right)
      default: return camera
      }
    }
  }

  static let mixedOrder: [Camera] = [
    .front,
    .back,
    .left_repeater,
    .right_repeater,
    .left,
    .right,
    .left_pillar,
    .right_pillar
  ]

  var displayName: String {
    switch self {
    case .front: return "Front"
    case .back: return "Back"
    case .left_repeater: return "Left Repeater"
    case .right_repeater: return "Right Repeater"
    case .left: return "Left"
    case .right: return "Right"
    case .left_pillar: return "Left Pillar"
    case .right_pillar: return "Right Pillar"
    }
  }

  /// Compact label for the camera switches in the dense Mac dock.
  var shortName: String {
    switch self {
    case .front: return "Front"
    case .back: return "Back"
    case .left_repeater: return "L Rep"
    case .right_repeater: return "R Rep"
    case .left: return "Left"
    case .right: return "Right"
    case .left_pillar: return "L Pil"
    case .right_pillar: return "R Pil"
    }
  }
}

/// What one camera's cell shows at an instant. Only `.live` may present a
/// decoded frame (the sample covering the time, or a short hold while it
/// decodes); every other state is a black cell with a state label, never the
/// last frame. Export reports the same distinction in its warnings.
nonisolated enum CameraPreviewState: Equatable {
  /// The camera has footage covering this time.
  case live
  /// The set has no clip for this camera.
  case absent
  /// The clip is shorter than the set and has finished (or its stream ran out early).
  case ended
  /// The clip failed to probe (corrupt or truncated media).
  case unreadable
  /// The clip probed fine but this sample could not be decoded.
  case failed
  /// Decoding fell too far behind the playback clock; the reader is skipping ahead.
  case catchingUp

  /// Short, system-styled text for the cell; nil when nothing needs explaining.
  var label: String? {
    switch self {
    case .live: return nil
    case .catchingUp: return "Catching up"
    case .absent: return "No footage"
    case .ended: return "Clip ended"
    case .unreadable: return "Unreadable clip"
    case .failed: return "Can\u{2019}t decode"
    }
  }

  /// Slack past a clip's duration before it counts as ended.
  static let endTolerance = 0.001

  /// NORMAL END GRACE: per-camera durations routinely differ by tens of ms, so
  /// a camera whose clip ends before its set holds its last valid sample for
  /// this long past its own end. Only after it does the cell go black with the
  /// "Clip ended" state. Same rule as the export side (see the end-grace rule
  /// in docs/architecture/domain-contract.md); keep the two values equal.
  static let normalEndGrace = 0.25

  /// State from what is known without decoding. `streamEnd` is where the
  /// stream actually ran out, when that is earlier than its declared duration.
  static func resolve(
    hasFile: Bool,
    isUnreadable: Bool,
    seconds: Double,
    duration: Double?,
    streamEnd: Double? = nil
  ) -> CameraPreviewState {
    guard hasFile else { return .absent }
    if isUnreadable { return .unreadable }
    if let duration, duration.isFinite, seconds > duration + normalEndGrace + endTolerance { return .ended }
    if let streamEnd, seconds >= streamEnd + normalEndGrace { return .ended }
    return .live
  }
}

nonisolated enum CameraLayoutProfile: String, CaseIterable, Identifiable {
  case hw3FourCam
  case hw4SixCam
  case mixedUnknown

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .hw3FourCam:
      return "HW3 4-Camera"
    case .hw4SixCam:
      return "HW4 6-Camera"
    case .mixedUnknown:
      return "Mixed / Unknown"
    }
  }

  var orderedCameras: [Camera] {
    switch self {
    case .hw3FourCam:
      return Camera.hw3ClassicOrder
    case .hw4SixCam:
      return Camera.hw4SixCamOrder
    case .mixedUnknown:
      return Camera.mixedOrder
    }
  }
}

nonisolated enum CameraLayoutRequest: String, CaseIterable, Codable {
  case auto
  case legacy4
  case sixcam

  var displayName: String {
    switch self {
    case .auto:
      return "Auto"
    case .legacy4:
      return "4-Cam"
    case .sixcam:
      return "6-Cam"
    }
  }
}

extension CameraLayoutRequest: Identifiable {
  var id: String { rawValue }
}

enum PreviewLayoutMode: String, CaseIterable, Identifiable, Codable {
  case grid
  case focus
  case frontRear
  case horizontal
  case pictureInPicture

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .grid:
      return "Grid"
    case .focus:
      return "Focus"
    case .frontRear:
      return "Front/Rear"
    case .horizontal:
      return "Strip"
    case .pictureInPicture:
      return "PiP"
    }
  }
}

nonisolated enum CameraLayoutKind: String {
  case fourUp = "4up"
  case sixUp = "6up"
}

struct CameraLayoutCell: Codable, Equatable {
  let width: Int
  let height: Int
  let x: Int
  let y: Int
}

struct DomainLayoutCanvas: Codable, Equatable {
  let width: Int
  let height: Int
}

struct DomainLayoutManifest: Codable, Equatable {
  let profile: String
  let kind: String
  let expectedCameras: [String]
  let renderOrder: [String]
  let hiddenCameras: [String]
  let canvas: DomainLayoutCanvas
  let cells: [String: CameraLayoutCell]

  enum CodingKeys: String, CodingKey {
    case profile
    case kind
    case expectedCameras = "expected_cameras"
    case renderOrder = "render_order"
    case hiddenCameras = "hidden_cameras"
    case canvas
    case cells
  }
}

nonisolated struct CameraLayoutPlan {
  let requestedProfile: CameraLayoutRequest
  let kind: CameraLayoutKind
  let expectedCameras: [Camera]
  let renderOrder: [Camera]
  let hiddenCameras: [Camera]
  let canvasSize: CGSize
  let cellByCamera: [Camera: CGRect]
  /// The canvas before it was scaled down to `maximumSide`; nil when it was not.
  let fullCanvasSize: CGSize?

  /// `maximumSide` is the longest side the encoder takes. A larger canvas is
  /// scaled down evenly, with the same whole-number arithmetic as the CLI
  /// (fixtures/domain/canvas_limit.json).
  static func build(
    requestedProfile: CameraLayoutRequest,
    detectedCameras: Set<Camera>,
    enabledCameras: Set<Camera>,
    naturalSizes: [Camera: CGSize],
    maximumSide: Int? = nil
  ) -> CameraLayoutPlan {
    let available = detectedCameras.union(enabledCameras)
    let kind = layoutKind(requestedProfile: requestedProfile, cameras: available)
    let expected = expectedCameras(for: kind, present: available)
    let sizes = filledSizes(for: expected, naturalSizes: naturalSizes)
    var columns = columnWidths(kind: kind, cameras: expected, sizes: sizes)
    var rows = rowHeights(kind: kind, cameras: expected, sizes: sizes)
    var fullCanvas: CGSize?
    let canvas = CGSize(width: columns.reduce(0, +), height: rows.reduce(0, +))
    if let maximumSide, let scaled = scaleDown(canvas, to: maximumSide) {
      fullCanvas = canvas
      columns = columns.map(scaled)
      rows = rows.map(scaled)
    }
    let cells = buildCells(cameras: expected, columns: columns, rows: rows)
    let maxX = cells.values.map(\.maxX).max() ?? 1280
    let maxY = cells.values.map(\.maxY).max() ?? 960
    let hidden = available.subtracting(expected).sortedByContractOrder()
    return CameraLayoutPlan(
      requestedProfile: requestedProfile,
      kind: kind,
      expectedCameras: expected,
      renderOrder: expected,
      hiddenCameras: hidden,
      canvasSize: CGSize(width: maxX, height: maxY),
      cellByCamera: cells,
      fullCanvasSize: fullCanvas
    )
  }

  static func detectedProfile(for cameras: Set<Camera>) -> CameraLayoutProfile {
    guard !cameras.isEmpty else { return .mixedUnknown }
    return layoutKind(requestedProfile: .auto, cameras: cameras) == .sixUp ? .hw4SixCam : .hw3FourCam
  }

  var domainLayoutManifest: DomainLayoutManifest {
    var cells: [String: CameraLayoutCell] = [:]
    for camera in renderOrder {
      guard let rect = cellByCamera[camera] else { continue }
      cells[camera.rawValue] = CameraLayoutCell(
        width: Int(rect.width.rounded()),
        height: Int(rect.height.rounded()),
        x: Int(rect.minX.rounded()),
        y: Int(rect.minY.rounded())
      )
    }
    return DomainLayoutManifest(
      profile: requestedProfile.rawValue,
      kind: kind.rawValue,
      expectedCameras: expectedCameras.map(\.rawValue),
      renderOrder: renderOrder.map(\.rawValue),
      hiddenCameras: hiddenCameras.map(\.rawValue),
      canvas: DomainLayoutCanvas(
        width: Int(canvasSize.width.rounded()),
        height: Int(canvasSize.height.rounded())
      ),
      cells: cells
    )
  }

  /// The grid for `cameras`: the one rule behind the movie, the plan text, the
  /// camera switches and the preview.
  static func layoutKind(
    requestedProfile: CameraLayoutRequest,
    cameras: Set<Camera>
  ) -> CameraLayoutKind {
    switch requestedProfile {
    case .legacy4:
      return .fourUp
    case .sixcam:
      return .sixUp
    case .auto:
      if !cameras.isDisjoint(with: [.left_pillar, .right_pillar]) { return .sixUp }
      // Left and Right without their repeater need the six-camera grid's side cells.
      let needsSideCell = (cameras.contains(.left) && !cameras.contains(.left_repeater))
        || (cameras.contains(.right) && !cameras.contains(.right_repeater))
      return needsSideCell ? .sixUp : .fourUp
    }
  }

  private static func expectedCameras(for kind: CameraLayoutKind, present: Set<Camera>) -> [Camera] {
    switch kind {
    case .fourUp:
      return Camera.hw3ClassicOrder
    case .sixUp:
      return Camera.sixCamOrder(present: present)
    }
  }

  private static func filledSizes(
    for cameras: [Camera],
    naturalSizes: [Camera: CGSize]
  ) -> [Camera: CGSize] {
    let known = naturalSizes.values.filter { $0.width > 0 && $0.height > 0 }
    let fallback = CGSize(
      width: known.map(\.width).max() ?? 1280,
      height: known.map(\.height).max() ?? 960
    )
    return Dictionary(uniqueKeysWithValues: cameras.map { camera in
      (camera, naturalSizes[camera] ?? fallback)
    })
  }

  private static func columnCount(_ kind: CameraLayoutKind) -> Int {
    kind == .sixUp ? 3 : 2
  }

  /// Six cells share one size; the four-camera grid fits each column to its cameras.
  private static func columnWidths(kind: CameraLayoutKind, cameras: [Camera], sizes: [Camera: CGSize]) -> [CGFloat] {
    let count = columnCount(kind)
    let widths = cameras.map { sizes[$0]?.width ?? 1280 }
    if kind == .sixUp { return [CGFloat](repeating: widths.max() ?? 1280, count: count) }
    return (0..<count).map { column in
      widths.enumerated().filter { $0.offset % count == column }.map(\.element).max() ?? 1280
    }
  }

  private static func rowHeights(kind: CameraLayoutKind, cameras: [Camera], sizes: [Camera: CGSize]) -> [CGFloat] {
    let count = columnCount(kind)
    let heights = cameras.map { sizes[$0]?.height ?? 960 }
    let rows = cameras.count / count
    if kind == .sixUp { return [CGFloat](repeating: heights.max() ?? 960, count: rows) }
    return (0..<rows).map { row in
      heights.enumerated().filter { $0.offset / count == row }.map(\.element).max() ?? 960
    }
  }

  /// Turns a column width or row height into its size on the scaled canvas,
  /// rounded down to an even number; nil when `canvas` is within the limit.
  private static func scaleDown(_ canvas: CGSize, to maximumSide: Int) -> ((CGFloat) -> CGFloat)? {
    let longest = max(canvas.width, canvas.height)
    guard longest.isFinite, longest > CGFloat(maximumSide), longest < 1e9 else { return nil }
    let whole = Int(longest.rounded())
    return { length in CGFloat(max(2, Int(length.rounded()) * maximumSide / whole / 2 * 2)) }
  }

  /// Fills the grid row by row with `cameras`, in their order.
  private static func buildCells(cameras: [Camera], columns: [CGFloat], rows: [CGFloat]) -> [Camera: CGRect] {
    Dictionary(uniqueKeysWithValues: cameras.enumerated().map { index, camera in
      let (row, column) = index.quotientAndRemainder(dividingBy: columns.count)
      return (camera, CGRect(
        x: columns[..<column].reduce(0, +),
        y: rows[..<row].reduce(0, +),
        width: columns[column],
        height: rows[row]
      ))
    })
  }
}

nonisolated private extension Sequence where Element == Camera {
  func sortedByContractOrder() -> [Camera] {
    let order = Dictionary(uniqueKeysWithValues: Camera.mixedOrder.enumerated().map { ($0.element, $0.offset) })
    return sorted { lhs, rhs in
      let lhsIndex = order[lhs] ?? Int.max
      let rhsIndex = order[rhs] ?? Int.max
      if lhsIndex == rhsIndex { return lhs.rawValue < rhs.rawValue }
      return lhsIndex < rhsIndex
    }
  }
}

/// What the camera switches, captions and export summary say, derived from the
/// one `CameraLayoutPlan` that also places the picture cells. Controls sit at the
/// grid position of their cell, so a switch is always beside the image it governs.
///
/// Three different reasons a camera may not contribute pictures are kept apart:
/// - omitted by the profile: recorded, but the chosen layout has no cell for it
///   (a classic repeater in a 6-camera layout). Never exported, never a switch.
/// - no recording: the layout has a cell but the footage has none (black cell).
/// - excluded from export: recorded and in the layout, switched off on purpose
///   (black cell in the export; the preview still shows it).
nonisolated struct CameraControlPlan: Equatable {
  enum Status: Equatable {
    case included
    case excludedFromExport
    case noRecording
  }

  struct Control: Equatable, Identifiable {
    let camera: Camera
    /// Position in the picture grid (row 0 is the top row, column 0 the left).
    let row: Int
    let column: Int
    let status: Status
    /// True when this is the only exported camera: switching it off would leave
    /// nothing to export, so the control stays on.
    let isLastIncluded: Bool

    var id: Camera { camera }
    var isRecorded: Bool { status != .noRecording }
    var canToggle: Bool { isRecorded && !isLastIncluded }
    var isOn: Bool { status == .included }

    /// Short secondary caption under the camera name; nil when nothing needs saying.
    var detail: String? {
      switch status {
      case .included: return isLastIncluded ? "Only camera exported" : nil
      case .excludedFromExport: return "Not exported"
      case .noRecording: return "No recording"
      }
    }
  }

  struct Note: Equatable, Identifiable {
    enum Kind: Equatable {
      case exported
      case excluded
      case missing
      case omitted
    }
    let kind: Kind
    let text: String
    var id: Kind { kind }
  }

  /// One control per picture cell, in render (row-major) order.
  let controls: [Control]
  let rows: Int
  let columns: Int
  /// Recorded cameras the chosen layout leaves out.
  let omittedByProfile: [Camera]
  let layoutName: String

  var exported: [Camera] { controls.filter { $0.status == .included }.map(\.camera) }
  var excludedFromExport: [Camera] { controls.filter { $0.status == .excludedFromExport }.map(\.camera) }
  var missingRecordings: [Camera] { controls.filter { $0.status == .noRecording }.map(\.camera) }

  func control(for camera: Camera) -> Control? {
    controls.first { $0.camera == camera }
  }

  /// Export camera summary, one note per reason, empty reasons left out.
  var notes: [Note] {
    var result: [Note] = []
    let cells = controls.count
    if exported.isEmpty {
      result.append(Note(kind: .exported, text: "Nothing to export: no recorded camera is in the \(layoutName)."))
    } else {
      result.append(Note(
        kind: .exported,
        text: "Export shows \(exported.count) of \(cells) cells: \(Self.names(exported))."
      ))
    }
    if !excludedFromExport.isEmpty {
      result.append(Note(
        kind: .excluded,
        text: "Black in export, by choice (preview still shows them): \(Self.names(excludedFromExport))."
      ))
    }
    if !missingRecordings.isEmpty {
      result.append(Note(
        kind: .missing,
        text: "Black in export, no recording: \(Self.names(missingRecordings))."
      ))
    }
    if !omittedByProfile.isEmpty {
      result.append(Note(
        kind: .omitted,
        text: "Recorded but not in the \(layoutName), never exported: \(Self.names(omittedByProfile))."
      ))
    }
    return result
  }

  /// The selection after the user flips `camera`. Cameras without a control
  /// (omitted or unrecorded) cannot be flipped, and the last exported camera
  /// stays on instead of silently switching a different one on.
  func selection(afterSetting camera: Camera, enabled: Bool, from selected: Set<Camera>) -> Set<Camera> {
    guard let control = control(for: camera), control.isRecorded else { return selected }
    // Without a selected camera in the grid every recorded one shows as on.
    var next = selected.isDisjoint(with: exported) ? selected.union(exported) : selected
    if enabled {
      next.insert(camera)
    } else {
      guard !control.isLastIncluded else { return selected }
      next.remove(camera)
    }
    return next
  }

  /// `recorded` is every camera the footage has, `selected` the user's export
  /// switches. Selected cameras without a cell are ignored; if no cell has a
  /// selected recording, every recorded cell is exported (the export's own fallback).
  static func make(
    layout: CameraLayoutPlan,
    recorded: Set<Camera>,
    selected: Set<Camera>
  ) -> CameraControlPlan {
    let cellCameras = layout.renderOrder.filter { layout.cellByCamera[$0] != nil }
    let exportable = Set(cellCameras).intersection(recorded)
    var included = selected.intersection(exportable)
    if included.isEmpty { included = exportable }

    let columnOrigins = uniqueSorted(cellCameras.compactMap { layout.cellByCamera[$0]?.minX })
    let rowOrigins = uniqueSorted(cellCameras.compactMap { layout.cellByCamera[$0]?.minY })

    let controls = cellCameras.map { camera -> Control in
      let cell = layout.cellByCamera[camera] ?? .zero
      let status: Status
      if !recorded.contains(camera) {
        status = .noRecording
      } else if included.contains(camera) {
        status = .included
      } else {
        status = .excludedFromExport
      }
      return Control(
        camera: camera,
        row: rowOrigins.firstIndex(of: cell.minY) ?? 0,
        column: columnOrigins.firstIndex(of: cell.minX) ?? 0,
        status: status,
        isLastIncluded: status == .included && included.count == 1
      )
    }
    let omitted = recorded.subtracting(cellCameras)
    return CameraControlPlan(
      controls: controls,
      rows: max(1, rowOrigins.count),
      columns: max(1, columnOrigins.count),
      omittedByProfile: Camera.mixedOrder.filter { omitted.contains($0) },
      layoutName: layout.kind == .sixUp ? "6-camera layout" : "4-camera layout"
    )
  }

  private static func uniqueSorted(_ values: [CGFloat]) -> [CGFloat] {
    Array(Set(values)).sorted()
  }

  private static func names(_ cameras: [Camera]) -> String {
    cameras.map(\.displayName).joined(separator: ", ")
  }
}

/// How the preview shows one camera inspected on its own. Pure so the rules
/// (what counts as inspectable, what the header says) are testable.
nonisolated enum CameraInspection {
  /// The camera to show full frame, or nil for the grid. A camera the footage
  /// does not contain can never be inspected.
  static func resolved(_ requested: Camera?, recorded: [Camera]) -> Camera? {
    guard let requested, recorded.contains(requested) else { return nil }
    return requested
  }

  /// Header text beside the single camera: its name, plus why the picture is
  /// black when it has ended or has no footage at this moment.
  static func headerText(camera: Camera, state: CameraPreviewState) -> String {
    guard let label = state.label else { return camera.displayName }
    return "\(camera.displayName) · \(label)"
  }

  /// Position of a camera's cell as fractions of the whole picture (0...1), so
  /// tile overlays and tap targets can be placed over the Metal view.
  static func normalizedCell(for camera: Camera, in layout: CameraLayoutPlan) -> CGRect? {
    guard let cell = layout.cellByCamera[camera],
          layout.canvasSize.width > 0, layout.canvasSize.height > 0 else { return nil }
    return CGRect(
      x: cell.minX / layout.canvasSize.width,
      y: cell.minY / layout.canvasSize.height,
      width: cell.width / layout.canvasSize.width,
      height: cell.height / layout.canvasSize.height
    )
  }
}

/// Source video codec detected from a clip's video track. Tesla hardware
/// generations differ: older cars (HW2/2.5/3) record H.264, HW4 records HEVC
/// (H.265). It describes the recording only: a movie is always encoded again, in
/// the codec chosen for the export.
nonisolated enum VideoCodec: String, Hashable, Codable {
  case hevc
  case h264
  case other

  /// Maps a CoreMedia media sub-type (`CMFormatDescriptionGetMediaSubType`).
  init(mediaSubType: CMVideoCodecType) {
    switch mediaSubType {
    case kCMVideoCodecType_HEVC:
      self = .hevc
    case kCMVideoCodecType_H264:
      self = .h264
    default:
      self = .other
    }
  }

  var displayName: String {
    switch self {
    case .hevc: return "H.265"
    case .h264: return "H.264"
    case .other: return "Source"
    }
  }
}

enum ExportPreset: String, CaseIterable, Identifiable {
  case originalTracksMOV
  case maxQualityHEVC
  case maxQualityH264
  case fastHEVC
  case socialShareHEVC
  case proxyHEVC
  case editFriendlyProRes

  private static let referenceCanvasPixels = 1_920.0 * 1_080.0
  private static let defaultFrameRate = 30.0

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .originalTracksMOV:
      return "Original"
    case .maxQualityHEVC:
      return "Evidence HEVC"
    case .maxQualityH264:
      return "Evidence H.264"
    case .fastHEVC:
      return "Fast Review HEVC"
    case .socialShareHEVC:
      return "Social 25 MB HEVC"
    case .proxyHEVC:
      return "Proxy HEVC"
    case .editFriendlyProRes:
      return "Master ProRes"
    }
  }

  var scriptPreset: String {
    switch self {
    case .originalTracksMOV:
      return "PASSTHROUGH_MOV"
    case .maxQualityHEVC:
      return "HEVC_CPU_MAX"
    case .maxQualityH264:
      return "H264_CPU_MAX"
    case .fastHEVC:
      return "HEVC_MAX"
    case .socialShareHEVC:
      return "HEVC_SOCIAL"
    case .proxyHEVC:
      return "HEVC_PROXY"
    case .editFriendlyProRes:
      return "PRORES_HQ"
    }
  }

  var defaultExtension: String {
    switch self {
    case .originalTracksMOV, .editFriendlyProRes:
      return "mov"
    case .maxQualityHEVC, .maxQualityH264, .fastHEVC, .socialShareHEVC, .proxyHEVC:
      return "mp4"
    }
  }

  var outputLabel: String {
    switch self {
    case .originalTracksMOV:
      return "original_tracks"
    case .maxQualityHEVC:
      return "evidence_hevc"
    case .maxQualityH264:
      return "evidence_h264"
    case .fastHEVC:
      return "fast_review_hevc"
    case .socialShareHEVC:
      return "social_25mb_hevc"
    case .proxyHEVC:
      return "proxy_hevc"
    case .editFriendlyProRes:
      return "master_prores"
    }
  }

  func nativeCompressionProperties(for canvasSize: CGSize, frameRate: Double = Self.defaultFrameRate) -> [String: Any] {
    let sourceFrameRate = Int(max(1, min(120, frameRate.rounded())))
    switch self {
    case .originalTracksMOV, .editFriendlyProRes:
      return [:]
    case .maxQualityHEVC:
      return [
        AVVideoAverageBitRateKey: scaledHEVCBitRate(
          for: canvasSize,
          referenceBitRate: 45_000_000,
          scalingExponent: 0.8,
          maximumBitRate: 240_000_000
        ),
        AVVideoExpectedSourceFrameRateKey: sourceFrameRate,
        AVVideoMaxKeyFrameIntervalKey: sourceFrameRate
      ]
    case .maxQualityH264:
      // H.264 is ~1.4× the bits of HEVC for equivalent quality, so the
      // reference/ceiling are scaled up accordingly. Same max-quality intent
      // as the HEVC evidence preset, just on the faster/wider-compatible codec.
      return [
        AVVideoAverageBitRateKey: scaledHEVCBitRate(
          for: canvasSize,
          referenceBitRate: 63_000_000,
          scalingExponent: 0.8,
          maximumBitRate: 320_000_000
        ),
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        AVVideoExpectedSourceFrameRateKey: sourceFrameRate,
        AVVideoMaxKeyFrameIntervalKey: sourceFrameRate
      ]
    case .fastHEVC:
      return [
        AVVideoAverageBitRateKey: scaledHEVCBitRate(
          for: canvasSize,
          referenceBitRate: 20_000_000,
          scalingExponent: 0.78,
          maximumBitRate: 120_000_000
        ),
        AVVideoExpectedSourceFrameRateKey: sourceFrameRate,
        AVVideoMaxKeyFrameIntervalKey: sourceFrameRate
      ]
    case .socialShareHEVC:
      return [
        AVVideoAverageBitRateKey: scaledHEVCBitRate(
          for: canvasSize,
          referenceBitRate: 8_000_000,
          scalingExponent: 0.72,
          maximumBitRate: 35_000_000
        ),
        AVVideoExpectedSourceFrameRateKey: sourceFrameRate,
        AVVideoMaxKeyFrameIntervalKey: sourceFrameRate
      ]
    case .proxyHEVC:
      return [
        AVVideoAverageBitRateKey: scaledHEVCBitRate(
          for: canvasSize,
          referenceBitRate: 4_000_000,
          scalingExponent: 0.70,
          maximumBitRate: 18_000_000
        ),
        AVVideoExpectedSourceFrameRateKey: sourceFrameRate,
        AVVideoMaxKeyFrameIntervalKey: sourceFrameRate
      ]
    }
  }

  private func scaledHEVCBitRate(
    for canvasSize: CGSize,
    referenceBitRate: Double,
    scalingExponent: Double,
    maximumBitRate: Double
  ) -> Int {
    let width = max(1, Double(canvasSize.width.rounded(.up)))
    let height = max(1, Double(canvasSize.height.rounded(.up)))
    let pixelScale = max(1, (width * height) / Self.referenceCanvasPixels)
    let scaled = referenceBitRate * pow(pixelScale, scalingExponent)
    return Int(min(maximumBitRate, max(referenceBitRate, scaled)).rounded())
  }
}

enum ExportJobPhase: String {
  case idle
  case preparing
  case renderingParts
  case concatenating
  case finishing
  case failed
  case cancelled
  case completed

  var displayName: String {
    switch self {
    case .idle: return "Idle"
    case .preparing: return "Preparing clips"
    case .renderingParts: return "Rendering"
    case .concatenating: return "Concatenating"
    case .finishing: return "Finalizing video"
    case .failed: return "Failed"
    case .cancelled: return "Cancelled"
    case .completed: return "Completed"
    }
  }
}

enum ExportFailureCategory: String {
  case missingScript
  case missingTools
  case outputWrite
  case launch
  case preparation
  case partRender
  case concat
  case cancelled
  case unknown

  var displayName: String {
    switch self {
    case .missingScript: return "Missing Script"
    case .missingTools: return "Missing Tools"
    case .outputWrite: return "Output Write Failure"
    case .launch: return "Launch Failure"
    case .preparation: return "Preparation Failure"
    case .partRender: return "Part Render Failure"
    case .concat: return "Concat Failure"
    case .cancelled: return "Cancelled"
    case .unknown: return "Unknown Failure"
    }
  }
}

struct ExportRequest: Identifiable {
  let id = UUID()
  let sets: [ClipSet]
  /// Set again once the save panel has returned; everything else is fixed.
  var outputURL: URL
  /// For the usage count only: `ExportPlan` works the grid out from `sets`.
  let useSixCam: Bool
  let preset: ExportPreset
  let enabledCameras: Set<Camera>
  let layoutRequest: CameraLayoutRequest
  let overlayOptions: ExportOverlayOptions
  let trimStartSeconds: Double
  let trimEndSeconds: Double
  let trimStartDate: Date
  let trimEndDate: Date
  /// Ordered clip identities with local in/out. Empty means "derive from the
  /// dates" (callers that only know a wall-clock window).
  let intervals: [SelectedClipInterval]
  let selectedRangeText: String
  let partialClipCount: Int
  let cameraTrack: CameraTrack
  let isPreviewSample: Bool
  /// Write the manifest next to the video.
  let evidenceFiles: Bool
  /// With the manifest, also write the telemetry CSV and GPX: route and driving data.
  let evidenceTelemetry: Bool
  /// Folders the user chose; source clip paths in the manifest are relative to them.
  let evidenceSourceRoots: [URL]
  let evidenceTimeZone: TimeZone
  /// The user agreed, in the system's save panel, to replace the file at `outputURL`.
  var replacesExistingFile = false
  /// Recordings the export must not replace, besides the clips in `sets`:
  /// the loaded source also holds clips outside the selected range.
  var protectedRecordings: [URL] = []
  /// The app made the folder of `outputURL` for this export alone.
  var createdOutputFolder = false

  init(
    sets: [ClipSet],
    outputURL: URL,
    useSixCam: Bool,
    preset: ExportPreset,
    enabledCameras: Set<Camera>,
    layoutRequest: CameraLayoutRequest = .auto,
    overlayOptions: ExportOverlayOptions = ExportOverlayOptions(),
    trimStartSeconds: Double,
    trimEndSeconds: Double,
    trimStartDate: Date,
    trimEndDate: Date,
    intervals: [SelectedClipInterval] = [],
    selectedRangeText: String,
    partialClipCount: Int,
    cameraTrack: CameraTrack = .empty,
    isPreviewSample: Bool = false,
    evidenceFiles: Bool = false,
    evidenceTelemetry: Bool = false,
    evidenceSourceRoots: [URL] = [],
    evidenceTimeZone: TimeZone = .current
  ) {
    self.sets = sets
    self.outputURL = outputURL
    self.useSixCam = useSixCam
    self.preset = preset
    self.enabledCameras = enabledCameras
    self.layoutRequest = layoutRequest
    self.overlayOptions = overlayOptions
    self.trimStartSeconds = trimStartSeconds
    self.trimEndSeconds = trimEndSeconds
    self.trimStartDate = trimStartDate
    self.trimEndDate = trimEndDate
    self.intervals = intervals
    self.selectedRangeText = selectedRangeText
    self.partialClipCount = partialClipCount
    self.cameraTrack = cameraTrack.normalized
    self.isPreviewSample = isPreviewSample
    self.evidenceFiles = evidenceFiles
    self.evidenceTelemetry = evidenceTelemetry
    self.evidenceSourceRoots = evidenceSourceRoots
    self.evidenceTimeZone = evidenceTimeZone
  }

  var totalParts: Int {
    sets.count
  }

  var totalDuration: Double {
    if !intervals.isEmpty {
      return SelectedClipInterval.totalDuration(ResolvedClipInterval.resolve(intervals, sets: sets).map(\.interval))
    }
    let dateSpan = trimEndDate.timeIntervalSince(trimStartDate)
    if dateSpan > 0 {
      return dateSpan
    }
    return max(0, trimEndSeconds - trimStartSeconds)
  }
}

struct ExportIssue: Identifiable {
  let id = UUID()
  let message: String
  let isBlocking: Bool
}

struct ExportPreflightSummary {
  let blockingIssues: [ExportIssue]
  let warnings: [ExportIssue]
  let hasWriteAccess: Bool
  let resolvedOutputURL: URL
  let requiresUserSavePanel: Bool

  var canExport: Bool {
    blockingIssues.isEmpty
  }
}

/// The inputs the planned-export summary depends on.
nonisolated struct ExportPlanKey: Equatable {
  var clipSetsRevision: Int
  var trimStartSeconds: Double
  var trimEndSeconds: Double
  var cameras: Set<Camera>
  var preset: ExportPreset
  var overlay: ExportOverlayOptions
  var evidence: Bool
  var evidenceTelemetry = false
  var layout: CameraLayoutRequest
  var hasCameraTrack: Bool
  /// Counts the moments at which free space can have changed without a setting.
  var revision = 0
}

/// What the app outside the export sheet needs to know of a job. Progress is not part of it.
struct ExportActivity: Equatable {
  let id: UUID?
  let hasEnded: Bool

  init(_ job: ExportJobSnapshot?) {
    id = job?.id
    hasEnded = job?.isTerminal ?? false
  }
}

/// A computed summary and the settings it was computed for; nil summary means
/// the selection cannot be planned (no clips in range).
struct ExportPlanResult {
  let key: ExportPlanKey
  let summary: ExportPlanSummary?
}

struct TimelineTrimSelection: Equatable {
  var startSeconds: Double
  var endSeconds: Double
  var isDragging: Bool
}

nonisolated enum ExportTelemetryHUDMode: String, Codable, CaseIterable, Identifiable {
  case minimal
  case detailed

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .minimal:
      return "Minimal"
    case .detailed:
      return "Detailed"
    }
  }
}

nonisolated enum TelemetrySpeedUnit: String, Codable, CaseIterable, Identifiable {
  case kilometersPerHour
  case milesPerHour

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .kilometersPerHour:
      return "km/h"
    case .milesPerHour:
      return "mph"
    }
  }

  func speed(fromKmh speedKmh: Double) -> Double {
    switch self {
    case .kilometersPerHour:
      return speedKmh
    case .milesPerHour:
      return speedKmh * 0.621371
    }
  }

  /// The unit of the road signs where the device is set to live.
  static func regional(_ locale: Locale = .current) -> TelemetrySpeedUnit {
    let system = locale.measurementSystem
    return system == .uk || system == .us ? .milesPerHour : .kilometersPerHour
  }
}

/// The panel choices people made last. Nothing is stored until they choose.
nonisolated enum TelemetryPanelDefaults {
  private static let modeKey = "tescam.telemetryPanelMode"
  private static let unitKey = "tescam.telemetrySpeedUnit"

  static func mode(in defaults: UserDefaults = .standard) -> ExportTelemetryHUDMode {
    defaults.string(forKey: modeKey).flatMap(ExportTelemetryHUDMode.init(rawValue:)) ?? .detailed
  }

  static func speedUnit(in defaults: UserDefaults = .standard, locale: Locale = .current) -> TelemetrySpeedUnit {
    defaults.string(forKey: unitKey).flatMap(TelemetrySpeedUnit.init(rawValue:)) ?? .regional(locale)
  }

  static func store(_ options: ExportOverlayOptions, replacing old: ExportOverlayOptions, in defaults: UserDefaults = .standard) {
    if options.telemetryHUDMode != old.telemetryHUDMode { defaults.set(options.telemetryHUDMode.rawValue, forKey: modeKey) }
    if options.speedUnit != old.speedUnit { defaults.set(options.speedUnit.rawValue, forKey: unitKey) }
  }
}

nonisolated struct ExportOverlayOptions: Codable, Equatable, Hashable {
  var telemetryHUD: Bool = false
  var routeMap: Bool = false
  var privacyMask: Bool = false
  var includeReport: Bool = false
  var includeScreenshot: Bool = false
  var telemetryHUDMode: ExportTelemetryHUDMode = .detailed
  var speedUnit: TelemetrySpeedUnit = .kilometersPerHour

  init(
    telemetryHUD: Bool = false,
    routeMap: Bool = false,
    privacyMask: Bool = false,
    includeReport: Bool = false,
    includeScreenshot: Bool = false,
    telemetryHUDMode: ExportTelemetryHUDMode = .detailed,
    speedUnit: TelemetrySpeedUnit = .kilometersPerHour
  ) {
    self.telemetryHUD = telemetryHUD
    self.routeMap = routeMap
    self.privacyMask = privacyMask
    self.includeReport = includeReport
    self.includeScreenshot = includeScreenshot
    self.telemetryHUDMode = telemetryHUDMode
    self.speedUnit = speedUnit
  }

  enum CodingKeys: String, CodingKey {
    case telemetryHUD
    case routeMap
    case privacyMask
    case includeReport
    case includeScreenshot
    case telemetryHUDMode
    case speedUnit
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    telemetryHUD = try container.decodeIfPresent(Bool.self, forKey: .telemetryHUD) ?? false
    routeMap = try container.decodeIfPresent(Bool.self, forKey: .routeMap) ?? false
    privacyMask = try container.decodeIfPresent(Bool.self, forKey: .privacyMask) ?? false
    includeReport = try container.decodeIfPresent(Bool.self, forKey: .includeReport) ?? false
    includeScreenshot = try container.decodeIfPresent(Bool.self, forKey: .includeScreenshot) ?? false
    telemetryHUDMode = try container.decodeIfPresent(ExportTelemetryHUDMode.self, forKey: .telemetryHUDMode) ?? .detailed
    speedUnit = try container.decodeIfPresent(TelemetrySpeedUnit.self, forKey: .speedUnit) ?? .kilometersPerHour
  }

  var needsTelemetry: Bool {
    telemetryHUD || routeMap || includeReport
  }

  var needsSidecars: Bool {
    includeReport || includeScreenshot
  }
}

struct CameraTrackKeyframe: Codable, Equatable, Hashable, Identifiable {
  let seconds: Double
  let camera: Camera

  var id: String {
    "\(seconds)-\(camera.rawValue)"
  }
}

struct CameraTrack: Codable, Equatable, Hashable {
  static let empty = CameraTrack(keyframes: [])

  let keyframes: [CameraTrackKeyframe]

  var normalized: CameraTrack {
    CameraTrack(
      keyframes: keyframes.sorted {
        if abs($0.seconds - $1.seconds) < 0.001 {
          return $0.camera.rawValue < $1.camera.rawValue
        }
        return $0.seconds < $1.seconds
      }
    )
  }

  var isEmpty: Bool {
    keyframes.isEmpty
  }

  func camera(at seconds: Double) -> Camera? {
    var active: Camera?
    for keyframe in normalized.keyframes {
      guard keyframe.seconds <= seconds + 0.001 else { break }
      active = keyframe.camera
    }
    return active
  }

  func addingCut(seconds: Double, camera: Camera) -> CameraTrack {
    let rounded = (max(0, seconds) * 10).rounded() / 10
    let filtered = keyframes.filter { abs($0.seconds - rounded) >= 0.25 }
    return CameraTrack(keyframes: filtered + [CameraTrackKeyframe(seconds: rounded, camera: camera)]).normalized
  }
}

enum TelemetryEventKind: String, Codable, CaseIterable, Identifiable {
  case brake
  case accelerator
  case leftBlinker
  case rightBlinker
  case steering
  case autopilot
  case gForce

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .brake: return "Brake"
    case .accelerator: return "Gas"
    case .leftBlinker: return "Left"
    case .rightBlinker: return "Right"
    case .steering: return "Steer"
    case .autopilot: return "Assist"
    case .gForce: return "G"
    }
  }
}

struct TelemetryEventMarker: Equatable, Hashable, Identifiable {
  let seconds: Double
  let kind: TelemetryEventKind
  let intensity: Double

  var id: String {
    "\(Int(seconds * 10))-\(kind.rawValue)"
  }

  static func markers(from timeline: TelemetryTimeline) -> [TelemetryEventMarker] {
    var markers: [TelemetryEventMarker] = []
    var seen = Set<String>()

    func append(second: Double, kind: TelemetryEventKind, intensity: Double) {
      let wholeSecond = floor(max(0, second))
      let key = "\(Int(wholeSecond))-\(kind.rawValue)"
      guard seen.insert(key).inserted else { return }
      markers.append(
        TelemetryEventMarker(
          seconds: wholeSecond,
          kind: kind,
          intensity: min(1, max(0, intensity))
        )
      )
    }

    for frame in timeline.frames {
      let seconds = frame.timestampMs / 1000.0
      let sei = frame.sei
      if sei.brakeApplied {
        append(second: seconds, kind: .brake, intensity: 1)
      }
      if sei.blinkerLeft {
        append(second: seconds, kind: .leftBlinker, intensity: 1)
      }
      if sei.blinkerRight {
        append(second: seconds, kind: .rightBlinker, intensity: 1)
      }
      let pedal = Double(sei.acceleratorPedalPosition)
      if pedal >= 35 {
        append(second: seconds, kind: .accelerator, intensity: pedal / 100.0)
      }
      let steering = abs(Double(sei.steeringWheelAngle))
      if steering >= 35 {
        append(second: seconds, kind: .steering, intensity: min(1, steering / 90.0))
      }
      if sei.autopilotState != .none {
        append(second: seconds, kind: .autopilot, intensity: 1)
      }
      let g = sqrt(
        (sei.linearAccelX * sei.linearAccelX)
        + (sei.linearAccelY * sei.linearAccelY)
        + (sei.linearAccelZ * sei.linearAccelZ)
      ) / TelemetryDisplayModel.standardGravity
      if g >= 0.7 {
        append(second: seconds, kind: .gForce, intensity: min(1, g / 2.0))
      }
    }

    return markers.sorted {
      if abs($0.seconds - $1.seconds) < 0.001 {
        return $0.kind.rawValue < $1.kind.rawValue
      }
      return $0.seconds < $1.seconds
    }
  }
}

struct CustomLayoutPreset: Codable, Equatable, Hashable {
  let name: String
  let layoutRequest: CameraLayoutRequest
  let previewLayoutMode: PreviewLayoutMode
  let focusedCamera: Camera?
  let overlayOptions: ExportOverlayOptions
  let cameraTrack: CameraTrack
}

enum CustomLayoutPresetCodec {
  static func encode(_ preset: CustomLayoutPreset) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(preset)
  }

  static func decode(_ data: Data) throws -> CustomLayoutPreset {
    try JSONDecoder().decode(CustomLayoutPreset.self, from: data)
  }
}

nonisolated struct TelemetryCoordinate: Equatable, Hashable {
  let latitude: Double
  let longitude: Double

  /// A coordinate is usable only when both components are finite, within valid
  /// geographic bounds, and not the null-island origin. Corrupt SEI telemetry
  /// can decode raw bit patterns into NaN/Inf or absurd magnitudes; feeding
  /// those to MapKit or the export HUD is a crash/garbage risk, so they are
  /// rejected here — the single gate every telemetry consumer goes through.
  var isUsable: Bool {
    latitude.isFinite && longitude.isFinite
      && abs(latitude) <= 90.0 && abs(longitude) <= 180.0
      && (abs(latitude) > 0.0001 || abs(longitude) > 0.0001)
  }
}

nonisolated struct TelemetryRoutePoint: Equatable, Hashable, Identifiable {
  let id: Int
  let seconds: Double
  let coordinate: TelemetryCoordinate
  let speedKmh: Double
  let headingDeg: Double
}

enum ClipHealthSeverity: String, Codable, Equatable, Hashable {
  case info
  case warning
}

struct ClipHealthFact: Codable, Equatable, Hashable, Identifiable {
  let title: String
  let value: String
  let severity: ClipHealthSeverity

  var id: String {
    "\(title)-\(value)"
  }
}

nonisolated struct TelemetryDisplayModel: Equatable, Hashable {
  /// A reading the file could not supply (corrupt SEI decodes raw bits into
  /// NaN/Inf) is nil, never 0: a genuine zero must stay distinguishable from
  /// invalid data.
  let speedKmh: Double?
  let acceleratorPercent: Double?
  let steeringAngleDeg: Double?
  let gear: String
  let autopilot: String
  let brakeApplied: Bool
  let blinkerLeft: Bool
  let blinkerRight: Bool
  /// Missing without a usable position: a heading the file left out reads as 0, which is north.
  let headingDeg: Double?
  let coordinate: TelemetryCoordinate?
  /// Acceleration in g. The file stores metres per second squared.
  let accelX: Double?
  let accelY: Double?
  let accelZ: Double?

  private static func finite(_ value: Double) -> Double? { value.isFinite ? value : nil }

  /// Metres per second squared in one g.
  static let standardGravity = 9.80665

  /// Placeholder for an unreadable value in text.
  static let missingValueText = "--"

  init(sei: SeiMetadata) {
    speedKmh = Self.finite(Double(sei.vehicleSpeedMps)).map { $0 * 3.6 }
    acceleratorPercent = Self.finite(Double(sei.acceleratorPedalPosition)).map { max(0, $0) }
    steeringAngleDeg = Self.finite(Double(sei.steeringWheelAngle))
    switch sei.gearState {
    case .park: gear = "P"
    case .drive: gear = "D"
    case .reverse: gear = "R"
    case .neutral: gear = "N"
    case .unknown: gear = "Unknown"
    }
    switch sei.autopilotState {
    case .none: autopilot = "Off"
    case .selfDriving: autopilot = "Self-driving"
    case .autosteer: autopilot = "Steering"
    case .tacc: autopilot = "Cruise"
    case .unknown: autopilot = "Unknown"
    }
    brakeApplied = sei.brakeApplied
    blinkerLeft = sei.blinkerLeft
    blinkerRight = sei.blinkerRight
    let coordinate = TelemetryCoordinate(latitude: sei.latitudeDeg, longitude: sei.longitudeDeg)
    self.coordinate = coordinate.isUsable ? coordinate : nil
    headingDeg = coordinate.isUsable ? Self.finite(sei.headingDeg) : nil
    accelX = Self.finite(sei.linearAccelX / Self.standardGravity)
    accelY = Self.finite(sei.linearAccelY / Self.standardGravity)
    accelZ = Self.finite(sei.linearAccelZ / Self.standardGravity)
  }

  var speedText: String {
    speedText(unit: .kilometersPerHour)
  }

  func speedText(unit: TelemetrySpeedUnit) -> String {
    guard let speedKmh else { return Self.missingValueText }
    return String(format: "%.1f %@", unit.speed(fromKmh: speedKmh), unit.displayName)
  }

  var acceleratorText: String {
    acceleratorPercent.map { String(format: "%.0f%%", $0) } ?? Self.missingValueText
  }

  var steeringText: String {
    steeringAngleDeg.map { String(format: "%.0f deg", $0) } ?? Self.missingValueText
  }

  var headingText: String {
    headingDeg.map { String(format: "%.0f deg", $0) } ?? Self.missingValueText
  }

  var locationText: String {
    guard let coordinate else { return "No GPS" }
    return String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
  }

  var signalText: String {
    switch (blinkerLeft, blinkerRight) {
    case (true, true):
      return "Hazard"
    case (true, false):
      return "Left"
    case (false, true):
      return "Right"
    case (false, false):
      return "Off"
    }
  }

  var gForceText: String {
    func part(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? Self.missingValueText }
    return "\(part(accelX))/\(part(accelY))/\(part(accelZ))"
  }

  var compactText: String {
    compactText(unit: .kilometersPerHour)
  }

  func compactText(unit: TelemetrySpeedUnit) -> String {
    "Speed: \(speedText(unit: unit))  Pedal: \(acceleratorText)  Steer: \(steeringText)  Gear: \(gear)  Assist: \(autopilot)  Brake: \(brakeApplied ? "On" : "Off")"
  }
}

nonisolated struct TescamEventSummary: Identifiable, Hashable {
  let id: String
  let clipIndex: Int
  let timestamp: Date
  let folderURL: URL?
  let thumbnailURL: URL?
  let city: String
  let street: String
  let reason: String
  let camera: String
  let coordinate: TelemetryCoordinate?
  /// False when the event has no readable trigger timestamp and `timestamp` is only
  /// the clip's own start, so playback falls back to the folder start.
  var hasRecordedTrigger: Bool = true
  /// Every clip set that covers a minute of the event's folder, in timeline order,
  /// also where the loaded copy lies in another folder. Empty means `clipIndex` alone.
  var clipIndices: [Int] = []
  /// There is an event.json, but nothing could be read from it.
  var isEventFileUnreadable: Bool = false

  var locationTitle: String {
    let trimmedStreet = street.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedCity = city.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedStreet.isEmpty, !trimmedCity.isEmpty {
      return "\(trimmedStreet), \(trimmedCity)"
    }
    if !trimmedStreet.isEmpty || !trimmedCity.isEmpty {
      return trimmedStreet + trimmedCity
    }
    return coordinate?.isUsable == true ? "GPS Event" : "Event"
  }

  var reasonTitle: String {
    reason
      .replacingOccurrences(of: "_", with: " ")
      .capitalized
  }
}

enum TescamEventSortMode: String, CaseIterable, Identifiable {
  case oldestFirst
  case newestFirst
  case location

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .oldestFirst:
      return "Oldest"
    case .newestFirst:
      return "Newest"
    case .location:
      return "Place"
    }
  }
}

struct PreviewTimelineState: Equatable {
  var currentGlobalSeconds: Double
  var activeClipSetIndex: Int
  var playing: Bool
}

@MainActor
final class PlaybackUIState: ObservableObject {
  @Published var currentSeconds: Double = 0
  @Published var overlayText: String = ""
  @Published var telemetryText: String = ""
  @Published var telemetryModel: TelemetryDisplayModel?
  @Published var telemetryReading = TelemetryReading.unavailable(source: nil, requestedSeconds: 0)
  /// What each camera's cell in the preview shows, or why it is black.
  @Published var cameraStates: [Camera: CameraPreviewState] = [:]
}

struct DebugEvent: Identifiable, Hashable {
  let id = UUID()
  let timestamp: Date
  let category: String
  let message: String
}

final class DebugLogSink: ObservableObject {
  @Published private(set) var events: [DebugEvent] = []

  private let logger = Logger(subsystem: "com.magrathean.Tescam", category: "debug")
  private let maxEventCount = 250

  func record(_ message: String, category: String) {
    // Categories are fixed identifiers (e.g. "export", "import") so they
    // stay .public for filtering. Message content is dynamic and may
    // contain user-facing file paths (export destinations, source-folder
    // URLs). Mark it .private so it's redacted in Console.app /
    // sysdiagnose without a debugger attached. The in-app `Show Log`
    // surface still receives the full string via the in-memory `events`
    // array below — that's the canonical user-facing diagnostic.
    logger.log("[\(category, privacy: .public)] \(message, privacy: .private)")
    events.append(DebugEvent(timestamp: Date(), category: category, message: message))
    if events.count > maxEventCount {
      events.removeFirst(events.count - maxEventCount)
    }
  }
}

struct TimelinePlaybackSegment: Equatable {
  let clipIndex: Int?
  let startSeconds: Double
  let duration: Double

  func matchesLoadedSegment(
    clipIndex: Int?,
    startSeconds: Double,
    duration: Double,
    tolerance: Double = 0.001
  ) -> Bool {
    self.clipIndex == clipIndex
      && abs(self.startSeconds - startSeconds) <= tolerance
      && abs(self.duration - duration) <= tolerance
  }
}

/// One selected passage of one clip: which clip (by identity, never by
/// wall-clock date) and the local in/out seconds inside it. Ordered lists of
/// these carry a selection from the timeline through rendering and evidence, so
/// two recordings that overlap in wall-clock time stay distinguishable.
nonisolated struct SelectedClipInterval: Equatable, Hashable {
  let clipID: String
  let localStart: Double
  let localEnd: Double
  /// Timeline (displayed-order) seconds at `localStart`, when known.
  let timelineStart: Double?

  init(clipID: String, localStart: Double, localEnd: Double, timelineStart: Double? = nil) {
    self.clipID = clipID
    self.localStart = localStart
    self.localEnd = localEnd
    self.timelineStart = timelineStart
  }

  var duration: Double { max(0, localEnd - localStart) }

  static func totalDuration(_ intervals: [SelectedClipInterval]) -> Double {
    intervals.reduce(0) { $0 + $1.duration }
  }

  /// Intervals from wall-clock bounds, for callers that only have dates: each
  /// set, ordered by date then timestamp, contributes its overlap with the
  /// window.
  static func derived(from sets: [ClipSet], trimStartDate: Date, trimEndDate: Date) -> [SelectedClipInterval] {
    let ordered = sets.sorted { lhs, rhs in
      lhs.date == rhs.date ? lhs.timestamp < rhs.timestamp : lhs.date < rhs.date
    }
    var result: [SelectedClipInterval] = []
    for set in ordered {
      let clipEnd = set.date.addingTimeInterval(max(1.0 / 30.0, set.duration))
      let from = max(set.date, trimStartDate)
      let to = min(clipEnd, trimEndDate)
      guard to.timeIntervalSince(from) > 0 else { continue }
      result.append(SelectedClipInterval(
        clipID: set.id,
        localStart: from.timeIntervalSince(set.date),
        localEnd: to.timeIntervalSince(set.date)
      ))
    }
    return result
  }

  /// Clock bounds of a selection, derived from its intervals: the earliest
  /// recorded start and the latest recorded end.
  static func clockBounds(of intervals: [SelectedClipInterval], sets: [ClipSet]) -> (start: Date, end: Date)? {
    let byID = Dictionary(sets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var start: Date?
    var end: Date?
    for interval in intervals {
      guard let set = byID[interval.clipID] else { continue }
      let from = set.date.addingTimeInterval(interval.localStart)
      let to = set.date.addingTimeInterval(interval.localEnd)
      start = start.map { min($0, from) } ?? from
      end = end.map { max($0, to) } ?? to
    }
    guard let start, let end else { return nil }
    return (start, end)
  }
}

/// A selected interval bound to its clip set, clamped to the set's duration.
nonisolated struct ResolvedClipInterval {
  let set: ClipSet
  let interval: SelectedClipInterval

  var localStart: Double { interval.localStart }
  var localEnd: Double { interval.localEnd }
  var duration: Double { interval.duration }

  /// Intervals in their given order. Unknown clips and empty passages are
  /// dropped; local bounds are clamped to the clip.
  static func resolve(_ intervals: [SelectedClipInterval], sets: [ClipSet]) -> [ResolvedClipInterval] {
    let byID = Dictionary(sets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var result: [ResolvedClipInterval] = []
    for interval in intervals {
      guard let set = byID[interval.clipID] else { continue }
      let from = max(0, interval.localStart)
      let to = min(max(1.0 / 30.0, set.duration), interval.localEnd)
      guard to > from else { continue }
      result.append(ResolvedClipInterval(
        set: set,
        interval: SelectedClipInterval(
          clipID: interval.clipID, localStart: from, localEnd: to, timelineStart: interval.timelineStart
        )
      ))
    }
    return result
  }
}

/// Lays the recorded clips end to end in clock order: unrecorded time takes no
/// place on the timeline, so every position belongs to a clip.
struct TimelineCoverageMap {
  let anchorDate: Date?
  let totalDuration: Double

  private let sortedOriginalIndices: [Int]
  private let sortedClipIDs: [String]
  private let originalToSortedIndices: [Int]
  private let startOffsets: [Double]
  private let endOffsets: [Double]
  private let prefixMaxEndOffsets: [Double]
  private let sortedEndOffsets: [Double]
  private let sourceStartDates: [Date]
  private let sourceEndDates: [Date]

  init(sets: [ClipSet]) {
    guard !sets.isEmpty else {
      anchorDate = nil
      totalDuration = 0
      sortedOriginalIndices = []
      sortedClipIDs = []
      originalToSortedIndices = []
      startOffsets = []
      endOffsets = []
      prefixMaxEndOffsets = []
      sortedEndOffsets = []
      sourceStartDates = []
      sourceEndDates = []
      return
    }

    let ordered = sets.enumerated().sorted { lhs, rhs in
      if lhs.element.date == rhs.element.date {
        if lhs.element.timestamp == rhs.element.timestamp {
          return lhs.element.id < rhs.element.id
        }
        return lhs.element.timestamp < rhs.element.timestamp
      }
      return lhs.element.date < rhs.element.date
    }

    anchorDate = ordered[0].element.date

    var sortedOriginalIndices: [Int] = []
    var originalToSortedIndices = Array(repeating: -1, count: sets.count)
    var startOffsets: [Double] = []
    var endOffsets: [Double] = []
    var sortedEndOffsets: [Double] = []
    var sourceStartDates: [Date] = []
    var sourceEndDates: [Date] = []
    var recordedOffset = 0.0
    sortedOriginalIndices.reserveCapacity(ordered.count)
    startOffsets.reserveCapacity(ordered.count)
    endOffsets.reserveCapacity(ordered.count)
    sortedEndOffsets.reserveCapacity(ordered.count)
    sourceStartDates.reserveCapacity(ordered.count)
    sourceEndDates.reserveCapacity(ordered.count)

    for (sortedIndex, item) in ordered.enumerated() {
      let originalIndex = item.offset
      let set = item.element
      let duration = max(1.0 / 30.0, set.duration)
      let start = recordedOffset
      let end = start + duration
      recordedOffset = end

      sortedOriginalIndices.append(originalIndex)
      originalToSortedIndices[originalIndex] = sortedIndex
      startOffsets.append(start)
      endOffsets.append(end)
      sortedEndOffsets.append(end)
      sourceStartDates.append(set.date)
      sourceEndDates.append(set.date.addingTimeInterval(duration))
    }

    var prefixMaxEndOffsets: [Double] = []
    prefixMaxEndOffsets.reserveCapacity(endOffsets.count)
    var coveredEnd = 0.0
    for endOffset in endOffsets {
      coveredEnd = max(coveredEnd, endOffset)
      prefixMaxEndOffsets.append(coveredEnd)
    }

    self.sortedOriginalIndices = sortedOriginalIndices
    self.sortedClipIDs = ordered.map(\.element.id)
    self.originalToSortedIndices = originalToSortedIndices
    self.startOffsets = startOffsets
    self.endOffsets = endOffsets
    self.prefixMaxEndOffsets = prefixMaxEndOffsets
    self.sortedEndOffsets = sortedEndOffsets.sorted()
    self.sourceStartDates = sourceStartDates
    self.sourceEndDates = sourceEndDates
    self.totalDuration = max(1.0 / 30.0, endOffsets.max() ?? 0)
  }

  func date(forGlobalSeconds seconds: Double) -> Date? {
    guard let anchorDate else { return nil }
    let clamped = max(0, min(seconds, totalDuration))
    guard !startOffsets.isEmpty else { return anchorDate }
    if clamped >= totalDuration, let last = sourceEndDates.last {
      return last
    }
    let index = max(0, min(startOffsets.count - 1, upperBound(in: startOffsets, for: clamped) - 1))
    let local = max(0, min(clamped - startOffsets[index], endOffsets[index] - startOffsets[index]))
    return sourceStartDates[index].addingTimeInterval(local)
  }

  func globalSeconds(for date: Date) -> Double {
    guard !sourceStartDates.isEmpty else { return 0 }
    if date <= sourceStartDates[0] {
      return 0
    }
    for index in sourceStartDates.indices {
      if date >= sourceStartDates[index], date <= sourceEndDates[index] {
        return max(0, min(totalDuration, startOffsets[index] + date.timeIntervalSince(sourceStartDates[index])))
      }
      if index + 1 < sourceStartDates.count,
         date > sourceEndDates[index],
         date < sourceStartDates[index + 1] {
        return startOffsets[index + 1]
      }
    }
    return totalDuration
  }

  func clipStartOffset(at index: Int) -> Double {
    guard index >= 0, index < originalToSortedIndices.count else { return 0 }
    let sortedIndex = originalToSortedIndices[index]
    guard sortedIndex >= 0 else { return 0 }
    return startOffsets[sortedIndex]
  }

  func activeClipIndex(at globalSeconds: Double, tolerance: Double = 0.001) -> Int? {
    guard !startOffsets.isEmpty else { return nil }
    let clamped = max(0, min(globalSeconds, totalDuration))
    var candidate = upperBound(in: startOffsets, for: clamped) - 1

    while candidate >= 0 {
      if prefixMaxEndOffsets[candidate] + tolerance < clamped {
        break
      }
      if endOffsets[candidate] + tolerance >= clamped {
        return sortedOriginalIndices[candidate]
      }
      candidate -= 1
    }

    return nil
  }

  func nearestClipIndex(to globalSeconds: Double) -> Int {
    if let active = activeClipIndex(at: globalSeconds) {
      return active
    }
    guard !startOffsets.isEmpty else { return 0 }
    let candidate = max(0, upperBound(in: startOffsets, for: globalSeconds) - 1)
    return sortedOriginalIndices[candidate]
  }

  func playbackSegment(
    at globalSeconds: Double,
    tolerance: Double = 0.001,
    minimumDuration: Double = 1.0 / 30.0
  ) -> TimelinePlaybackSegment {
    guard !startOffsets.isEmpty else {
      return TimelinePlaybackSegment(
        clipIndex: nil,
        startSeconds: 0,
        duration: max(minimumDuration, totalDuration)
      )
    }

    let clamped = max(0, min(globalSeconds, totalDuration))
    let clipIndex = activeClipIndex(at: clamped, tolerance: tolerance) ?? nearestClipIndex(to: clamped)
    let sortedIndex = originalToSortedIndices[clipIndex]
    let start = startOffsets[sortedIndex]
    let end = endOffsets[sortedIndex]
    return TimelinePlaybackSegment(
      clipIndex: clipIndex,
      startSeconds: start,
      duration: max(minimumDuration, end - start)
    )
  }

  /// The clips, in displayed order, that the timeline selection
  /// `startSeconds..<endSeconds` covers, each with its own local in/out. This is
  /// the identity of the selection: it stays correct when recordings overlap in
  /// wall-clock time, where dates cannot tell the clips apart.
  func selectedIntervals(
    startSeconds: Double,
    endSeconds: Double,
    minimumDuration: Double = 1e-6
  ) -> [SelectedClipInterval] {
    guard !startOffsets.isEmpty, endSeconds > startSeconds else { return [] }
    var result: [SelectedClipInterval] = []
    // Clip starts are non-decreasing in displayed order, so nothing at or
    // after the selection end can contribute.
    let limit = upperBound(in: startOffsets, for: endSeconds)
    // Recorded-clip offsets are contiguous, so earlier clips end before the selection starts.
    let first = max(0, upperBound(in: startOffsets, for: startSeconds) - 1)
    for index in first..<max(first, limit) {
      let clipStart = startOffsets[index]
      let from = max(startSeconds, clipStart)
      let to = min(endSeconds, endOffsets[index])
      guard to - from > minimumDuration else { continue }
      result.append(SelectedClipInterval(
        clipID: sortedClipIDs[index],
        localStart: from - clipStart,
        localEnd: to - clipStart,
        timelineStart: from
      ))
    }
    return result
  }

  func completedClipCount(at globalSeconds: Double) -> Int {
    guard !sortedEndOffsets.isEmpty else { return 0 }
    let clamped = max(0, min(globalSeconds, totalDuration))
    return upperBound(in: sortedEndOffsets, for: clamped)
  }

  /// Where playback of the whole timeline skips unrecorded clock time.
  func clockJumps(minimumSkip: Double = 1) -> [ClockJump] {
    ClockJump.all(
      in: startOffsets.indices.map {
        (timelineSeconds: startOffsets[$0], start: sourceStartDates[$0], end: sourceEndDates[$0])
      },
      minimumSkip: minimumSkip
    )
  }

  /// Earliest recorded start and latest recorded end, in clock time.
  var clockExtent: (start: Date, end: Date)? {
    guard let start = sourceStartDates.first, let end = sourceEndDates.max() else { return nil }
    return (start, end)
  }

  private func upperBound(in values: [Double], for target: Double) -> Int {
    var low = 0
    var high = values.count

    while low < high {
      let mid = (low + high) / 2
      if values[mid] <= target {
        low = mid + 1
      } else {
        high = mid
      }
    }

    return low
  }
}

/// One join on the compressed (recorded) timeline where the clock skips
/// unrecorded time: playback goes straight from `lastCoveredDate` to
/// `nextStartDate`, `skippedSeconds` of clock later.
nonisolated struct ClockJump: Equatable, Hashable {
  /// Position of the join on the compressed timeline.
  let timelineSeconds: Double
  let skippedSeconds: Double
  let lastCoveredDate: Date
  let nextStartDate: Date

  /// The jumps between passages shown in this order. A passage that starts inside
  /// time an earlier one already covers, or exactly where it ends, is not a jump.
  static func all(
    in passages: [(timelineSeconds: Double, start: Date, end: Date)], minimumSkip: Double = 1
  ) -> [ClockJump] {
    guard var coveredEnd = passages.first?.end else { return [] }
    var jumps: [ClockJump] = []
    for passage in passages.dropFirst() {
      let skipped = passage.start.timeIntervalSince(coveredEnd)
      if skipped > minimumSkip {
        jumps.append(ClockJump(
          timelineSeconds: passage.timelineSeconds,
          skippedSeconds: skipped,
          lastCoveredDate: coveredEnd,
          nextStartDate: passage.start
        ))
      }
      coveredEnd = max(coveredEnd, passage.end)
    }
    return jumps
  }

  /// The jumps of a selection. Measured between the selected passages alone: a
  /// longer recording beside them may cover time that the movie does not show.
  static func all(in intervals: [ResolvedClipInterval]) -> [ClockJump] {
    var passages: [(timelineSeconds: Double, start: Date, end: Date)] = []
    var position = 0.0
    for item in intervals {
      passages.append((
        timelineSeconds: item.interval.timelineStart ?? position,
        start: item.set.date.addingTimeInterval(item.localStart),
        end: item.set.date.addingTimeInterval(item.localEnd)
      ))
      position += item.duration
    }
    return all(in: passages)
  }
}

/// One join in a movie where the clock goes back: recordings that overlap are
/// shown one after the other, each in full.
nonisolated struct ClockRewind: Equatable, Hashable {
  /// Position of the join in the movie.
  let movieSeconds: Double
  let seconds: Double

  var message: String {
    "The clock goes back \(ClockText.duration(seconds)) at \(ExportCoverageGap.clock(movieSeconds)) in the video."
  }

  /// The joins of `intervals` in movie order, with the tolerance of `clockJumps`.
  static func all(in intervals: [ResolvedClipInterval], minimumSeconds: Double = 1) -> [ClockRewind] {
    var result: [ClockRewind] = []
    var position = 0.0
    var shownUntil: Date?
    for item in intervals {
      let start = item.set.date.addingTimeInterval(item.localStart)
      if let shownUntil, shownUntil.timeIntervalSince(start) > minimumSeconds {
        result.append(ClockRewind(movieSeconds: position, seconds: shownUntil.timeIntervalSince(start)))
      }
      shownUntil = item.set.date.addingTimeInterval(item.localEnd)
      position += item.duration
    }
    return result
  }
}

/// Recorded footage versus clock time, for onboarding, coverage and export text.
/// "Recorded" is footage that exists; "clock span" is first start to last end and
/// includes every skipped jump.
nonisolated struct ClockCoverage: Equatable {
  let recordedSeconds: Double
  let clockSpanSeconds: Double
  let start: Date?
  let end: Date?
  let jumps: [ClockJump]

  var skippedSeconds: Double { jumps.reduce(0) { $0 + $1.skippedSeconds } }

  static let empty = ClockCoverage(recordedSeconds: 0, clockSpanSeconds: 0, start: nil, end: nil, jumps: [])

  init(recordedSeconds: Double, clockSpanSeconds: Double, start: Date?, end: Date?, jumps: [ClockJump]) {
    self.recordedSeconds = recordedSeconds
    self.clockSpanSeconds = clockSpanSeconds
    self.start = start
    self.end = end
    self.jumps = jumps
  }

  init(sets: [ClipSet], minimumSkip: Double = 1) {
    let map = TimelineCoverageMap(sets: sets)
    guard let extent = map.clockExtent else {
      self = .empty
      return
    }
    self.init(
      recordedSeconds: map.totalDuration,
      clockSpanSeconds: extent.end.timeIntervalSince(extent.start),
      start: extent.start,
      end: extent.end,
      jumps: map.clockJumps(minimumSkip: minimumSkip)
    )
  }
}

/// Wording for recorded duration, clock span and jumps. Pure; all clock times
/// are read in the zone the footage was indexed in.
nonisolated enum ClockText {
  /// "30 s", "2 min 10 s", "1 h 05 min".
  static func duration(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    if total < 60 { return "\(total) s" }
    if total < 3600 {
      let s = total % 60
      return s == 0 ? "\(total / 60) min" : "\(total / 60) min \(s) s"
    }
    let m = (total % 3600) / 60
    return m == 0 ? "\(total / 3600) h" : "\(total / 3600) h \(String(format: "%02d", m)) min"
  }

  /// Length of a selection or a movie: `duration`, with tenths below one minute ("8.7 s").
  static func length(_ seconds: Double) -> String {
    let tenths = Int((max(0, seconds) * 10).rounded())
    guard tenths < 600, tenths % 10 != 0 else { return duration(seconds) }
    return "\(tenths / 10).\(tenths % 10) s"
  }

  static func timeOfDay(_ date: Date, timeZone: TimeZone, withDate: Bool = false) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = withDate ? "yyyy-MM-dd HH:mm:ss" : "HH:mm:ss"
    return formatter.string(from: date)
  }

  static func spansDays(_ start: Date, _ end: Date, timeZone: TimeZone) -> Bool {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return !calendar.isDate(start, inSameDayAs: end)
  }

  /// "30 s recorded · 2 min 10 s clock span · 2 clock jumps (1 min 40 s skipped)".
  static func coverageLine(_ coverage: ClockCoverage) -> String {
    var parts = ["\(duration(coverage.recordedSeconds)) recorded"]
    if !coverage.jumps.isEmpty || abs(coverage.clockSpanSeconds - coverage.recordedSeconds) > 1 {
      parts.append("\(duration(coverage.clockSpanSeconds)) clock span")
    }
    if !coverage.jumps.isEmpty {
      let n = coverage.jumps.count
      parts.append("\(n) clock \(n == 1 ? "jump" : "jumps") (\(duration(coverage.skippedSeconds)) skipped)")
    }
    return parts.joined(separator: " · ")
  }

  /// "clock change +00:00 → +01:00" when the clocks changed between the two times.
  private static func clockChange(_ start: Date, _ end: Date, timeZone: TimeZone) -> String? {
    guard timeZone.secondsFromGMT(for: start) != timeZone.secondsFromGMT(for: end) else { return nil }
    return "clock change \(EvidenceFormat.offsetText(for: timeZone, at: start)) → \(EvidenceFormat.offsetText(for: timeZone, at: end))"
  }

  /// "Skips 50 s: 10:00:10 → 10:01:00". Dates are included when the join crosses
  /// midnight or a clock change, which is named: the two times alone would then
  /// contradict the length.
  static func jumpLabel(_ jump: ClockJump, timeZone: TimeZone) -> String {
    let change = clockChange(jump.lastCoveredDate, jump.nextStartDate, timeZone: timeZone)
    let withDate = change != nil || spansDays(jump.lastCoveredDate, jump.nextStartDate, timeZone: timeZone)
    return "Skips \(duration(jump.skippedSeconds)): "
      + "\(timeOfDay(jump.lastCoveredDate, timeZone: timeZone, withDate: withDate)) → "
      + "\(timeOfDay(jump.nextStartDate, timeZone: timeZone, withDate: withDate))"
      + (change.map { " · \($0)" } ?? "")
  }

  /// The selection in unambiguous terms: clock bounds (with dates when it spans
  /// midnight, and the offset change when the clock changed), footage length, and
  /// any jumps inside it. `footageSeconds` is what the export will contain.
  static func selectionLine(
    start: Date,
    end: Date,
    footageSeconds: Double,
    jumpsInside: [ClockJump],
    timeZone: TimeZone
  ) -> String {
    let change = clockChange(start, end, timeZone: timeZone)
    let withDate = change != nil || spansDays(start, end, timeZone: timeZone)
    var line = "\(timeOfDay(start, timeZone: timeZone, withDate: withDate)) → "
      + "\(timeOfDay(end, timeZone: timeZone, withDate: withDate))"
    line += " · \(length(footageSeconds)) of footage"
    if let change { line += " · \(change)" }
    let elapsed = end.timeIntervalSince(start)
    if !jumpsInside.isEmpty {
      let skipped = jumpsInside.reduce(0) { $0 + $1.skippedSeconds }
      line += " · \(jumpsInside.count) clock \(jumpsInside.count == 1 ? "jump" : "jumps") (\(duration(skipped)) skipped)"
    } else if abs(elapsed - footageSeconds) > 1 {
      line += " · \(duration(elapsed)) on the clock"
    }
    return line
  }
}

struct ExportJobSnapshot: Identifiable {
  let id: UUID
  let request: ExportRequest
  var phase: ExportJobPhase
  var progress: Double
  var phaseLabel: String
  var startedAt: Date
  var finishedAt: Date?
  var outputURL: URL
  var logFileURL: URL
  var workingDirectoryURL: URL?
  var failureCategory: ExportFailureCategory?
  var failureReason: String?
  var completedParts: Int
  var totalParts: Int
  var completedDuration: Double
  var totalDuration: Double
  var isIndeterminate: Bool
  var isTerminal: Bool
  var canRevealOutput: Bool
  var canRevealWorkingFiles: Bool
  var canRetry: Bool
  var isCancelled: Bool
  /// Evidence files written next to `outputURL`, if the option was on.
  var evidenceFileURLs: [URL] = []
  /// Source clips that could not be read to the end, so they have no hash.
  var evidenceUnreadableClips: [String] = []
  /// The whole movie is at its destination; only its evidence files are missing.
  var movieIsComplete: Bool = false
  /// A stop was requested and the job has not settled yet. The phase stays the
  /// real work phase; the destination decides the outcome.
  var cancelRequested: Bool = false
  /// The job never started: preflight refused it. No work, no movie.
  var isBlocked: Bool = false
  /// Length of the partial movie that was saved after a stop, read from the file.
  var savedDuration: Double?
  /// Exports that were waiting in the queue when this one was stopped; stopping
  /// removes them so the next one does not start by itself.
  var discardedQueuedCount: Int = 0
  /// The name a partial movie should have, when it had to take the name chosen
  /// for the whole one.
  var suggestedPartialName: String?
  /// Black stretches found while rendering, one line for each camera and stretch.
  var missingFootage: [String] = []
  /// Names of clips whose telemetry was wanted and could not be read in full.
  var incompleteTelemetry: [String] = []
  /// The export was stopped because the app left the screen (iPhone and iPad).
  var leftScreen = false

  var elapsedTime: TimeInterval {
    (finishedAt ?? Date()).timeIntervalSince(startedAt)
  }

  var progressPercentText: String {
    "\(Int((progress * 100).rounded()))%"
  }

  var detailText: String {
    if totalDuration > 0 {
      return "\(formatPlaybackDuration(completedDuration)) / \(formatPlaybackDuration(totalDuration))"
    }
    if totalParts > 0 {
      return "\(completedParts) / \(totalParts) clips"
    }
    return request.selectedRangeText
  }
}

/// The confirmation shown when the Mac is asked to quit during an export.
nonisolated struct ExportQuitPrompt: Equatable {
  let title: String
  let message: String
  let stopLabel: String
  let keepLabel: String

  static func make(
    phaseLabel: String, progressPercent: Int, queuedCount: Int,
    writesEvidence: Bool = false, movieIsComplete: Bool = false
  ) -> ExportQuitPrompt {
    var message = "An export is still running (\(phaseLabel.lowercased()), \(progressPercent)%). "
    if movieIsComplete {
      message += ExportEvidenceNotes.stopKeepsWholeMovie
    } else {
      message += "Stopping keeps the footage rendered so far as a partial video at the place you chose. "
        + "If nothing has been rendered yet, nothing is saved."
      if writesEvidence { message += " " + ExportEvidenceNotes.stopWritesNone }
    }
    message += " Tescam quits once the export has stopped."
    if queuedCount > 0 {
      message += " \(queuedCount) queued \(queuedCount == 1 ? "export" : "exports") will not run."
    }
    return ExportQuitPrompt(
      title: "Stop the export and quit?", message: message, stopLabel: "Stop and Quit", keepLabel: "Keep Exporting"
    )
  }

  /// Asked when the app is about to quit while original clips are being copied.
  static let copying = ExportQuitPrompt(
    title: "Stop copying and quit?",
    message: "The original clips are still being copied. If you quit now, the unfinished copy is removed. "
      + "The recordings themselves are not changed.",
    stopLabel: "Stop and Quit", keepLabel: "Keep Copying"
  )

  /// Asked when a stopped export has not settled for a long time.
  static func overdue(movieIsComplete: Bool) -> ExportQuitPrompt {
    ExportQuitPrompt(
      title: "The export has not stopped yet",
      message: "The drive may be slow or not responding. " + (movieIsComplete
        ? "The video is complete. If you quit now, it has no evidence files."
        : "If you quit now, the partial video is not saved."),
      stopLabel: "Quit Now", keepLabel: "Keep Waiting"
    )
  }
}

/// What the export sheet shows for a job. Pure, so each state of the export
/// controller can be checked against it without a view.
struct ExportStatusPresentation: Equatable {
  enum Bar: Equatable {
    case none
    case determinate(Double)
    case indeterminate
  }

  let title: String
  let detail: String
  let bar: Bar
  /// "Cancel Export" is offered while the job runs; once asked it stays visible but disabled.
  let showsCancel: Bool
  let cancelEnabled: Bool
}

/// Where a finished movie is when the job ends. The Mac writes straight to the
/// place chosen in the save panel; iPhone and iPad render into temporary app
/// storage, so the movie is only "saved" once the user has sent it somewhere.
nonisolated enum ExportResultPlacement: Equatable {
  case chosenDestination
  case temporaryStorage

  static var current: ExportResultPlacement {
    #if os(macOS)
    return .chosenDestination
    #else
    return .temporaryStorage
    #endif
  }
}

/// What the system reported about the last attempt to move a temporary result
/// out of the app. Only `savedToFiles` and `shared` are confirmations, and
/// neither says the temporary copy is gone: it stays available.
nonisolated enum ExportTransferOutcome: Equatable {
  /// The document picker returned copies at the chosen place.
  case savedToFiles(count: Int, folder: String?)
  /// A share activity ran to completion. The destination is the activity's, unknown here.
  case shared(activity: String?)
  /// The picker or share sheet was dismissed with nothing done.
  case cancelled
  case failed(String)
}

nonisolated enum ExportEvidenceNotes {
  static let stopKeepsWholeMovie = "The video is complete. Stopping now leaves it without evidence files."
  static let stopWritesNone = "No evidence files are written if you stop."

  /// "a.mp4, b.mp4, c.mp4 and 2 more".
  static func clipList(_ names: [String]) -> String {
    let shown = names.prefix(3).joined(separator: ", ")
    return names.count > 3 ? "\(shown) and \(names.count - 3) more" : shown
  }

  /// "Manifest", "Telemetry CSV", "GPS track" or a generic name for a companion file.
  static func role(ofCompanion url: URL) -> String {
    let name = url.lastPathComponent.lowercased()
    if name.hasSuffix("manifest.json") { return "Manifest" }
    switch url.pathExtension.lowercased() {
    case "csv": return "Telemetry CSV"
    case "gpx": return "GPS track"
    case "pdf": return "Report"
    case "png": return "Poster frame"
    default: return "Companion file"
    }
  }

  /// Why a companion file the user asked for is not among the results. The CSV
  /// is written from the first telemetry sample in range and the GPX track from
  /// the first sample with a GPS position, so a clip without them yields no file.
  /// Empty unless evidence files were requested and the manifest was written.
  static func omissions(
    requested: Bool, privacyMask: Bool, files: [URL], telemetryIsIncomplete: Bool = false
  ) -> [String] {
    guard requested, !files.isEmpty else { return [] }
    let hasCSV = files.contains { $0.pathExtension.lowercased() == "csv" }
    let hasGPX = files.contains { $0.pathExtension.lowercased() == "gpx" }
    if privacyMask {
      return hasCSV || hasGPX ? [] : ["No telemetry CSV or GPX track was written because privacy mode is on."]
    }
    switch (hasCSV, hasGPX) {
    case (true, true):
      return []
    case (true, false):
      return ["No GPX track was written: the telemetry in this range has no GPS position."]
    case (false, true):
      return []
    case (false, false) where telemetryIsIncomplete:
      return ["No telemetry CSV or GPX track was written, because the telemetry could not be read."]
    case (false, false):
      return ["No telemetry CSV or GPX track was written: none of the selected clips has telemetry samples in this range, so the manifest is the only companion file."]
    }
  }
}

extension ExportJobSnapshot {
  /// Files that exist on disk and belong to a finished or partial result.
  var savedOutputURLs: [URL] {
    guard canRevealOutput else { return [] }
    return ([outputURL] + evidenceFileURLs).filter { FileManager.default.fileExists(atPath: $0.path) }
  }

  var statusDismissLabel: String {
    savedOutputURLs.isEmpty ? "Back to export settings" : "Done"
  }

  var statusTitle: String { presentation.title }
  var statusDetail: String { presentation.detail }

  /// Companion files that were asked for and are missing, with the reason.
  var evidenceOmissionNotes: [String] {
    if savedDuration != nil, request.evidenceFiles {
      return ["No evidence files were written, because the video is partial."]
    }
    guard phase == .completed, failureReason == nil else { return [] }
    let files = evidenceFileURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
    var notes = ExportEvidenceNotes.omissions(
      requested: request.evidenceFiles && request.evidenceTelemetry,
      privacyMask: request.overlayOptions.privacyMask,
      files: files,
      telemetryIsIncomplete: !incompleteTelemetry.isEmpty
    )
    if !files.isEmpty, !evidenceUnreadableClips.isEmpty {
      notes.append("Could not be read to the end, so the manifest lists no hash for: \(ExportEvidenceNotes.clipList(evidenceUnreadableClips)).")
    }
    return notes
  }

  var presentation: ExportStatusPresentation {
    presentation(placement: .current, transfer: nil)
  }

  /// The black stretches found while rendering, the first ones in full.
  private var missingFootageLines: [String] {
    guard !missingFootage.isEmpty else { return [] }
    let shown = missingFootage.prefix(6)
    let more = missingFootage.count - shown.count
    let rest = "\(more) more\(request.evidenceFiles && phase == .completed ? ", all listed in the manifest" : "")."
    return ["Missing from this video:"] + shown + (more > 0 ? [rest] : [])
  }

  /// The recorded time in a result, to tell one from another in a list.
  var resultTitle: String {
    // Of a video from an earlier launch only the time of the export is known.
    guard request.trimEndDate > request.trimStartDate else { return request.selectedRangeText }
    let zone = request.evidenceTimeZone
    let spansDays = ClockText.spansDays(request.trimStartDate, request.trimEndDate, timeZone: zone)
    return "\(ClockText.timeOfDay(request.trimStartDate, timeZone: zone, withDate: true)) → "
      + ClockText.timeOfDay(request.trimEndDate, timeZone: zone, withDate: spansDays)
  }

  /// "Ready to save · 1.2 GB", with "Partial" in front for a movie that was stopped.
  func resultDetail(isSavedToFiles: Bool) -> String {
    let bytes = savedOutputURLs.reduce(Int64(0)) { sum, url in
      sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    let parts = [savedDuration != nil || isCancelled ? "Partial" : nil, isSavedToFiles ? "Saved to Files" : "Ready to save"]
    return (parts.compactMap { $0 } + [ExportPreflight.formatBytes(bytes)]).joined(separator: " · ")
  }

  private var incompleteTelemetryLines: [String] {
    guard !incompleteTelemetry.isEmpty else { return [] }
    return ["The telemetry could not be read in full from: \(ExportEvidenceNotes.clipList(incompleteTelemetry))."]
  }

  /// What a result file is, for the list of files in a result.
  func role(of url: URL) -> String {
    if url == outputURL { return "Video" }
    return ExportEvidenceNotes.role(ofCompanion: url)
  }

  /// `placement` says whether a finished movie is at its destination or still
  /// in temporary storage; `transfer` is the outcome of the last attempt to
  /// move it out, `confirmedCopy` the last one that Files confirmed, which a later
  /// attempt does not undo. Nothing claims a permanent destination without a
  /// confirmation.
  func presentation(
    placement: ExportResultPlacement,
    transfer: ExportTransferOutcome?,
    confirmedCopy: ExportTransferOutcome? = nil,
    listsFiles: Bool = true
  ) -> ExportStatusPresentation {
    let saved = !savedOutputURLs.isEmpty
    let temporary = placement == .temporaryStorage
    let names = savedOutputURLs.map(\.lastPathComponent)
    func withSaved(_ text: String) -> String {
      let text = text.trimmingCharacters(in: .newlines)
      var lines = text.isEmpty ? [] : [text]
      if listsFiles, !names.isEmpty { lines.append("\(temporary ? "Ready to save" : "Saved"): \(names.joined(separator: ", "))") }
      if saved { lines += missingFootageLines + incompleteTelemetryLines + evidenceOmissionNotes }
      if temporary, saved {
        if let confirmedCopy, confirmedCopy != transfer, let note = Self.transferNote(confirmedCopy) { lines.append(note) }
        if let note = Self.transferNote(transfer) { lines.append(note) }
      }
      return lines.joined(separator: "\n")
    }
    var queueNote: String {
      discardedQueuedCount == 0 ? "" : "\n\(discardedQueuedCount) queued \(discardedQueuedCount == 1 ? "export was" : "exports were") removed and will not start; queue \(discardedQueuedCount == 1 ? "it" : "them") again if you still want \(discardedQueuedCount == 1 ? "it" : "them")."
    }
    var partialNote: String {
      guard let savedDuration else { return "" }
      var note = " It is \(ClockText.length(savedDuration)) long; the selection was \(ClockText.length(totalDuration))."
      if suggestedPartialName != nil {
        note += outputURL.deletingLastPathComponent().path == request.outputURL.deletingLastPathComponent().path
          ? " Its name still gives the whole selection, so rename it before you pass it on."
          : " There was no free name for it at the chosen place, so it is in a temporary folder. Move it to keep it."
      }
      return note
    }
    let confirmedInFiles: Bool = {
      if case .savedToFiles = confirmedCopy ?? transfer { return true }
      return false
    }()

    if !isTerminal {
      if cancelRequested {
        return ExportStatusPresentation(
          title: "Stopping Export",
          detail: movieIsComplete
            ? "The video is complete. Waiting for the evidence files to stop.\(queueNote)"
            : "Waiting for the export to settle: \(phaseLabel.lowercased()). What is saved depends on how far it got, and is shown here when it is done.\(queueNote)",
          bar: .indeterminate, showsCancel: true, cancelEnabled: false
        )
      }
      var lines = [detailText]
      if !evidenceUnreadableClips.isEmpty {
        lines.append("Could not be read to the end, so the evidence files will have no hash for: \(ExportEvidenceNotes.clipList(evidenceUnreadableClips)).\(movieIsComplete ? "" : " Cancel the export if you need it.")")
      }
      if movieIsComplete {
        lines.append(ExportEvidenceNotes.stopKeepsWholeMovie)
      } else {
        var stop = "Stopping keeps the footage rendered so far as a partial video. If nothing has been rendered yet, nothing is saved."
        if request.evidenceFiles { stop += " " + ExportEvidenceNotes.stopWritesNone }
        lines.append(stop)
      }
      if temporary {
        lines.append("Keep Tescam open and on screen until the export has finished."
          + (movieIsComplete ? "" : " If you leave it, the export stops and tries to keep the footage rendered so far."))
      }
      return ExportStatusPresentation(
        title: "Exporting Video",
        detail: lines.joined(separator: "\n"),
        bar: .determinate(max(0, min(progress, 1))), showsCancel: true, cancelEnabled: true
      )
    }

    if isBlocked {
      return ExportStatusPresentation(
        title: "Export Blocked",
        detail: (failureReason ?? "The export cannot start.") + "\nNo video was created.",
        bar: .none, showsCancel: false, cancelEnabled: false
      )
    }

    switch phase {
    case .completed:
      if !savedOutputURLs.contains(outputURL) {
        var missing = temporary
          ? "The export finished, but \(outputURL.lastPathComponent) is no longer in temporary storage. Export again to get a new copy."
          : "The export finished, but \(outputURL.lastPathComponent) is no longer where it was saved."
        if let failureReason { missing += "\n\(failureReason)" }
        if saved { missing += "\nOnly these files are left: \(names.joined(separator: ", "))" }
        return ExportStatusPresentation(
          title: "Video Not Found",
          detail: missing,
          bar: .none, showsCancel: false, cancelEnabled: false
        )
      }
      // The sheet shows the length and size with the file itself.
      var detail = failureReason ?? ""
      if cancelRequested, failureReason == nil {
        detail += "\nThe stop request arrived after the video was finished, so the whole video was kept."
      }
      if temporary, !confirmedInFiles {
        detail += "\nThe video is in temporary storage on this device. Choose Save to Files or Share to keep it."
      }
      let complete = missingFootage.isEmpty
      let title: String
      if temporary {
        title = (confirmedInFiles ? "Saved to Files" : "Video ready to save") + (complete ? "" : ", footage missing")
      } else if failureReason == nil {
        title = complete ? "Export Complete" : "Exported with Missing Footage"
      } else {
        title = complete ? "Video saved" : "Video saved, footage missing"
      }
      return ExportStatusPresentation(
        title: title, detail: withSaved(detail), bar: .determinate(1), showsCancel: false, cancelEnabled: false
      )
    case .failed:
      var detail = failureReason ?? detailText
      if savedDuration != nil, saved {
        detail += "\nThe footage rendered before that was \(temporary ? "kept in temporary storage" : "saved") as a partial video.\(partialNote)"
        if temporary, !confirmedInFiles { detail += "\nChoose Save to Files or Share to keep it." }
      } else if !canRevealOutput {
        detail += "\nNo video was saved."
      }
      return ExportStatusPresentation(
        title: savedDuration != nil && saved ? "Export Failed, Partial Video Kept" : "Export Failed", detail: withSaved(detail),
        bar: .none, showsCancel: false, cancelEnabled: false
      )
    case .cancelled:
      if saved {
        var detail = leftScreen ? "The export stopped because you left Tescam." : "Export stopped."
        detail += " A partial video was \(temporary ? "kept in temporary storage" : "saved")."
        detail += partialNote
        if temporary, !confirmedInFiles { detail += "\nChoose Save to Files or Share to keep it." }
        detail += queueNote
        return ExportStatusPresentation(
          title: temporary ? (confirmedInFiles ? "Partial Video Saved to Files" : "Partial video ready to save") : "Partial Video Saved",
          detail: withSaved(detail),
          bar: .none, showsCancel: false, cancelEnabled: false
        )
      }
      var detail = failureReason ?? "Export cancelled. No partial video was saved."
      if savedDuration != nil {
        detail = "Export stopped. A partial video was saved, but it is no longer where it was saved."
      } else if leftScreen {
        detail = "You left Tescam while the export was running.\n" + detail
      }
      return ExportStatusPresentation(
        title: "Export Cancelled", detail: detail + queueNote, bar: .none, showsCancel: false, cancelEnabled: false
      )
    default:
      return ExportStatusPresentation(
        title: "Exporting Video", detail: withSaved(failureReason ?? detailText),
        bar: .none, showsCancel: false, cancelEnabled: false
      )
    }
  }

  /// One line for the last transfer attempt, or nil before any.
  static func transferNote(_ transfer: ExportTransferOutcome?) -> String? {
    switch transfer {
    case nil:
      return nil
    case .savedToFiles(let count, let folder)?:
      let place = folder.map { "the folder \"\($0)\"" } ?? "the place you chose"
      return "Files confirmed \(count) \(count == 1 ? "copy" : "copies") in \(place). The temporary copy is deleted when you close this."
    case .shared(let activity)?:
      return "Shared\(activity.map { " with \($0)" } ?? ""). Sharing does not say where it was kept; use Save to Files to keep a copy you can find."
    case .cancelled?:
      return "The transfer was cancelled. The video is still here; try again."
    case .failed(let reason)?:
      return "The transfer did not finish: \(reason) The video is still here; try again."
    }
  }
}

struct MutableExportSession {
  let id: UUID
  let request: ExportRequest
  var phase: ExportJobPhase
  var progress: Double
  var phaseLabel: String
  var startedAt: Date
  var finishedAt: Date?
  var outputURL: URL
  var logFileURL: URL
  var tempRootURL: URL?
  var failureCategory: ExportFailureCategory?
  var failureReason: String?
  var completedParts: Int
  var totalParts: Int
  var completedDuration: Double
  var totalDuration: Double
  var isIndeterminate: Bool
  var isTerminal: Bool
  var canRevealOutput: Bool
  var canRevealWorkingFiles: Bool
  var canRetry: Bool
  var isCancelled: Bool
  var evidenceFileURLs: [URL] = []
  var evidenceUnreadableClips: [String] = []
  var movieIsComplete: Bool = false
  var cancelRequested: Bool = false
  var isBlocked: Bool = false
  var savedDuration: Double?
  var discardedQueuedCount: Int = 0
  var suggestedPartialName: String?
  var missingFootage: [String] = []
  var incompleteTelemetry: [String] = []
  var leftScreen = false

  func snapshot(fileManager: FileManager) -> ExportJobSnapshot {
    ExportJobSnapshot(
      id: id,
      request: request,
      phase: phase,
      progress: progress,
      phaseLabel: phaseLabel,
      startedAt: startedAt,
      finishedAt: finishedAt,
      outputURL: outputURL,
      logFileURL: logFileURL,
      workingDirectoryURL: tempRootURL,
      failureCategory: failureCategory,
      failureReason: failureReason,
      completedParts: completedParts,
      totalParts: totalParts,
      completedDuration: completedDuration,
      totalDuration: totalDuration,
      isIndeterminate: isIndeterminate,
      isTerminal: isTerminal,
      canRevealOutput: canRevealOutput && fileManager.fileExists(atPath: outputURL.path),
      canRevealWorkingFiles: canRevealWorkingFiles && tempRootURL != nil,
      canRetry: canRetry,
      isCancelled: isCancelled,
      evidenceFileURLs: evidenceFileURLs.filter { fileManager.fileExists(atPath: $0.path) },
      evidenceUnreadableClips: evidenceUnreadableClips,
      movieIsComplete: movieIsComplete,
      cancelRequested: cancelRequested,
      isBlocked: isBlocked,
      savedDuration: savedDuration,
      discardedQueuedCount: discardedQueuedCount,
      suggestedPartialName: suggestedPartialName,
      missingFootage: missingFootage,
      incompleteTelemetry: incompleteTelemetry,
      leftScreen: leftScreen
    )
  }
}

enum DuplicateClipPolicy: String, CaseIterable, Identifiable {
  case mergeByTime
  case keepAll
  case preferNewest

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .mergeByTime:
      return "Merge by Time"
    case .keepAll:
      return "Keep All"
    case .preferNewest:
      return "Prefer Newest"
    }
  }
}

enum ScanStage: Int, CaseIterable, Identifiable {
  case scanningNestedFolders
  case parsingTimestamps
  case mergingClips
  case preparingTimeline

  var id: Int { rawValue }

  var title: String {
    switch self {
    case .scanningNestedFolders:
      return "Scanning nested folders"
    case .parsingTimestamps:
      return "Parsing timestamps"
    case .mergingClips:
      return "Merging clips by time"
    case .preparingTimeline:
      return "Preparing timeline"
    }
  }
}

nonisolated struct ClipSet: Identifiable, Hashable {
  let id: String
  let timestamp: String
  let date: Date
  let duration: Double
  var files: [Camera: URL]
  var cameraDurations: [Camera: Double]
  var naturalSizes: [Camera: CGSize]
  var cameraFrameRates: [Camera: Double]
  var cameraCodecs: [Camera: VideoCodec]
  /// Cameras in this set whose clip failed to probe (corrupt/truncated media).
  /// Empty for a healthy set. The clip still occupies its grid cell (rendered
  /// black) so the timeline is unbroken, but the UI can flag it.
  var unreadableCameras: Set<Camera>

  init(
    id: String? = nil,
    timestamp: String,
    date: Date,
    duration: Double,
    files: [Camera: URL],
    cameraDurations: [Camera: Double] = [:],
    naturalSizes: [Camera: CGSize] = [:],
    cameraFrameRates: [Camera: Double] = [:],
    cameraCodecs: [Camera: VideoCodec] = [:],
    unreadableCameras: Set<Camera> = []
  ) {
    self.id = id ?? timestamp
    self.timestamp = timestamp
    self.date = date
    self.duration = duration
    self.files = files
    self.cameraDurations = cameraDurations
    self.naturalSizes = naturalSizes
    self.cameraFrameRates = cameraFrameRates
    self.cameraCodecs = cameraCodecs
    self.unreadableCameras = unreadableCameras
  }

  init(
    timestamp: String,
    date: Date,
    duration: Double,
    files: [Camera: URL],
    cameraDurations: [Camera: Double] = [:],
    naturalSizes: [Camera: CGSize] = [:],
    cameraFrameRates: [Camera: Double] = [:],
    cameraCodecs: [Camera: VideoCodec] = [:],
    unreadableCameras: Set<Camera> = []
  ) {
    self.init(
      id: nil,
      timestamp: timestamp,
      date: date,
      duration: duration,
      files: files,
      cameraDurations: cameraDurations,
      naturalSizes: naturalSizes,
      cameraFrameRates: cameraFrameRates,
      cameraCodecs: cameraCodecs,
      unreadableCameras: unreadableCameras
    )
  }

  /// Whether any camera in this set is corrupt/unreadable.
  var hasUnreadableCameras: Bool { !unreadableCameras.isEmpty }

  func file(for camera: Camera) -> URL? {
    files[camera]
  }

  func duration(for camera: Camera) -> Double? {
    cameraDurations[camera]
  }

  func naturalSize(for camera: Camera) -> CGSize? {
    naturalSizes[camera]
  }

  func frameRate(for camera: Camera) -> Double? {
    cameraFrameRates[camera]
  }

  func codec(for camera: Camera) -> VideoCodec? {
    cameraCodecs[camera]
  }

  /// The codec the export pipeline should adopt for this set: the first
  /// readable camera's codec, preferring concrete H.264/HEVC over `.other`.
  var dominantCodec: VideoCodec? {
    let codecs = cameraCodecs.values
    if let concrete = codecs.first(where: { $0 == .hevc || $0 == .h264 }) {
      return concrete
    }
    return codecs.first
  }

  var endDate: Date {
    date.addingTimeInterval(duration)
  }
}

nonisolated struct DuplicateResolutionSummary: Hashable {
  let duplicateFileCount: Int
  let duplicateTimestampCount: Int
  /// How much time was recorded more than once, in seconds.
  let overlapSeconds: Double

  var hasConflicts: Bool {
    duplicateFileCount > 0 || overlapSeconds > 0
  }
}

nonisolated struct ClipIndex {
  let sets: [ClipSet]
  let minDate: Date
  let maxDate: Date
  let totalDuration: Double
  let camerasFound: Set<Camera>
  let layoutProfile: CameraLayoutProfile
  let duplicateSummary: DuplicateResolutionSummary
  /// The zone of the times in the clip names. A fixed offset when the names show that
  /// the camera did not follow the clock changes of the scan's zone.
  var timeZone: TimeZone = .current
  var events: [TescamEventSummary] = []
  var notes = ScanNotes()

  var duplicateFileCount: Int {
    duplicateSummary.duplicateFileCount
  }
}

struct DomainClipSetManifest: Codable, Equatable {
  let timestamp: String
  let startTime: String
  let cameras: [String]
  let files: [String: String]

  enum CodingKeys: String, CodingKey {
    case timestamp
    case startTime = "start_time"
    case cameras
    case files
  }
}

struct DomainScanManifest: Codable, Equatable {
  let schemaVersion: Int
  let type: String
  let clipSetCount: Int
  let duplicateFileCount: Int
  let duplicateTimestampCount: Int
  let cameras: [String]
  let clipSets: [DomainClipSetManifest]

  enum CodingKeys: String, CodingKey {
    case schemaVersion = "schema_version"
    case type
    case clipSetCount = "clip_set_count"
    case duplicateFileCount = "duplicate_file_count"
    case duplicateTimestampCount = "duplicate_timestamp_count"
    case cameras
    case clipSets = "clip_sets"
  }
}

extension ClipIndex {
  func domainScanManifest(relativeTo rootURL: URL) -> DomainScanManifest {
    let cameraOrder = Dictionary(uniqueKeysWithValues: Camera.mixedOrder.enumerated().map { ($0.element, $0.offset) })
    let orderedCameras = camerasFound.sorted { lhs, rhs in
      let lhsIndex = cameraOrder[lhs] ?? Int.max
      let rhsIndex = cameraOrder[rhs] ?? Int.max
      if lhsIndex == rhsIndex { return lhs.rawValue < rhs.rawValue }
      return lhsIndex < rhsIndex
    }
    let clipSetManifests = sets.map { set -> DomainClipSetManifest in
      let cameras = set.files.keys.sorted { lhs, rhs in
        let lhsIndex = cameraOrder[lhs] ?? Int.max
        let rhsIndex = cameraOrder[rhs] ?? Int.max
        if lhsIndex == rhsIndex { return lhs.rawValue < rhs.rawValue }
        return lhsIndex < rhsIndex
      }
      var files: [String: String] = [:]
      for camera in cameras {
        if let url = set.files[camera] {
          files[camera.rawValue] = Self.contractPath(url, relativeTo: rootURL)
        }
      }
      return DomainClipSetManifest(
        timestamp: set.timestamp,
        startTime: Self.contractTimestamp(set.date, timeZone: timeZone),
        cameras: cameras.map(\.rawValue),
        files: files
      )
    }

    return DomainScanManifest(
      schemaVersion: 1,
      type: "tescam.scan",
      clipSetCount: sets.count,
      duplicateFileCount: duplicateSummary.duplicateFileCount,
      duplicateTimestampCount: duplicateSummary.duplicateTimestampCount,
      cameras: orderedCameras.map(\.rawValue),
      clipSets: clipSetManifests
    )
  }

  private static func contractTimestamp(_ date: Date, timeZone: TimeZone) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    return formatter.string(from: date)
  }

  private static func contractPath(_ url: URL, relativeTo rootURL: URL) -> String {
    let rootPath = rootURL.standardizedFileURL.path
    let path = url.standardizedFileURL.path
    let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
    if path.hasPrefix(prefix) {
      return String(path.dropFirst(prefix.count))
    }
    return path
  }
}

// The rules shared with the command line that the scan applies (recording time,
// copies of one clip) live in `Tescam/DomainContract.swift`.

struct ExportHealthSummary {
  let totalMinutes: Int
  /// Footage that exists, versus the clock span from first start to last end.
  var recordedSeconds: Double = 0
  var clockSpanSeconds: Double = 0
  /// Clock jumps between covered intervals (not overlaps or adjacent clips).
  let gapCount: Int
  let partialSetCount: Int
  let fourCameraSetCount: Int
  let sixCameraSetCount: Int
  let missingCameraCounts: [Camera: Int]

  var hasMixedCoverage: Bool {
    fourCameraSetCount > 0 && sixCameraSetCount > 0
  }

  var missingCoverageSummary: String {
    let ordered = Camera.mixedOrder.compactMap { camera -> String? in
      guard let count = missingCameraCounts[camera], count > 0 else { return nil }
      return "\(camera.displayName): \(count)"
    }
    return ordered.joined(separator: "  ")
  }
}

private func formatPlaybackDuration(_ seconds: Double) -> String {
  let wholeSeconds = max(0, Int(seconds.rounded(.down)))
  let hours = wholeSeconds / 3600
  let minutes = (wholeSeconds % 3600) / 60
  let secs = wholeSeconds % 60
  if hours > 0 {
    return String(format: "%d:%02d:%02d", hours, minutes, secs)
  }
  return String(format: "%d:%02d", minutes, secs)
}

// MARK: - Trim track geometry and edit rules (#17)

/// One coordinate system for the selection track. Handles, ticks, the playhead and
/// taps all convert between seconds and x through this value, with x measured in
/// the track view's own coordinate space (an inset track inside the view), never
/// in the local space of a handle that has been offset.
nonisolated struct TrimTrackGeometry: Equatable {
  let totalWidth: Double
  let inset: Double
  let duration: Double
  /// The part of the timeline the track shows; all of it unless zoomed in.
  var windowStart: Double = 0
  var windowLength: Double?

  var trackWidth: Double { max(totalWidth - inset * 2, 1) }
  private var shownLength: Double { windowLength ?? duration }
  var windowEnd: Double { windowStart + shownLength }

  func shows(seconds: Double) -> Bool {
    seconds >= windowStart - 1e-6 && seconds <= windowEnd + 1e-6
  }

  /// Visible centre of a mark at `seconds`. Not clamped by the control size: the
  /// inset leaves room for the grab area instead.
  func x(forSeconds seconds: Double) -> Double {
    let fraction = max(0, min(1, (seconds - windowStart) / max(shownLength, 1e-9)))
    return inset + trackWidth * fraction
  }

  func seconds(forX x: Double) -> Double {
    let fraction = max(0, min(1, (x - inset) / trackWidth))
    return windowStart + shownLength * fraction
  }

  /// Time change for a horizontal drag of `points`.
  func seconds(forTranslation points: Double) -> Double {
    points / trackWidth * shownLength
  }

  /// Evenly spaced interior ticks (`count` of them, e.g. 4 gives 20/40/60/80 %).
  func interiorTickSeconds(count: Int) -> [Double] {
    guard count > 0 else { return [] }
    return (1...count).map { duration * Double($0) / Double(count + 1) }
  }

  /// Grab-area extents either side of a handle's visible centre. Nearby handles
  /// share the gap between them, so each stays individually reachable; the
  /// outer side always keeps its full reach.
  static func handleReach(
    startX: Double, endX: Double, fullReach: Double = 12, outerReach: Double = 12
  ) -> (start: (left: Double, right: Double), end: (left: Double, right: Double)) {
    let inner = max(0, min(fullReach, (endX - startX) / 2))
    return ((outerReach, inner), (inner, outerReach))
  }
}

nonisolated enum TrimRejection: Equatable {
  case notANumber
  case beforeStart
  case pastEnd(limit: Double)
  case crossed
  case tooShort

  var message: String {
    switch self {
    case .notANumber:
      return "Enter a time from the start as hours:minutes:seconds, for example 0:12 or 1:05:30, "
        + "or the recorded date and time, for example 2026-12-23 14:32:00."
    case .beforeStart: return "That time is before the start of the timeline."
    case .pastEnd(let limit): return "That time is past the end of the timeline (\(formatPreciseHMS(limit)))."
    case .crossed: return "Export start must be before export end. The range was not changed."
    case .tooShort: return "The range must be at least one frame long. It was not changed."
    }
  }
}

nonisolated enum TrimEdit: Equatable {
  case accepted(start: Double, end: Double)
  case rejected(TrimRejection)
}

/// Mapping and snapping rules for the export range. Exact by default; minute
/// snapping happens only inside the preset helpers that ask for it.
nonisolated enum TrimRules {
  static let minimumDuration = 1.0 / 30.0
  /// Times are shown to hundredths of a second, so the end of the timeline can
  /// read up to this much later than it is.
  static let displayRounding = 0.005

  /// An explicit edit (typed time, set at playhead). Valid values are accepted
  /// exactly as given; anything crossed or out of range is rejected so the
  /// caller keeps the previous range instead of silently reshaping it.
  static func validate(start: Double, end: Double, totalDuration: Double) -> TrimEdit {
    guard start.isFinite, end.isFinite else { return .rejected(.notANumber) }
    if start < 0 || end < 0 { return .rejected(.beforeStart) }
    let slack = 1e-6
    let limit = totalDuration + displayRounding + slack
    if start > limit || end > limit {
      return .rejected(.pastEnd(limit: totalDuration))
    }
    let start = min(start, totalDuration), end = min(end, totalDuration)
    if end < start || end == start { return .rejected(.crossed) }
    if end - start < minimumDuration - slack { return .rejected(.tooShort) }
    return .accepted(start: start, end: end)
  }

  enum Handle { case start, end }

  /// A handle dragged to `pointerSeconds`. The grab offset keeps the handle
  /// under the pointer where it was picked up. A handle stops at the other one
  /// (leaving one frame) rather than crossing or dragging it along.
  static func draggedRange(
    _ handle: Handle,
    anchorStart: Double,
    anchorEnd: Double,
    pointerSeconds: Double,
    grabOffsetSeconds: Double = 0,
    totalDuration: Double
  ) -> (start: Double, end: Double) {
    let target = pointerSeconds - grabOffsetSeconds
    switch handle {
    case .start:
      let latest = max(0, anchorEnd - minimumDuration)
      return (max(0, min(target, latest)), anchorEnd)
    case .end:
      let earliest = min(totalDuration, anchorStart + minimumDuration)
      return (anchorStart, min(totalDuration, max(target, earliest)))
    }
  }

  /// The whole selection moved by `delta`: length is preserved exactly, and the
  /// selection stops at either end of the timeline.
  static func movedRange(
    anchorStart: Double, anchorEnd: Double, delta: Double, totalDuration: Double
  ) -> (start: Double, end: Double) {
    let length = max(0, anchorEnd - anchorStart)
    let start = max(0, min(anchorStart + delta, max(0, totalDuration - length)))
    return (start, start + length)
  }

  /// The minute containing `currentSeconds` (a deliberate whole-minute choice).
  /// Where the timeline ends within a few seconds of that minute's start, the last
  /// 60 seconds stand in for it.
  static func currentMinuteRange(currentSeconds: Double, totalDuration: Double) -> (start: Double, end: Double) {
    // At the end of the timeline the playhead shows the last frame.
    let position = max(0, min(currentSeconds, totalDuration - minimumDuration))
    let start = floor(position / 60) * 60
    let end = min(totalDuration, start + 60)
    return end - start < 5 ? (max(0, totalDuration - 60), totalDuration) : (start, end)
  }

  /// A `minutes`-long window centred on the playhead, shifted to stay inside the
  /// timeline, so the length is the one requested whenever the timeline allows.
  static func centredRange(minutes: Int, currentSeconds: Double, totalDuration: Double) -> (start: Double, end: Double) {
    let window = min(Double(max(1, minutes) * 60), totalDuration)
    let start = max(0, min(currentSeconds - window / 2, totalDuration - window))
    return (start, start + window)
  }
}

/// Time for a text field or readout. Whole seconds stay "00:00:12"; a fractional
/// edit shows up to two decimals ("00:00:12.37") so a precise range is not
/// displayed as something else.
nonisolated func formatPreciseHMS(_ seconds: Double) -> String {
  let clamped = max(0, seconds)
  let hundredths = Int((clamped * 100).rounded())
  let whole = hundredths / 100
  let fraction = hundredths % 100
  let base = String(format: "%02d:%02d:%02d", whole / 3600, (whole % 3600) / 60, whole % 60)
  guard fraction != 0 else { return base }
  let digits = fraction % 10 == 0 ? String(format: "%d", fraction / 10) : String(format: "%02d", fraction)
  return base + "." + digits
}
