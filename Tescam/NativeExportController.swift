import Foundation
import TescamTelemetry
import Darwin
import Combine
import AVFoundation
import CoreVideo
import CoreGraphics
import CoreText
import CoreImage
import ImageIO
@preconcurrency import Metal
import Synchronization
import UniformTypeIdentifiers
import VideoToolbox

#if canImport(AppKit)
import AppKit
#endif

#if canImport(UIKit)
import UIKit
#endif

struct ExportPlan {
  enum ValidationError: LocalizedError, Equatable {
    case noClips
    case emptyTrimRange
    case noEnabledCameras
    case invalidCanvas

    var errorDescription: String? {
      switch self {
      case .noClips:
        return "There are no clips in the selected export range."
      case .emptyTrimRange:
        return "Selected trim range is empty."
      case .noEnabledCameras:
        return "Select at least one camera to export."
      case .invalidCanvas:
        return "Export canvas could not be prepared."
      }
    }
  }

  let sets: [ClipSet]
  let outputURL: URL
  let useSixCam: Bool
  let preset: ExportPreset
  let enabledCameras: Set<Camera>
  let layoutRequest: CameraLayoutRequest
  let overlayOptions: ExportOverlayOptions
  let trimStartSeconds: Double
  let trimEndSeconds: Double
  let trimStartDate: Date
  let trimEndDate: Date
  /// Ordered clip identities with local in/out; never empty after validation
  /// (derived from the dates when the request carries none).
  let intervals: [SelectedClipInterval]
  private let hasExplicitIntervals: Bool
  let selectedRangeText: String
  let partialClipCount: Int
  let cameraTrack: CameraTrack
  let isPreviewSample: Bool
  let evidenceFiles: Bool
  let evidenceTelemetry: Bool
  let evidenceSourceRoots: [URL]
  let evidenceTimeZone: TimeZone
  fileprivate let layout: TimelineFrameLayout

  var totalParts: Int { sets.count }
  var totalDuration: Double {
    !hasExplicitIntervals
      ? trimEndDate.timeIntervalSince(trimStartDate)
      : SelectedClipInterval.totalDuration(resolvedIntervals.map(\.interval))
  }
  var resolvedIntervals: [ResolvedClipInterval] {
    ResolvedClipInterval.resolve(intervals, sets: sets)
  }
  var renderDuration: Double {
    TimelineFrameProvider.renderDuration(
      sets: sets,
      intervals: intervals,
      trimStartDate: trimStartDate,
      trimEndDate: trimEndDate
    )
  }
  var canvasSize: CGSize { layout.canvasSize }
  var tileSize: CGSize { layout.tileSize }
  var cameraOrder: [Camera] { layout.cameraOrder }
  var boundsByCamera: [Camera: CGRect] { layout.boundsByCamera }

  init(request: ExportRequest) throws {
    guard !request.sets.isEmpty else {
      throw ValidationError.noClips
    }
    guard request.totalDuration > 0,
          request.trimEndDate > request.trimStartDate || !request.intervals.isEmpty else {
      throw ValidationError.emptyTrimRange
    }
    guard !request.enabledCameras.isEmpty else {
      throw ValidationError.noEnabledCameras
    }

    let layout = try TimelineFrameLayout.build(
      sets: request.sets,
      enabledCameras: request.enabledCameras,
      useSixCam: request.useSixCam,
      layoutRequest: request.layoutRequest
    )
    guard layout.canvasSize.width.isFinite,
          layout.canvasSize.height.isFinite,
          layout.canvasSize.width > 0,
          layout.canvasSize.height > 0 else {
      throw ValidationError.invalidCanvas
    }

    self.sets = request.sets
    self.outputURL = request.outputURL
    self.useSixCam = request.useSixCam
    self.preset = request.preset
    self.enabledCameras = request.enabledCameras
    self.layoutRequest = request.layoutRequest
    self.overlayOptions = request.overlayOptions
    self.trimStartSeconds = request.trimStartSeconds
    self.trimEndSeconds = request.trimEndSeconds
    self.trimStartDate = request.trimStartDate
    self.trimEndDate = request.trimEndDate
    self.hasExplicitIntervals = !request.intervals.isEmpty
    self.intervals = request.intervals.isEmpty
      ? SelectedClipInterval.derived(
        from: request.sets, trimStartDate: request.trimStartDate, trimEndDate: request.trimEndDate
      )
      : request.intervals
    self.selectedRangeText = request.selectedRangeText
    self.partialClipCount = request.partialClipCount
    self.cameraTrack = request.cameraTrack
    self.isPreviewSample = request.isPreviewSample
    self.evidenceFiles = request.evidenceFiles
    self.evidenceTelemetry = request.evidenceTelemetry
    self.evidenceSourceRoots = request.evidenceSourceRoots
    self.evidenceTimeZone = request.evidenceTimeZone
    self.layout = layout
  }
}

extension ExportPlan {
  /// Hardware encoders refuse a canvas wider or taller than this; ProRes (not
  /// offered in the controls) is exempt.
  var exceedsEncoderCeiling: Bool {
    preset != .originalTracksMOV
      && preset != .editFriendlyProRes
      && (canvasSize.width > ExportPreflight.hevcEncoderMaxSidePixels
        || canvasSize.height > ExportPreflight.hevcEncoderMaxSidePixels)
  }

  var encoderName: String { preset == .maxQualityH264 ? "H.264" : "HEVC" }

  /// The canvas if only `cameras` were exported; nil when it cannot be built.
  func canvasSize(exporting cameras: Set<Camera>) -> CGSize? {
    (try? TimelineFrameLayout.build(
      sets: sets, enabledCameras: cameras, useSixCam: useSixCam, layoutRequest: layoutRequest
    ))?.canvasSize
  }

  /// Cameras to switch off, largest recording first, that bring an oversized
  /// canvas under the encoder ceiling; nil when no choice of cameras does (the
  /// codec and preset controls cannot help, as the ceiling applies to both).
  func camerasToSwitchOffForCeiling() -> [Camera]? {
    func area(_ camera: Camera) -> CGFloat {
      sets.compactMap { $0.naturalSize(for: camera) }.map { $0.width * $0.height }.max() ?? 0
    }
    var remaining = enabledCameras.intersection(Set(cameraOrder))
    var dropped: [Camera] = []
    while remaining.count > 1 {
      guard let largest = remaining.max(by: { (area($0), $1.rawValue) < (area($1), $0.rawValue) }) else { return nil }
      remaining.remove(largest)
      dropped.append(largest)
      guard let size = canvasSize(exporting: remaining) else { return nil }
      if size.width <= ExportPreflight.hevcEncoderMaxSidePixels, size.height <= ExportPreflight.hevcEncoderMaxSidePixels {
        return dropped
      }
    }
    return nil
  }

  /// What can be done about an oversized canvas with the controls that exist.
  var oversizeRemedyText: String {
    if let dropped = camerasToSwitchOffForCeiling() {
      return "Switch off \(dropped.map(\.displayName).joined(separator: ", ")) in Cameras to bring it under the limit."
    }
    return "No camera or codec setting brings it under the limit."
  }
}

// Prefer a private sibling in the granted folder. A file-only save-panel
// grant may require the system's same-volume replacement directory instead.
final class NativeMovieStaging {
  let directory: URL
  let movieURL: URL
  let destination: URL
  private let replacesExistingFile: Bool
  private let exclusiveRename: ExclusiveMove.Rename
  private var movieFinished = false
  private var movieConsumed = false
  private var cleaned = false

  init(
    destination: URL,
    useReplacementDirectory: Bool = false,
    replacesExistingFile: Bool = false,
    exclusiveRename: @escaping ExclusiveMove.Rename = ExclusiveMove.kernelRename
  ) throws {
    self.destination = destination
    self.replacesExistingFile = replacesExistingFile
    self.exclusiveRename = exclusiveRename
    let sibling = destination.deletingLastPathComponent()
      .appendingPathComponent(".tescam-export-\(UUID().uuidString)", isDirectory: true)
    if !useReplacementDirectory && mkdir(sibling.path, 0o700) == 0 {
      directory = sibling
    } else {
      // Foundation creates a new temporary directory on the destination volume.
      directory = try FileManager.default.url(
        for: .itemReplacementDirectory,
        in: .userDomainMask,
        appropriateFor: destination,
        create: true
      )
    }
    movieURL = directory.appendingPathComponent("movie.\(destination.pathExtension)")
  }

  /// Call only once the whole movie has been written: from here on `cleanup()`
  /// keeps it, published or not.
  func publish() throws {
    movieFinished = true
    if replacesExistingFile {
      // The user agreed to it. The rename swaps the old file for the new one in one step.
      guard rename(movieURL.path, destination.path) == 0 else { throw Self.moveError(errno) }
      movieConsumed = true
    } else {
      try moveWithoutReplacing(to: destination)
    }
  }

  /// Publishes the movie of a stopped export. It never replaces a file, whatever
  /// the user agreed to for the whole movie. Returns where the movie is.
  func publishPartial() throws -> URL {
    movieFinished = true
    do {
      try moveWithoutReplacing(to: destination)
      return destination
    } catch {
      return try publishUnderFreeName()
    }
  }

  /// Publishes under the next free name beside the destination ("name-2.mov").
  func publishUnderFreeName() throws -> URL {
    let folder = destination.deletingLastPathComponent()
    let base = destination.deletingPathExtension().lastPathComponent
    for suffix in 2...999 {
      let candidate = folder.appendingPathComponent("\(base)-\(suffix).\(destination.pathExtension)")
      do {
        try moveWithoutReplacing(to: candidate)
        return candidate
      } catch let error as NSError where error.code == Int(EEXIST) {
        continue
      }
    }
    throw Self.moveError(EEXIST)
  }

  private func moveWithoutReplacing(to url: URL) throws {
    let code = ExclusiveMove.move(from: movieURL, to: url, rename: exclusiveRename)
    guard code == 0 else { throw Self.moveError(code) }
    movieConsumed = true
  }

  private static func moveError(_ code: Int32) -> Error {
    guard code == EEXIST else { return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    return NSError(domain: "Tescam", code: Int(code), userInfo: [
      NSLocalizedDescriptionKey: "The export destination already exists."
    ])
  }

  func cleanup() {
    // Do not revisit names after publication or an earlier cleanup.
    guard !cleaned else { return }
    cleaned = true
    // A finished movie that could not be published stays for the user.
    if movieFinished, !movieConsumed { return }
    if !movieConsumed { _ = unlink(movieURL.path) }
    _ = rmdir(directory.path)
  }
}

/// Whether an export may take its destination.
enum ExportDestinationCheck {
  /// Why the destination can never be used, or nil. Recordings are recognised by
  /// file identity, so another spelling of the path or a link is caught as well.
  /// A scan leaves out duplicates and other sources are not loaded, so no file with
  /// a recording's name and no file inside the source is replaced either.
  static func recordingConflict(for request: ExportRequest) -> String? {
    guard let destination = identity(of: request.outputURL) else { return nil }
    let recordings = Set(request.sets.flatMap { $0.files.values } + request.protectedRecordings)
    if recordings.contains(where: { identity(of: $0) == destination }) {
      return "The export destination is one of the source recordings. Choose another name."
    }
    guard request.replacesExistingFile else { return nil }
    if ClipIndexer.isRecordingName(request.outputURL.lastPathComponent) {
      return "The file to replace has the name of a recording. Choose another name."
    }
    if isInside(request.evidenceSourceRoots, file: request.outputURL) {
      return "The file to replace is in the folder of the source recordings. Choose another name or folder."
    }
    return nil
  }

  private static func isInside(_ roots: [URL], file: URL) -> Bool {
    let folders = roots.compactMap { identity(of: $0) }
    var path = file.deletingLastPathComponent().resolvingSymlinksInPath().path
    while true {
      if let folder = identity(of: URL(fileURLWithPath: path)), folders.contains(folder) { return true }
      let parent = (path as NSString).deletingLastPathComponent
      if parent == path || parent.isEmpty { return false }
      path = parent
    }
  }

  /// Stops an export before rendering when its destination is taken and the user
  /// has not agreed to replace it. A folder is never replaced.
  static func occupiedMessage(for request: ExportRequest) -> String? {
    var info = stat()
    guard lstat(request.outputURL.path, &info) == 0 else { return nil }
    let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
    guard isFolder || !request.replacesExistingFile else { return nil }
    return "The export destination already exists. Choose another name and try again."
  }

  private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
  }

  private static func identity(of url: URL) -> FileIdentity? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return FileIdentity(device: info.st_dev, inode: info.st_ino)
  }
}

protocol ExportPreflightFileAccess {
  func canWrite(to outputURL: URL) -> Bool
  func availableCapacity(forWritingTo outputURL: URL) -> Int64?
}

struct FileManagerExportPreflightFileAccess: ExportPreflightFileAccess {
  var fileManager: FileManager = .default

  func canWrite(to outputURL: URL) -> Bool {
    let targetDirectory = outputURL.deletingLastPathComponent()
    let scopeURL = beginSecurityScope(outputURL: outputURL, targetDirectory: targetDirectory)
    defer { scopeURL?.stopAccessingSecurityScopedResource() }

    do {
      let staging = try NativeMovieStaging(destination: outputURL)
      staging.cleanup()
      return true
    } catch {
      return false
    }
  }

  func availableCapacity(forWritingTo outputURL: URL) -> Int64? {
    let targetDirectory = outputURL.deletingLastPathComponent()
    do {
      let values = try targetDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      if let important = values.volumeAvailableCapacityForImportantUsage {
        return important
      }
      let fallback = try fileManager.attributesOfFileSystem(forPath: targetDirectory.path)
      if let number = fallback[.systemFreeSize] as? NSNumber {
        return number.int64Value
      }
      return fallback[.systemFreeSize] as? Int64
    } catch {
      return nil
    }
  }

  private func beginSecurityScope(outputURL: URL, targetDirectory: URL) -> URL? {
    if outputURL.startAccessingSecurityScopedResource() {
      return outputURL
    }
    if targetDirectory.startAccessingSecurityScopedResource() {
      return targetDirectory
    }
    return nil
  }
}

struct ExportPreflight {
  static let minimumDiskHeadroomBytes: Int64 = 256 * 1024 * 1024
  private static let maximumCoverageWarnings = 6
  static let hevcEncoderMaxSidePixels: CGFloat = 8192
  static let fullDestinationAdvice: String = {
    #if os(macOS)
    return "Choose another folder, or shorten the range."
    #else
    return "Free up space on this device, or shorten the range."
    #endif
  }()

  var fileAccess: ExportPreflightFileAccess = FileManagerExportPreflightFileAccess()

  func summary(for plan: ExportPlan) -> ExportPreflightSummary {
    var blocking: [ExportIssue] = []
    var warnings: [ExportIssue] = []

    if plan.partialClipCount > 0 {
      warnings.append(ExportIssue(message: "\(plan.partialClipCount) selected clip span(s) are missing one or more cameras and will export with black placeholders.", isBlocking: false))
    }

    if plan.preset != .originalTracksMOV {
      let provider = TimelineFrameProvider(
        sets: plan.sets, intervals: plan.intervals, trimStartDate: plan.trimStartDate, trimEndDate: plan.trimEndDate
      )
      let gaps = provider.coverageGaps(cameras: plan.cameraOrder.filter { plan.enabledCameras.contains($0) })
      for gap in gaps.prefix(Self.maximumCoverageWarnings) {
        warnings.append(ExportIssue(message: gap.message, isBlocking: false))
      }
      if gaps.count > Self.maximumCoverageWarnings {
        warnings.append(ExportIssue(message: "\(gaps.count - Self.maximumCoverageWarnings) more camera gap(s) will export black; the export log lists them all.", isBlocking: false))
      }
    }

    let visibleCameras = Set(plan.sets.flatMap { $0.files.keys }).union(plan.enabledCameras)
    let hiddenCameras = Camera.mixedOrder.filter { visibleCameras.contains($0) && !plan.enabledCameras.contains($0) }
    if !hiddenCameras.isEmpty {
      warnings.append(ExportIssue(message: "Hidden cameras will export as black tiles: \(hiddenCameras.map(\.displayName).joined(separator: ", ")).", isBlocking: false))
    }

    if plan.preset == .originalTracksMOV {
      if plan.overlayOptions.telemetryHUD
          || plan.overlayOptions.routeMap
          || plan.overlayOptions.privacyMask
          || plan.overlayOptions.needsSidecars
          || !plan.cameraTrack.isEmpty {
        blocking.append(
          ExportIssue(
            message: "Original Tracks MOV preserves source video streams and cannot include overlays, reports, privacy masking, or camera cuts. Switch to an HEVC or ProRes preset for rendered output.",
            isBlocking: true
          )
        )
      }
    }

    if plan.exceedsEncoderCeiling {
      blocking.append(
        ExportIssue(
          message: "Composite canvas \(Int(plan.canvasSize.width.rounded(.up)))×\(Int(plan.canvasSize.height.rounded(.up))) exceeds the hardware \(plan.encoderName) encoder ceiling (\(Int(Self.hevcEncoderMaxSidePixels)) px per side). \(plan.oversizeRemedyText)",
          isBlocking: true
        )
      )
    }

    let hasWriteAccess = fileAccess.canWrite(to: plan.outputURL)
    if !hasWriteAccess {
      blocking.append(ExportIssue(message: "The selected export location is not writable.", isBlocking: true))
    }

    let requiredBytes = estimatedRequiredDiskBytes(for: plan)
    if let availableBytes = fileAccess.availableCapacity(forWritingTo: plan.outputURL) {
      if availableBytes < requiredBytes {
        blocking.append(
          ExportIssue(
            message: "The selected export location has only \(Self.formatBytes(availableBytes)) free. Export preflight requires at least \(Self.formatBytes(requiredBytes)). \(Self.fullDestinationAdvice)",
            isBlocking: true
          )
        )
      }
    } else {
      warnings.append(ExportIssue(message: "Free disk space could not be checked for the selected export location.", isBlocking: false))
    }

    return ExportPreflightSummary(
      blockingIssues: blocking,
      warnings: warnings,
      hasWriteAccess: hasWriteAccess,
      resolvedOutputURL: plan.outputURL,
      requiresUserSavePanel: false
    )
  }

  private func estimatedRequiredDiskBytes(for plan: ExportPlan) -> Int64 {
    Self.requiredBytes(preset: plan.preset, seconds: plan.renderDuration)
  }

  /// Space an export of `seconds` needs: the estimated movie plus a fixed headroom.
  static func requiredBytes(preset: ExportPreset, seconds: Double) -> Int64 {
    max(minimumDiskHeadroomBytes, Int64((max(1, seconds) * bytesPerSecond(of: preset)).rounded(.up)) + minimumDiskHeadroomBytes)
  }

  /// How long a movie fits in `availableBytes` once the headroom is kept free.
  static func fittingSeconds(preset: ExportPreset, availableBytes: Int64) -> Double {
    max(0, Double(availableBytes - minimumDiskHeadroomBytes) / bytesPerSecond(of: preset))
  }

  private static func bytesPerSecond(of preset: ExportPreset) -> Double {
    switch preset {
    case .originalTracksMOV: return 6 * 1024 * 1024
    case .editFriendlyProRes: return 32 * 1024 * 1024
    case .maxQualityHEVC: return 8 * 1024 * 1024
    case .maxQualityH264: return 11 * 1024 * 1024
    case .fastHEVC: return 4 * 1024 * 1024
    case .socialShareHEVC: return 2 * 1024 * 1024
    case .proxyHEVC: return 1 * 1024 * 1024
    }
  }

  static func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useMB, .useGB, .useTB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
  }
}

// MARK: - Plan summary

/// What only the file system can say about a planned export: where it will be
/// written, how much room is there and whether the source files can still be opened.
nonisolated struct ExportPlanEnvironment: Equatable {
  enum Destination: Equatable {
    /// iPhone and iPad render into app storage; saving or sharing comes afterwards.
    case temporaryStorage
    /// The Mac save panel names the place once Export is pressed.
    case chosenInSavePanel
  }

  var destination: Destination
  /// Free bytes where the movie will be written (or, on the Mac, where the save
  /// panel opens); nil when it could not be checked.
  var availableBytes: Int64?
  /// Source files the index lists for the selected spans that cannot be opened now.
  var unreadableNow: [String] = []
}

/// The export as it will run, in words, before anything renders: what goes in,
/// what comes out, what will be black and why, and what could go wrong, each
/// with only the corrections the current controls offer. Pure; the app builds
/// it from the same `ExportPlan` the renderer uses.
nonisolated struct ExportPlanSummary: Equatable {
  struct Row: Equatable, Identifiable {
    let title: String
    let value: String
    var id: String { title }
  }

  struct Notice: Equatable, Identifiable {
    enum Kind: String, Equatable {
      case oversizedOutput, unreadableClips, sourceFilesUnavailable
      case capacityUnknown, destinationFull
    }
    enum Severity: Equatable {
      /// The export cannot start until this is resolved.
      case blocking
      case warning
    }
    let kind: Kind
    let severity: Severity
    let message: String
    /// Something the current controls can do about it; nil when nothing can.
    let remedy: String?
    var id: String { kind.rawValue }
  }

  let rows: [Row]
  /// One line per recorded camera that will be black for part of the movie, and why.
  let blankSpans: [String]
  let notices: [Notice]
  let canvas: CGSize
  let headline: String

  var blockingNotices: [Notice] { notices.filter { $0.severity == .blocking } }
  var isBlocked: Bool { !blockingNotices.isEmpty }
  /// Nothing to warn about: Export is simply one click.
  var isClean: Bool { notices.isEmpty }

  /// Where the telemetry panel would sit, as fractions of the movie (origin at
  /// the top left, y down) - the #31 indicative bounds, ready to draw.
  static func telemetryPlacement(canvas: CGSize, mode: ExportTelemetryHUDMode) -> CGRect? {
    guard canvas.width > 0, canvas.height > 0 else { return nil }
    let bounds = TelemetryPanelGeometry.indicativeBounds(canvas: canvas, rowCount: mode.indicativeRowCount)
    return CGRect(
      x: bounds.minX / canvas.width,
      y: (canvas.height - bounds.maxY) / canvas.height,
      width: bounds.width / canvas.width,
      height: bounds.height / canvas.height
    )
  }

  static func make(
    plan: ExportPlan,
    cameras: CameraControlPlan,
    coverage: ClockCoverage,
    timeZone: TimeZone,
    codecLabel: String,
    environment: ExportPlanEnvironment
  ) -> ExportPlanSummary {
    var rows: [Row] = []
    var notices: [Notice] = []
    let seconds = plan.renderDuration
    let canvas = plan.canvasSize
    let width = Int(canvas.width.rounded(.up))
    let height = Int(canvas.height.rounded(.up))

    rows.append(Row(title: "Footage", value: ClockText.selectionLine(
      start: plan.trimStartDate,
      end: plan.trimEndDate,
      footageSeconds: seconds,
      jumpsInside: coverage.jumps(inSelection: plan.trimStartSeconds, plan.trimEndSeconds),
      timeZone: timeZone
    )))
    rows.append(Row(
      title: "Output",
      value: "\(width) × \(height) px · \(cameras.columns) × \(cameras.rows) grid · \(codecLabel) · .\(plan.preset.defaultExtension)"
    ))

    func names(_ list: [Camera]) -> String { list.map(\.displayName).joined(separator: ", ") }
    rows.append(Row(title: "Cameras", value: cameras.exported.isEmpty ? "None" : names(cameras.exported)))
    if !cameras.excludedFromExport.isEmpty {
      rows.append(Row(
        title: "Switched off",
        value: "\(names(cameras.excludedFromExport)): black cells. Switch them on in Cameras to include them."
      ))
    }
    if !cameras.missingRecordings.isEmpty {
      rows.append(Row(title: "No recording", value: "\(names(cameras.missingRecordings)): black cells, nothing was recorded."))
    }
    if !cameras.omittedByProfile.isEmpty {
      rows.append(Row(
        title: "Left out",
        value: "\(names(cameras.omittedByProfile)): recorded, but the \(cameras.layoutName) has no cell for them."
      ))
    }

    let blankSpans = plan.preset == .originalTracksMOV ? [] : Self.blankSpanLines(plan: plan)
    let unreadable = plan.preset == .originalTracksMOV ? [] : Self.unreadableCameras(plan: plan)

    let overlay = plan.overlayOptions
    if overlay.telemetryHUD {
      let placement = telemetryPlacement(canvas: canvas, mode: overlay.telemetryHUDMode)
      let size = placement.map { "up to \(Int(($0.width * canvas.width).rounded())) × \(Int(($0.height * canvas.height).rounded())) px" } ?? ""
      rows.append(Row(title: "Telemetry", value: "Engraved in the top left corner, \(size)."))
    } else if overlay.privacyMask {
      rows.append(Row(title: "Telemetry", value: "Not engraved: privacy mode is on."))
    } else {
      rows.append(Row(title: "Telemetry", value: "Not engraved."))
    }

    if plan.evidenceFiles {
      var value = "Manifest with SHA-256 hashes"
      if overlay.privacyMask {
        value += "; no telemetry CSV or GPX (privacy mode is on)."
      } else if plan.evidenceTelemetry {
        value += ", plus a telemetry CSV and GPX track where the clips carry telemetry and GPS. These show the route, speed and controls."
      } else {
        value += ", without route or driving data."
      }
      value += " Times assume \(EvidenceFormat.zoneText(timeZone, at: plan.trimStartDate))."
      if environment.destination == .chosenInSavePanel { value += " Saved in a folder you name." }
      rows.append(Row(title: "Evidence files", value: value))
    } else {
      rows.append(Row(title: "Evidence files", value: "Off."))
    }

    // Warnings, each with a correction only if one exists in the controls.
    if plan.exceedsEncoderCeiling {
      let remedy = plan.camerasToSwitchOffForCeiling().map {
        "Switch off \(names($0)) in Cameras to bring it under the limit."
      }
      notices.append(Notice(
        kind: .oversizedOutput,
        severity: .blocking,
        message: "The \(width) × \(height) movie is larger than the \(plan.encoderName) encoder allows (\(Int(ExportPreflight.hevcEncoderMaxSidePixels)) px per side).",
        remedy: remedy
      ))
    }

    if !unreadable.isEmpty {
      notices.append(Notice(
        kind: .unreadableClips,
        severity: .warning,
        message: "\(names(unreadable)) could not be read when the footage was scanned, so \(unreadable.count == 1 ? "it" : "they") will be black where listed below.",
        remedy: nil
      ))
    }
    if !environment.unreadableNow.isEmpty {
      let shown = environment.unreadableNow.prefix(3).joined(separator: ", ")
      let more = environment.unreadableNow.count > 3 ? " and \(environment.unreadableNow.count - 3) more" : ""
      notices.append(Notice(
        kind: .sourceFilesUnavailable,
        severity: .warning,
        message: "\(environment.unreadableNow.count) source file(s) cannot be opened now: \(shown)\(more). The drive may have been disconnected.",
        remedy: "Reconnect the drive, then reload the source."
      ))
    }

    let isMac = environment.destination == .chosenInSavePanel
    let required = ExportPreflight.requiredBytes(preset: plan.preset, seconds: seconds)
    if let available = environment.availableBytes {
      if available < required {
        var fixes: [String] = []
        if isMac { fixes.append("choose another folder in the save panel") }
        let fits = ExportPreflight.fittingSeconds(preset: plan.preset, availableBytes: available)
        if fits >= 1, fits < seconds { fixes.append("shorten the range to about \(ClockText.duration(fits))") }
        if plan.preset == .maxQualityH264,
           ExportPreflight.requiredBytes(preset: .maxQualityHEVC, seconds: seconds) <= available {
          fixes.append("switch the codec to H.265")
        }
        if !isMac { fixes.insert("free up space on this device", at: 0) }
        let place = isMac ? "The folder the save panel opens in" : "This device"
        notices.append(Notice(
          kind: .destinationFull,
          severity: isMac ? .warning : .blocking,
          message: "\(place) has \(ExportPreflight.formatBytes(available)) free; this export needs about \(ExportPreflight.formatBytes(required)).",
          remedy: Self.sentence(fixes)
        ))
      }
    } else {
      notices.append(Notice(
        kind: .capacityUnknown,
        severity: .warning,
        message: "Free space could not be checked, so the export may run out of room.",
        remedy: isMac ? "Choose a folder with room in the save panel; its space is checked when you confirm." : nil
      ))
    }

    let headline = Self.headline(
      seconds: seconds, width: width, height: height, codecLabel: codecLabel,
      exported: cameras.exported.count, cells: cameras.controls.count
    )
    return ExportPlanSummary(
      rows: rows, blankSpans: blankSpans, notices: notices, canvas: canvas, headline: headline
    )
  }

  /// "Switch off X to ..." style sentence from lowercase clauses: "Choose a, or b."
  private static func sentence(_ clauses: [String]) -> String? {
    guard let first = clauses.first else { return nil }
    let joined = ([first.prefix(1).uppercased() + first.dropFirst()] + clauses.dropFirst()).joined(separator: ", or ")
    return joined + "."
  }

  static func headline(seconds: Double, width: Int, height: Int, codecLabel: String, exported: Int, cells: Int) -> String {
    "\(ClockText.duration(seconds)) · \(width) × \(height) · \(codecLabel) · \(exported) of \(cells) cameras"
  }

  private static func gaps(plan: ExportPlan) -> [ExportCoverageGap] {
    let provider = TimelineFrameProvider(
      sets: plan.sets, intervals: plan.intervals, trimStartDate: plan.trimStartDate, trimEndDate: plan.trimEndDate
    )
    return provider.coverageGaps(cameras: plan.cameraOrder.filter { plan.enabledCameras.contains($0) })
  }

  private static func unreadableCameras(plan: ExportPlan) -> [Camera] {
    let cameras = Set(gaps(plan: plan).filter { $0.reason == .unreadable }.map(\.camera))
    return Camera.mixedOrder.filter { cameras.contains($0) }
  }

  /// One line per exported camera that goes black: total, then each span and its cause.
  static func blankSpanLines(plan: ExportPlan) -> [String] {
    let all = gaps(plan: plan)
    return plan.cameraOrder.compactMap { camera in
      let mine = all.filter { $0.camera == camera }.sorted { $0.start < $1.start }
      guard !mine.isEmpty else { return nil }
      let total = mine.reduce(0) { $0 + ($1.end - $1.start) }
      var parts = mine.prefix(3).map { "\($0.reasonText) \(ExportCoverageGap.clock($0.start))–\(ExportCoverageGap.clock($0.end))" }
      if mine.count > 3 { parts.append("\(mine.count - 3) more") }
      return "\(camera.displayName): black for \(ClockText.duration(total)) (\(parts.joined(separator: "; ")))"
    }
  }
}

nonisolated extension ExportTelemetryHUDMode {
  /// Rows the engraved panel has in this mode (`TelemetryPanelRow.rows`), which
  /// sets how tall the indicative placement is.
  var indicativeRowCount: Int { self == .minimal ? 3 : 6 }
}

/// Reads the file system for an `ExportPlanEnvironment`. Blocking; call it off
/// the main thread.
nonisolated enum ExportPlanEnvironmentProbe {
  static func probe(
    sets: [ClipSet],
    cameras: Set<Camera>,
    destination: ExportPlanEnvironment.Destination,
    destinationFolder: URL?,
    fileAccess: ExportPreflightFileAccess = FileManagerExportPreflightFileAccess(),
    isReadable: (URL) -> Bool = { FileManager.default.isReadableFile(atPath: $0.path) }
  ) -> ExportPlanEnvironment {
    var unreadable: [String] = []
    var seen = Set<String>()
    for set in sets {
      for camera in cameras where !set.unreadableCameras.contains(camera) {
        guard let url = set.file(for: camera), seen.insert(url.path).inserted else { continue }
        if !isReadable(url) { unreadable.append(url.lastPathComponent) }
      }
    }
    var available: Int64?
    if let folder = destinationFolder {
      available = fileAccess.availableCapacity(forWritingTo: folder.appendingPathComponent("movie"))
    }
    return ExportPlanEnvironment(destination: destination, availableBytes: available, unreadableNow: unreadable)
  }
}

final class NativeExportController: ObservableObject {
  private static let staleWorkdirAge: TimeInterval = 24 * 60 * 60

  @Published var log: String = ""
  @Published var lastError: String = ""
  @Published var currentJob: ExportJobSnapshot?
  @Published var exportHistory: [ExportJobSnapshot] = []
  @Published var queuedRequests: [ExportRequest] = []
  @Published var isStatusPresented: Bool = false

  weak var debugLog: DebugLogSink?

  var isExporting: Bool {
    guard let currentJob else { return false }
    return !currentJob.isTerminal
  }

  private let fm = FileManager.default
  private var activeSession: MutableExportSession?
  private var settleHandlers: [() -> Void] = []
  private let cancelFlag = AtomicFlag()
  private var cancelRequested: Bool {
    get { cancelFlag.value }
    set { cancelFlag.value = newValue }
  }
  // Test seam for deterministic collision and cancellation timing.
  var exportTestHook: ((String) throws -> Void)?
  // Test seams for GPU failure and CPU-only composition, and the counters from
  // the most recent render.
  var exportFaults = ExportFaultInjection()
  private(set) var lastRenderStats: ExportRenderStats?
  private var activeOutputScopeURL: URL?
  private let beginSourceAccess: ([URL]) -> [URL]
  private let endSourceAccess: ([URL]) -> Void
  /// The access each waiting or running export took, by request.
  private var heldSourceAccess: [UUID: [URL]] = [:]
  #if os(iOS)
  /// The idle timer setting from before the export; nil while none is held.
  private var idleTimerDisabledBefore: Bool?
  #endif
  /// The log file is written from the main and the export thread, one line at a time.
  private static let logFileQueue = DispatchQueue(label: "com.magrathean.Tescam.export-log")
  private lazy var logFileURL: URL = {
    let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    let dir = base.appendingPathComponent("Tescam", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("native-export.log")
  }()

  private enum ExportError: LocalizedError {
    case preparation(String)
    case encoding(String)
    case cancelled
    /// Cancelled, but finishing or publishing the partial movie failed.
    case partialNotSaved(String)
    /// The whole movie is finished and kept at `url`, not at the chosen destination.
    case keptElsewhere(url: URL, detail: String)

    var errorDescription: String? {
      switch self {
      case .keptElsewhere(_, let detail):
        return detail
      case .preparation(let detail), .encoding(let detail):
        return detail
      case .cancelled:
        return "Export cancelled by user."
      case .partialNotSaved(let detail):
        return "Export cancelled. The partial video could not be saved: \(detail)"
      }
    }
  }

  /// `beginSourceAccess` returns the URLs whose security-scoped access it
  /// started; exactly those are given to `endSourceAccess` later.
  init(
    beginSourceAccess: @escaping ([URL]) -> [URL] = { $0.filter { $0.startAccessingSecurityScopedResource() } },
    endSourceAccess: @escaping ([URL]) -> Void = { $0.forEach { $0.stopAccessingSecurityScopedResource() } }
  ) {
    self.beginSourceAccess = beginSourceAccess
    self.endSourceAccess = endSourceAccess
  }

  func preflightSummary(request: ExportRequest) -> ExportPreflightSummary {
    do {
      let plan = try ExportPlan(request: request)
      if let conflict = ExportDestinationCheck.recordingConflict(for: request) {
        return ExportPreflightSummary(
          blockingIssues: [ExportIssue(message: conflict, isBlocking: true)],
          warnings: [],
          hasWriteAccess: false,
          resolvedOutputURL: request.outputURL,
          requiresUserSavePanel: false
        )
      }
      return ExportPreflight().summary(for: plan)
    } catch {
      return ExportPreflightSummary(
        blockingIssues: [
          ExportIssue(message: error.localizedDescription, isBlocking: true)
        ],
        warnings: [],
        hasWriteAccess: false,
        resolvedOutputURL: request.outputURL,
        requiresUserSavePanel: false
      )
    }
  }

  func export(request: ExportRequest) {
    guard !isExporting else {
      enqueue(request: request)
      return
    }
    holdSourceAccess(for: request)
    cleanupStaleTempDirectories()
    beginOutputScope(for: request.outputURL)
    debug("start \(request.outputURL.lastPathComponent) preset=\(request.preset.rawValue)", category: "export")

    let preflight = preflightSummary(request: request)
    guard preflight.canExport else {
      publishBlockedPreflight(request: request, preflight: preflight)
      endOutputScope()
      releaseSourceAccess(for: request)
      startNextQueuedExportIfIdle()
      return
    }

    let renderDuration = (try? ExportPlan(request: request).renderDuration) ?? request.totalDuration
    let session = MutableExportSession(
      id: UUID(),
      request: request,
      phase: .preparing,
      progress: 0.02,
      phaseLabel: ExportJobPhase.preparing.displayName,
      startedAt: Date(),
      finishedAt: nil,
      outputURL: request.outputURL,
      logFileURL: logFileURL,
      tempRootURL: nil,
      failureCategory: nil,
      failureReason: nil,
      completedParts: 0,
      totalParts: request.totalParts,
      completedDuration: 0,
      totalDuration: renderDuration,
      isIndeterminate: false,
      isTerminal: false,
      canRevealOutput: false,
      canRevealWorkingFiles: false,
      canRetry: false,
      isCancelled: false
    )

    activeSession = session
    cancelRequested = false
    log = ""
    lastError = ""
    resetLogFile()
    appendLog("Log file: \(logFileURL.path)\n")
    appendLog("Export start: \(Date())\n")
    appendLog("Output: \(request.outputURL.path)\n")
    appendLog("Preset: \(request.preset.displayName)\n")
    appendLog("Range: \(request.selectedRangeText)\n")
    appendLog("Selected cameras: \(request.enabledCameras.sorted { $0.rawValue < $1.rawValue }.map(\.displayName).joined(separator: ", "))\n")
    appendStructuredLogEvent(
      "export_started",
      fields: [
        "output": request.outputURL.path,
        "preset": request.preset.rawValue,
        "range": request.selectedRangeText,
        "duration": String(format: "%.3f", request.totalDuration),
        "parts": "\(request.totalParts)"
      ]
    )
    for warning in preflight.warnings {
      appendLog("Warning: \(warning.message)\n")
      appendStructuredLogEvent("preflight_warning", fields: ["message": warning.message])
    }
    publishCurrentSession()
    isStatusPresented = true

    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try self.performExport(request: request)
      } catch {
        self.runOnMain {
          if case ExportError.cancelled = error {} else {
            MainActor.assumeIsolated { TescamTelemetry.recordExport(request, ok: false) }
          }
          self.finishFailure(request: request, error: error)
        }
      }
    }
  }

  func enqueue(request: ExportRequest) {
    holdSourceAccess(for: request)
    queuedRequests.append(request)
    appendStructuredLogEvent("export_queued", fields: ["output": request.outputURL.path])
    startNextQueuedExportIfIdle()
  }

  func clearQueue() {
    queuedRequests.forEach { releaseSourceAccess(for: $0) }
    queuedRequests.removeAll()
  }

  private func publishBlockedPreflight(request: ExportRequest, preflight: ExportPreflightSummary) {
    let message = preflight.blockingIssues.map(\.message).joined(separator: "\n")
    let now = Date()
    let session = MutableExportSession(
      id: UUID(),
      request: request,
      phase: .failed,
      progress: 0,
      phaseLabel: "Export blocked",
      startedAt: now,
      finishedAt: now,
      outputURL: request.outputURL,
      logFileURL: logFileURL,
      tempRootURL: nil,
      failureCategory: .preparation,
      failureReason: message,
      completedParts: 0,
      totalParts: request.totalParts,
      completedDuration: 0,
      totalDuration: request.totalDuration,
      isIndeterminate: false,
      isTerminal: true,
      canRevealOutput: false,
      canRevealWorkingFiles: false,
      canRetry: false,
      isCancelled: false,
      isBlocked: true
    )

    activeSession = session
    currentJob = session.snapshot(fileManager: fm)
    lastError = message
    isStatusPresented = true
    appendLog("Export blocked: \(message)\n")
    appendStructuredLogEvent("export_blocked", fields: ["message": message])
    debug("blocked \(request.outputURL.lastPathComponent): \(message)", category: "export")
  }

  func retry(_ snapshot: ExportJobSnapshot) {
    export(request: snapshot.request)
  }

  /// Brings a finished result back to the status sheet, for example after it
  /// was dismissed before a transfer to Files was confirmed. Nothing renders.
  func presentResult(_ snapshot: ExportJobSnapshot) {
    guard !isExporting, snapshot.isTerminal else { return }
    currentJob = snapshot
    isStatusPresented = true
  }

  func dismissStatus() {
    isStatusPresented = false
    if currentJob?.isTerminal == true {
      currentJob = nil
      activeSession = nil
    }
  }

  /// Asks the running export to stop. The job shows a pending stop until the
  /// writer has decided what the destination holds (a partial movie, the whole
  /// movie if it was already being finalised, or nothing); only then does it
  /// become terminal. Asking again, or when nothing runs, changes nothing.
  func cancelExport() {
    guard isExporting, !cancelRequested else { return }
    cancelRequested = true
    // Stopping this export must not hand the Mac straight to the next one in the
    // queue: the user asked to stop, so the waiting exports are removed, and the
    // sheet says so.
    let discarded = queuedRequests.count
    clearQueue()
    appendLog("\nCancel requested.\n")
    if discarded > 0 { appendLog("Removed \(discarded) queued export(s).\n") }
    debug("cancel requested, dropped \(discarded) queued", category: "export")
    updateSession {
      $0.cancelRequested = true
      $0.discardedQueuedCount = discarded
    }
  }

  /// Calls `handler` once the running export has reached a terminal state, or
  /// at once if none is running. Used to quit only after a stop has settled.
  func whenSettled(_ handler: @escaping () -> Void) {
    if isExporting {
      settleHandlers.append(handler)
    } else {
      handler()
    }
  }

  func revealLog() {
    #if os(macOS)
    NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
    #endif
  }

  /// The log of the last export, from the file: it is complete and survives a relaunch.
  var savedLogText: String {
    let text = Self.logFileQueue.sync { try? String(contentsOf: logFileURL, encoding: .utf8) }
    return text ?? log
  }

  /// Shows the requested job's files, or if they are gone the newest export
  /// whose files still exist.
  func revealOutput(for snapshot: ExportJobSnapshot? = nil) {
    exportHistory = ExportHistoryPolicy.updated(
      history: exportHistory, adding: Optional<ExportJobSnapshot>.none, savedFiles: { $0.savedOutputURLs }
    )
    guard let job = RevealTarget.resolve(
      requested: snapshot ?? currentJob, history: exportHistory, savedFiles: { $0.savedOutputURLs }
    ) else { return }
    let urls = job.savedOutputURLs
    #if os(macOS)
    NSWorkspace.shared.activateFileViewerSelecting(urls)
    #else
    // The share sheet carries the evidence files with the video.
    PlatformFileAccess.shareFiles(urls)
    #endif
  }

  func revealWorkingFiles(for snapshot: ExportJobSnapshot? = nil) {
    guard let url = (snapshot ?? currentJob)?.workingDirectoryURL else { return }
    #if os(macOS)
    NSWorkspace.shared.activateFileViewerSelecting([url])
    #endif
  }

  private func performExport(request: ExportRequest) throws {
    try measure("native_export_full") {
      let plan = try ExportPlan(request: request)
      try exportTestHook?("beforeWriter")
      if cancelRequested { throw ExportError.cancelled }
      if let occupied = ExportDestinationCheck.occupiedMessage(for: request) {
        throw ExportError.preparation(occupied)
      }
      if plan.evidenceFiles, !plan.isPreviewSample {
        try EvidenceExporter.checkAvailable(for: plan.outputURL, includeTelemetry: plan.writesEvidenceTelemetry)
      }
      let staging = try NativeMovieStaging(
        destination: plan.outputURL, replacesExistingFile: request.replacesExistingFile
      )
      defer { staging.cleanup() }
      runOnMain { self.keepScreenAwake() }
      // Keep the machine awake and out of App Nap for the whole render. Long
      // exports otherwise stall when the Mac idle-sleeps. No-op on iOS, where
      // `keepScreenAwake` does the job.
      let activityToken = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .idleSystemSleepDisabled],
        reason: "Tescam export"
      )
      defer { ProcessInfo.processInfo.endActivity(activityToken) }
      let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tescam_export_\(UUID().uuidString)", isDirectory: true)
      try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
      let logRoot = tempRoot.appendingPathComponent("logs", isDirectory: true)
      try fm.createDirectory(at: logRoot, withIntermediateDirectories: true)

      runOnMain {
        self.updateSession {
          $0.tempRootURL = tempRoot
          $0.canRevealWorkingFiles = true
          $0.phase = .preparing
          $0.phaseLabel = "Preparing clips"
          $0.progress = 0.05
          $0.isIndeterminate = false
        }
      }

      for jump in EvidencePassage.clockJumps(EvidencePassage.list(plan.resolvedIntervals)) {
        appendLog("Clock jump at \(formatHMS(jump.timelineSeconds)) in the movie. \(ClockText.jumpLabel(jump, timeZone: plan.evidenceTimeZone))\n")
        appendStructuredLogEvent(
          "clock_jump",
          fields: [
            "movie_seconds": String(format: "%.3f", jump.timelineSeconds),
            "skipped_seconds": String(format: "%.3f", jump.skippedSeconds),
            "last_covered": EvidenceFormat.iso8601(jump.lastCoveredDate, fractional: true),
            "next_start": EvidenceFormat.iso8601(jump.nextStartDate, fractional: true)
          ]
        )
      }

      // Evidence files: fingerprint the source clips before anything is read for
      // the video, so the manifest describes the clips the export started from.
      // A clip that cannot be read is named in the sheet at once; cancel stops now.
      let usage = EvidenceSourceUsage()
      var evidence: EvidenceRun?
      if plan.evidenceFiles, !plan.isPreviewSample {
        evidence = EvidenceRun(usage: usage, prepared: prepareEvidence(plan))
        if cancelRequested { throw ExportError.cancelled }
      }

      if plan.preset == .originalTracksMOV {
        appendLog("Mode: original camera tracks passthrough\n")
        do {
          try PassthroughMovieMuxer.export(
            plan: plan,
            outputURL: staging.movieURL,
            usage: usage,
            shouldCancel: { self.cancelRequested },
            progress: { progress in
              self.runOnMain {
                self.updateSession {
                  $0.phase = .concatenating
                  $0.phaseLabel = "Muxing original tracks"
                  $0.completedDuration = plan.renderDuration * progress
                  $0.progress = self.movieProgress(min(0.98, 0.10 + progress * 0.88), plan: plan)
                }
              }
            }
          )
        } catch is PassthroughMovieMuxer.Cancelled {
          throw ExportError.cancelled
        }
        try exportTestHook?("beforePublish")
        if cancelRequested { throw ExportError.cancelled }
        try publishFinishedMovie(staging)
        staging.cleanup()
        try? fm.removeItem(at: tempRoot)
        completeExport(plan: plan, request: request, renderDuration: plan.renderDuration, evidence: evidence)
        return
      }

      let frameProvider = TimelineFrameProvider(
        sets: plan.sets,
        intervals: plan.intervals,
        trimStartDate: plan.trimStartDate,
        trimEndDate: plan.trimEndDate
      )
      let renderDuration = frameProvider.totalDuration
      let layout = plan.layout
      let plannedGaps = frameProvider.coverageGaps(cameras: layout.cameraOrder.filter { plan.enabledCameras.contains($0) })
      for gap in plannedGaps {
        appendLog("Warning: \(gap.message)\n")
        appendStructuredLogEvent(
          "coverage_gap",
          fields: [
            "camera": gap.camera.rawValue,
            "reason": gap.reason.rawValue,
            "start": String(format: "%.3f", gap.start),
            "end": String(format: "%.3f", gap.end)
          ]
        )
      }
      appendLog("Canvas: \(Int(layout.canvasSize.width))x\(Int(layout.canvasSize.height))\n")
      appendLog("Graph: \(NativeFilterGraphSummary(plan: plan).description)\n")
      debug("layout cameras=\(layout.cameraOrder.map(\.rawValue).joined(separator: ",")) canvas=\(Int(layout.canvasSize.width))x\(Int(layout.canvasSize.height))", category: "export")

      // Match the render clock to the actual source frame rate instead of a
      // hardcoded 30. Tesla HW3 footage is 24/36 fps depending on firmware; a
      // 30 fps clock duplicates (24->30) or drops (36->30) ~1 frame in 6 and
      // wastes encode on the duplicates. Rule: `ExportFrameRate`.
      let frameRate = self.resolveExportFrameRate(for: plan)
      let fps = frameRate.fps
      appendLog("Render fps: \(String(format: "%.3f", fps)) (\(frameRate.summary))\n")
      let writer = try NativeMovieWriter(outputURL: staging.movieURL, size: plan.canvasSize, preset: plan.preset, frameRate: fps)
      writer.testHoldAfterAppends = exportFaults.writerNotReadyAfterFrames
      writer.onWait = { [weak self] in try? self?.exportTestHook?("writerWaiting") }
      try writer.start()
      do {
        try exportTestHook?("afterWriter")
      } catch {
        writer.cancel()
        throw error
      }

      runOnMain {
        self.updateSession {
          $0.phase = .renderingParts
          $0.phaseLabel = "Rendering timeline"
          $0.progress = 0.10
        }
      }

      let composer = TimelineFrameComposer(
        layout: layout,
        enabledCameras: plan.enabledCameras,
        overlayOptions: plan.overlayOptions,
        timeZone: plan.evidenceTimeZone,
        usage: usage
      )
      composer.faults = exportFaults
      defer {
        let finalStats = composer.stats
        runOnMain { self.lastRenderStats = finalStats }
      }
      appendLog("Render pipeline: \(composer.pipelineDescription)\n")
      let frameCount = ExportFrameCount.frames(seconds: frameProvider.totalDuration, fps: fps)
      var renderedFrames = 0
      var pendingFrame: PendingFrameBuffer?
      // Whatever way this scope is left (finish, cancel, error), the GPU must be
      // done with the pending frame's textures before they are released.
      defer { pendingFrame?.drain() }
      var renderMetrics = ExportRenderMetrics()
      let shouldCancel = { self.cancelRequested }

      for frameIndex in 0..<frameCount {
        if cancelRequested {
          if renderedFrames > 0 {
            try keepPartialMovie(
              writer: writer, staging: staging, tempRoot: tempRoot, plan: plan, request: request,
              fps: fps, renderedFrames: renderedFrames
            )
            return
          }
          writer.cancel()
          throw ExportError.cancelled
        }

        let renderSeconds = Double(frameIndex) / fps
        let context = frameProvider.context(for: renderSeconds)
        let cameraOverride = plan.cameraTrack.camera(
          at: context.timelineSeconds ?? (request.trimStartSeconds + context.sourceSecondsFromTrimStart)
        )

        if frameIndex == 0 || frameIndex % Int(max(1, fps / 2)) == 0 {
          let completedParts = min(
            request.totalParts,
            max(frameProvider.completedSetCount(at: renderSeconds), (context.clipIndex.map { $0 + 1 } ?? 0))
          )
          runOnMain {
            self.updateSession {
              $0.completedParts = completedParts
              $0.completedDuration = min(renderSeconds, renderDuration)
              $0.phase = .renderingParts
              $0.phaseLabel = "Rendering timeline"
              $0.progress = self.movieProgress(self.renderProgress(completed: renderSeconds, total: renderDuration), plan: plan)
            }
          }
        }

        do {
          try autoreleasepool {
            let prepareStarted = ContinuousClock.now
            let nextFrame = try composer.makePendingFrameBuffer(
              at: context.localSeconds,
              set: context.set,
              cameraOverride: cameraOverride,
              presentationTime: CMTime(seconds: renderSeconds, preferredTimescale: 600),
              shouldCancel: shouldCancel
            )
            renderMetrics.recordPrepare(prepareStarted.duration(to: .now))
            if let pendingFrame {
              let compositeStarted = ContinuousClock.now
              try pendingFrame.complete()
              renderMetrics.recordComposite(compositeStarted.duration(to: .now))
              let appendStarted = ContinuousClock.now
              let writerWait = try writer.append(buffer: pendingFrame.buffer, at: pendingFrame.presentationTime, shouldCancel: shouldCancel)
              renderMetrics.recordAppend(appendStarted.duration(to: .now), writerWait: writerWait)
              if writerWait > 0 { composer.stats.writerWaits += 1; composer.stats.writerWaitSeconds += writerWait }
              renderedFrames += 1
              if renderedFrames == 1 { try exportTestHook?("afterFirstFrame") }
              if renderMetrics.shouldLog(frame: renderedFrames, fps: fps) {
                appendLog(renderMetrics.summaryLine(frame: renderedFrames, totalFrames: frameCount, renderSeconds: renderSeconds))
              }
            }
            pendingFrame = nextFrame
          }
        } catch {
          // A compose/encode failure mid-render: tear the writer down cleanly
          // and report it as an encoding failure (not "Unknown Failure").
          if error is NativeMovieWriter.Cancelled, renderedFrames > 0 {
            // Cancelled while waiting on the encoder: same route as a cancel at
            // the top of the loop, keep what was rendered.
            try keepPartialMovie(
              writer: writer, staging: staging, tempRoot: tempRoot, plan: plan, request: request,
              fps: fps, renderedFrames: renderedFrames
            )
            return
          }
          writer.cancel()
          if error is NativeMovieWriter.Cancelled { throw ExportError.cancelled }
          throw ExportError.encoding(error.localizedDescription)
        }
      }

      if let lastFrame = pendingFrame {
        do {
          let compositeStarted = ContinuousClock.now
          try lastFrame.complete()
          renderMetrics.recordComposite(compositeStarted.duration(to: .now))
          let appendStarted = ContinuousClock.now
          let writerWait = try writer.append(buffer: lastFrame.buffer, at: lastFrame.presentationTime, shouldCancel: shouldCancel)
          renderMetrics.recordAppend(appendStarted.duration(to: .now), writerWait: writerWait)
          if writerWait > 0 { composer.stats.writerWaits += 1; composer.stats.writerWaitSeconds += writerWait }
          renderedFrames += 1
        } catch {
          if error is NativeMovieWriter.Cancelled, renderedFrames > 0 {
            // Cancelled while waiting on the encoder: same route as a cancel at
            // the top of the loop, keep what was rendered.
            try keepPartialMovie(
              writer: writer, staging: staging, tempRoot: tempRoot, plan: plan, request: request,
              fps: fps, renderedFrames: renderedFrames
            )
            return
          }
          writer.cancel()
          if error is NativeMovieWriter.Cancelled { throw ExportError.cancelled }
          throw ExportError.encoding(error.localizedDescription)
        }
        pendingFrame = nil
      }
      appendLog(renderMetrics.summaryLine(frame: renderedFrames, totalFrames: frameCount, renderSeconds: renderDuration))
      appendLog(composer.stats.summary)
      if let version = composer.stats.unknownTelemetryVersion {
        appendLog("Warning: the clips hold telemetry version \(version), which is newer than this app knows. New values show as Unknown.\n")
      }
      for (url, record) in composer.stats.sourceLosses.sorted(by: { $0.key.path < $1.key.path }) {
        appendLog("Warning: \(record.message) (\(url.lastPathComponent))\n")
        appendStructuredLogEvent(
          "source_lost",
          fields: ["camera": record.camera.rawValue, "clip": record.setTimestamp, "file": url.lastPathComponent]
        )
      }
      for url in composer.stats.unreadableSources.sorted(by: { $0.path < $1.path })
      where composer.stats.sourceLosses[url] == nil {
        appendLog("Warning: \(url.lastPathComponent) could not be read; its tile was left black.\n")
      }

      runOnMain {
        self.updateSession {
          $0.phase = .finishing
          $0.phaseLabel = "Finalizing movie"
          $0.completedParts = request.totalParts
          $0.completedDuration = renderDuration
          $0.progress = self.movieProgress(0.98, plan: plan)
        }
      }

      try writer.finishWriting()
      try exportTestHook?("beforePublish")
      try publishFinishedMovie(staging)
      staging.cleanup()
      if plan.overlayOptions.needsSidecars {
        generateSidecarArtifacts(plan: plan, composer: composer, frameProvider: frameProvider)
      }
      try? fm.removeItem(at: tempRoot)

      completeExport(plan: plan, request: request, renderDuration: renderDuration, evidence: evidence)
    }
  }

  /// Publishes the whole movie. If its destination cannot be used, the movie is
  /// kept under the next free name, or else where it was rendered, and the error
  /// says where it is.
  private func publishFinishedMovie(_ staging: NativeMovieStaging) throws {
    do {
      try staging.publish()
    } catch {
      let reason = error.localizedDescription
      if let kept = try? staging.publishUnderFreeName() {
        throw ExportError.keptElsewhere(
          url: kept, detail: "The finished movie was kept in the same folder as \(kept.lastPathComponent). \(reason)"
        )
      }
      throw ExportError.keptElsewhere(
        url: staging.movieURL, detail: "The finished movie was kept at \(staging.movieURL.path). \(reason)"
      )
    }
  }

  /// Keeps the footage rendered so far as a playable partial rather than
  /// discarding a long export the user cancelled near the end, and reports the
  /// cancellation with the partial's real duration. Runs on the export thread.
  private func keepPartialMovie(
    writer: NativeMovieWriter,
    staging: NativeMovieStaging,
    tempRoot: URL,
    plan: ExportPlan,
    request: ExportRequest,
    fps: Double,
    renderedFrames: Int
  ) throws {
    do {
      try writer.finishWriting()
      try exportTestHook?("beforePublish")
    } catch {
      writer.cancel()
      throw ExportError.partialNotSaved(error.localizedDescription)
    }
    let partialURL: URL
    do {
      partialURL = try staging.publishPartial()
    } catch {
      throw ExportError.partialNotSaved(
        "\(error.localizedDescription)\nThe partial movie was kept at \(staging.movieURL.path)."
      )
    }
    staging.cleanup()
    try? fm.removeItem(at: tempRoot)
    // What is on disk now, read from the file; the frame count is the fallback.
    let savedDuration = Self.movieDuration(at: partialURL) ?? Double(renderedFrames) / fps
    runOnMain {
      self.finishCancelled(request: request, outputURL: partialURL, savedDuration: savedDuration)
    }
  }

  private struct EvidenceRun {
    let usage: EvidenceSourceUsage
    let prepared: Result<EvidencePreparedSources, Error>
  }

  private func prepareEvidence(_ plan: ExportPlan) -> Result<EvidencePreparedSources, Error> {
    runOnMain {
      self.updateSession { $0.phaseLabel = "Fingerprinting source clips" }
    }
    var lastReported = 0.0
    do {
      let prepared = try EvidenceExporter.prepare(
        plan.evidenceInput,
        shouldCancel: { self.cancelRequested },
        progress: { fraction in
          guard fraction - lastReported >= 0.01 || fraction >= 1 else { return }
          lastReported = fraction
          self.runOnMain {
            self.updateSession { $0.progress = 0.05 + 0.05 * min(1, fraction) }
          }
        }
      )
      let unreadable = prepared.unreadableNames
      if !unreadable.isEmpty {
        for name in unreadable { appendLog("Warning: \(name) could not be read to the end, so it has no hash.\n") }
        appendStructuredLogEvent("evidence_clips_unreadable", fields: ["files": unreadable.joined(separator: ", ")])
        runOnMain { self.updateSession { $0.evidenceUnreadableClips = unreadable } }
      }
      return .success(prepared)
    } catch {
      if error as? EvidenceError != .cancelled {
        appendStructuredLogEvent("evidence_prepare_failed", fields: ["message": error.localizedDescription])
      }
      return .failure(error)
    }
  }

  /// Runs on the export thread once the video is final: writes the optional
  /// evidence files, then finishes the job. The video is kept whatever happens
  /// to the evidence files.
  private func completeExport(plan: ExportPlan, request: ExportRequest, renderDuration: Double, evidence: EvidenceRun?) {
    guard let evidence else {
      runOnMain {
        self.finishCompleted(request: request, outputURL: plan.outputURL, renderDuration: renderDuration)
      }
      return
    }
    runOnMain {
      self.updateSession {
        $0.phase = .finishing
        $0.phaseLabel = "Writing evidence files"
        $0.movieIsComplete = true
        $0.progress = Self.evidenceProgressStart
      }
    }
    var lastReported = 0.0
    var publishedEvidence: [URL] = []
    do {
      try exportTestHook?("beforeEvidenceWrite")
      let input = plan.evidenceInput
      let prepared = try evidence.prepared.get()
      let urls = try EvidenceExporter.write(
        input,
        prepared: prepared,
        usage: evidence.usage,
        shouldCancel: { self.cancelRequested },
        progress: { fraction in
          guard fraction - lastReported >= 0.01 || fraction >= 1 else { return }
          lastReported = fraction
          self.runOnMain {
            self.updateSession { $0.progress = Self.evidenceProgressStart + (0.99 - Self.evidenceProgressStart) * min(1, fraction) }
          }
        },
        onCheckingSources: {
          self.runOnMain { self.updateSession { $0.phaseLabel = "Checking source clips" } }
        },
        onPublished: { publishedEvidence.append($0) }
      )
      appendLog("Evidence files: \(urls.map(\.lastPathComponent).joined(separator: ", "))\n")
      // Only the clips that the manifest lists without a hash, not every candidate.
      let unreadable = EvidenceExporter.unreadableClips(input, prepared: prepared, usage: evidence.usage)
        .map { ($0.path as NSString).lastPathComponent }
      runOnMain {
        self.updateSession { $0.evidenceUnreadableClips = unreadable }
        self.finishCompleted(
          request: request,
          outputURL: plan.outputURL,
          renderDuration: renderDuration,
          evidenceFiles: urls
        )
      }
    } catch {
      let publishedFiles = publishedEvidence
      let cancelled = (error as? EvidenceError) == .cancelled
      let reason = cancelled ? "Evidence files were cancelled." : "Evidence files failed. \(error.localizedDescription)"
      let published = publishedFiles.isEmpty ? "" : " Paths published before stopping: \(publishedFiles.map(\.lastPathComponent).joined(separator: ", ")). They may have changed and the evidence set is incomplete."
      // "exported", not "saved": on iPhone and iPad the movie is still in temporary storage.
      let message = "Video exported. \(reason)\(published)"
      appendLog("\(message)\n")
      appendStructuredLogEvent("evidence_failed", fields: ["message": error.localizedDescription])
      runOnMain {
        self.finishCompleted(
          request: request,
          outputURL: plan.outputURL,
          renderDuration: renderDuration,
          evidenceError: message
        )
      }
    }
  }

  private func finishCompleted(
    request: ExportRequest,
    outputURL: URL,
    renderDuration: Double,
    evidenceFiles: [URL] = [],
    evidenceError: String? = nil
  ) {
    TescamTelemetry.recordExport(request, ok: true)
    // Before the session settles: quitting may follow at once.
    appendLog("\nDone: \(outputURL.path)\n")
    appendStructuredLogEvent("export_completed", fields: ["output": outputURL.path])
    updateSession {
      // A cancellation request can arrive after the movie or manifest is committed.
      $0.failureCategory = evidenceError == nil ? nil : .outputWrite
      $0.failureReason = evidenceError
      $0.isCancelled = false
      $0.evidenceFileURLs = evidenceFiles
      $0.phase = .completed
      $0.phaseLabel = evidenceError == nil ? "Export complete" : "Video exported"
      $0.progress = 1.0
      $0.finishedAt = Date()
      $0.completedParts = request.totalParts
      $0.completedDuration = renderDuration
      $0.isTerminal = true
      $0.canRevealOutput = true
      $0.canRevealWorkingFiles = false
      $0.tempRootURL = nil
      $0.canRetry = true
      $0.isIndeterminate = false
    }
    lastError = evidenceError ?? ""
    debug("completed \(outputURL.lastPathComponent)", category: "export")
    endOutputScope()
    releaseSourceAccess(for: request)
    publishCurrentSession()
    isStatusPresented = true
    startNextQueuedExportIfIdle()
    letScreenSleepIfIdle()
  }

  private func generateSidecarArtifacts(
    plan: ExportPlan,
    composer: TimelineFrameComposer,
    frameProvider: TimelineFrameProvider
  ) {
    let outputBase = plan.outputURL.deletingPathExtension()
    if plan.overlayOptions.includeScreenshot {
      let screenshotURL = outputBase.appendingPathExtension("poster.png")
      do {
        let context = frameProvider.context(for: 0)
        let buffer = try composer.makeFrameBuffer(
          at: context.localSeconds,
          set: context.set,
          cameraOverride: plan.cameraTrack.camera(at: plan.trimStartSeconds)
        )
        try ExportSidecarFile.write(to: screenshotURL) { try writePNG(from: buffer, to: $0) }
        appendStructuredLogEvent("export_screenshot_written", fields: ["path": screenshotURL.path])
      } catch {
        appendStructuredLogEvent("export_screenshot_failed", fields: ["message": error.localizedDescription])
      }
    }

    if plan.overlayOptions.includeReport {
      let reportURL = outputBase.appendingPathExtension("report.pdf")
      do {
        try ExportSidecarFile.write(to: reportURL) { try writeReport(plan: plan, to: $0) }
        appendStructuredLogEvent("export_report_written", fields: ["path": reportURL.path])
      } catch {
        appendStructuredLogEvent("export_report_failed", fields: ["message": error.localizedDescription])
      }
    }
  }

  private func writePNG(from buffer: CVPixelBuffer, to url: URL) throws {
    let image = CIImage(cvPixelBuffer: buffer)
    let context = CIContext()
    guard let cgImage = context.createCGImage(image, from: image.extent) else {
      throw NSError(domain: "Tescam", code: 8, userInfo: [NSLocalizedDescriptionKey: "Failed to create export screenshot."])
    }
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
      throw NSError(domain: "Tescam", code: 9, userInfo: [NSLocalizedDescriptionKey: "Failed to open screenshot destination."])
    }
    CGImageDestinationAddImage(destination, cgImage, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw NSError(domain: "Tescam", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to write screenshot."])
    }
  }

  private func writeReport(plan: ExportPlan, to url: URL) throws {
    var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else {
      throw NSError(domain: "Tescam", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to create report."])
    }
    context.beginPDFPage(nil)
    drawReportLine("Tescam Export Report", y: 730, size: 22, context: context, mediaBox: mediaBox)
    drawReportLine("Range: \(plan.selectedRangeText)", y: 690, size: 12, context: context, mediaBox: mediaBox)
    drawReportLine("Duration: \(formatHMS(plan.totalDuration))", y: 670, size: 12, context: context, mediaBox: mediaBox)
    drawReportLine("Cameras: \(plan.enabledCameras.sorted { $0.rawValue < $1.rawValue }.map(\.displayName).joined(separator: ", "))", y: 650, size: 12, context: context, mediaBox: mediaBox)
    drawReportLine("Preset: \(plan.preset.displayName)", y: 630, size: 12, context: context, mediaBox: mediaBox)
    drawReportLine("Output: \(plan.outputURL.lastPathComponent)", y: 610, size: 12, context: context, mediaBox: mediaBox)
    drawReportLine("Clip spans: \(plan.sets.count)", y: 590, size: 12, context: context, mediaBox: mediaBox)
    drawReportLine("Graph: \(NativeFilterGraphSummary(plan: plan).description)", y: 570, size: 10, context: context, mediaBox: mediaBox)
    drawReportLine("HUD: \(plan.overlayOptions.telemetryHUD ? plan.overlayOptions.telemetryHUDMode.displayName : "Off") - Units: \(plan.overlayOptions.speedUnit.displayName)", y: 550, size: 12, context: context, mediaBox: mediaBox)
    if plan.isPreviewSample {
      drawReportLine("Type: Preview sample", y: 530, size: 12, context: context, mediaBox: mediaBox)
    }
    if !plan.cameraTrack.isEmpty {
      drawReportLine("Camera cuts: \(plan.cameraTrack.keyframes.count)", y: plan.isPreviewSample ? 510 : 530, size: 12, context: context, mediaBox: mediaBox)
    }
    if plan.partialClipCount > 0 {
      drawReportLine("Partial spans: \(plan.partialClipCount)", y: 490, size: 12, context: context, mediaBox: mediaBox)
    }
    context.endPDFPage()
    context.closePDF()
  }

  private func drawReportLine(
    _ text: String,
    y: CGFloat,
    size: CGFloat,
    context: CGContext,
    mediaBox: CGRect
  ) {
    let rect = CGRect(x: 54, y: y, width: mediaBox.width - 108, height: 28)
    ExportOverlayDrawing.drawText(
      text,
      in: rect,
      context: context,
      canvasHeight: mediaBox.height,
      size: size,
      color: CGColor(gray: 0.1, alpha: 1)
    )
  }

  private func measure<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
    let start = ContinuousClock.now
    defer {
      let elapsed = start.duration(to: .now)
      NSLog("[perf] %@ took %@", name, String(describing: elapsed))
    }
    return try work()
  }

  private func finishFailure(request: ExportRequest, error: Error) {
    let category: ExportFailureCategory
    if let exportError = error as? ExportError {
      switch exportError {
      case .preparation:
        category = .preparation
      case .encoding:
        category = .partRender
      case .cancelled, .partialNotSaved:
        category = .cancelled
      case .keptElsewhere:
        category = .outputWrite
      }
    } else {
      category = .unknown
    }

    let message = error.localizedDescription
    var partialLost = false
    if case .partialNotSaved = error as? ExportError { partialLost = true }
    var keptMovieURL: URL?
    if case .keptElsewhere(let url, _) = error as? ExportError { keptMovieURL = url }
    if category == .cancelled {
      appendLog("Export cancelled: \(message)\n")
    } else {
      appendLog("Export failed: \(message)\n")
    }
    appendStructuredLogEvent(
      category == .cancelled ? "export_cancelled" : "export_failed",
      fields: [
        "category": category.rawValue,
        "message": message
      ]
    )
    debug(category == .cancelled ? "cancelled \(message)" : "failed \(message)", category: "export")
    updateSession {
      $0.phase = category == .cancelled ? .cancelled : .failed
      $0.phaseLabel = category == .cancelled ? "Export cancelled" : "Export failed"
      $0.finishedAt = Date()
      $0.failureCategory = category
      $0.failureReason = category == .cancelled
        ? (partialLost ? message : "Export cancelled. No partial video was saved.")
        : message
      $0.isTerminal = true
      $0.canRetry = true
      $0.canRevealWorkingFiles = true
      $0.isIndeterminate = false
      $0.isCancelled = category == .cancelled
      if let keptMovieURL {
        $0.outputURL = keptMovieURL
        $0.canRevealOutput = true
      }
    }
    lastError = category == .cancelled ? "" : message
    endOutputScope()
    releaseSourceAccess(for: request)
    publishCurrentSession()
    isStatusPresented = true
    startNextQueuedExportIfIdle()
    letScreenSleepIfIdle()
  }

  private func finishCancelled(request: ExportRequest, outputURL: URL, savedDuration: Double?) {
    let keptPartial = savedDuration != nil
    appendLog("Export cancelled\(keptPartial ? " — partial saved" : "").\n")
    appendStructuredLogEvent(
      "export_cancelled",
      fields: [
        "category": ExportFailureCategory.cancelled.rawValue,
        "kept_partial": keptPartial ? "1" : "0"
      ]
    )
    debug("cancelled\(keptPartial ? " (partial kept)" : "") \(outputURL.lastPathComponent)", category: "export")
    updateSession {
      $0.phase = .cancelled
      $0.phaseLabel = keptPartial ? "Export cancelled — partial saved" : "Export cancelled"
      $0.finishedAt = Date()
      $0.failureCategory = .cancelled
      $0.failureReason = keptPartial
        ? "Export cancelled. A partial video was saved."
        : "Export cancelled. No partial video was saved."
      $0.isTerminal = true
      $0.canRetry = true
      $0.outputURL = outputURL
      $0.canRevealOutput = keptPartial
      $0.savedDuration = savedDuration
      if let savedDuration { $0.completedDuration = savedDuration }
      $0.canRevealWorkingFiles = false
      $0.tempRootURL = nil
      $0.isIndeterminate = false
      $0.isCancelled = true
    }
    lastError = ""
    endOutputScope()
    releaseSourceAccess(for: request)
    publishCurrentSession()
    isStatusPresented = true
    startNextQueuedExportIfIdle()
    letScreenSleepIfIdle()
  }

  /// The export frame rate (#39): the highest accepted source rate across the
  /// rendered cameras of every selected clip set, else 36.027. See
  /// `ExportFrameRate` and the domain contract. Matching the footage's own
  /// rate keeps duplicated and skipped samples to a minimum: slower sources
  /// repeat a sample, none is dropped.
  private func resolveExportFrameRate(for plan: ExportPlan) -> ExportFrameRate.Resolution {
    var rates: [Double?] = []
    let cameras = plan.cameraOrder.filter { plan.enabledCameras.contains($0) }
    for set in plan.sets {
      for camera in cameras {
        guard let url = set.files[camera], !set.unreadableCameras.contains(camera) else { continue }
        if let indexed = set.frameRate(for: camera) {
          rates.append(indexed)
        } else {
          rates.append(Self.probeNominalFrameRate(url: url))
        }
      }
    }
    return ExportFrameRate.resolve(rates)
  }

  /// Duration of the movie file as written, in seconds.
  private static func movieDuration(at url: URL) -> Double? {
    let asset = AVURLAsset(url: url)
    let semaphore = DispatchSemaphore(value: 0)
    var result: Double?
    Task.detached(priority: .userInitiated) {
      defer { semaphore.signal() }
      if let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 {
        result = duration.seconds
      }
    }
    semaphore.wait()
    return result
  }

  private static func probeNominalFrameRate(url: URL) -> Double? {
    let asset = AVURLAsset(url: url)
    let semaphore = DispatchSemaphore(value: 0)
    var result: Double?
    Task.detached(priority: .userInitiated) {
      defer { semaphore.signal() }
      guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return }
      if let rate = try? await track.load(.nominalFrameRate), rate > 0 {
        result = Double(rate)
      }
    }
    semaphore.wait()
    return result
  }

  private func startNextQueuedExportIfIdle() {
    guard !isExporting, !queuedRequests.isEmpty else { return }
    let next = queuedRequests.removeFirst()
    export(request: next)
  }

  private func updateSession(_ update: (inout MutableExportSession) -> Void) {
    guard var session = activeSession else { return }
    let previousPhase = session.phase
    update(&session)
    activeSession = session
    if session.phase != previousPhase {
      appendStructuredLogEvent(
        "phase_changed",
        fields: [
          "from": previousPhase.rawValue,
          "to": session.phase.rawValue
        ]
      )
      debug("phase \(previousPhase.rawValue) -> \(session.phase.rawValue)", category: "export")
    }
    publishCurrentSession()
  }

  private func publishCurrentSession() {
    guard let session = activeSession else {
      currentJob = nil
      return
    }
    let snapshot = session.snapshot(fileManager: fm)
    currentJob = snapshot
    if snapshot.isTerminal {
      exportHistory = ExportHistoryPolicy.updated(
        history: exportHistory, adding: snapshot, savedFiles: { $0.savedOutputURLs }
      )
      let handlers = settleHandlers
      settleHandlers = []
      handlers.forEach { $0() }
    }
  }

  private func beginOutputScope(for outputURL: URL) {
    endOutputScope()
    if outputURL.startAccessingSecurityScopedResource() {
      activeOutputScopeURL = outputURL
      return
    }
    let parent = outputURL.deletingLastPathComponent()
    if parent.startAccessingSecurityScopedResource() {
      activeOutputScopeURL = parent
    }
  }

  private func endOutputScope() {
    activeOutputScopeURL?.stopAccessingSecurityScopedResource()
    activeOutputScopeURL = nil
  }

  /// Takes the export's own access to its recordings, once per request. A scan
  /// that finishes meanwhile ends only the access of the session.
  func holdSourceAccess(for request: ExportRequest) {
    guard heldSourceAccess[request.id] == nil else { return }
    heldSourceAccess[request.id] = beginSourceAccess(request.evidenceSourceRoots)
  }

  /// Gives back exactly what `holdSourceAccess` took; without that it does nothing.
  func releaseSourceAccess(for request: ExportRequest) {
    guard let held = heldSourceAccess.removeValue(forKey: request.id) else { return }
    endSourceAccess(held)
  }

  /// iPhone and iPad lock after their idle time, which suspends the app and with
  /// it the export. Main thread only; does nothing on the Mac.
  private func keepScreenAwake() {
    #if os(iOS)
    guard idleTimerDisabledBefore == nil else { return }
    idleTimerDisabledBefore = UIApplication.shared.isIdleTimerDisabled
    UIApplication.shared.isIdleTimerDisabled = true
    #endif
  }

  /// Restores the earlier setting unless another export has already started.
  private func letScreenSleepIfIdle() {
    #if os(iOS)
    guard !isExporting, let before = idleTimerDisabledBefore else { return }
    UIApplication.shared.isIdleTimerDisabled = before
    idleTimerDisabledBefore = nil
    #endif
  }

  private func cleanupStaleTempDirectories(now: Date = Date()) {
    let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
    guard let entries = try? fm.contentsOfDirectory(
      at: tempRoot,
      includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
    ) else { return }

    for entry in entries where entry.lastPathComponent.hasPrefix("tescam_export_") {
      let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
      guard values?.isDirectory == true else { continue }
      let modified = values?.contentModificationDate ?? .distantPast
      if now.timeIntervalSince(modified) > Self.staleWorkdirAge {
        try? fm.removeItem(at: entry)
      }
    }
  }

  private func appendStructuredLogEvent(_ name: String, fields: [String: String] = [:]) {
    var payload = fields
    payload["event"] = name
    payload["timestamp"] = ISO8601DateFormatter().string(from: Date())
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
       let line = String(data: data, encoding: .utf8) {
      appendLog("event: \(line)\n")
    } else {
      appendLog("event: \(name)\n")
    }
  }

  private func appendLog(_ text: String) {
    appendLogToFile(text)
    if Thread.isMainThread {
      appendLogInMemory(text)
    } else {
      runOnMain { self.appendLogInMemory(text) }
    }
  }

  private func appendLogInMemory(_ text: String) {
    let maxLen = 60000
    log.append(text)
    if log.count > maxLen {
      log = String(log.suffix(maxLen))
    }
  }

  private func resetLogFile() {
    Self.logFileQueue.sync {
      if fm.fileExists(atPath: logFileURL.path) {
        try? fm.removeItem(at: logFileURL)
      }
      fm.createFile(atPath: logFileURL.path, contents: nil)
    }
  }

  private func appendLogToFile(_ text: String) {
    guard let data = text.data(using: .utf8) else { return }
    // Waits for the write, so every line is on disk before the job can settle.
    Self.logFileQueue.sync {
      if let handle = try? FileHandle(forWritingTo: logFileURL) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
      } else {
        fm.createFile(atPath: logFileURL.path, contents: data)
      }
    }
  }

  /// Where the bar stands when only the evidence files are left. That step reads
  /// the movie and every used clip in full, so it needs a visible share.
  private static let evidenceProgressStart = 0.85

  /// Fits the movie's progress (0.10 to 0.98) before that share, if there is one.
  private func movieProgress(_ progress: Double, plan: ExportPlan) -> Double {
    guard plan.evidenceFiles, !plan.isPreviewSample else { return progress }
    return 0.10 + (progress - 0.10) * (Self.evidenceProgressStart - 0.10) / 0.88
  }

  private func renderProgress(completed: Double, total: Double) -> Double {
    guard total > 0 else { return 0.10 }
    let clamped = min(max(completed / total, 0), 1)
    return 0.10 + (0.80 * clamped)
  }

  private func runOnMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread {
      block()
    } else {
      let runLoop = CFRunLoopGetMain()
      CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
      CFRunLoopWakeUp(runLoop)
    }
  }

  private func debug(_ message: String, category: String) {
    runOnMain { self.debugLog?.record(message, category: category) }
  }
}

private struct TimelineFrameContext {
  let clipIndex: Int?
  let set: ClipSet?
  let localSeconds: Double
  let sourceSecondsFromTrimStart: Double
  /// Position on the timeline the selection was made on, when known.
  var timelineSeconds: Double? = nil
}

private struct TimelineFrameSegment {
  let clipIndex: Int
  let set: ClipSet
  let sourceStartSeconds: Double
  let renderStartSeconds: Double
  let duration: Double
  /// Timeline seconds at `sourceStartSeconds`, when the selection carried them.
  var timelineStartSeconds: Double? = nil

  var renderEndSeconds: Double {
    renderStartSeconds + duration
  }
}

private struct NativeFilterGraphSummary {
  let steps: [String]

  init(plan: ExportPlan) {
    if plan.preset == .originalTracksMOV {
      steps = ["read", "mux"]
      return
    }

    var steps = [
      "read",
      "scale",
      plan.cameraTrack.isEmpty ? "stack" : "camera-cut",
      "overlay"
    ]
    if plan.overlayOptions.needsTelemetry {
      steps.append("telemetry")
    }
    steps.append(plan.preset.defaultExtension == "mov" ? "prores" : "hevc")
    self.steps = steps
  }

  var description: String {
    steps.joined(separator: " -> ")
  }
}

private struct ExportRenderMetrics {
  private var prepareSeconds: Double = 0
  private var compositeSeconds: Double = 0
  private var appendSeconds: Double = 0
  private var writerWaitSeconds: Double = 0
  private var preparedFrames: Int = 0
  private var compositedFrames: Int = 0
  private var appendedFrames: Int = 0

  mutating func recordPrepare(_ duration: Duration) {
    prepareSeconds += Self.seconds(duration)
    preparedFrames += 1
  }

  mutating func recordComposite(_ duration: Duration) {
    compositeSeconds += Self.seconds(duration)
    compositedFrames += 1
  }

  mutating func recordAppend(_ duration: Duration, writerWait: TimeInterval) {
    appendSeconds += Self.seconds(duration)
    writerWaitSeconds += writerWait
    appendedFrames += 1
  }

  func shouldLog(frame: Int, fps: Double) -> Bool {
    let cadence = max(24, Int((fps * 5).rounded()))
    return frame > 0 && frame.isMultiple(of: cadence)
  }

  func summaryLine(frame: Int, totalFrames: Int, renderSeconds: Double) -> String {
    "perf render frame=\(frame)/\(totalFrames) seconds=\(String(format: "%.2f", renderSeconds)) prepare_avg_ms=\(Self.ms(prepareSeconds, preparedFrames)) composite_avg_ms=\(Self.ms(compositeSeconds, compositedFrames)) append_avg_ms=\(Self.ms(appendSeconds, appendedFrames)) writer_wait_avg_ms=\(Self.ms(writerWaitSeconds, appendedFrames))\n"
  }

  private static func ms(_ seconds: Double, _ count: Int) -> String {
    guard count > 0 else { return "0.00" }
    return String(format: "%.2f", seconds * 1000.0 / Double(count))
  }

  static func seconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000.0
  }
}

private struct TimelineFrameProvider {
  let sets: [ClipSet]
  let trimStartDate: Date
  let trimEndDate: Date
  let totalDuration: Double

  private let segments: [TimelineFrameSegment]
  private let segmentStartSeconds: [Double]
  private let segmentEndSeconds: [Double]

  /// `intervals` are the selection's ordered clip identities with local in/out.
  /// Empty derives them from the dates (callers that only have a window).
  init(sets: [ClipSet], intervals: [SelectedClipInterval] = [], trimStartDate: Date, trimEndDate: Date) {
    self.sets = sets.sorted { lhs, rhs in
      if lhs.date == rhs.date {
        return lhs.timestamp < rhs.timestamp
      }
      return lhs.date < rhs.date
    }
    self.trimStartDate = trimStartDate
    self.trimEndDate = max(trimEndDate, trimStartDate.addingTimeInterval(1.0 / 30.0))
    self.segments = Self.segments(
      sets: self.sets,
      intervals: intervals,
      trimStartDate: self.trimStartDate,
      trimEndDate: self.trimEndDate
    )
    self.segmentStartSeconds = self.segments.map(\.renderStartSeconds)
    self.segmentEndSeconds = self.segments.map(\.renderEndSeconds)
    self.totalDuration = max(1.0 / 30.0, self.segments.last?.renderEndSeconds ?? 0)
  }

  static func renderDuration(
    sets: [ClipSet], intervals: [SelectedClipInterval] = [], trimStartDate: Date, trimEndDate: Date
  ) -> Double {
    let endDate = max(trimEndDate, trimStartDate.addingTimeInterval(1.0 / 30.0))
    let segments = Self.segments(sets: sets, intervals: intervals, trimStartDate: trimStartDate, trimEndDate: endDate)
    return max(1.0 / 30.0, segments.last?.renderEndSeconds ?? 0)
  }

  private static func segments(
    sets: [ClipSet],
    intervals: [SelectedClipInterval],
    trimStartDate: Date,
    trimEndDate: Date
  ) -> [TimelineFrameSegment] {
    let selected = intervals.isEmpty
      ? SelectedClipInterval.derived(from: sets, trimStartDate: trimStartDate, trimEndDate: trimEndDate)
      : intervals
    var renderStartSeconds = 0.0
    var segments: [TimelineFrameSegment] = []
    segments.reserveCapacity(selected.count)

    for resolved in ResolvedClipInterval.resolve(selected, sets: sets) {
      segments.append(
        TimelineFrameSegment(
          clipIndex: segments.count,
          set: resolved.set,
          sourceStartSeconds: resolved.localStart,
          renderStartSeconds: renderStartSeconds,
          duration: resolved.duration,
          timelineStartSeconds: resolved.interval.timelineStart
        )
      )
      renderStartSeconds += resolved.duration
    }

    return segments
  }

  func context(for renderSeconds: Double) -> TimelineFrameContext {
    guard !segments.isEmpty else {
      return TimelineFrameContext(clipIndex: nil, set: nil, localSeconds: 0, sourceSecondsFromTrimStart: 0)
    }

    let clamped = max(0, min(renderSeconds, totalDuration))
    if clamped >= totalDuration, let segment = segments.last {
      return TimelineFrameContext(
        clipIndex: segment.clipIndex,
        set: segment.set,
        localSeconds: segment.sourceStartSeconds + segment.duration,
        sourceSecondsFromTrimStart: segment.set.date
          .addingTimeInterval(segment.sourceStartSeconds + segment.duration)
          .timeIntervalSince(trimStartDate),
        timelineSeconds: segment.timelineStartSeconds.map { $0 + segment.duration }
      )
    }

    let index = max(0, min(segments.count - 1, upperBound(in: segmentStartSeconds, for: clamped) - 1))
    let segment = segments[index]
    let localSeconds = segment.sourceStartSeconds + clamped - segment.renderStartSeconds
    return TimelineFrameContext(
      clipIndex: segment.clipIndex,
      set: segment.set,
      localSeconds: localSeconds,
      sourceSecondsFromTrimStart: segment.set.date
        .addingTimeInterval(localSeconds)
        .timeIntervalSince(trimStartDate),
      timelineSeconds: segment.timelineStartSeconds.map { $0 + (localSeconds - segment.sourceStartSeconds) }
    )
  }

  /// Where each rendered camera has no valid picture (absent, unreadable or
  /// shorter than its clip set) on the exported movie's clock.
  func coverageGaps(cameras: [Camera]) -> [ExportCoverageGap] {
    ExportCoverageGap.merged(segments.flatMap { segment in
      ExportCoverageGap.gaps(
        in: segment.set,
        cameras: cameras,
        localStart: segment.sourceStartSeconds,
        localEnd: segment.sourceStartSeconds + segment.duration,
        renderStart: segment.renderStartSeconds
      )
    })
  }

  func completedSetCount(at renderSeconds: Double) -> Int {
    let clamped = max(0, min(renderSeconds, totalDuration))
    return upperBound(in: segmentEndSeconds, for: clamped)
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

private struct TimelineFrameLayout {
  let cameraOrder: [Camera]
  let canvasSize: CGSize
  let tileSize: CGSize
  /// Core Graphics coordinates have their origin at the lower left.
  let boundsByCamera: [Camera: CGRect]
  /// Metal viewports have their origin at the upper left.
  let metalBoundsByCamera: [Camera: CGRect]

  static func build(
    sets: [ClipSet],
    enabledCameras: Set<Camera>,
    useSixCam: Bool,
    layoutRequest: CameraLayoutRequest = .auto
  ) throws -> TimelineFrameLayout {
    let present = Set(sets.flatMap { $0.files.keys })
    let probe = TimelineFrameSizeProbe(sets: sets)
    let requestedProfile: CameraLayoutRequest
    if layoutRequest == .auto {
      requestedProfile = useSixCam ? .sixcam : .auto
    } else {
      requestedProfile = layoutRequest
    }
    // Only cameras that are exported decide the cell and canvas size. A camera
    // switched off stays a black cell, but its (possibly larger) recording must
    // not keep the canvas big: that made "switch the camera off" useless against
    // an oversized canvas. With no exported camera present, every recording counts.
    let exported = enabledCameras.intersection(present)
    let sizing = exported.isEmpty ? present : exported
    var sizes = probe.naturalSizes(for: Camera.mixedOrder.filter { sizing.contains($0) })
    // The layout gives a camera of unknown size the largest known one. A camera
    // switched off therefore keeps its own size, cut to the largest exported
    // one: its black cell can shrink the canvas but never enlarge it.
    if let maxWidth = sizes.values.map(\.width).max(), let maxHeight = sizes.values.map(\.height).max() {
      let switchedOff = Camera.mixedOrder.filter { present.contains($0) && !sizing.contains($0) }
      for (camera, size) in probe.naturalSizes(for: switchedOff) {
        sizes[camera] = CGSize(width: min(size.width, maxWidth), height: min(size.height, maxHeight))
      }
    }
    let plan = CameraLayoutPlan.build(
      requestedProfile: requestedProfile,
      detectedCameras: present,
      enabledCameras: enabledCameras,
      naturalSizes: sizes
    )
    let sizedCells = plan.renderOrder.filter { sizing.contains($0) }

    var bounds: [Camera: CGRect] = [:]
    var metalBounds: [Camera: CGRect] = [:]
    for camera in plan.renderOrder {
      guard let cell = plan.cellByCamera[camera] else { continue }
      metalBounds[camera] = cell
      bounds[camera] = CameraFitting.coreGraphicsRect(fromTopLeft: cell, canvasHeight: plan.canvasSize.height)
    }

    return TimelineFrameLayout(
      cameraOrder: plan.renderOrder,
      canvasSize: plan.canvasSize,
      tileSize: probe.tileSize(for: sizedCells.isEmpty ? plan.renderOrder : sizedCells),
      boundsByCamera: bounds,
      metalBoundsByCamera: metalBounds
    )
  }
}

private struct TimelineFrameSizeProbe {
  let sets: [ClipSet]

  func tileSize(for cameras: [Camera]) -> CGSize {
    var maxWidth: CGFloat = 1
    var maxHeight: CGFloat = 1
    var foundVideo = false

    for set in sets {
      for camera in cameras {
        if let naturalSize = set.naturalSize(for: camera), naturalSize.width > 0, naturalSize.height > 0 {
          maxWidth = max(maxWidth, naturalSize.width)
          maxHeight = max(maxHeight, naturalSize.height)
          foundVideo = true
          continue
        }

        guard let url = set.file(for: camera) else { continue }
        let asset = AVURLAsset(
          url: url,
          options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        guard let size = AssetVideoTrackLoader.presentationSize(for: asset) else { continue }
        maxWidth = max(maxWidth, size.width)
        maxHeight = max(maxHeight, size.height)
        foundVideo = true
      }
    }

    if !foundVideo {
      return CGSize(width: 320, height: 240)
    }

    let fallbackWidth = max(maxWidth, 1280)
    let fallbackHeight = max(maxHeight, 960)
    return CGSize(width: fallbackWidth, height: fallbackHeight)
  }

  func naturalSizes(for cameras: [Camera]) -> [Camera: CGSize] {
    var sizes: [Camera: CGSize] = [:]
    for set in sets {
      for camera in cameras where sizes[camera] == nil {
        if let naturalSize = set.naturalSize(for: camera), naturalSize.width > 0, naturalSize.height > 0 {
          sizes[camera] = naturalSize
        }
      }
    }
    return sizes
  }
}

private enum AssetVideoTrackLoader {
  static nonisolated func presentationSize(for asset: AVURLAsset) -> CGSize? {
    let semaphore = DispatchSemaphore(value: 0)
    var loadedSize: CGSize?

    Task.detached(priority: .userInitiated) {
      defer { semaphore.signal() }
      do {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
          loadedSize = nil
          return
        }
        async let naturalSize = track.load(.naturalSize)
        async let preferredTransform = track.load(.preferredTransform)
        let transformed = try await naturalSize.applying(preferredTransform)
        loadedSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
      } catch {
        loadedSize = nil
      }
    }

    semaphore.wait()
    return loadedSize
  }
}

/// Sequential per-clip frame decoder for export. Decodes BGRA frames in order
/// with a single AVAssetReader instead of the per-frame random-access GOP
/// decode the image-generator path did — that redundant decode was the export
/// throughput ceiling. Synchronous: the export render loop is offline and walks
/// frames in order, so blocking the worker is fine, and decoding each frame
/// exactly once is dramatically cheaper than re-seeking a GOP per frame.
nonisolated private final class SequentialExportDecoder: @unchecked Sendable {
  let url: URL
  private var reader: AVAssetReader?
  private var output: AVAssetReaderOutput?
  private var pending: CMSampleBuffer?
  private var lastTime: Double = -1
  private var lastImage: CGImage?
  private var hold = ExportSampleHold()
  /// Set when the source cannot be opened. Reopening the asset every frame
  /// for a damaged clip costs far more than the frame is worth.
  private(set) var isUnreadable = false
  /// Why the last `image(at:)` call had no valid picture, if it was a loss of
  /// coverage rather than a transient decode miss.
  private(set) var loss: ExportSourceLoss?

  init(url: URL) { self.url = url }

  /// The frame at/just-before `target` seconds. Advances the reader forward;
  /// only a backward jump recreates it (rare in an offline forward render).
  /// Returns nil, with `loss` set, once the clip no longer covers `target`.
  func image(at target: Double) -> CGImage? {
    loss = nil
    if !isUnreadable, reader == nil || target < lastTime - 0.001 {
      recreate(at: target)
      if reader == nil { isUnreadable = true }
    }
    if isUnreadable {
      loss = .unreadable
      return nil
    }
    guard let output, let reader else { return nil }
    if hold.ending == .none {
      while true {
        let sample = pending ?? output.copyNextSampleBuffer()
        pending = nil
        guard let sample else {
          hold.markEnded(failed: reader.status != .completed)
          break
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard pts.isFinite else { continue }
        if pts <= target + 1.0 / 120.0 {
          lastTime = pts
          let duration = CMSampleBufferGetDuration(sample).seconds
          hold.recordSample(pts: pts, duration: duration.isFinite ? duration : nil)
          // A sample that cannot be converted leaves no picture rather than
          // the previous one.
          lastImage = CMSampleBufferGetImageBuffer(sample).flatMap(Self.makeCGImage(from:))
        } else {
          pending = sample // future frame; consume it on the next call
          break
        }
      }
    }
    if let missing = hold.loss(at: target) {
      loss = missing
      return nil
    }
    return lastImage
  }

  func tearDown() {
    reader?.cancelReading()
    reader = nil; output = nil; pending = nil; lastImage = nil
  }

  private func recreate(at seconds: Double) {
    reader?.cancelReading()
    reader = nil; output = nil; pending = nil; lastTime = -1; lastImage = nil
    hold = ExportSampleHold()
    let asset = AVURLAsset(url: url)
    guard let track = Self.loadFirstVideoTrack(asset),
          let newReader = try? AVAssetReader(asset: asset) else { return }
    let settings: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
    ]
    // Upright frames whatever the track's transform: orientation is applied once, here.
    let newOutput = PreviewOrientation.makeReaderOutput(track: track, settings: settings)
    newOutput.alwaysCopiesSampleData = false
    guard newReader.canAdd(newOutput) else { return }
    newReader.add(newOutput)
    if seconds > 0.05 {
      newReader.timeRange = CMTimeRange(
        start: CMTime(seconds: seconds, preferredTimescale: 600),
        duration: .positiveInfinity
      )
    }
    guard newReader.startReading() else { return }
    reader = newReader
    output = newOutput
  }

  private static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    guard width > 0, height > 0,
          let base = CVPixelBufferGetBaseAddress(pixelBuffer),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
            data: base, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ) else { return nil }
    return context.makeImage()
  }

  private static func loadFirstVideoTrack(_ asset: AVURLAsset) -> AVAssetTrack? {
    let semaphore = DispatchSemaphore(value: 0)
    var result: AVAssetTrack?
    Task.detached(priority: .userInitiated) {
      result = try? await asset.loadTracks(withMediaType: .video).first
      semaphore.signal()
    }
    semaphore.wait()
    return result
  }
}

nonisolated private struct FrameImageRequest {
  let camera: Camera
  let url: URL
  let seconds: Double
  let rect: CGRect
}

/// Export frame-rate selection, shared with the CLI (#39). Pinned by
/// fixtures/domain/frame_rate.json and docs/architecture/domain-contract.md.
///
/// A source's metadata rate is accepted when it is finite and within 12...60
/// fps inclusive. The export rate is the highest accepted rate, rounded half
/// up to three decimals; with none accepted it is 36.027 (Tesla nominal).
nonisolated enum ExportFrameRate {
  static let defaultFPS = TelemetryTimeline.nominalFramesPerSecond
  static let minimum = 12.0
  static let maximum = 60.0

  struct Resolution: Equatable {
    let fps: Double
    let isDefault: Bool
    let isMixed: Bool
    let acceptedRates: [Double]
    let ignoredSources: Int

    var summary: String {
      if isDefault { return "default, no usable source rate (\(ignoredSources) ignored)" }
      let rates = acceptedRates.map { String(format: "%.3f", $0) }.joined(separator: ", ")
      return isMixed ? "highest of mixed source rates \(rates)" : "source rate"
    }
  }

  static func accepted(_ value: Double?) -> Double? {
    guard let value, value.isFinite, value >= minimum, value <= maximum else { return nil }
    return ((value * 1000.0 + 0.5).rounded(.down)) / 1000.0
  }

  static func resolve(_ rates: [Double?]) -> Resolution {
    var accepted: [Double] = []
    var ignored = 0
    for rate in rates {
      if let value = Self.accepted(rate) { accepted.append(value) } else { ignored += 1 }
    }
    let distinct = Array(Set(accepted)).sorted()
    guard let highest = distinct.last else {
      return Resolution(fps: defaultFPS, isDefault: true, isMixed: false, acceptedRates: [], ignoredSources: ignored)
    }
    return Resolution(fps: highest, isDefault: false, isMixed: distinct.count > 1, acceptedRates: distinct, ignoredSources: ignored)
  }
}

/// Why a camera has no picture at some instant of an export (#13). A normal
/// hold of the latest decoded sample is not a loss; these are.
nonisolated enum ExportSourceLoss: Equatable {
  /// The clip cannot be opened at all.
  case unreadable
  /// The clip's samples ran out; `at` is the last second it covered.
  case ended(at: Double)
  /// The reader failed part-way (truncated or damaged media) after `at`.
  case failed(at: Double)
  /// The clip's first sample is still in the future. Not a warning.
  case notStarted
}

/// When a decoded sample may stay on screen. While a clip is being read, the
/// newest sample is held until the next one arrives (normal playback of any
/// frame rate). Once the reader reports the end of the clip or a failure, the
/// last sample covers only its own duration, so a short, truncated or failed
/// camera never shows a stale picture past its real coverage.
nonisolated struct ExportSampleHold {
  enum Ending: Equatable { case none, ended, failed }

  /// Hold used when a sample has no duration and no neighbour to measure:
  /// the slowest accepted export rate (12 fps).
  static let fallbackInterval = 1.0 / 12.0

  /// Normal end grace (fixtures/domain/end_grace.json): once a clip ends or
  /// fails, its last sample is held this much longer as an ordinary hold, so
  /// per-camera duration differences of tens of milliseconds never show a
  /// black frame. Past it the cell is black and the interval is reported.
  static let normalEndGrace = 0.25

  private(set) var lastPTS: Double?
  private(set) var interval: Double?
  private(set) var ending: Ending = .none

  mutating func recordSample(pts: Double, duration: Double?) {
    if let duration, duration.isFinite, duration > 0 {
      interval = duration
    } else if let lastPTS, pts > lastPTS {
      interval = pts - lastPTS
    }
    lastPTS = pts
  }

  mutating func markEnded(failed: Bool) {
    ending = failed ? .failed : .ended
  }

  /// Seconds up to which the held sample is valid; nil while still reading.
  var coverageEnd: Double? {
    guard ending != .none, let lastPTS else { return nil }
    return lastPTS + (interval ?? Self.fallbackInterval) + Self.normalEndGrace
  }

  func covers(_ target: Double) -> Bool {
    guard lastPTS != nil else { return false }
    guard let end = coverageEnd else { return true }
    return target < end
  }

  func loss(at target: Double) -> ExportSourceLoss? {
    if covers(target) { return nil }
    switch ending {
    case .none: return .notStarted
    case .ended: return .ended(at: coverageEnd ?? target)
    case .failed: return .failed(at: coverageEnd ?? target)
    }
  }
}

/// A stretch of the export where one camera has no valid picture and renders
/// black. Times are seconds on the exported movie's own clock.
nonisolated struct ExportCoverageGap: Equatable {
  enum Reason: String, Equatable {
    case absent, unreadable, ended
  }

  let camera: Camera
  var start: Double
  var end: Double
  let reason: Reason

  /// Short cause for lists: "no clip", "could not be read", "ended early".
  var reasonText: String {
    switch reason {
    case .absent: return "no clip"
    case .unreadable: return "could not be read"
    case .ended: return "ended early"
    }
  }

  var message: String {
    let what: String
    switch reason {
    case .absent: what = "has no clip"
    case .unreadable: what = "could not be read"
    case .ended: what = "ended early"
    }
    return "\(camera.displayName) camera \(what): black from \(Self.clock(start)) to \(Self.clock(end))."
  }

  static func clock(_ seconds: Double) -> String {
    let tenths = Int((max(0, seconds) * 10).rounded())
    let whole = tenths / 10
    return String(format: "%d:%02d.%d", whole / 60, whole % 60, tenths % 10)
  }

  /// Gaps for one clip set's segment of the export. `localStart..<localEnd` is
  /// the part of the set that is exported, placed at `renderStart`.
  static func gaps(
    in set: ClipSet,
    cameras: [Camera],
    localStart: Double,
    localEnd: Double,
    renderStart: Double,
    tolerance: Double = ExportSampleHold.normalEndGrace
  ) -> [ExportCoverageGap] {
    var result: [ExportCoverageGap] = []
    for camera in cameras {
      let reason: Reason
      var coveredUntil = 0.0
      if set.files[camera] == nil {
        reason = .absent
      } else if set.unreadableCameras.contains(camera) {
        reason = .unreadable
      } else if let duration = set.cameraDurations[camera], duration < set.duration - tolerance {
        reason = .ended
        coveredUntil = max(0, duration) + tolerance
      } else {
        continue
      }
      let from = max(localStart, coveredUntil)
      guard localEnd > from + 0.001 else { continue }
      result.append(ExportCoverageGap(
        camera: camera,
        start: renderStart + (from - localStart),
        end: renderStart + (localEnd - localStart),
        reason: reason
      ))
    }
    return result
  }

  /// Joins back-to-back gaps of the same camera and reason across segments.
  static func merged(_ gaps: [ExportCoverageGap]) -> [ExportCoverageGap] {
    var result: [ExportCoverageGap] = []
    for gap in gaps.sorted(by: { ($0.camera.rawValue, $0.start) < ($1.camera.rawValue, $1.start) }) {
      if let last = result.last, last.camera == gap.camera, last.reason == gap.reason, gap.start <= last.end + 0.001 {
        result[result.count - 1].end = max(last.end, gap.end)
      } else {
        result.append(gap)
      }
    }
    return result.sorted { ($0.start, $0.camera.rawValue) < ($1.start, $1.camera.rawValue) }
  }
}

/// A composed frame whose GPU work may still be running.
///
/// `complete` waits for that work and throws if it cannot produce a valid frame
/// (after any fallback the composer allows). `drain` only waits; it is for the
/// cancel and error paths that drop the frame without appending it.
nonisolated private struct PendingFrameBuffer {
  let buffer: CVPixelBuffer
  let presentationTime: CMTime
  let complete: () throws -> Void
  var drain: () -> Void = {}
}

/// Why a GPU command buffer did not produce a usable frame, or nil if it did.
nonisolated enum ExportGPUCompletion {
  static func failure(status: MTLCommandBufferStatus, error: Error?) -> String? {
    if let error { return error.localizedDescription }
    switch status {
    case .completed: return nil
    case .error: return "GPU command buffer finished with an error."
    case .notEnqueued, .enqueued, .committed, .scheduled:
      return "GPU command buffer did not finish (status \(status.rawValue))."
    @unknown default: return "GPU command buffer ended in an unknown state."
    }
  }
}

nonisolated private struct DecodedMetalFrame {
  let texture: MTLTexture
  let retainedTexture: CVMetalTexture
}

/// Owns everything the GPU reads or writes for one composited frame: the input
/// texture wrappers, the target wrapper and the command buffer. Core Video may
/// recycle a texture's backing store once its wrapper is released, so the
/// wrappers live exactly as long as this object, and releasing it waits for the
/// command buffer. That makes cancellation, errors and teardown safe without
/// every exit path having to remember to wait.
nonisolated private final class PendingMetalComposite: @unchecked Sendable {
  let commandBuffer: MTLCommandBuffer
  private var retainedTextures: [CVMetalTexture]
  private var retainedTarget: CVMetalTexture?
  private let injectedFailure: Bool

  init(commandBuffer: MTLCommandBuffer, retainedTextures: [CVMetalTexture], retainedTarget: CVMetalTexture, injectedFailure: Bool = false) {
    self.commandBuffer = commandBuffer
    self.retainedTextures = retainedTextures
    self.retainedTarget = retainedTarget
    self.injectedFailure = injectedFailure
  }

  /// Waits for the GPU. Returns a failure description, or nil when the target
  /// holds a fully rendered frame. Releases the wrappers once the GPU is done.
  func complete() -> String? {
    commandBuffer.waitUntilCompleted()
    let failure = injectedFailure
      ? "injected GPU failure"
      : ExportGPUCompletion.failure(status: commandBuffer.status, error: commandBuffer.error)
    release()
    return failure
  }

  func drain() {
    commandBuffer.waitUntilCompleted()
    release()
  }

  private func release() {
    retainedTextures.removeAll()
    retainedTarget = nil
  }

  deinit {
    commandBuffer.waitUntilCompleted()
  }
}

/// Counts the camera reads in progress. Cameras are read one after the other:
/// decoding several irregular clips at once can stall VideoToolbox.
nonisolated private final class DecodeActivity: @unchecked Sendable {
  private let lock = NSLock()
  private var active = 0
  private var highest = 0

  var peak: Int { lock.withLock { highest } }

  func begin() {
    lock.withLock {
      active += 1
      highest = max(highest, active)
    }
  }

  func end() {
    lock.withLock { active -= 1 }
  }
}

/// Sequential per-clip decoder that yields zero-copy Metal textures for the GPU
/// export compositor. Same sequential-read strategy as SequentialExportDecoder,
/// but wraps each decoded BGRA frame as a CVMetalTextureCache texture instead of
/// copying it into a CGImage — no CPU pixel copy.
nonisolated private final class SequentialMetalDecoder: @unchecked Sendable {
  let url: URL
  private let textureCache: CVMetalTextureCache
  private let activity: DecodeActivity
  private var reader: AVAssetReader?
  private var output: AVAssetReaderOutput?
  private var pending: CMSampleBuffer?
  private var lastTime: Double = -1
  private var current: DecodedMetalFrame?
  private var hold = ExportSampleHold()
  /// Set when the source cannot be opened; see `SequentialExportDecoder`.
  private(set) var isUnreadable = false
  /// Why the last `frame(at:)` call had no valid picture, if it was a loss of
  /// coverage rather than a transient texture failure.
  private(set) var loss: ExportSourceLoss?

  init(url: URL, textureCache: CVMetalTextureCache, activity: DecodeActivity) {
    self.url = url
    self.textureCache = textureCache
    self.activity = activity
  }

  func frame(at target: Double) -> DecodedMetalFrame? {
    activity.begin()
    defer { activity.end() }
    loss = nil
    if !isUnreadable, reader == nil || target < lastTime - 0.001 {
      recreate(at: target)
      if reader == nil { isUnreadable = true }
    }
    if isUnreadable {
      loss = .unreadable
      return nil
    }
    guard let output, let reader else { return nil }
    if hold.ending == .none {
      while true {
        let sample = pending ?? output.copyNextSampleBuffer()
        pending = nil
        guard let sample else {
          hold.markEnded(failed: reader.status != .completed)
          break
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard pts.isFinite else { continue }
        if pts <= target + 1.0 / 120.0 {
          lastTime = pts
          let duration = CMSampleBufferGetDuration(sample).seconds
          hold.recordSample(pts: pts, duration: duration.isFinite ? duration : nil)
          // A sample that cannot be wrapped leaves no picture (the caller
          // redraws the frame on the CPU) rather than the previous one.
          current = CMSampleBufferGetImageBuffer(sample).flatMap { makeTexture(from: $0) }
        } else {
          pending = sample
          break
        }
      }
    }
    if let missing = hold.loss(at: target) {
      loss = missing
      return nil
    }
    return current
  }

  func tearDown() {
    reader?.cancelReading()
    reader = nil; output = nil; pending = nil; current = nil
  }

  private func recreate(at seconds: Double) {
    reader?.cancelReading()
    reader = nil; output = nil; pending = nil; lastTime = -1; current = nil
    hold = ExportSampleHold()
    let asset = AVURLAsset(url: url)
    guard let track = Self.loadFirstVideoTrack(asset),
          let newReader = try? AVAssetReader(asset: asset) else { return }
    let settings: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:]
    ]
    // Upright frames whatever the track's transform: orientation is applied once, here.
    let newOutput = PreviewOrientation.makeReaderOutput(track: track, settings: settings)
    newOutput.alwaysCopiesSampleData = false
    guard newReader.canAdd(newOutput) else { return }
    newReader.add(newOutput)
    if seconds > 0.05 {
      newReader.timeRange = CMTimeRange(
        start: CMTime(seconds: seconds, preferredTimescale: 600),
        duration: .positiveInfinity
      )
    }
    guard newReader.startReading() else { return }
    reader = newReader
    output = newOutput
  }

  private func makeTexture(from pixelBuffer: CVPixelBuffer) -> DecodedMetalFrame? {
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    guard width > 0, height > 0 else { return nil }
    var cvTexture: CVMetalTexture?
    let status = CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, textureCache, pixelBuffer, nil,
      .bgra8Unorm, width, height, 0, &cvTexture
    )
    guard status == kCVReturnSuccess, let cvTexture,
          let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
    return DecodedMetalFrame(texture: texture, retainedTexture: cvTexture)
  }

  private static func loadFirstVideoTrack(_ asset: AVURLAsset) -> AVAssetTrack? {
    let semaphore = DispatchSemaphore(value: 0)
    var result: AVAssetTrack?
    Task.detached(priority: .userInitiated) {
      result = try? await asset.loadTracks(withMediaType: .video).first
      semaphore.signal()
    }
    semaphore.wait()
    return result
  }
}

/// GPU export compositor: decodes each camera to a zero-copy Metal texture and
/// composites the grid into the output pixel buffer with a single Metal render
/// pass — replacing the CoreGraphics per-frame CPU composite. Decode (hardware
/// VideoToolbox), composite (GPU), and encode (hardware HEVC) are all off the
/// CPU; only the small HUD text overlay stays on CoreGraphics.
nonisolated private final class MetalExportCompositor: @unchecked Sendable {
  static var decodeModeDescription: String {
    "serial"
  }

  let device: MTLDevice
  private let commandQueue: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let sampler: MTLSamplerState
  private let vertexBuffer: MTLBuffer
  private let textureCache: CVMetalTextureCache
  private let decodeActivity = DecodeActivity()
  /// Most cameras read at the same time so far.
  var peakConcurrentDecodes: Int { decodeActivity.peak }
  private var decoders: [URL: SequentialMetalDecoder] = [:]
  private var activeDecoderURLs = Set<URL>()
  private var compositeCount = 0

  init?() {
    guard let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue(),
          let library = MetalShaderLibrary.load(device: device),
          let vertexFunc = library.makeFunction(name: "vertex_main"),
          let fragFunc = library.makeFunction(name: "fragment_main") else { return nil }

    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = vertexFunc
    descriptor.fragmentFunction = fragFunc
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }

    let samplerDesc = MTLSamplerDescriptor()
    samplerDesc.minFilter = .linear
    samplerDesc.magFilter = .linear
    samplerDesc.sAddressMode = .clampToEdge
    samplerDesc.tAddressMode = .clampToEdge
    guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else { return nil }

    // Same fullscreen quad + texcoords as the on-screen renderer, so the
    // offscreen orientation matches the preview.
    let quad: [Float] = [
      -1, -1, 0, 1,
       1, -1, 1, 1,
      -1,  1, 0, 0,
       1, -1, 1, 1,
       1,  1, 1, 0,
      -1,  1, 0, 0
    ]
    guard let vertexBuffer = device.makeBuffer(bytes: quad, length: quad.count * MemoryLayout<Float>.size, options: []) else { return nil }

    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }

    self.device = device
    self.commandQueue = queue
    self.pipeline = pipeline
    self.sampler = sampler
    self.vertexBuffer = vertexBuffer
    self.textureCache = cache
  }

  /// Composites the requested cameras into `outputBuffer`. Returns nil if the
  /// buffer can't be wrapped, in which case the caller uses the CPU path.
  /// Cameras with no valid picture (unreadable, ended, failed) are left as
  /// black cells and reported through `onSourceBlack`; any other missing frame
  /// returns nil so the CPU path can try.
  func composite(
    requests: [FrameImageRequest],
    canvasSize: CGSize,
    into outputBuffer: CVPixelBuffer,
    injectFailure: Bool = false,
    onSourceBlack: (FrameImageRequest, ExportSourceLoss) -> Void = { _, _ in }
  ) -> PendingMetalComposite? {
    let width = CVPixelBufferGetWidth(outputBuffer)
    let height = CVPixelBufferGetHeight(outputBuffer)
    var cvTarget: CVMetalTexture?
    guard CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, textureCache, outputBuffer, nil, .bgra8Unorm, width, height, 0, &cvTarget
    ) == kCVReturnSuccess, let cvTarget, let target = CVMetalTextureGetTexture(cvTarget) else {
      return nil
    }

    let active = Set(requests.map(\.url))
    let decoderSetChanged = active != activeDecoderURLs
    activeDecoderURLs = active
    for url in decoders.keys where !active.contains(url) {
      decoders.removeValue(forKey: url)?.tearDown()
    }

    let decoderRequests: [(decoder: SequentialMetalDecoder, request: FrameImageRequest)] = requests.map { request in
      let decoder = decoders[request.url] ?? {
        let d = SequentialMetalDecoder(url: request.url, textureCache: textureCache, activity: decodeActivity)
        decoders[request.url] = d
        return d
      }()
      return (decoder, request)
    }

    var draws: [(index: Int, frame: DecodedMetalFrame, viewport: MTLViewport)] = []
    draws.reserveCapacity(decoderRequests.count)

    func makeDraw(index: Int, item: (decoder: SequentialMetalDecoder, request: FrameImageRequest)) -> (index: Int, frame: DecodedMetalFrame, viewport: MTLViewport)? {
      guard let frame = item.decoder.frame(at: item.request.seconds) else { return nil }
      return (
        index: index,
        frame: frame,
        viewport: aspectFitViewport(
          cell: item.request.rect,
          textureWidth: frame.texture.width,
          textureHeight: frame.texture.height
        )
      )
    }

    // A grid frame is complete only when every requested camera has a frame.
    // Serial reads keep VideoToolbox resource use deterministic on macOS and
    // iOS; a failed GPU read falls back to the CPU compositor below instead
    // of silently leaving that camera's cell black.
    for (index, item) in decoderRequests.enumerated() {
      guard let draw = makeDraw(index: index, item: item) else {
        // A camera with no valid picture (unreadable, ended or failed) is a
        // black cell on the CPU path too, so sending the whole grid there every
        // frame would only double the decoders. Keep the grid on the GPU and
        // say which source lost coverage; never hold its last picture.
        if let loss = item.decoder.loss {
          if loss != .notStarted { onSourceBlack(item.request, loss) }
          continue
        }
        return nil
      }
      draws.append(draw)
    }

    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    pass.colorAttachments[0].storeAction = .store
    guard let commandBuffer = commandQueue.makeCommandBuffer(),
          let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
      return nil
    }
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
    encoder.setFragmentSamplerState(sampler, index: 0)
    for draw in draws {
      encoder.setViewport(draw.viewport)
      encoder.setFragmentTexture(draw.frame.texture, index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }
    encoder.endEncoding()
    commandBuffer.commit()
    compositeCount += 1
    if decoderSetChanged || compositeCount.isMultiple(of: 120) {
      CVMetalTextureCacheFlush(textureCache, 0)
    }
    return PendingMetalComposite(
      commandBuffer: commandBuffer,
      retainedTextures: draws.map { $0.frame.retainedTexture },
      retainedTarget: cvTarget,
      injectedFailure: injectFailure
    )
  }

  /// Aspect-fit a source texture into a canvas cell, returning the Metal
  /// viewport (top-left origin, matching the canvas cell coordinates).
  private func aspectFitViewport(cell: CGRect, textureWidth: Int, textureHeight: Int) -> MTLViewport {
    let fitted = CameraFitting.aspectFit(cell: cell, textureWidth: textureWidth, textureHeight: textureHeight)
    return MTLViewport(
      originX: Double(fitted.minX), originY: Double(fitted.minY),
      width: Double(fitted.width), height: Double(fitted.height), znear: 0, zfar: 1
    )
  }
}

/// Memory limits for one export. A 5760x2160 BGRA canvas is ~47.5 MiB, so each
/// pooled buffer is expensive: keep few resident and cap the total.
nonisolated enum ExportMemoryPolicy {
  /// Buffers the pool keeps allocated. One being composed, one pending on the
  /// GPU and one in the writer is enough to keep the pipeline moving.
  static let poolMinimumBuffers = 3
  /// Hard cap on buffers in flight (pending + encoder backlog). Allocation waits
  /// for a buffer to come back instead of growing past this.
  static let poolAllocationThreshold = 12
}

/// How long the render has waited for a frame buffer. Only time spent polling
/// counts: a computer that slept or an app that was suspended during one pause
/// adds at most `longestPause`, so it cannot use up the limit.
nonisolated struct FrameBufferWait: Equatable {
  static let limit: TimeInterval = 60
  static let longestPause: TimeInterval = 1

  private(set) var waited: TimeInterval = 0

  var isExhausted: Bool { waited >= Self.limit }

  mutating func record(_ pause: TimeInterval) {
    waited += min(max(0, pause), Self.longestPause)
  }
}

/// Counters for one export, used for the log and for tests.
/// A camera clip that stopped covering the export before it should have (#13).
nonisolated struct ExportSourceLossRecord: Equatable {
  let camera: Camera
  let setTimestamp: String
  let loss: ExportSourceLoss
  /// End of the clip's expected coverage, in seconds from the clip set's start.
  let expectedEnd: Double

  var message: String {
    switch loss {
    case .unreadable:
      return "\(camera.displayName) camera in clip \(setTimestamp) could not be read; its tile was left black."
    case .ended(let at):
      return String(format: "%@ camera in clip %@ ended at %.1fs of %.1fs; its tile was left black for the rest.", camera.displayName, setTimestamp, at, expectedEnd)
    case .failed(let at):
      return String(format: "%@ camera in clip %@ stopped decoding after %.1fs of %.1fs (damaged or truncated media); its tile was left black for the rest.", camera.displayName, setTimestamp, at, expectedEnd)
    case .notStarted:
      return "\(camera.displayName) camera in clip \(setTimestamp) had no picture at the start of its tile."
    }
  }
}

nonisolated struct ExportRenderStats: Equatable {
  var metalFrames = 0
  var cpuFrames = 0
  /// Frames that went to the CPU because Metal decoding or texture wrapping failed.
  var decodeFallbackFrames = 0
  /// Frames whose GPU command buffer finished in error and were redrawn on the CPU.
  var gpuFailureFrames = 0
  var unreadableSources = Set<URL>()
  /// Cameras whose clip ended early or failed mid-read (first occurrence per clip).
  var sourceLosses: [URL: ExportSourceLossRecord] = [:]
  var writerWaits = 0
  var writerWaitSeconds: Double = 0
  /// Most full-size decoded images held at once by the CPU path.
  var peakRetainedImages = 0
  var peakCachedTelemetrySources = 0
  /// A telemetry message version newer than this app knows (the first one met).
  var unknownTelemetryVersion: UInt32?
  var poolWaits = 0
  /// Most cameras the GPU path read at the same time.
  var peakConcurrentDecodes = 0

  var summary: String {
    "perf fallback metal_frames=\(metalFrames) cpu_frames=\(cpuFrames) decode_fallback_frames=\(decodeFallbackFrames) gpu_failure_frames=\(gpuFailureFrames) unreadable_sources=\(unreadableSources.count) lost_sources=\(sourceLosses.count) writer_waits=\(writerWaits) writer_wait_ms=\(String(format: "%.1f", writerWaitSeconds * 1000)) pool_waits=\(poolWaits) peak_retained_images=\(peakRetainedImages)\n"
  }
}

/// Test seam: forces the failure paths that real hardware rarely takes.
nonisolated struct ExportFaultInjection {
  /// Frame indexes (in composition order) whose GPU command buffer reports an error.
  var failGPUFrames = Set<Int>()
  /// Compose every frame on the CPU, as when no Metal device exists.
  var forceCPUComposite = false
  /// Make the CPU redraw after a GPU failure fail too.
  var failCPUFallback = false
  /// Once this many frames are appended the writer reports not-ready until the
  /// export is cancelled, as a stalled disk would.
  var writerNotReadyAfterFrames: Int?
  /// The frame buffer pool never returns a buffer, so the render waits for one.
  var withholdPoolBuffers = false
  /// Called each time the render starts waiting on the pool (once per buffer).
  var onPoolWait: (() -> Void)?
}

nonisolated private final class TimelineFrameComposer: @unchecked Sendable {
  let layout: TimelineFrameLayout
  let enabledCameras: Set<Camera>
  let overlayOptions: ExportOverlayOptions
  /// Zone of the burned-in clock: the footage's index-time zone.
  let timeZone: TimeZone
  private var exportDecoders: [URL: SequentialExportDecoder] = [:]
  private var lastImages: [URL: CGImage] = [:]
  var stats = ExportRenderStats()
  var faults = ExportFaultInjection()
  private var composedFrames = 0
  // GPU compositor — composites the camera grid on the GPU. nil when no Metal
  // device is available, in which case the CoreGraphics CPU path is used.
  private let metalCompositor: MetalExportCompositor?
  private var telemetryCache: [URL: TelemetryTimeline] = [:]
  private var telemetryFailures = Set<URL>()
  private var routeCache: [URL: [TelemetryRoutePoint]] = [:]
  /// Fonts and laid-out rows kept across frames of one export.
  private let telemetryPanel = TelemetryPanelRenderer()
  private let pixelBufferPool: CVPixelBufferPool?
  /// Notes every clip the render asks a frame from (for the evidence manifest).
  private let usage: EvidenceSourceUsage?

  init(
    layout: TimelineFrameLayout,
    enabledCameras: Set<Camera>,
    overlayOptions: ExportOverlayOptions = ExportOverlayOptions(),
    timeZone: TimeZone = .current,
    usage: EvidenceSourceUsage? = nil
  ) {
    self.usage = usage
    self.timeZone = timeZone
    self.layout = layout
    self.enabledCameras = enabledCameras
    self.overlayOptions = overlayOptions
    self.metalCompositor = MetalExportCompositor()
    let width = Int(layout.canvasSize.width.rounded(.up))
    let height = Int(layout.canvasSize.height.rounded(.up))
    let poolAttributes: [String: Any] = [
      kCVPixelBufferPoolMinimumBufferCountKey as String: ExportMemoryPolicy.poolMinimumBuffers
    ]
    let pixelAttributes: [String: Any] = [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height
    ]
    var pool: CVPixelBufferPool?
    CVPixelBufferPoolCreate(
      kCFAllocatorDefault,
      poolAttributes as CFDictionary,
      pixelAttributes as CFDictionary,
      &pool
    )
    pixelBufferPool = pool
  }

  var pipelineDescription: String {
    if metalCompositor != nil {
      return "composite=metal decode=\(MetalExportCompositor.decodeModeDescription)"
    }
    return "composite=coregraphics decode=cpu"
  }

  func makeFrameBuffer(at localSeconds: Double, set: ClipSet?, cameraOverride: Camera? = nil) throws -> CVPixelBuffer {
    let pending = try makePendingFrameBuffer(
      at: localSeconds,
      set: set,
      cameraOverride: cameraOverride,
      presentationTime: .zero
    )
    try pending.complete()
    return pending.buffer
  }

  func makePendingFrameBuffer(
    at localSeconds: Double,
    set: ClipSet?,
    cameraOverride: Camera? = nil,
    presentationTime: CMTime,
    shouldCancel: () -> Bool = { false }
  ) throws -> PendingFrameBuffer {
    let width = Int(layout.canvasSize.width.rounded(.up))
    let height = Int(layout.canvasSize.height.rounded(.up))
    let attributes: [String: Any] = [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
    ]
    var buffer: CVPixelBuffer?
    var status: CVReturn
    if let pixelBufferPool {
      // Bounded pool: when the cap is reached the writer still holds buffers,
      // so wait for one to come back rather than growing without limit.
      let auxiliary = [
        kCVPixelBufferPoolAllocationThresholdKey as String: ExportMemoryPolicy.poolAllocationThreshold
      ] as CFDictionary
      var wait = FrameBufferWait()
      var announcedWait = false
      repeat {
        if faults.withholdPoolBuffers {
          status = kCVReturnWouldExceedAllocationThreshold
        } else {
          status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pixelBufferPool, auxiliary, &buffer)
        }
        if status != kCVReturnWouldExceedAllocationThreshold { break }
        if shouldCancel() { throw NativeMovieWriter.Cancelled() }
        // Checked after asking the pool, so it is always asked once more after
        // the last pause.
        if wait.isExhausted {
          throw NSError(domain: "Tescam", code: 1, userInfo: [NSLocalizedDescriptionKey: "The video encoder stopped responding and released no frame buffer."])
        }
        if !announcedWait { announcedWait = true; faults.onPoolWait?() }
        stats.poolWaits += 1
        let pauseStarted = ProcessInfo.processInfo.systemUptime
        Thread.sleep(forTimeInterval: 0.002)
        wait.record(ProcessInfo.processInfo.systemUptime - pauseStarted)
      } while true
    } else {
      status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
    }
    guard status == kCVReturnSuccess, let buffer else {
      throw NSError(domain: "Tescam", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate frame buffer."])
    }

    let (imageRequests, drawFocusCamera, focusRect) = frameImageRequests(
      set: set, localSeconds: localSeconds, cameraOverride: cameraOverride
    )

    // GPU path: composite the camera grid with Metal (no CPU pixel work), then
    // draw only the overlay (small HUD/timestamp text) with CoreGraphics.
    let metalRequests: [FrameImageRequest]
    if drawFocusCamera == nil {
      metalRequests = imageRequests.map { request in
        FrameImageRequest(
          camera: request.camera,
          url: request.url,
          seconds: request.seconds,
          rect: layout.metalBoundsByCamera[request.camera] ?? request.rect
        )
      }
    } else {
      metalRequests = imageRequests
    }

    let frameNumber = composedFrames
    composedFrames += 1

    if !faults.forceCPUComposite, let metalCompositor {
      defer { stats.peakConcurrentDecodes = metalCompositor.peakConcurrentDecodes }
      if let composite = metalCompositor.composite(
        requests: metalRequests,
        canvasSize: layout.canvasSize,
        into: buffer,
        injectFailure: faults.failGPUFrames.contains(frameNumber),
        onSourceBlack: { [weak self] request, loss in self?.recordSourceLoss(request, loss, set: set) }
      ) {
        return PendingFrameBuffer(
          buffer: buffer,
          presentationTime: presentationTime,
          complete: { [weak self] in
            let failure = composite.complete()
            guard let self else {
              if let failure { throw NSError(domain: "Tescam", code: 8, userInfo: [NSLocalizedDescriptionKey: "GPU composite failed: \(failure)"]) }
              return
            }
            if let failure {
              // Never publish a frame the GPU did not finish. Redraw it whole on
              // the CPU, or fail the export if that cannot be done either.
              self.stats.gpuFailureFrames += 1
              guard !self.faults.failCPUFallback else {
                throw NSError(domain: "Tescam", code: 8, userInfo: [NSLocalizedDescriptionKey: "GPU composite failed (\(failure)) and the CPU fallback was unavailable."])
              }
              try self.renderOnCPU(
                buffer: buffer, width: width, height: height, imageRequests: imageRequests,
                set: set, localSeconds: localSeconds, drawFocusCamera: drawFocusCamera, focusRect: focusRect
              )
              return
            }
            self.stats.metalFrames += 1
            if set != nil, self.overlayOptions.privacyMask || self.overlayOptions.needsTelemetry {
              self.withCGContext(for: buffer, width: width, height: height) { context in
                self.drawOverlays(
                  in: context,
                  set: set,
                  localSeconds: localSeconds,
                  drawFocusCamera: drawFocusCamera,
                  focusRect: focusRect
                )
              }
            }
          },
          drain: { composite.drain() }
        )
      }
      stats.decodeFallbackFrames += 1
    }

    // CPU path: CoreGraphics composite + overlay.
    try renderOnCPU(
      buffer: buffer, width: width, height: height, imageRequests: imageRequests,
      set: set, localSeconds: localSeconds, drawFocusCamera: drawFocusCamera, focusRect: focusRect
    )
    return PendingFrameBuffer(buffer: buffer, presentationTime: presentationTime, complete: {})
  }

  /// Notes a camera clip that has no valid picture for the current frame. Clips
  /// that merely finish within a normal tolerance of their indexed length are
  /// not reported.
  fileprivate func recordSourceLoss(_ request: FrameImageRequest, _ loss: ExportSourceLoss, set: ClipSet?) {
    let expectedEnd = set.map { $0.duration(for: request.camera) ?? $0.duration } ?? 0
    if loss == .unreadable {
      stats.unreadableSources.insert(request.url)
    } else if case .ended(let at) = loss, at >= expectedEnd - 0.001 {
      return
    }
    guard stats.sourceLosses[request.url] == nil else { return }
    stats.sourceLosses[request.url] = ExportSourceLossRecord(
      camera: request.camera,
      setTimestamp: set?.timestamp ?? "?",
      loss: loss,
      expectedEnd: expectedEnd
    )
  }

  private func renderOnCPU(
    buffer: CVPixelBuffer, width: Int, height: Int, imageRequests: [FrameImageRequest],
    set: ClipSet?, localSeconds: Double, drawFocusCamera: Camera?, focusRect: CGRect
  ) throws {
    stats.cpuFrames += 1
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
      throw NSError(domain: "Tescam", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to access frame buffer."])
    }
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
      throw NSError(domain: "Tescam", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create color space."])
    }
    guard let context = CGContext(
      data: baseAddress,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
      throw NSError(domain: "Tescam", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create drawing context."])
    }

    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(origin: .zero, size: layout.canvasSize))

    guard set != nil else { return }

    let images = images(for: imageRequests, set: set)
    for request in imageRequests {
      guard let image = images[request.camera] else { continue }
      let fitted = AVMakeRect(aspectRatio: CGSize(width: image.width, height: image.height), insideRect: request.rect)
      context.draw(image, in: fitted)
    }
    drawOverlays(in: context, set: set, localSeconds: localSeconds, drawFocusCamera: drawFocusCamera, focusRect: focusRect)
  }

  /// The per-camera frame requests for `set` at `localSeconds`, plus the focus
  /// camera and full-canvas rect used by the overlay. Cameras whose clip has
  /// ended by `localSeconds` are dropped (rendered black).
  private func frameImageRequests(
    set: ClipSet?, localSeconds: Double, cameraOverride: Camera?
  ) -> (requests: [FrameImageRequest], focusCamera: Camera?, focusRect: CGRect) {
    let focusRect = CGRect(origin: .zero, size: layout.canvasSize)
    guard let set else { return ([], nil, focusRect) }
    let result = plannedFrameImageRequests(set: set, localSeconds: localSeconds, cameraOverride: cameraOverride, focusRect: focusRect)
    for request in result.requests {
      usage?.record(url: request.url, camera: request.camera, clipStart: set.date)
    }
    return result
  }

  private func plannedFrameImageRequests(
    set: ClipSet, localSeconds: Double, cameraOverride: Camera?, focusRect: CGRect
  ) -> (requests: [FrameImageRequest], focusCamera: Camera?, focusRect: CGRect) {
    let drawFocusCamera = cameraOverride.flatMap { camera in
      enabledCameras.contains(camera) && set.file(for: camera) != nil ? camera : nil
    }
    if let camera = drawFocusCamera, let url = set.file(for: camera) {
      if let duration = set.duration(for: camera), localSeconds >= duration + ExportSampleHold.normalEndGrace {
        return ([], drawFocusCamera, focusRect)
      }
      return ([FrameImageRequest(camera: camera, url: url, seconds: localSeconds, rect: focusRect)], drawFocusCamera, focusRect)
    }
    var requests: [FrameImageRequest] = []
    requests.reserveCapacity(layout.cameraOrder.count)
    for camera in layout.cameraOrder {
      guard enabledCameras.contains(camera),
            let rect = layout.boundsByCamera[camera],
            let url = set.file(for: camera) else { continue }
      if let duration = set.duration(for: camera), localSeconds >= duration + ExportSampleHold.normalEndGrace { continue }
      requests.append(FrameImageRequest(camera: camera, url: url, seconds: localSeconds, rect: rect))
    }
    return (requests, nil, focusRect)
  }

  private func drawOverlays(in context: CGContext, set: ClipSet?, localSeconds: Double, drawFocusCamera: Camera?, focusRect: CGRect) {
    guard let set else { return }
    if overlayOptions.privacyMask {
      ExportOverlayDrawing.drawPrivacyMask(
        context: context,
        canvasSize: layout.canvasSize,
        tileRects: drawFocusCamera == nil ? layout.boundsByCamera.values.map { $0 } : [focusRect]
      )
    }
    if overlayOptions.needsTelemetry {
      // The same source choice as the preview and the evidence files.
      let choice = TelemetrySource.choose(for: set)
      _ = usage?.recordOverlaySource(for: set)
      let timeline = choice.flatMap { telemetryTimeline(for: $0.url) }
      let reading = TelemetryReading.resolve(timeline: timeline, source: choice, localSeconds: localSeconds)
      let route = choice.flatMap { routePoints(for: $0.url, timeline: timeline) } ?? []
      ExportOverlayDrawing.drawTelemetryOverlay(
        options: overlayOptions,
        reading: reading,
        route: route,
        timestamp: set.date.addingTimeInterval(max(0, localSeconds)),
        timeZone: timeZone,
        localSeconds: localSeconds,
        context: context,
        canvasSize: layout.canvasSize,
        panelRenderer: telemetryPanel
      )
    }
  }

  /// Runs `body` with a CoreGraphics context bound to `buffer` (locked for the
  /// duration), for drawing the overlay on top of the GPU-composited frame.
  private func withCGContext(for buffer: CVPixelBuffer, width: Int, height: Int, _ body: (CGContext) -> Void) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(buffer),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
            data: baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ) else { return }
    body(context)
  }

  private func telemetryTimeline(for url: URL) -> TelemetryTimeline? {
    if let cached = telemetryCache[url] {
      return cached
    }
    if telemetryFailures.contains(url) {
      return nil
    }
    do {
      let timeline = try TelemetryParser.parseTimeline(url: url)
      // Export time only moves forward through clips, so earlier timelines and
      // routes are dead weight; keep just the source being drawn.
      telemetryCache = [url: timeline]
      routeCache = routeCache.filter { $0.key == url }
      if stats.unknownTelemetryVersion == nil { stats.unknownTelemetryVersion = timeline.unknownVersion }
      stats.peakCachedTelemetrySources = max(stats.peakCachedTelemetrySources, telemetryCache.count)
      return timeline
    } catch {
      telemetryFailures.insert(url)
      return nil
    }
  }

  private func routePoints(for url: URL, timeline: TelemetryTimeline?) -> [TelemetryRoutePoint] {
    if let cached = routeCache[url] {
      return cached
    }
    guard let timeline else {
      routeCache = [url: []]
      return []
    }
    let points = ExportOverlayDrawing.routePoints(from: timeline)
    routeCache = [url: points]
    return points
  }

  private func images(for requests: [FrameImageRequest], set: ClipSet?) -> [Camera: CGImage] {
    guard !requests.isEmpty else { return [:] }

    // Release decoders for clips the render has advanced past.
    let activeURLs = Set(requests.map(\.url))
    for url in exportDecoders.keys where !activeURLs.contains(url) {
      exportDecoders.removeValue(forKey: url)?.tearDown()
    }
    // The last-good-frame fallback is only useful for clips still being read.
    // Without this every visited clip kept a full image until the export ended.
    for url in lastImages.keys where !activeURLs.contains(url) {
      lastImages.removeValue(forKey: url)
    }

    // Decode each unique clip URL once (cameras in a frame share one time),
    // creating decoders up front so the worker closures never mutate the map.
    var secondsByURL: [URL: Double] = [:]
    var camerasByURL: [URL: [Camera]] = [:]
    for request in requests {
      secondsByURL[request.url] = max(0, request.seconds)
      camerasByURL[request.url, default: []].append(request.camera)
      if exportDecoders[request.url] == nil {
        exportDecoders[request.url] = SequentialExportDecoder(url: request.url)
      }
    }

    let group = DispatchGroup()
    let lock = NSLock()
    var imageByURL: [URL: CGImage] = [:]
    var lossByURL: [URL: ExportSourceLoss] = [:]
    for (url, seconds) in secondsByURL {
      guard let decoder = exportDecoders[url] else { continue }
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        let decoded = decoder.image(at: seconds)
        lock.lock()
        if let decoded {
          imageByURL[url] = decoded
          self.lastImages[url] = decoded
        } else {
          // No valid picture: the cell stays black. The previous frame is
          // never carried over a decode miss or past the end of the clip.
          self.lastImages.removeValue(forKey: url)
          if let loss = decoder.loss { lossByURL[url] = loss }
        }
        lock.unlock()
        group.leave()
      }
    }
    group.wait()
    stats.peakRetainedImages = max(stats.peakRetainedImages, lastImages.count)
    for request in requests {
      if let loss = lossByURL[request.url] {
        if loss != .notStarted { recordSourceLoss(request, loss, set: set) }
      }
    }

    var results: [Camera: CGImage] = [:]
    for (url, cameras) in camerasByURL {
      guard let image = imageByURL[url] else { continue }
      for camera in cameras { results[camera] = image }
    }
    return results
  }
}

nonisolated private enum ExportOverlayDrawing {
  /// The burned-in clock is the footage's own (index-time) zone, not the
  /// device's current one, so it matches the evidence files after a zone change.
  static func timestampText(_ date: Date, timeZone: TimeZone) -> String {
    let day = TelemetryClock.formatter("yyyy-MM-dd", timeZone: timeZone).string(from: date)
    let time = TelemetryClock.formatter("HH:mm:ss", timeZone: timeZone).string(from: date)
    return "\(day)  \(time)"
  }

  static func drawTelemetryOverlay(
    options: ExportOverlayOptions,
    reading: TelemetryReading,
    route: [TelemetryRoutePoint],
    timestamp: Date,
    timeZone: TimeZone,
    localSeconds: Double,
    context: CGContext,
    canvasSize: CGSize,
    panelRenderer: TelemetryPanelRenderer
  ) {
    if options.routeMap, !route.isEmpty {
      drawRouteMap(route: route, currentSeconds: localSeconds, context: context, canvasSize: canvasSize)
    }

    guard options.telemetryHUD else { return }

    let rows = TelemetryPanelRow.rows(
      reading: reading,
      timestampText: Self.timestampText(timestamp, timeZone: timeZone),
      mode: options.telemetryHUDMode,
      speedUnit: options.speedUnit
    )
    panelRenderer.draw(rows: rows, canvas: canvasSize, in: context)
  }

  static func drawPrivacyMask(context: CGContext, canvasSize: CGSize, tileRects: [CGRect]) {
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.76))
    let topBand = CGRect(x: 0, y: canvasSize.height - 96, width: canvasSize.width, height: 96)
    context.fill(topBand)
    for rect in tileRects {
      let bandHeight = max(54, rect.height * 0.16)
      context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: bandHeight))
    }
  }

  static func routePoints(from timeline: TelemetryTimeline) -> [TelemetryRoutePoint] {
    CameraFitting.routePoints(from: timeline)
  }

  private static func drawRouteMap(
    route: [TelemetryRoutePoint],
    currentSeconds: Double,
    context: CGContext,
    canvasSize: CGSize
  ) {
    let displayRoute = TelemetryRouteReplay.displaySamples(from: route, maxPoints: 900)
    let side = min(310, min(canvasSize.width, canvasSize.height) * 0.28)
    let panel = CGRect(x: canvasSize.width - side - 26, y: 26, width: side, height: side)
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.58))
    context.fill(panel)
    context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    context.stroke(panel, width: 1)

    let points = displayRoute.map(\.coordinate)
    let latitudes = points.map(\.latitude)
    let longitudes = points.map(\.longitude)
    guard let minLat = latitudes.min(),
          let maxLat = latitudes.max(),
          let minLon = longitudes.min(),
          let maxLon = longitudes.max() else { return }

    let latSpan = max(0.00001, maxLat - minLat)
    let lonSpan = max(0.00001, maxLon - minLon)
    let inset: CGFloat = 22
    let drawRect = panel.insetBy(dx: inset, dy: inset)
    func point(for coordinate: TelemetryCoordinate) -> CGPoint {
      let x = drawRect.minX + CGFloat((coordinate.longitude - minLon) / lonSpan) * drawRect.width
      let y = drawRect.minY + CGFloat((coordinate.latitude - minLat) / latSpan) * drawRect.height
      return CGPoint(x: x, y: y)
    }

    let path = CGMutablePath()
    for (index, item) in displayRoute.enumerated() {
      let p = point(for: item.coordinate)
      if index == 0 {
        path.move(to: p)
      } else {
        path.addLine(to: p)
      }
    }
    context.setStrokeColor(CGColor(red: 0.22, green: 0.58, blue: 1, alpha: 0.95))
    context.setLineWidth(max(3, CGFloat(TelemetryRouteStyle.lineWidth(latitudeDelta: latSpan, longitudeDelta: lonSpan))))
    context.addPath(path)
    context.strokePath()

    let current = TelemetryRouteReplay(route: route).frame(at: currentSeconds)
    let p = point(for: current.coordinate)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    context.fillEllipse(in: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12))
  }

  static func drawText(
    _ text: String,
    in rect: CGRect,
    context: CGContext,
    canvasHeight: CGFloat,
    size: CGFloat,
    color: CGColor
  ) {
    // Export rendering runs on a background queue. CoreText is safe there;
    // AppKit attributed-string drawing can crash while resolving font attributes.
    // The pixel-buffer context is already y-up, so no coordinate flip is needed.
    context.saveGState()
    context.textMatrix = .identity
    let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
    let attributed = NSAttributedString(
      string: text,
      attributes: [
        .font: font,
        .foregroundColor: color
      ]
    )
    let framesetter = CTFramesetterCreateWithAttributedString(attributed)
    let path = CGPath(rect: rect, transform: nil)
    let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), path, nil)
    CTFrameDraw(frame, context)
    context.restoreGState()
  }
}

nonisolated private enum PassthroughMovieMuxer {
  struct Cancelled: Error {}

  private struct SourceTrack {
    let track: AVAssetTrack
    let preferredTransform: CGAffineTransform
  }

  static func export(
    plan: ExportPlan,
    outputURL: URL,
    usage: EvidenceSourceUsage,
    shouldCancel: @escaping () -> Bool,
    progress: @escaping (Double) -> Void
  ) throws {
    let completionState = Mutex((didFinish: false, result: Optional<Result<Void, Error>>.none))
    let exportTask = Task.detached(priority: .userInitiated) {
      do {
        try await exportAsync(plan: plan, outputURL: outputURL, usage: usage, shouldCancel: shouldCancel, progress: progress)
        completionState.withLock {
          $0.result = .success(())
          $0.didFinish = true
        }
      } catch {
        completionState.withLock {
          $0.result = .failure(error)
          $0.didFinish = true
        }
      }
    }

    defer {
      exportTask.cancel()
    }

    while true {
      let finished = completionState.withLock { $0.didFinish }
      if finished {
        break
      }
      if shouldCancel() {
        exportTask.cancel()
      }
      progress(0.65)
      Thread.sleep(forTimeInterval: 0.05)
    }

    let result = completionState.withLock { $0.result }

    switch result {
    case .success:
      progress(1)
    case .failure(let error):
      if (error as NSError).code == NSUserCancelledError || shouldCancel() {
        throw Cancelled()
      }
      throw error
    case nil:
      throw NSError(domain: "Tescam", code: 16, userInfo: [NSLocalizedDescriptionKey: "Passthrough export did not complete."])
    }
  }

  private static func exportAsync(
    plan: ExportPlan,
    outputURL: URL,
    usage: EvidenceSourceUsage,
    shouldCancel: @escaping () -> Bool,
    progress: @escaping (Double) -> Void
  ) async throws {
    let composition = AVMutableComposition()
    var tracksByCamera: [Camera: AVMutableCompositionTrack] = [:]
    let orderedCameras = Camera.mixedOrder.filter { plan.enabledCameras.contains($0) }
    var renderCursor = CMTime.zero
    var insertedSegmentCount = 0

    let resolved = plan.resolvedIntervals
    for (index, item) in resolved.enumerated() {
      if shouldCancel() {
        throw Cancelled()
      }

      let set = item.set
      let segmentDurationSeconds = item.duration
      let sourceStartSeconds = item.localStart
      for camera in orderedCameras {
        guard let url = set.file(for: camera) else { continue }
        let cameraDuration = set.duration(for: camera) ?? set.duration
        let availableDuration = max(0, cameraDuration - sourceStartSeconds)
        let durationSeconds = min(segmentDurationSeconds, availableDuration)
        guard durationSeconds > 0 else { continue }

        let asset = AVURLAsset(url: url)
        guard let source = await loadFirstVideoTrack(from: asset) else { continue }
        let compositionTrack: AVMutableCompositionTrack
        if let existing = tracksByCamera[camera] {
          compositionTrack = existing
        } else {
          guard let created = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
          ) else {
            throw NSError(domain: "Tescam", code: 12, userInfo: [NSLocalizedDescriptionKey: "Failed to create passthrough video track."])
          }
          created.preferredTransform = source.preferredTransform
          tracksByCamera[camera] = created
          compositionTrack = created
        }

        let timeRange = CMTimeRange(
          start: CMTime(seconds: sourceStartSeconds, preferredTimescale: 600),
          duration: CMTime(seconds: durationSeconds, preferredTimescale: 600)
        )
        try compositionTrack.insertTimeRange(timeRange, of: source.track, at: renderCursor)
        usage.record(url: url, camera: camera, clipStart: set.date)
        insertedSegmentCount += 1
      }

      renderCursor = renderCursor + CMTime(seconds: segmentDurationSeconds, preferredTimescale: 600)
      progress(Double(index + 1) / Double(max(1, resolved.count)) * 0.35)
    }

    guard insertedSegmentCount > 0 else {
      throw NSError(domain: "Tescam", code: 13, userInfo: [NSLocalizedDescriptionKey: "No readable source video tracks were available for passthrough export."])
    }

    guard let exportSession = AVAssetExportSession(
      asset: composition,
      presetName: AVAssetExportPresetPassthrough
    ) else {
      throw NSError(domain: "Tescam", code: 14, userInfo: [NSLocalizedDescriptionKey: "Passthrough export is not available for this composition."])
    }

    exportSession.shouldOptimizeForNetworkUse = false

    do {
      try await exportSession.export(to: outputURL, as: .mov)
    } catch {
      if (error as NSError).code == NSUserCancelledError || shouldCancel() {
        throw Cancelled()
      }
      throw error
    }
    if shouldCancel() {
      exportSession.cancelExport()
      throw Cancelled()
    }
    progress(1)
  }

  private static func loadFirstVideoTrack(from asset: AVURLAsset) async -> SourceTrack? {
    do {
      guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
      let transform = try await track.load(.preferredTransform)
      return SourceTrack(track: track, preferredTransform: transform)
    } catch {
      return nil
    }
  }
}

private final class NativeMovieWriter {
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor

  init(outputURL: URL, size: CGSize, preset: ExportPreset, frameRate: Double = 30.0) throws {
    writer = try AVAssetWriter(outputURL: outputURL, fileType: preset.defaultExtension == "mov" ? .mov : .mp4)

    let codec: AVVideoCodecType
    let compression: [String: Any]
    let requiresHardwareEncoder: Bool
    switch preset {
    case .originalTracksMOV:
      throw NSError(domain: "Tescam", code: 17, userInfo: [NSLocalizedDescriptionKey: "Original Tracks MOV uses passthrough export, not the native frame writer."])
    case .editFriendlyProRes:
      codec = .proRes422HQ
      compression = preset.nativeCompressionProperties(for: size, frameRate: frameRate)
      requiresHardwareEncoder = false
    case .maxQualityHEVC, .fastHEVC, .socialShareHEVC, .proxyHEVC:
      codec = .hevc
      compression = preset.nativeCompressionProperties(for: size, frameRate: frameRate)
      requiresHardwareEncoder = true
    case .maxQualityH264:
      codec = .h264
      compression = preset.nativeCompressionProperties(for: size, frameRate: frameRate)
      requiresHardwareEncoder = true
    }

    var settings: [String: Any] = [
      AVVideoCodecKey: codec.rawValue,
      AVVideoWidthKey: Int(size.width.rounded(.up)),
      AVVideoHeightKey: Int(size.height.rounded(.up)),
      // Tag the output as Rec.709 SDR. The composited frames are sRGB-ish BGRA;
      // without explicit color properties the HEVC/ProRes stream is untagged
      // and players guess, producing washed-out or oversaturated playback.
      AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
      ]
    ]
    if !compression.isEmpty {
      settings[AVVideoCompressionPropertiesKey] = compression
    }
    #if os(macOS)
    if requiresHardwareEncoder {
      settings[AVVideoEncoderSpecificationKey] = Self.hardwareEncoderSpecification()
    }
    #endif

    input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false

    adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferWidthKey as String: Int(size.width.rounded(.up)),
        kCVPixelBufferHeightKey as String: Int(size.height.rounded(.up))
      ]
    )

    guard writer.canAdd(input) else {
      throw NSError(domain: "Tescam", code: 5, userInfo: [NSLocalizedDescriptionKey: "Writer cannot accept video input."])
    }
    writer.add(input)
  }

  private static func hardwareEncoderSpecification() -> [String: Any] {
    var specification: [String: Any] = [
      kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
    ]
    #if !targetEnvironment(simulator)
    specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] = true
    #endif
    return specification
  }

  func start() throws {
    guard writer.startWriting() else {
      throw NSError(domain: "Tescam", code: 6, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Failed to start writer."])
    }
    writer.startSession(atSourceTime: .zero)
  }

  struct Cancelled: Error {}

  /// Test seams: report not-ready after this many appends, and say when the
  /// first wait begins.
  var testHoldAfterAppends: Int?
  var onWait: (() -> Void)?
  private var appendedFrames = 0

  private var isReady: Bool {
    if let hold = testHoldAfterAppends, appendedFrames >= hold { return false }
    return input.isReadyForMoreMediaData
  }

  /// Appends one frame, waiting for the encoder to accept it. The wait backs
  /// off from 0.5 ms to 8 ms so a slow destination does not spin a core, and it
  /// stays responsive to `shouldCancel` (a stalled disk must not trap a cancel).
  /// Returns the seconds spent waiting.
  @discardableResult
  func append(buffer: CVPixelBuffer, at time: CMTime, shouldCancel: () -> Bool = { false }) throws -> TimeInterval {
    let waitStarted = ContinuousClock.now
    var waited = false
    var interval = 0.0005
    while !isReady {
      if writer.status == .failed || writer.status == .cancelled {
        throw NSError(domain: "Tescam", code: 7, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Writer stopped before accepting the next frame."])
      }
      if shouldCancel() { throw Cancelled() }
      if !waited { onWait?() }
      waited = true
      Thread.sleep(forTimeInterval: interval)
      interval = min(interval * 2, 0.008)
    }
    let waitSeconds = waited ? ExportRenderMetrics.seconds(waitStarted.duration(to: .now)) : 0
    guard adaptor.append(buffer, withPresentationTime: time) else {
      throw NSError(domain: "Tescam", code: 7, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Failed to append frame."])
    }
    appendedFrames += 1
    return waitSeconds
  }

  func finishWriting() throws {
    input.markAsFinished()
    let group = DispatchGroup()
    group.enter()
    var finishError: Error?
    writer.finishWriting {
      finishError = self.writer.error
      group.leave()
    }
    group.wait()
    if let finishError {
      throw finishError
    }
  }

  /// Tears the writer down on failure, releasing the encoder session and
  /// discarding the incomplete file. Safe to call from any state.
  func cancel() {
    if writer.status == .writing {
      writer.cancelWriting()
    }
  }
}
