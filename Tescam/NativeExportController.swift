import Foundation
import TescamTelemetry
import Darwin
import Combine
import AVFoundation
import CoreVideo
import CoreGraphics
@preconcurrency import Metal
import Synchronization
import VideoToolbox

#if canImport(AppKit)
import AppKit
#endif

#if canImport(UIKit)
import UIKit
#endif

nonisolated struct ExportPlan {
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
  let preset: ExportPreset
  let enabledCameras: Set<Camera>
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
  let evidenceFiles: Bool
  let evidenceTelemetry: Bool
  let evidenceSourceRoots: [URL]
  let evidenceTimeZone: TimeZone
  fileprivate let layout: TimelineFrameLayout
  /// Which cell shows which camera, and which cameras stay black or have no
  /// cell. From the layout the movie is rendered with, so the text beside Export
  /// describes that movie.
  let cameraControls: CameraControlPlan
  /// The longest side the encoder takes. Below the limit of the preset when this
  /// device's encoder takes less.
  let maximumCanvasSide: Int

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
  var useSixCam: Bool { layout.usesSixCells }
  var canvasSize: CGSize { layout.canvasSize }
  /// The canvas before it was scaled down for the encoder; nil when it was not.
  var fullCanvasSize: CGSize? { layout.fullCanvasSize }
  /// Diagnostic size only. Probing missing metadata can open the clips, so
  /// keep it out of normal planning and encoder size retries.
  var tileSize: CGSize {
    TimelineFrameSizeProbe(sets: sets).tileSize(for: layout.tileCameras)
  }
  var cameraOrder: [Camera] { layout.cameraOrder }
  var boundsByCamera: [Camera: CGRect] { layout.boundsByCamera }

  /// `encoderAccepts` says whether this device can encode a picture of a size.
  init(
    request: ExportRequest,
    encoderAccepts: (ExportPreset, CGSize) -> Bool = { VideoEncoderCheck.accepts($0, $1) }
  ) throws {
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

    func makeLayout(maximumSide: Int) throws -> TimelineFrameLayout {
      try TimelineFrameLayout.build(
        sets: request.sets,
        enabledCameras: request.enabledCameras,
        maximumSide: maximumSide
      )
    }
    var maximumSide = request.preset.maximumCanvasSide
    var layout = try makeLayout(maximumSide: maximumSide)
    if !encoderAccepts(request.preset, layout.canvasSize) {
      for side in stride(from: 7680, through: 2048, by: -512) {
        let smaller = try makeLayout(maximumSide: side)
        guard encoderAccepts(request.preset, smaller.canvasSize) else { continue }
        layout = smaller
        maximumSide = side
        break
      }
    }
    let longestSide = max(layout.canvasSize.width, layout.canvasSize.height)
    guard layout.canvasSize.width.isFinite,
          layout.canvasSize.height.isFinite,
          layout.canvasSize.width > 0,
          layout.canvasSize.height > 0,
          longestSide <= CGFloat(request.preset.maximumCanvasSide) else {
      throw ValidationError.invalidCanvas
    }
    let controls = CameraControlPlan.make(
      layout: layout.plan,
      recorded: Set(request.sets.flatMap { $0.files.keys }),
      selected: request.enabledCameras
    )

    self.sets = request.sets
    self.outputURL = request.outputURL
    self.preset = request.preset
    // With no switched-on camera in the grid the controls include every recorded
    // one, so the movie does too.
    let exported = Set(controls.exported)
    self.enabledCameras = request.enabledCameras.isDisjoint(with: exported)
      ? request.enabledCameras.union(exported)
      : request.enabledCameras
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
    self.evidenceFiles = request.evidenceFiles
    self.evidenceTelemetry = request.evidenceTelemetry
    self.evidenceSourceRoots = request.evidenceSourceRoots
    self.evidenceTimeZone = request.evidenceTimeZone
    self.layout = layout
    self.cameraControls = controls
    self.maximumCanvasSide = maximumSide
  }
}

/// Whether this device can encode a picture of a certain size. The sides have a
/// limit of their own, but a device can take less, for H.264 and for H.265, and
/// that follows the area as well as the sides, so the system is asked.
nonisolated enum VideoEncoderCheck {
  private static let system = VideoEncoderAnswers {
    NativeMovieWriter.canEncode($0, width: $1, height: $2)
  }

  static func accepts(_ preset: ExportPreset, _ size: CGSize) -> Bool {
    system.accepts(preset, size)
  }

  static func takes(_ preset: ExportPreset, _ size: CGSize) -> Bool {
    system.takes(preset, size)
  }
}

/// What the encoder has said so far. A plan is made again with every change of the
/// settings, so each codec is asked only once about each size.
nonisolated final class VideoEncoderAnswers: Sendable {
  /// Every device this app runs on encodes a picture of this size with both codecs.
  static let unquestionedSide: CGFloat = 4096
  static let unquestionedArea: CGFloat = 4096 * 2304

  nonisolated private struct State {
    var answers: [String: Bool] = [:]
    /// Asked already; the answer may still come.
    var asked: Set<String> = []
  }

  private let state = Mutex(State())
  private let ask: @Sendable (ExportPreset, Int32, Int32) -> Bool
  private let patience: TimeInterval

  /// `patience` is how long the encoder may take to answer, in seconds.
  init(patience: TimeInterval = 3, ask: @escaping @Sendable (ExportPreset, Int32, Int32) -> Bool) {
    self.patience = patience
    self.ask = ask
  }

  func accepts(_ preset: ExportPreset, _ size: CGSize) -> Bool {
    if max(size.width, size.height) <= Self.unquestionedSide, size.width * size.height <= Self.unquestionedArea { return true }
    // Where not even a small picture is taken, as in a virtual machine without
    // the encoder, the answer says nothing about the size.
    return takes(preset, size) || !takes(preset, CGSize(width: 1280, height: 720))
  }

  func takes(_ preset: ExportPreset, _ size: CGSize) -> Bool {
    let width = Int32(clamping: Int(size.width.rounded(.up)))
    let height = Int32(clamping: Int(size.height.rounded(.up)))
    let key = "\(preset.rawValue) \(width)x\(height)"
    let (known, isNew) = state.withLock { ($0.answers[key], $0.asked.insert(key).inserted) }
    if let known { return known }
    // An encoder whose driver is blocked never answers. The plan must not wait for it
    // for ever, and no answer says nothing about the size. A late answer counts for
    // the next plan, and nobody waits for the same one twice.
    if isNew {
      let answered = DispatchSemaphore(value: 0)
      DispatchQueue.global(qos: .userInitiated).async {
        let answer = self.ask(preset, width, height)
        self.state.withLock { $0.answers[key] = answer }
        answered.signal()
      }
      _ = answered.wait(timeout: .now() + patience)
    }
    return state.withLock { $0.answers[key] } ?? true
  }
}

nonisolated extension ExportPreset {
  /// Hardware encoders refuse a picture wider or taller than this, so a larger
  /// canvas is scaled down to it.
  var maximumCanvasSide: Int { 8192 }
}

nonisolated extension ExportPlan {
  /// When the footage was filmed, written into the movie so that it survives a new
  /// file name. The place is left out.
  var movieMetadata: [AVMetadataItem] {
    let item = AVMutableMetadataItem()
    item.identifier = .commonIdentifierCreationDate
    item.value = EvidenceFormat.iso8601(trimStartDate, fractional: false, timeZone: evidenceTimeZone) as NSString
    item.dataType = kCMMetadataBaseDataType_UTF8 as String
    return [item]
  }

  /// Joins where the movie's clock goes back because recordings overlap.
  var clockRewinds: [ClockRewind] { ClockRewind.all(in: resolvedIntervals) }

  /// Why the movie is smaller than its recordings; nil when it is not.
  func scaledDownText(codecLabel: String) -> String? {
    guard let full = fullCanvasSize else { return nil }
    let side = maximumCanvasSide
    let size = "From \(Int(full.width.rounded())) × \(Int(full.height.rounded())) px, "
    guard side == preset.maximumCanvasSide else {
      let reason = size + "because the \(codecLabel) encoder of this device takes no larger picture."
      // H.265 is only worth advising to someone who has not chosen it already.
      return preset == .maxQualityH264 ? reason + " Choose H.265 for a larger one." : reason
    }
    return size + "because the \(codecLabel) encoder takes at most \(side) px per side."
  }
}

// Prefer a private sibling in the granted folder. A file-only save-panel
// grant may require the system's same-volume replacement directory instead.
nonisolated final class NativeMovieStaging {
  let directory: URL
  let movieURL: URL
  let destination: URL
  private let replacesExistingFile: Bool
  private let exclusiveRename: ExclusiveMove.Rename
  private var movieFinished = false
  private var movieConsumed = false
  private var cleaned = false
  private let note: ExportFolderNote?
  /// Keep the locks until exit so a second copy of the app cannot remove a
  /// folder still owned by the writer.
  private static let abandonedNotes = LockedBox<[ExportFolderNote]>([])

  /// With `noteDirectory`, the next launch can remove the folder after a crash, and
  /// the folder around it when the app `madeParent` for this export.
  init(
    destination: URL,
    useReplacementDirectory: Bool = false,
    replacesExistingFile: Bool = false,
    madeParent: Bool = false,
    noteDirectory: URL? = nil,
    exclusiveRename: @escaping ExclusiveMove.Rename = ExclusiveMove.kernelRename
  ) throws {
    self.destination = destination
    self.replacesExistingFile = replacesExistingFile
    self.exclusiveRename = exclusiveRename
    let sibling = destination.deletingLastPathComponent()
      .appendingPathComponent(ExportLeftovers.folderPrefix + UUID().uuidString, isDirectory: true)
    if !useReplacementDirectory && mkdir(sibling.path, 0o700) == 0 {
      directory = sibling
    } else {
      // The sandbox answers EPERM where only the chosen name was granted. A folder
      // or volume that takes no files at all would refuse the finished movie too.
      let refusal = errno
      let folder = destination.deletingLastPathComponent().path
      if !useReplacementDirectory, refusal == EACCES || refusal == EROFS, access(folder, W_OK) != 0 {
        throw Self.moveError(refusal)
      }
      // Foundation creates a new temporary directory on the destination volume.
      directory = try FileManager.default.url(
        for: .itemReplacementDirectory,
        in: .userDomainMask,
        appropriateFor: destination,
        create: true
      )
    }
    movieURL = directory.appendingPathComponent("\(ExportLeftovers.movieBaseName).\(destination.pathExtension)")
    let folder = directory
    note = noteDirectory.flatMap {
      ExportFolderNote(
        folder: folder, movieName: destination.lastPathComponent, isEvidence: false, madeParent: madeParent, in: $0
      )
    }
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

  /// Publishes the movie of a stopped export as `name`, beside the chosen place.
  /// Where the save panel granted only the chosen name, the movie goes there and
  /// `isNamed` is false. It never replaces a file, whatever the user agreed to
  /// for the whole movie: with that name taken it stays where it was rendered,
  /// until it is given a place of its own.
  func publishPartial(named name: String) -> (url: URL, isNamed: Bool) {
    movieFinished = true
    let renamed = destination.deletingLastPathComponent().appendingPathComponent(name)
    if let url = try? publishWithoutReplacing(at: renamed) { return (url, true) }
    return ((try? publishWithoutReplacing(at: destination)) ?? movieURL, false)
  }

  private func publishWithoutReplacing(at url: URL) throws -> URL {
    do {
      try moveWithoutReplacing(to: url)
      return url
    } catch {
      return try publishUnderFreeName(beside: url)
    }
  }

  /// Publishes under the next free name beside the destination ("name-2.mov").
  func publishUnderFreeName() throws -> URL {
    try publishUnderFreeName(beside: destination)
  }

  private func publishUnderFreeName(beside url: URL) throws -> URL {
    let folder = url.deletingLastPathComponent()
    let base = url.deletingPathExtension().lastPathComponent
    for suffix in 2...999 {
      let candidate = folder.appendingPathComponent("\(base)-\(suffix).\(url.pathExtension)")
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

  /// For a writer that did not finish: nothing here is touched again. The folder and
  /// its note, which stays locked while the app runs, are left for a later launch.
  func abandon() {
    guard !cleaned else { return }
    cleaned = true
    guard let note else { return }
    note.keepForNextLaunch()
    Self.abandonedNotes.update { $0.append(note) }
  }

  func cleanup() {
    // Do not revisit names after publication or an earlier cleanup.
    guard !cleaned else { return }
    cleaned = true
    // A finished movie that could not be published stays for the user.
    if movieFinished, !movieConsumed {
      note?.remove()
      return
    }
    if !movieConsumed { _ = unlink(movieURL.path) }
    // What cannot be removed now, for example because the drive is gone, keeps its note.
    if rmdir(directory.path) == 0 { note?.remove() } else { note?.keepForNextLaunch() }
  }
}

/// The file name of a movie that ends before the range that was chosen: it says
/// "partial" and gives the range the movie covers.
nonisolated enum PartialMovieName {
  /// Stands in the name of every movie that ends early.
  static let marker = "_partial"

  static func make(for destination: URL, start: Date, plannedEnd: Date, end: Date, timeZone: TimeZone) -> String {
    let base = destination.deletingPathExtension().lastPathComponent
    var name = "\(base)\(marker)_\(range(start, end, timeZone))"
    // The suggested name holds the whole range, which this movie does not cover.
    for zone in [timeZone, .current] where base.contains(range(start, plannedEnd, zone)) {
      name = base.replacingOccurrences(of: range(start, plannedEnd, zone), with: range(start, end, zone)) + marker
      break
    }
    return destination.pathExtension.isEmpty ? name : "\(name).\(destination.pathExtension)"
  }

  private static func range(_ start: Date, _ end: Date, _ timeZone: TimeZone) -> String {
    let formatter = TelemetryClock.formatter("yyyy-MM-dd_HH-mm-ss", timeZone: timeZone)
    return "\(formatter.string(from: start))_to_\(formatter.string(from: end))"
  }
}

/// Opens a recording so that its pictures can only come from the file itself. A
/// QuickTime movie may keep them in another file, which nobody chose and which the
/// evidence manifest could not name.
nonisolated enum SourceAsset {
  static func open(_ url: URL, preciseTiming: Bool = false) -> AVURLAsset {
    var options: [String: Any] = [
      AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
    ]
    if preciseTiming { options[AVURLAssetPreferPreciseDurationAndTimingKey] = true }
    return AVURLAsset(url: url, options: options)
  }
}

/// A value that several threads use, one at a time.
nonisolated final class LockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value

  init(_ value: Value) { stored = value }

  var value: Value { lock.withLock { stored } }
  func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

/// How long an export waits for what the system has not answered. Only exports have
/// these limits, and they are for the export and decode threads.
nonisolated struct ExportWait: Sendable {
  let loadLimit: Duration
  /// One deadline covers all cameras and closing the movie after Stop.
  let stopGrace: Duration
  let stoppedAt: LockedBox<ContinuousClock.Instant?>
  /// A test may hold a load before it answers.
  var hold: (@Sendable (ExportLoad, URL) async -> Void)?

  enum Expiry { case unanswered, stopped }

  /// Nil once `answered` is signalled. Without a `limit` only Stop ends the wait.
  func expiry(of answered: DispatchSemaphore, limit: Duration?) -> Expiry? {
    let clock = ContinuousClock()
    let loadEnd = limit.map { clock.now.advanced(by: $0) }
    while answered.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
      let now = clock.now
      if let stop = stoppedAt.value {
        if now >= stop.advanced(by: stopGrace) { return .stopped }
      } else if let loadEnd, now >= loadEnd {
        return .unanswered
      }
    }
    return nil
  }
}

/// What an export loads from a file.
nonisolated enum ExportLoad: Sendable {
  case videoTrack, geometry, frameRate, duration
}

/// A recording whose load did not answer. It may well be there, so this is not a
/// missing camera.
nonisolated struct ExportSourceStalled: LocalizedError {
  let url: URL

  var errorDescription: String? {
    "\(url.lastPathComponent) did not respond, so the export was stopped. Check the drive it is on and repeat the export."
  }
}

/// Waits for what the system hands out only asynchronously. For the threads that
/// decode and export: the main thread must never wait here.
nonisolated enum BlockingLoad {
  /// `started` gets the task, for a caller that may want to cancel it.
  static func value<Value>(
    started: (Task<Void, Never>) -> Void = { _ in },
    _ load: @escaping @Sendable () async -> Value?
  ) -> Value? {
    let finished = DispatchSemaphore(value: 0)
    let result = LockedBox<Value?>(nil)
    let task = Task.detached(priority: .userInitiated) {
      let loaded = await load()
      result.update { $0 = loaded }
      finished.signal()
    }
    started(task)
    finished.wait()
    return result.value
  }

  /// The same for a value that belongs to the caller, such as a track.
  static func value<Subject, Value>(
    from subject: Subject,
    _ load: @escaping @Sendable (Subject) async -> Value?
  ) -> Value? {
    let lent = Lent(subject: subject)
    return value { await load(lent.subject) }
  }

  /// With `wait`, gives up on a load that does not answer: it throws
  /// `ExportSourceStalled`, or after Stop the writer's `Cancelled`. A late answer
  /// is dropped.
  static func value<Value>(
    _ kind: ExportLoad, of url: URL, within wait: ExportWait?,
    _ load: @escaping @Sendable () async -> Value?
  ) throws -> Value? {
    guard let wait else { return value(load) }
    let finished = DispatchSemaphore(value: 0)
    let result = LockedBox<Value?>(nil)
    let task = Task.detached(priority: .userInitiated) {
      defer { finished.signal() }
      await wait.hold?(kind, url)
      guard !Task.isCancelled else { return }
      let loaded = await load()
      result.update { $0 = loaded }
    }
    switch wait.expiry(of: finished, limit: wait.loadLimit) {
    case nil:
      return result.value
    case .unanswered:
      task.cancel()
      throw ExportSourceStalled(url: url)
    case .stopped:
      task.cancel()
      throw NativeMovieWriter.Cancelled()
    }
  }

  static func value<Subject, Value>(
    from subject: Subject, _ kind: ExportLoad, of url: URL, within wait: ExportWait?,
    _ load: @escaping @Sendable (Subject) async -> Value?
  ) throws -> Value? {
    let lent = Lent(subject: subject)
    return try value(kind, of: url, within: wait) { await load(lent.subject) }
  }

  /// Unchecked, because the wait is the guard: the caller stands still until the
  /// load has finished, so only one of the two uses the subject at any time. A
  /// caller that gives up on a load does not use the subject again.
  private struct Lent<Subject>: @unchecked Sendable {
    let subject: Subject
  }
}

/// A recording that was there when the export was planned and is not any more,
/// usually because its drive was disconnected.
nonisolated struct ExportSourceMissing: LocalizedError {
  let url: URL

  var errorDescription: String? {
    "\(url.lastPathComponent) can no longer be found, so the export was stopped. If its drive was disconnected, connect it again and repeat the export."
  }

  static func isReachable(_ url: URL) -> Bool {
    access(url.path, F_OK) == 0
  }
}

/// Whether an export may take its destination.
nonisolated enum ExportDestinationCheck {
  /// Why the destination can never be used, or nil. Recordings are recognised by
  /// file identity, so another spelling of the path or a link is caught as well.
  /// A scan leaves out duplicates and other sources are not loaded, so no file with
  /// a recording's name and no file inside a loaded source is replaced either.
  static func recordingConflict(for request: ExportRequest) -> String? {
    guard let destination = identity(of: request.outputURL) else { return nil }
    let recordings = request.protectedRecordings.union(request.sets.flatMap { $0.files.values })
    if recordings.contains(where: { identity(of: $0) == destination }) {
      return "The export destination is one of the source recordings. Choose another name."
    }
    guard request.replacesExistingFile else { return nil }
    if ClipIndexer.isRecordingName(request.outputURL.lastPathComponent) {
      return "The file to replace has the name of a recording. Choose another name."
    }
    let roots = request.protectedFolders.union(request.evidenceSourceRoots)
    if isInside(roots, file: request.outputURL, identity: destination) {
      return "The file to replace is in the folder of the source recordings. Choose another name or folder."
    }
    return nil
  }

  private static func isInside(_ roots: Set<URL>, file: URL, identity destination: FileIdentity) -> Bool {
    let folders = roots.compactMap { identity(of: $0) }
    if folders.contains(destination) { return true }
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

nonisolated protocol ExportPreflightFileAccess {
  func canWrite(to outputURL: URL) -> Bool
  func availableCapacity(forWritingTo outputURL: URL) -> Int64?
  /// The largest file the destination's volume can hold; nil when it does not say.
  func maximumFileSize(forWritingTo outputURL: URL) -> Int64?
}

nonisolated extension ExportPreflightFileAccess {
  func maximumFileSize(forWritingTo outputURL: URL) -> Int64? { nil }
}

nonisolated struct FileManagerExportPreflightFileAccess: ExportPreflightFileAccess {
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
    let scopeURL = beginSecurityScope(outputURL: outputURL, targetDirectory: targetDirectory)
    defer { scopeURL?.stopAccessingSecurityScopedResource() }
    do {
      let values = try targetDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      // Some volumes that cannot tell answer 0; the plain figure below says whether they are full.
      if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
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

  func maximumFileSize(forWritingTo outputURL: URL) -> Int64? {
    let values = try? outputURL.deletingLastPathComponent().resourceValues(forKeys: [.volumeMaximumFileSizeKey])
    guard let size = values?.volumeMaximumFileSize, size > 0 else { return nil }
    return Int64(size)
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

nonisolated struct ExportPreflight {
  static let minimumDiskHeadroomBytes: Int64 = 256 * 1024 * 1024
  private static let maximumCoverageWarnings = 6
  /// Room for an encoder that writes more than the average it was asked for.
  static let sizeMargin = 1.1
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
      warnings.append(ExportIssue(message: "\(plan.partialClipCount) selected \(plan.partialClipCount == 1 ? "clip is" : "clips are") missing one or more cameras and will export with black placeholders.", isBlocking: false))
    }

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

    let rewinds = plan.clockRewinds
    for rewind in rewinds.prefix(Self.maximumCoverageWarnings) {
      warnings.append(ExportIssue(message: rewind.message, isBlocking: false))
    }
    if rewinds.count > Self.maximumCoverageWarnings {
      warnings.append(ExportIssue(message: "The clock goes back at \(rewinds.count - Self.maximumCoverageWarnings) more join(s).", isBlocking: false))
    }

    let hiddenCameras = plan.cameraControls.excludedFromExport
    if !hiddenCameras.isEmpty {
      warnings.append(ExportIssue(message: "Hidden cameras will export as black tiles: \(hiddenCameras.map(\.displayName).joined(separator: ", ")).", isBlocking: false))
    }

    if let scaled = plan.scaledDownText(codecLabel: plan.preset == .maxQualityH264 ? "H.264" : "H.265") {
      warnings.append(ExportIssue(message: "The picture is scaled down, f\(scaled.dropFirst())", isBlocking: false))
    }

    if !fileAccess.canWrite(to: plan.outputURL) {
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

    if let limit = fileAccess.maximumFileSize(forWritingTo: plan.outputURL),
       let problem = Self.fileSizeProblem(preset: plan.preset, canvas: plan.canvasSize, seconds: plan.renderDuration, limit: limit) {
      let issue = ExportIssue(
        message: "\(problem.message) Choose another drive, or shorten the range to about \(ClockText.duration(problem.fittingSeconds)).",
        isBlocking: problem.isCertain
      )
      if problem.isCertain { blocking.append(issue) } else { warnings.append(issue) }
    }

    return ExportPreflightSummary(
      blockingIssues: blocking,
      warnings: warnings
    )
  }

  private func estimatedRequiredDiskBytes(for plan: ExportPlan) -> Int64 {
    Self.requiredBytes(preset: plan.preset, canvas: plan.canvasSize, seconds: plan.renderDuration)
  }

  /// Space an export of `seconds` needs: the planned movie with its margin plus a fixed headroom.
  static func requiredBytes(preset: ExportPreset, canvas: CGSize, seconds: Double) -> Int64 {
    let movie = max(1, seconds) * bytesPerSecond(preset: preset, canvas: canvas) * sizeMargin
    return Int64(movie.rounded(.up)) + minimumDiskHeadroomBytes
  }

  /// How long a movie fits in `availableBytes` once the headroom is kept free.
  static func fittingSeconds(preset: ExportPreset, canvas: CGSize, availableBytes: Int64) -> Double {
    max(0, Double(availableBytes - minimumDiskHeadroomBytes) / (bytesPerSecond(preset: preset, canvas: canvas) * sizeMargin))
  }

  /// The planned size of the movie: the average bit rate the encoder is given for
  /// this canvas.
  static func bytesPerSecond(preset: ExportPreset, canvas: CGSize) -> Double {
    Double(preset.averageBitRate(for: canvas)) / 8
  }

  /// A movie that is larger than one file can be on its volume (just under
  /// 4 GiB on FAT32), or that comes close.
  struct FileSizeProblem: Equatable {
    let message: String
    /// The planned size is above the limit, not only within the margin below it.
    let isCertain: Bool
    let fittingSeconds: Double
  }

  static func fileSizeProblem(preset: ExportPreset, canvas: CGSize, seconds: Double, limit: Int64) -> FileSizeProblem? {
    let rate = bytesPerSecond(preset: preset, canvas: canvas)
    let planned = seconds * rate
    guard planned * sizeMargin > Double(limit) else { return nil }
    let isCertain = planned > Double(limit)
    let size = formatBytes(Int64(planned))
    let largest = formatBytes(limit)
    return FileSizeProblem(
      message: isCertain
        ? "The video will be about \(size), but one file on this drive can be at most \(largest)."
        : "The video will be about \(size), close to the \(largest) that one file on this drive can be.",
      isCertain: isCertain,
      fittingSeconds: Double(limit) / (rate * sizeMargin)
    )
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
  /// The largest file the volume can hold; nil when it does not say.
  var maximumFileBytes: Int64?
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
      case clockGoesBack, unreadableClips, sourceFilesUnavailable
      case capacityUnknown, destinationFull, fileTooLarge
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
    /// The message in a few words, for the one line under Export.
    var shortMessage: String? = nil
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
  /// The first warning in words, and how many more there are; nil for a clean plan.
  var warningLine: String? {
    guard let first = notices.first else { return nil }
    let text = first.shortMessage ?? first.message
    return notices.count > 1 ? "\(text) (and \(notices.count - 1) more)" : text
  }

  /// Where the telemetry panel would sit, as fractions of the movie (origin at
  /// the top left, y down) - the #31 indicative bounds, ready to draw. On a
  /// movie too short for all the rows, only the part that lies on the picture.
  static func telemetryPlacement(canvas: CGSize, mode: ExportTelemetryHUDMode) -> CGRect? {
    guard canvas.width > 0, canvas.height > 0 else { return nil }
    let bounds = TelemetryPanelGeometry.indicativeBounds(canvas: canvas, rowCount: mode.indicativeRowCount)
      .intersection(CGRect(origin: .zero, size: canvas))
    guard !bounds.isEmpty else { return nil }
    return CGRect(
      x: bounds.minX / canvas.width,
      y: (canvas.height - bounds.maxY) / canvas.height,
      width: bounds.width / canvas.width,
      height: bounds.height / canvas.height
    )
  }

  static func make(
    plan: ExportPlan,
    timeZone: TimeZone,
    codecLabel: String,
    environment: ExportPlanEnvironment
  ) -> ExportPlanSummary {
    var rows: [Row] = []
    var notices: [Notice] = []
    let cameras = plan.cameraControls
    let seconds = plan.renderDuration
    let canvas = plan.canvasSize
    let width = Int(canvas.width.rounded(.up))
    let height = Int(canvas.height.rounded(.up))

    rows.append(Row(title: "Footage", value: ClockText.selectionLine(
      start: plan.trimStartDate,
      end: plan.trimEndDate,
      footageSeconds: seconds,
      jumpsInside: ClockJump.all(in: plan.resolvedIntervals),
      timeZone: timeZone
    )))
    rows.append(Row(
      title: "Output",
      value: "\(width) × \(height) px · \(cameras.columns) × \(cameras.rows) grid · \(codecLabel) · .\(plan.preset.defaultExtension)"
    ))

    if let scaled = plan.scaledDownText(codecLabel: codecLabel) {
      rows.append(Row(title: "Scaled down", value: scaled))
    }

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

    let gaps = Self.gaps(plan: plan)
    let blankSpans = Self.blankSpanLines(gaps, cameraOrder: plan.cameraOrder)
    let unreadable = Self.unreadableCameras(gaps)

    let overlay = plan.overlayOptions
    if overlay.telemetryHUD {
      if let placement = telemetryPlacement(canvas: canvas, mode: overlay.telemetryHUDMode) {
        let width = Int((placement.width * canvas.width).rounded())
        let height = Int((placement.height * canvas.height).rounded())
        let warning = placement.minY == 0 ? " The top rows may be cut off." : ""
        rows.append(Row(title: "Telemetry", value: "Engraved in the top left corner, up to \(width) × \(height) px.\(warning)"))
      } else {
        rows.append(Row(title: "Telemetry", value: "The picture is too small to show the telemetry panel."))
      }
    } else {
      rows.append(Row(title: "Telemetry", value: "Not engraved."))
    }

    if plan.evidenceFiles {
      var value = "Manifest with SHA-256 hashes"
      if plan.evidenceTelemetry {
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
    let rewinds = plan.clockRewinds
    if !rewinds.isEmpty {
      var lines = rewinds.prefix(3).map(\.message)
      if rewinds.count > 3 { lines.append("It also goes back at \(rewinds.count - 3) more \(rewinds.count == 4 ? "join" : "joins").") }
      notices.append(Notice(
        kind: .clockGoesBack,
        severity: .warning,
        message: "Recordings overlap and are shown one after the other. " + lines.joined(separator: " "),
        remedy: nil
      ))
    }

    if !unreadable.isEmpty {
      notices.append(Notice(
        kind: .unreadableClips,
        severity: .warning,
        message: "\(names(unreadable)) could not be read when the footage was scanned, so \(unreadable.count == 1 ? "it" : "they") will be black where listed below.",
        remedy: nil,
        shortMessage: "Clips from \(names(unreadable)) could not be read and will be black"
      ))
    }
    if !environment.unreadableNow.isEmpty {
      let shown = environment.unreadableNow.prefix(3).joined(separator: ", ")
      let more = environment.unreadableNow.count > 3 ? " and \(environment.unreadableNow.count - 3) more" : ""
      notices.append(Notice(
        kind: .sourceFilesUnavailable,
        severity: .warning,
        message: "\(environment.unreadableNow.count) source file(s) cannot be opened now: \(shown)\(more). The drive may have been disconnected.",
        remedy: "Reconnect the drive, then reload the source.",
        shortMessage: environment.unreadableNow.count == 1
          ? "1 source file cannot be opened now"
          : "\(environment.unreadableNow.count) source files cannot be opened now"
      ))
    }

    let isMac = environment.destination == .chosenInSavePanel
    let required = ExportPreflight.requiredBytes(preset: plan.preset, canvas: canvas, seconds: seconds)
    if let available = environment.availableBytes {
      if available < required {
        var fixes: [String] = []
        if isMac { fixes.append("choose another folder in the save panel") }
        let fits = ExportPreflight.fittingSeconds(preset: plan.preset, canvas: canvas, availableBytes: available)
        if fits >= 1, fits < seconds { fixes.append("shorten the range to about \(ClockText.duration(fits))") }
        if plan.preset == .maxQualityH264,
           ExportPreflight.requiredBytes(preset: .maxQualityHEVC, canvas: canvas, seconds: seconds) <= available {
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

    if let limit = environment.maximumFileBytes,
       let problem = ExportPreflight.fileSizeProblem(preset: plan.preset, canvas: canvas, seconds: seconds, limit: limit) {
      let shorten = "shorten the range to about \(ClockText.duration(problem.fittingSeconds))"
      notices.append(Notice(
        kind: .fileTooLarge,
        severity: problem.isCertain && !isMac ? .blocking : .warning,
        message: problem.message,
        remedy: Self.sentence(isMac ? ["choose another drive in the save panel", shorten] : [shorten])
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
    "\(ClockText.length(seconds)) · \(width) × \(height) · \(codecLabel) · \(exported) of \(cells) cameras"
  }

  private static func gaps(plan: ExportPlan) -> [ExportCoverageGap] {
    let provider = TimelineFrameProvider(
      sets: plan.sets, intervals: plan.intervals, trimStartDate: plan.trimStartDate, trimEndDate: plan.trimEndDate
    )
    return provider.coverageGaps(cameras: plan.cameraOrder.filter { plan.enabledCameras.contains($0) })
  }

  private static func unreadableCameras(_ gaps: [ExportCoverageGap]) -> [Camera] {
    let cameras = Set(gaps.filter { $0.reason == .unreadable }.map(\.camera))
    return Camera.mixedOrder.filter { cameras.contains($0) }
  }

  /// One line per exported camera that goes black: total, then each span and its cause.
  private static func blankSpanLines(_ all: [ExportCoverageGap], cameraOrder: [Camera]) -> [String] {
    cameraOrder.compactMap { camera in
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
    let movie = destinationFolder?.appendingPathComponent("movie")
    return ExportPlanEnvironment(
      destination: destination,
      availableBytes: movie.flatMap { fileAccess.availableCapacity(forWritingTo: $0) },
      unreadableNow: unreadable,
      maximumFileBytes: movie.flatMap { fileAccess.maximumFileSize(forWritingTo: $0) }
    )
  }
}

final class NativeExportController: ObservableObject {
  private static let staleWorkdirAge: TimeInterval = 24 * 60 * 60

  @Published var log: String = ""
  @Published var currentJob: ExportJobSnapshot?
  @Published var exportHistory: [ExportJobSnapshot] = []
  @Published var isStatusPresented: Bool = false

  weak var debugLog: DebugLogSink?
  /// Called when a partial movie had to take the name chosen for the whole one.
  var onPartialNeedsName: ((ExportJobSnapshot) -> Void)?
  /// Adds the source that is loaded by now to what a request made earlier must not
  /// replace. Asked before a retry and before a partial movie is renamed.
  var protectLoadedSource: ((inout ExportRequest) -> Void)?

  var isExporting: Bool {
    guard let currentJob else { return false }
    return !currentJob.isTerminal
  }

  private let fm = FileManager.default
  private var activeSession: MutableExportSession?
  private var settleHandlers: [() -> Void] = []
  nonisolated private let stoppedAt = LockedBox<ContinuousClock.Instant?>(nil)
  nonisolated private var cancelRequested: Bool { stoppedAt.value != nil }
  // Test seam for deterministic collision and cancellation timing. It runs on the
  // export thread, and an export keeps the one that was set when it started.
  var exportTestHook: (@Sendable (String) throws -> Void)?
  // Test seams for GPU failure and CPU-only composition (also read at the start),
  // and the counters from the most recent render.
  var exportFaults = ExportFaultInjection()
  private(set) var lastRenderStats: ExportRenderStats?
  private var activeOutputScopeURL: URL?
  private let beginSourceAccess: ([URL]) -> [URL]
  private let endSourceAccess: ([URL]) -> Void
  /// The access each prepared or running export took, by request.
  private var heldSourceAccess: [UUID: [URL]] = [:]
  /// Keeps the screen on during an export; nil while none runs.
  private var screenHold: ScreenAwake.Hold?
  #if os(iOS)
  /// Time the system gave to end an export after the app left the screen.
  private var backgroundTask = UIBackgroundTaskIdentifier.invalid
  #endif
  /// The export was stopped because the app left the screen.
  nonisolated private let leftScreen = AtomicFlag()
  /// The log file is written from the main and the export thread, one line at a time.
  nonisolated private static let logFileQueue = DispatchQueue(label: "com.magrathean.Tescam.export-log")
  nonisolated private let logFileURL: URL
  /// A line did not reach the file, so only the log in memory tells of this export.
  nonisolated private let logFileFailed = AtomicFlag()
  // The cache can be read-only. Remember just the failed write outside that folder,
  // so an earlier log cannot stand for the latest attempt on the next launch.
  private static let unavailableLogKey = "TescamExportLogUnavailable"
  private let logDefaults: UserDefaults?
  /// Lines that are not in `log` yet, in the order of the file. Only for `logFileQueue`.
  nonisolated(unsafe) private var waitingLog = ""
  nonisolated static let defaultLogFileURL: URL = {
    let fm = FileManager.default
    let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    let dir = base.appendingPathComponent("Tescam", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("native-export.log")
  }()

  /// The test seams of one export, handed to the export thread with it.
  nonisolated private struct TestSeams: Sendable {
    let hook: (@Sendable (String) throws -> Void)?
    let faults: ExportFaultInjection
  }

  nonisolated private enum ExportError: LocalizedError {
    case preparation(String)
    case encoding(String)
    case cancelled
    /// Cancelled, but the partial movie could not be finished.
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
    endSourceAccess: @escaping ([URL]) -> Void = { $0.forEach { $0.stopAccessingSecurityScopedResource() } },
    logFileURL: URL? = nil,
    logDefaults: UserDefaults? = nil
  ) {
    self.logFileURL = logFileURL ?? Self.defaultLogFileURL
    self.logDefaults = logFileURL == nil ? .standard : logDefaults
    self.beginSourceAccess = beginSourceAccess
    self.endSourceAccess = endSourceAccess
    logFileFailed.value = self.logDefaults?.bool(forKey: Self.unavailableLogKey) == true
  }

  /// The checks before an export, and the length of the movie of the plan they were
  /// made for. The render makes its own plan: a late answer of the encoder may change it.
  private func checkBeforeExport(_ request: ExportRequest) -> (summary: ExportPreflightSummary, renderDuration: Double) {
    do {
      let plan = try ExportPlan(request: request)
      if let conflict = ExportDestinationCheck.recordingConflict(for: request) {
        return (Self.blocked(conflict), plan.renderDuration)
      }
      return (ExportPreflight().summary(for: plan), plan.renderDuration)
    } catch {
      return (Self.blocked(error.localizedDescription), request.totalDuration)
    }
  }

  private static func blocked(_ message: String) -> ExportPreflightSummary {
    ExportPreflightSummary(blockingIssues: [ExportIssue(message: message, isBlocking: true)], warnings: [])
  }

  func export(request selection: ExportRequest) {
    guard !isExporting else {
      // One export at a time: a second one gives back what it took and does not start.
      guard selection.id != currentJob?.request.id else { return }
      debug("refused \(selection.outputURL.lastPathComponent): an export is running", category: "export")
      removeUnusedFolder(of: selection)
      releaseSourceAccess(for: selection)
      return
    }
    var protected = selection
    protectLoadedSource?(&protected)
    let request = protected
    holdSourceAccess(for: request)
    cleanupStaleTempDirectories()
    beginOutputScope(for: request.outputURL)
    debug("start \(request.outputURL.lastPathComponent) preset=\(request.preset.rawValue)", category: "export")

    let (preflight, renderDuration) = checkBeforeExport(request)
    guard preflight.canExport else {
      publishBlockedPreflight(request: request, preflight: preflight)
      removeUnusedFolder(of: request)
      endOutputScope()
      releaseSourceAccess(for: request)
      return
    }

    let session = MutableExportSession(
      id: UUID(),
      request: request,
      phase: .preparing,
      progress: 0.02,
      phaseLabel: "Preparing clips",
      startedAt: Date(),
      finishedAt: nil,
      outputURL: request.outputURL,
      logFileURL: logFileURL,
      failureReason: nil,
      completedParts: 0,
      totalParts: request.totalParts,
      completedDuration: 0,
      totalDuration: renderDuration,
      isTerminal: false,
      canRevealOutput: false
    )

    activeSession = session
    stoppedAt.update { $0 = nil }
    leftScreen.value = false
    startLog()
    // The log can be shared, so it names files but never the folders they are in.
    appendLog("Export start: \(Date())\n")
    appendLog("Output: \(request.outputURL.lastPathComponent)\n")
    appendLog("Preset: \(request.preset.displayName)\n")
    appendLog("Range: \(request.selectedRangeText)\n")
    appendLog("Selected cameras: \(request.enabledCameras.sorted { $0.rawValue < $1.rawValue }.map(\.displayName).joined(separator: ", "))\n")
    appendStructuredLogEvent(
      "export_started",
      fields: [
        "output": request.outputURL.lastPathComponent,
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

    let seams = TestSeams(hook: exportTestHook, faults: exportFaults)
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        try self.performExport(request: request, seams: seams)
      } catch {
        self.runOnMain {
          if case ExportError.cancelled = error {} else {
            // Evidence files come after the movie, so none were written.
            TescamTelemetry.recordExport(request, ok: false, evidence: .failed)
          }
          self.finishFailure(request: request, error: error)
        }
      }
    }
  }

  /// An export folder that the app made for this export goes again when nothing was
  /// saved in it. `rmdir` never removes a folder that holds anything.
  private func removeUnusedFolder(of request: ExportRequest) {
    guard request.createdOutputFolder else { return }
    _ = rmdir(request.outputURL.deletingLastPathComponent().path)
  }

  private func publishBlockedPreflight(request: ExportRequest, preflight: ExportPreflightSummary) {
    startLog()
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
      failureReason: message,
      completedParts: 0,
      totalParts: request.totalParts,
      completedDuration: 0,
      totalDuration: request.totalDuration,
      isTerminal: true,
      canRevealOutput: false,
      isBlocked: true
    )

    activeSession = session
    currentJob = session.snapshot(fileManager: fm)
    isStatusPresented = true
    appendLog("Export blocked: \(message)\n")
    appendLog("Output: \(request.outputURL.lastPathComponent)\n")
    appendStructuredLogEvent("export_blocked", fields: ["message": message])
    debug("blocked \(request.outputURL.lastPathComponent): \(message)", category: "export")
  }

  func retry(_ snapshot: ExportJobSnapshot) {
    if snapshot.request.createdOutputFolder {
      _ = mkdir(snapshot.request.outputURL.deletingLastPathComponent().path, 0o755)
    }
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
    stoppedAt.update { $0 = .now }
    appendLog("\nCancel requested.\n")
    debug("cancel requested", category: "export")
    updateSession { $0.cancelRequested = true }
  }

  /// iPhone and iPad: the app has left the screen, where the system allows no work
  /// on the GPU and soon none at all. The export stops now, in the time the system
  /// gives for it, so what was rendered is kept as a partial movie. Evidence files
  /// of a finished movie need no GPU and go on.
  func stopForBackground() {
    guard isExporting else { return }
    #if os(iOS)
    if backgroundTask == .invalid {
      backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish export") { [weak self] in
        self?.endBackgroundTime()
      }
    }
    #endif
    guard currentJob?.movieIsComplete != true, !cancelRequested else { return }
    leftScreen.value = true
    updateSession { $0.leftScreen = true }
    cancelExport()
  }

  private func endBackgroundTime() {
    #if os(iOS)
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
    #endif
  }

  // MARK: Earlier exports

  /// Removes what exports of an earlier launch left behind when the app ended
  /// before they did, and hands over which ones they were. Call once at launch.
  func removeLeftovers(then report: @escaping @MainActor @Sendable ([ExportLeftovers.Interrupted]) -> Void) {
    guard let directory = ExportFolderNote.defaultDirectory else { return }
    DispatchQueue.global(qos: .utility).async {
      let interrupted = ExportLeftovers.remove(in: directory)
      DispatchQueue.main.async { report(interrupted) }
    }
  }

  /// Where iPhone and iPad put a movie until the user has saved, shared or deleted it.
  static let temporaryResultsFolder = FileManager.default.temporaryDirectory
    .appendingPathComponent("tescam_export", isDirectory: true)

  /// Offers the finished movies of earlier launches again. Unfinished ones are in
  /// hidden folders and do not count.
  func restoreTemporaryResults(in folder: URL = NativeExportController.temporaryResultsFolder) {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
    guard let files = try? fm.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
    ) else { return }
    let known = Set(exportHistory.map(\.outputURL.lastPathComponent))
    let movies = files.compactMap { file -> (url: URL, date: Date)? in
      guard ["mp4", "mov"].contains(file.pathExtension.lowercased()),
            !known.contains(file.lastPathComponent),
            let values = try? file.resourceValues(forKeys: keys),
            values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
      return (file, values.contentModificationDate ?? .distantPast)
    }.sorted { $0.date > $1.date }

    guard !movies.isEmpty else { return }
    // Use the same three names as the evidence writer, including the movie extension.
    let byName = Dictionary(files.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { first, _ in first })
    exportHistory += movies.map { movie in
      let companions = EvidenceExporter.companionURLs(for: movie.url, includeTelemetry: true)
        .compactMap { byName[$0.lastPathComponent] }
        .filter {
          let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
          return values?.isRegularFile == true && values?.isSymbolicLink == false
        }
        .sorted { $0.path < $1.path }
      return Self.earlierResult(movie.url, finishedAt: movie.date, companions: companions)
    }
  }

  /// All that is known of a movie from an earlier launch: its file and its name.
  private static func earlierResult(_ movie: URL, finishedAt date: Date, companions: [URL]) -> ExportJobSnapshot {
    let isPartial = movie.lastPathComponent.contains(PartialMovieName.marker)
    let request = ExportRequest(
      sets: [], outputURL: movie, preset: .maxQualityHEVC,
      enabledCameras: [], trimStartSeconds: 0, trimEndSeconds: 0, trimStartDate: date, trimEndDate: date,
      selectedRangeText: "Exported \(date.formatted(date: .abbreviated, time: .shortened))", partialClipCount: 0
    )
    var job = ExportJobSnapshot(
      id: UUID(), request: request, phase: isPartial ? .cancelled : .completed, progress: 1,
      phaseLabel: "Export complete", startedAt: date, finishedAt: date, outputURL: movie,
      logFileURL: movie, failureReason: nil, completedParts: 0, totalParts: 0, completedDuration: 0, totalDuration: 0,
      isTerminal: true, canRevealOutput: true
    )
    job.evidenceFileURLs = companions
    job.isFromEarlierLaunch = true
    return job
  }

  /// Deletes a result that is still in temporary storage, with its companion files.
  /// A file at a place the user has chosen is never touched. False when a file
  /// could not be deleted.
  @discardableResult
  func deleteTemporaryResult(
    _ job: ExportJobSnapshot, in folder: URL = NativeExportController.temporaryResultsFolder
  ) -> Bool {
    guard job.isTerminal else { return false }
    let files = job.savedOutputURLs.filter { SourceStore.isSamePlace($0.deletingLastPathComponent(), folder) }
    for file in files { _ = unlink(file.path) }
    exportHistory = ExportHistoryPolicy.updated(
      history: exportHistory, adding: Optional<ExportJobSnapshot>.none, savedFiles: { $0.savedOutputURLs }
    )
    let isDeleted = !files.contains { fm.fileExists(atPath: $0.path) }
    if isDeleted, currentJob?.id == job.id { dismissStatus() }
    return isDeleted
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
    var shown = logFileURL
    if logFileFailed.value {
      // What is at the usual place may belong to an earlier attempt.
      guard !log.isEmpty else { return }
      shown = fm.temporaryDirectory.appendingPathComponent("Tescam-\(UUID().uuidString).log")
      guard (try? Data(log.utf8).write(to: shown, options: .withoutOverwriting)) != nil else { return }
    }
    NSWorkspace.shared.activateFileViewerSelecting([shown])
    #endif
  }

  /// The log of the last attempt, also of one that was blocked. It comes from the file,
  /// which is complete and survives a relaunch, unless that could not be written.
  var savedLogText: String {
    let text: String? = Self.logFileQueue.sync {
      guard !logFileFailed.value else { return nil }
      return try? String(contentsOf: logFileURL, encoding: .utf8)
    }
    return text ?? log
  }

  /// The log that the Mac shows in its window. Until the first attempt of this launch
  /// that is the one which an earlier launch left in the file.
  var shownLogText: String { log.isEmpty ? String(savedLogText.suffix(Self.shownLogLength)) : log }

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

  /// Runs on the export thread, like everything below that is not of the main actor.
  nonisolated private func performExport(request: ExportRequest, seams: TestSeams) throws {
    try measure("native_export_full") {
      let plan = try ExportPlan(request: request)
      try seams.hook?("beforeWriter")
      if cancelRequested { throw ExportError.cancelled }
      if let occupied = ExportDestinationCheck.occupiedMessage(for: request) {
        throw ExportError.preparation(occupied)
      }
      if plan.evidenceFiles {
        try EvidenceExporter.checkAvailable(for: plan.outputURL, includeTelemetry: plan.evidenceTelemetry)
      }
      let staging = try NativeMovieStaging(
        destination: plan.outputURL, replacesExistingFile: request.replacesExistingFile,
        madeParent: request.createdOutputFolder, noteDirectory: seams.faults.noteDirectory ?? ExportFolderNote.defaultDirectory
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

      runOnMain {
        self.updateSession {
          $0.phase = .preparing
          $0.phaseLabel = "Preparing clips"
          $0.progress = 0.05
        }
      }

      for jump in EvidencePassage.clockJumps(EvidencePassage.list(plan.resolvedIntervals)) {
        appendLog("Clock jump at \(formatHMS(jump.timelineSeconds)) in the video. \(ClockText.jumpLabel(jump, timeZone: plan.evidenceTimeZone))\n")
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
      var evidence: EvidenceRun?
      if plan.evidenceFiles {
        evidence = EvidenceRun(usage: EvidenceSourceUsage(), prepared: prepareEvidence(plan))
        if cancelRequested { throw ExportError.cancelled }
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
      let wait = ExportWait(
        loadLimit: seams.faults.loadLimit, stopGrace: seams.faults.stopGrace,
        stoppedAt: self.stoppedAt, hold: seams.faults.holdLoad
      )
      let frameRate: ExportFrameRate.Resolution
      do {
        frameRate = try self.resolveExportFrameRate(for: plan, wait: wait)
      } catch is NativeMovieWriter.Cancelled {
        throw ExportError.cancelled
      } catch {
        throw ExportError.encoding(error.localizedDescription)
      }
      if cancelRequested { throw ExportError.cancelled }
      let fps = frameRate.fps
      appendLog("Render fps: \(String(format: "%.3f", fps)) (\(frameRate.summary))\n")
      let writer = try NativeMovieWriter(
        outputURL: staging.movieURL, size: plan.canvasSize, preset: plan.preset, frameRate: fps,
        allowSoftwareEncoder: seams.faults.allowSoftwareEncoder, metadata: plan.movieMetadata
      )
      writer.testHoldAfterAppends = seams.faults.writerNotReadyAfterFrames
      writer.testDriveFullAfterAppends = seams.faults.driveFullAfterFrames
      writer.testDriveFullAtFinish = seams.faults.driveFullAtFinish
      writer.testHoldFinish = seams.faults.holdFinish
      writer.onWait = { try? seams.hook?("writerWaiting") }
      writer.onHold = { try? seams.hook?("writerHeld") }
      try writer.start()
      do {
        try seams.hook?("afterWriter")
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
        usage: evidence?.usage
      )
      composer.faults = seams.faults
      composer.wait = wait
      composer.onPoolGrowth = { cap in
        self.appendLog("Frame buffers: none came back for a second, so up to \(cap) may be in use now.\n")
      }
      let shouldCancel = { self.cancelRequested }
      composer.shouldCancel = shouldCancel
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
      // Ends the render before its last frame and keeps what there is.
      func stopEarly(after error: Error) throws {
        try self.stopRender(
          after: error, seams: seams, wait: wait, writer: writer, staging: staging, plan: plan, request: request,
          frameProvider: frameProvider, stats: composer.stats, renderedSeconds: Double(renderedFrames) / fps
        )
      }

      // By the clock and not by frames: a fast machine must not redraw the sheet more often.
      var lastReport: ContinuousClock.Instant?
      for frameIndex in 0..<frameCount {
        if cancelRequested {
          try stopEarly(after: NativeMovieWriter.Cancelled())
          return
        }

        let renderSeconds = Double(frameIndex) / fps
        let context = frameProvider.context(for: renderSeconds)

        if lastReport.map({ $0.duration(to: .now) >= .milliseconds(250) }) ?? true {
          lastReport = .now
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
              presentationTime: CMTime(seconds: renderSeconds, preferredTimescale: 600),
              endTime: CMTime(seconds: Double(frameIndex + 1) / fps, preferredTimescale: 600)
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
              if renderedFrames == 1 { try seams.hook?("afterFirstFrame") }
              if renderMetrics.shouldLog(frame: renderedFrames, fps: fps) {
                appendLog(renderMetrics.summaryLine(frame: renderedFrames, totalFrames: frameCount, renderSeconds: renderSeconds))
              }
            }
            pendingFrame = nextFrame
          }
        } catch {
          try stopEarly(after: error)
          return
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
          try stopEarly(after: error)
          return
        }
        pendingFrame = nil
      }
      appendLog(renderMetrics.summaryLine(frame: renderedFrames, totalFrames: frameCount, renderSeconds: renderDuration))
      let losses = logSourceLosses(composer.stats, movieSeconds: renderDuration)
      if let version = composer.stats.unknownTelemetryVersion {
        appendLog("Warning: the clips hold telemetry version \(version), which is newer than this app knows. New values show as Unknown.\n")
      }
      let telemetryProblems = composer.stats.telemetryProblems
      logTelemetryProblems(telemetryProblems)

      runOnMain {
        self.updateSession {
          $0.phase = .finishing
          $0.phaseLabel = "Finalizing video"
          $0.completedParts = request.totalParts
          $0.completedDuration = renderDuration
          $0.progress = self.movieProgress(0.98, plan: plan)
        }
      }

      do {
        try writer.finishWriting(wait: wait)
      } catch let stalled as NativeMovieWriter.Stalled {
        staging.abandon()
        throw ExportError.partialNotSaved(stalled.localizedDescription)
      } catch {
        try stopEarly(after: error)
        return
      }
      try seams.hook?("beforePublish")
      try publishFinishedMovie(staging)
      staging.cleanup()
      completeExport(
        plan: plan, request: request, seams: seams, renderDuration: renderDuration, evidence: evidence,
        plannedGaps: plannedGaps, losses: losses, telemetryProblems: telemetryProblems
      )
    }
  }

  /// Writes what was lost while rendering to the log and returns it in movie
  /// order, cut to the length of the movie.
  nonisolated private func logSourceLosses(_ stats: ExportRenderStats, movieSeconds: Double) -> [ExportSourceLossRecord] {
    appendLog(stats.summary)
    var losses: [ExportSourceLossRecord] = []
    for (url, records) in stats.sourceLosses.sorted(by: { $0.key.path < $1.key.path }) {
      let inMovie = records.within(movieSeconds: movieSeconds)
      losses += inMovie
      let byCamera = Dictionary(grouping: inMovie, by: \.camera)
      for (_, spans) in byCamera.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
        for record in spans.prefix([ExportSourceLossRecord].maximumLogged) {
          appendLog("Warning: \(record.message) (\(url.lastPathComponent))\n")
          var fields = [
            "camera": record.camera.rawValue, "clip": record.setTimestamp, "file": url.lastPathComponent,
            "start": String(format: "%.3f", record.start), "end": String(format: "%.3f", record.end)
          ]
          if let detail = record.detail { fields["error"] = detail }
          appendStructuredLogEvent("source_lost", fields: fields)
        }
        if let message = spans.unloggedMessage {
          appendLog("Warning: \(message) (\(url.lastPathComponent))\n")
        }
      }
    }
    for url in stats.unreadableSources.sorted(by: { $0.path < $1.path }) where stats.sourceLosses[url] == nil {
      appendLog("Warning: \(url.lastPathComponent) could not be read; its tile was left black.\n")
    }
    return losses.sorted { ($0.start, $0.camera.rawValue) < ($1.start, $1.camera.rawValue) }
  }

  nonisolated private func logTelemetryProblems(_ problems: [TelemetryProblem]) {
    for problem in problems {
      appendLog("Warning: \(problem.message)\n")
      appendStructuredLogEvent(
        "telemetry_incomplete",
        fields: [
          "file": problem.url.lastPathComponent, "camera": problem.camera.rawValue, "reason": problem.reason.rawValue
        ]
      )
    }
  }

  /// Publishes the whole movie. If its destination cannot be used, the movie is
  /// kept under the next free name, or else where it was rendered, and the error
  /// says where it is.
  nonisolated private func publishFinishedMovie(_ staging: NativeMovieStaging) throws {
    do {
      try staging.publish()
    } catch {
      let reason = error.localizedDescription
      if let kept = try? staging.publishUnderFreeName() {
        throw ExportError.keptElsewhere(
          url: kept, detail: "The finished video was kept in the same folder as \(kept.lastPathComponent). \(reason)"
        )
      }
      throw ExportError.keptElsewhere(
        url: staging.movieURL, detail: "The finished video was kept at \(staging.movieURL.path). \(reason)"
      )
    }
  }

  /// Ends a render that cannot go on, because the user stopped it or because of
  /// `error`. Footage rendered so far is kept as a playable partial movie instead
  /// of being discarded with a long export; without any the reason is thrown.
  /// Runs on the export thread.
  nonisolated private func stopRender(
    after error: Error,
    seams: TestSeams,
    wait: ExportWait,
    writer: NativeMovieWriter,
    staging: NativeMovieStaging,
    plan: ExportPlan,
    request: ExportRequest,
    frameProvider: TimelineFrameProvider,
    stats: ExportRenderStats,
    renderedSeconds: Double
  ) throws {
    // Once the app has left the screen the GPU and the decoders refuse to work. That
    // is the end of the time on screen and not a fault.
    let failure = error is NativeMovieWriter.Cancelled || leftScreen.value ? nil : error.localizedDescription
    guard renderedSeconds > 0 else {
      writer.cancel()
      throw failure.map(ExportError.encoding) ?? ExportError.cancelled
    }
    let writtenDuration: Double?
    do {
      let wasOpen = writer.isWriting
      var closingError: Error?
      if wasOpen {
        do {
          try writer.finishWriting(wait: wait)
        } catch let stalled as NativeMovieWriter.Stalled {
          throw stalled
        } catch {
          closingError = error
          appendLog("The partial movie could not be closed: \(error.localizedDescription)\n")
        }
      }
      // After a failure, also one while closing, the file plays up to its last whole
      // piece. Without a first piece it cannot be played.
      writtenDuration = Self.movieDuration(at: staging.movieURL, wait: wait)
      if !wasOpen || closingError != nil, writtenDuration == nil {
        throw closingError ?? writer.failure ?? error
      }
      try seams.hook?("beforePublish")
    } catch let stalled as NativeMovieWriter.Stalled {
      staging.abandon()
      throw ExportError.partialNotSaved([failure, stalled.localizedDescription].compactMap { $0 }.joined(separator: " "))
    } catch {
      writer.cancel()
      throw failure.map(ExportError.encoding) ?? ExportError.partialNotSaved(error.localizedDescription)
    }
    // What was written, read from the file; the frame count is the fallback.
    let savedDuration = writtenDuration ?? renderedSeconds
    let last = frameProvider.context(for: max(0, savedDuration - 0.001))
    let name = PartialMovieName.make(
      for: plan.outputURL,
      start: plan.trimStartDate,
      plannedEnd: plan.trimEndDate,
      end: last.set?.date.addingTimeInterval(last.localSeconds) ?? plan.trimStartDate.addingTimeInterval(savedDuration),
      timeZone: plan.evidenceTimeZone
    )
    let partial = staging.publishPartial(named: name)
    staging.cleanup()
    let losses = logSourceLosses(stats, movieSeconds: savedDuration)
    logTelemetryProblems(stats.telemetryProblems)
    runOnMain {
      self.finishPartial(
        request: request,
        outputURL: partial.url,
        savedDuration: savedDuration,
        suggestedName: partial.isNamed ? nil : name,
        missingFootage: losses.map(\.summaryLine),
        incompleteTelemetry: stats.telemetryProblems.map(\.url.lastPathComponent),
        failure: failure
      )
    }
  }

  nonisolated private struct EvidenceRun {
    let usage: EvidenceSourceUsage
    let prepared: Result<EvidencePreparedSources, Error>
  }

  nonisolated private func prepareEvidence(_ plan: ExportPlan) -> Result<EvidencePreparedSources, Error> {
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
  nonisolated private func completeExport(
    plan: ExportPlan,
    request: ExportRequest,
    seams: TestSeams,
    renderDuration: Double,
    evidence: EvidenceRun?,
    plannedGaps: [ExportCoverageGap] = [],
    losses: [ExportSourceLossRecord] = [],
    telemetryProblems: [TelemetryProblem] = []
  ) {
    var telemetryProblems = telemetryProblems
    let missingFootage = losses.map(\.summaryLine)
    guard let evidence else {
      let incomplete = telemetryProblems.map(\.url.lastPathComponent)
      runOnMain {
        self.finishCompleted(
          request: request, outputURL: plan.outputURL, renderDuration: renderDuration, evidence: .off, missingFootage: missingFootage,
          incompleteTelemetry: incomplete
        )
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
    var input = plan.evidenceInput
    input.missingFootage = plannedGaps.map {
      EvidenceMissingFootage(camera: $0.camera.rawValue, start: $0.start, end: $0.end, reason: $0.reason.rawValue)
    } + losses.map {
      EvidenceMissingFootage(camera: $0.camera.rawValue, start: $0.start, end: $0.end, reason: $0.loss.reason)
    }
    input.telemetryProblems = telemetryProblems
    do {
      try seams.hook?("beforeEvidenceWrite")
      let prepared = try evidence.prepared.get()
      let urls = try EvidenceExporter.write(
        input,
        prepared: prepared,
        usage: evidence.usage,
        noteDirectory: ExportFolderNote.defaultDirectory,
        shouldCancel: { self.cancelRequested },
        progress: { fraction in
          guard fraction - lastReported >= 0.01 || fraction >= 1 else { return }
          lastReported = fraction
          self.runOnMain {
            self.updateSession { $0.progress = Self.evidenceProgressStart + (0.99 - Self.evidenceProgressStart) * min(1, fraction) }
          }
        },
        onTelemetryProblem: { problem in
          guard !telemetryProblems.contains(where: { $0.url == problem.url }) else { return }
          telemetryProblems.append(problem)
          self.logTelemetryProblems([problem])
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
      let incomplete = telemetryProblems.map(\.url.lastPathComponent)
      runOnMain {
        self.updateSession { $0.evidenceUnreadableClips = unreadable }
        self.finishCompleted(
          request: request,
          outputURL: plan.outputURL,
          renderDuration: renderDuration,
          evidence: .ok,
          evidenceFiles: urls,
          missingFootage: missingFootage,
          incompleteTelemetry: incomplete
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
      let incomplete = telemetryProblems.map(\.url.lastPathComponent)
      runOnMain {
        self.finishCompleted(
          request: request,
          outputURL: plan.outputURL,
          renderDuration: renderDuration,
          evidence: cancelled ? .cancelled : .failed,
          evidenceError: message,
          missingFootage: missingFootage,
          incompleteTelemetry: incomplete
        )
      }
    }
  }

  private func finishCompleted(
    request: ExportRequest,
    outputURL: URL,
    renderDuration: Double,
    evidence: TescamTelemetry.EvidenceResult,
    evidenceFiles: [URL] = [],
    evidenceError: String? = nil,
    missingFootage: [String] = [],
    incompleteTelemetry: [String] = []
  ) {
    TescamTelemetry.recordExport(request, ok: true, evidence: evidence)
    // Before the session settles: quitting may follow at once.
    appendLog("\nDone: \(outputURL.lastPathComponent)\n")
    appendStructuredLogEvent("export_completed", fields: ["output": outputURL.lastPathComponent])
    changeSession {
      // A cancellation request can arrive after the movie or manifest is committed.
      $0.failureReason = evidenceError
      $0.evidenceFileURLs = evidenceFiles
      $0.missingFootage = missingFootage
      $0.incompleteTelemetry = incompleteTelemetry
      $0.phase = .completed
      $0.phaseLabel = evidenceError == nil ? "Export complete" : "Video exported"
      $0.progress = 1.0
      $0.finishedAt = Date()
      $0.completedParts = request.totalParts
      $0.completedDuration = renderDuration
      $0.isTerminal = true
      $0.canRevealOutput = true
    }
    debug("completed \(outputURL.lastPathComponent)", category: "export")
    endOutputScope()
    releaseSourceAccess(for: request)
    publishCurrentSession()
    isStatusPresented = true
    letScreenSleepIfIdle()
  }

  nonisolated private func measure<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
    #if DEBUG
    let start = ContinuousClock.now
    defer {
      let elapsed = start.duration(to: .now)
      NSLog("[perf] %@ took %@", name, String(describing: elapsed))
    }
    #endif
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
    var logMessage = message
    if case .keptElsewhere(let url, _) = error as? ExportError { keptMovieURL = url }
    if let keptMovieURL {
      logMessage = message.replacingOccurrences(of: keptMovieURL.path, with: keptMovieURL.lastPathComponent)
    }
    if category == .cancelled {
      appendLog("Export cancelled: \(logMessage)\n")
    } else {
      appendLog("Export failed: \(logMessage)\n")
    }
    appendStructuredLogEvent(
      category == .cancelled ? "export_cancelled" : "export_failed",
      fields: [
        "category": category.rawValue,
        "message": logMessage
      ]
    )
    debug(category == .cancelled ? "cancelled \(message)" : "failed \(message)", category: "export")
    changeSession {
      $0.phase = category == .cancelled ? .cancelled : .failed
      $0.phaseLabel = category == .cancelled ? "Export cancelled" : "Export failed"
      $0.finishedAt = Date()
      $0.failureReason = category == .cancelled
        ? (partialLost ? message : "Export cancelled. No partial video was saved.")
        : message
      $0.isTerminal = true
      if let keptMovieURL {
        $0.outputURL = keptMovieURL
        $0.canRevealOutput = true
      }
    }
    removeUnusedFolder(of: request)
    endOutputScope()
    releaseSourceAccess(for: request)
    publishCurrentSession()
    isStatusPresented = true
    letScreenSleepIfIdle()
  }

  /// The job ended early, by a stop or by `failure`, and a partial movie was kept.
  private func finishPartial(
    request: ExportRequest,
    outputURL: URL,
    savedDuration: Double,
    suggestedName: String?,
    missingFootage: [String],
    incompleteTelemetry: [String],
    failure: String?
  ) {
    if failure != nil { TescamTelemetry.recordExport(request, ok: false, evidence: .failed) }
    appendLog("\(failure.map { "Export failed: \($0)" } ?? "Export cancelled") — partial saved: \(outputURL.lastPathComponent)\n")
    appendStructuredLogEvent(
      failure == nil ? "export_cancelled" : "export_failed",
      fields: [
        "category": (failure == nil ? ExportFailureCategory.cancelled : .partRender).rawValue,
        "kept_partial": "1"
      ]
    )
    debug("\(failure == nil ? "cancelled" : "failed") (partial kept) \(outputURL.lastPathComponent)", category: "export")
    changeSession {
      $0.phase = failure == nil ? .cancelled : .failed
      $0.phaseLabel = failure == nil ? "Export cancelled — partial saved" : "Export failed — partial saved"
      $0.finishedAt = Date()
      $0.failureReason = failure ?? "Export cancelled. A partial video was saved."
      $0.isTerminal = true
      $0.outputURL = outputURL
      $0.canRevealOutput = true
      $0.savedDuration = savedDuration
      $0.suggestedPartialName = suggestedName
      $0.missingFootage = missingFootage
      $0.incompleteTelemetry = incompleteTelemetry
      $0.completedDuration = savedDuration
    }
    endOutputScope()
    releaseSourceAccess(for: request)
    publishCurrentSession()
    isStatusPresented = true
    if suggestedName != nil, let job = currentJob { onPartialNeedsName?(job) }
    letScreenSleepIfIdle()
  }

  /// Moves a partial movie to the place and name chosen for it afterwards. A file
  /// there is replaced only because the save panel has asked.
  func movePartial(_ job: ExportJobSnapshot, to url: URL) throws {
    guard url.standardizedFileURL != job.outputURL.standardizedFileURL else { return }
    var request = job.request
    protectLoadedSource?(&request)
    request.outputURL = url
    request.replacesExistingFile = fm.fileExists(atPath: url.path)
    if let problem = ExportDestinationCheck.recordingConflict(for: request) ?? ExportDestinationCheck.occupiedMessage(for: request) {
      throw ExportError.preparation(problem)
    }
    // Another drive needs a copy, which never replaces a file.
    if request.replacesExistingFile {
      if rename(job.outputURL.path, url.path) != 0 { try fm.moveItem(at: job.outputURL, to: url) }
    } else if ExclusiveMove.move(from: job.outputURL, to: url) != 0 {
      try fm.moveItem(at: job.outputURL, to: url)
    }
    // A movie that found no place had stayed in the hidden folder it was rendered in.
    let folder = job.outputURL.deletingLastPathComponent()
    if folder.lastPathComponent.hasPrefix(ExportLeftovers.folderPrefix) { _ = rmdir(folder.path) }
    if activeSession?.id == job.id {
      updateSession {
        $0.outputURL = url
        $0.suggestedPartialName = nil
      }
    } else if let index = exportHistory.firstIndex(where: { $0.id == job.id }) {
      exportHistory[index].outputURL = url
      exportHistory[index].suggestedPartialName = nil
    }
  }

  /// The export frame rate (#39): the highest accepted source rate across the
  /// rendered cameras of every selected clip set, else 36.027. See
  /// `ExportFrameRate` and the domain contract. Matching the footage's own
  /// rate keeps duplicated and skipped samples to a minimum: slower sources
  /// repeat a sample, none is dropped.
  nonisolated private func resolveExportFrameRate(
    for plan: ExportPlan, wait: ExportWait
  ) throws -> ExportFrameRate.Resolution {
    var rates: [Double?] = []
    let cameras = plan.cameraOrder.filter { plan.enabledCameras.contains($0) }
    for set in plan.sets {
      for camera in cameras {
        if cancelRequested { throw NativeMovieWriter.Cancelled() }
        guard let url = set.files[camera], !set.unreadableCameras.contains(camera) else { continue }
        if let indexed = set.frameRate(for: camera) {
          rates.append(indexed)
        } else {
          rates.append(try Self.probeNominalFrameRate(url: url, wait: wait))
        }
      }
    }
    return ExportFrameRate.resolve(rates)
  }

  /// Duration of the movie file as written, in seconds.
  nonisolated fileprivate static func movieDuration(at url: URL, wait: ExportWait? = nil) -> Double? {
    let asset = AVURLAsset(url: url)
    // A load that does not answer says as little as one that failed.
    return try? BlockingLoad.value(.duration, of: url, within: wait) {
      guard let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0 else { return nil }
      return duration.seconds
    }
  }

  nonisolated private static func probeNominalFrameRate(url: URL, wait: ExportWait) throws -> Double? {
    let asset = SourceAsset.open(url)
    return try BlockingLoad.value(.frameRate, of: url, within: wait) {
      guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let rate = try? await track.load(.nominalFrameRate), rate > 0 else { return nil }
      return Double(rate)
    }
  }

  private func updateSession(_ update: (inout MutableExportSession) -> Void) {
    guard activeSession != nil else { return }
    changeSession(update)
    publishCurrentSession()
  }

  /// Changes the session without telling anyone. An export that ends gives back its
  /// access to the files first and then publishes its result once.
  private func changeSession(_ update: (inout MutableExportSession) -> Void) {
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
    if screenHold == nil { screenHold = ScreenAwake.shared.hold() }
  }

  /// Gives up the hold unless another export has already started.
  private func letScreenSleepIfIdle() {
    if !isExporting { endBackgroundTime() }
    guard !isExporting else { return }
    screenHold?.release()
    screenHold = nil
  }

  /// Earlier versions made an empty folder in the temporary folder for each export.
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
        _ = rmdir(entry.path)
      }
    }
  }

  nonisolated private func appendStructuredLogEvent(_ name: String, fields: [String: String] = [:]) {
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

  /// The main and the export thread both write here, so a line takes its place in the
  /// file and in the log that is shown at the same moment. Internal for the tests.
  nonisolated func appendLog(_ text: String) {
    appendLogToFile(text)
    runOnMain { self.showWaitingLog() }
  }

  private func showWaitingLog() {
    let text = Self.logFileQueue.sync {
      defer { waitingLog = "" }
      return waitingLog
    }
    // An earlier call may have shown this line already.
    guard !text.isEmpty else { return }
    if logFileFailed.value, let logDefaults, !logDefaults.bool(forKey: Self.unavailableLogKey) {
      logDefaults.set(true, forKey: Self.unavailableLogKey)
    }
    log.append(text)
    if log.count > Self.shownLogLength {
      log = String(log.suffix(Self.shownLogLength))
    }
  }

  /// Most characters of a log that are kept in memory and shown on the Mac.
  private static let shownLogLength = 60000

  /// Every attempt that is not refused outright has a log of its own.
  private func startLog() {
    log = ""
    let started = Self.logFileQueue.sync {
      waitingLog = ""
      do {
        try fm.createDirectory(at: logFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: logFileURL, options: .atomic)
        return true
      } catch {
        return false
      }
    }
    logFileFailed.value = !started
    logDefaults?.set(!started, forKey: Self.unavailableLogKey)
  }

  nonisolated private func appendLogToFile(_ text: String) {
    // Waits for the write, so every line is on disk before the job can settle.
    Self.logFileQueue.sync {
      waitingLog.append(text)
      guard !logFileFailed.value else { return }
      do {
        let handle = try FileHandle(forWritingTo: logFileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
      } catch {
        logFileFailed.value = true
      }
    }
  }

  /// Where the bar stands when only the evidence files are left. That step reads
  /// the movie and every used clip in full, so it needs a visible share.
  nonisolated private static let evidenceProgressStart = 0.85

  /// Fits the movie's progress (0.10 to 0.98) before that share, if there is one.
  nonisolated private func movieProgress(_ progress: Double, plan: ExportPlan) -> Double {
    guard plan.evidenceFiles else { return progress }
    return 0.10 + (progress - 0.10) * (Self.evidenceProgressStart - 0.10) / 0.88
  }

  nonisolated private func renderProgress(completed: Double, total: Double) -> Double {
    guard total > 0 else { return 0.10 }
    let clamped = min(max(completed / total, 0), 1)
    return 0.10 + (0.80 * clamped)
  }

  /// At once on the main thread, otherwise in the order of the calls.
  nonisolated private func runOnMain(_ block: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread {
      MainActor.assumeIsolated(block)
    } else {
      let runLoop = CFRunLoopGetMain()
      CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated(block) }
      CFRunLoopWakeUp(runLoop)
    }
  }

  nonisolated private func debug(_ message: String, category: String) {
    runOnMain { self.debugLog?.record(message, category: category) }
  }
}

nonisolated private struct TimelineFrameContext {
  let clipIndex: Int?
  let set: ClipSet?
  let localSeconds: Double
}

nonisolated private struct TimelineFrameSegment {
  let clipIndex: Int
  let set: ClipSet
  let sourceStartSeconds: Double
  let renderStartSeconds: Double
  let duration: Double

  var renderEndSeconds: Double {
    renderStartSeconds + duration
  }
}

nonisolated private struct NativeFilterGraphSummary {
  let steps: [String]

  init(plan: ExportPlan) {
    var steps = ["read", "scale", "stack", "overlay"]
    if plan.overlayOptions.telemetryHUD {
      steps.append("telemetry")
    }
    steps.append(plan.preset == .maxQualityH264 ? "h264" : "hevc")
    self.steps = steps
  }

  var description: String {
    steps.joined(separator: " -> ")
  }
}

nonisolated private struct ExportRenderMetrics {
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

nonisolated private struct TimelineFrameProvider {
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
          duration: resolved.duration
        )
      )
      renderStartSeconds += resolved.duration
    }

    return segments
  }

  func context(for renderSeconds: Double) -> TimelineFrameContext {
    guard !segments.isEmpty else {
      return TimelineFrameContext(clipIndex: nil, set: nil, localSeconds: 0)
    }

    let clamped = max(0, min(renderSeconds, totalDuration))
    if clamped >= totalDuration, let segment = segments.last {
      return TimelineFrameContext(
        clipIndex: segment.clipIndex,
        set: segment.set,
        localSeconds: segment.sourceStartSeconds + segment.duration
      )
    }

    let index = max(0, min(segments.count - 1, upperBound(in: segmentStartSeconds, for: clamped) - 1))
    let segment = segments[index]
    let localSeconds = segment.sourceStartSeconds + clamped - segment.renderStartSeconds
    return TimelineFrameContext(
      clipIndex: segment.clipIndex,
      set: segment.set,
      localSeconds: localSeconds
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

nonisolated private struct TimelineFrameLayout {
  let plan: CameraLayoutPlan
  let tileCameras: [Camera]
  /// Core Graphics coordinates have their origin at the lower left.
  let boundsByCamera: [Camera: CGRect]
  /// Metal viewports have their origin at the upper left.
  let metalBoundsByCamera: [Camera: CGRect]

  var cameraOrder: [Camera] { plan.renderOrder }
  var canvasSize: CGSize { plan.canvasSize }
  var fullCanvasSize: CGSize? { plan.fullCanvasSize }
  var usesSixCells: Bool { plan.kind == .sixUp }

  /// The grid follows the cameras of the clip sets that are exported, never the
  /// rest of the library or the camera switches.
  static func build(
    sets: [ClipSet],
    enabledCameras: Set<Camera>,
    maximumSide: Int
  ) throws -> TimelineFrameLayout {
    let present = Set(sets.flatMap { $0.files.keys })
    let probe = TimelineFrameSizeProbe(sets: sets)
    let cells = CameraLayoutPlan.build(
      requestedProfile: .auto, detectedCameras: present, enabledCameras: [], naturalSizes: [:]
    ).renderOrder
    // Only cameras that are exported decide the cell and canvas size. A camera
    // switched off stays a black cell, but its (possibly larger) recording must
    // not keep the canvas big: that made "switch the camera off" useless against
    // an oversized canvas. With no exported camera present, every recording counts.
    let exported = enabledCameras.intersection(present)
    let sizing = exported.isDisjoint(with: cells) ? present : exported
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
      requestedProfile: .auto,
      detectedCameras: present,
      enabledCameras: [],
      naturalSizes: sizes,
      maximumSide: maximumSide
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
      plan: plan,
      tileCameras: sizedCells.isEmpty ? plan.renderOrder : sizedCells,
      boundsByCamera: bounds,
      metalBoundsByCamera: metalBounds
    )
  }
}

nonisolated private struct TimelineFrameSizeProbe {
  let sets: [ClipSet]

  func tileSize(for cameras: [Camera]) -> CGSize {
    var maxWidth: CGFloat = 1
    var maxHeight: CGFloat = 1
    var foundVideo = false

    for set in sets {
      for camera in cameras where !set.unreadableCameras.contains(camera) {
        if let naturalSize = set.naturalSize(for: camera), naturalSize.width > 0, naturalSize.height > 0 {
          maxWidth = max(maxWidth, naturalSize.width)
          maxHeight = max(maxHeight, naturalSize.height)
          foundVideo = true
          continue
        }

        guard let url = set.file(for: camera) else { continue }
        let asset = SourceAsset.open(url, preciseTiming: true)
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

  /// The largest width and height of each camera over all sets. A clip that could
  /// not be read has only a made-up size, so it does not count.
  func naturalSizes(for cameras: [Camera]) -> [Camera: CGSize] {
    var sizes: [Camera: CGSize] = [:]
    for set in sets {
      for camera in cameras where !set.unreadableCameras.contains(camera) {
        guard let size = set.naturalSize(for: camera), size.width > 0, size.height > 0 else { continue }
        let known = sizes[camera] ?? size
        sizes[camera] = CGSize(width: max(known.width, size.width), height: max(known.height, size.height))
      }
    }
    return sizes
  }
}

nonisolated enum AssetVideoTrackLoader {
  static func presentationSize(for asset: AVURLAsset) -> CGSize? {
    BlockingLoad.value {
      guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
      let size = PreviewOrientation.displayedSize(natural: natural, transform: transform)
      return size == .zero ? nil : size
    }
  }
}

/// A decoded picture of a clip.
nonisolated struct ClipPicture {
  /// Nil when the sample holds no picture.
  let pixels: CVPixelBuffer?
  /// The time in the clip from which it is shown.
  let shownFrom: Double
}

/// Reads the pictures of one clip in order. Both exports and the playback preview
/// read through this type, so the same moment looks the same in all of them.
///
/// Every picture is decoded once, which is far cheaper than asking for single
/// moments. The calls block, and nothing here is locked: a reader belongs to one
/// decode thread or serial queue at a time.
nonisolated final class ClipPictureReader: @unchecked Sendable {
  static var pixelSettings: [String: Any] {
    [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
  }
  /// Pictures that Metal can sample without a copy.
  static var metalSettings: [String: Any] {
    pixelSettings.merging([
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
    ]) { $1 }
  }

  let url: URL
  private let settings: [String: Any]
  private let bound: CGSize
  private let leadIn: Double
  /// The limits of an export; the preview has none.
  private let wait: ExportWait?
  /// Why the clip was given up while loading. That says nothing about the clip.
  private(set) var interruption: Error?
  private var videoTrack: AVAssetTrack?
  private var reader: AVAssetReader?
  private var output: AVAssetReaderOutput?
  private var pending: CMSampleBuffer?
  private var lastTime = -1.0
  /// Seconds from the start of the clip to its first picture.
  private var firstPictureStart = 0.0
  /// What the samples read so far cover.
  private(set) var hold = ExportSampleHold()
  /// Where the clip was opened.
  private(set) var position = 0.0
  /// Set when the clip cannot be opened. Opening a damaged clip again for every
  /// frame costs far more than the frame is worth.
  private(set) var isUnreadable = false
  /// What the system reported when it could not open or finish the clip.
  private(set) var failure: String?
  /// The pictures are smaller than the clip's own size.
  private(set) var isReduced = false

  /// `bound` limits the size of the pictures (`.zero` = the clip's own size).
  /// Reading starts `leadIn` seconds before the wanted time.
  init(url: URL, settings: [String: Any], bound: CGSize = .zero, leadIn: Double = 0, wait: ExportWait? = nil) {
    self.wait = wait
    self.url = url
    self.settings = settings
    self.bound = bound
    self.leadIn = leadIn
  }

  /// The first-picture allowance always starts at the beginning of the clip.
  func open(at seconds: Double) {
    close()
    lastTime = -1
    position = seconds
    hold = ExportSampleHold()
    defer { isUnreadable = reader == nil }
    let asset = SourceAsset.open(url)
    let found: ExportVideoTrack.Found?
    do {
      found = try ExportVideoTrack.load(from: asset, wait: wait)
    } catch {
      interruption = error
      return
    }
    guard let (track, pictureStart, usualInterval) = found,
          let newReader = try? AVAssetReader(asset: asset) else { return }
    firstPictureStart = pictureStart
    // Upright pictures whatever the track's transform: orientation is applied once, here.
    let made: (output: AVAssetReaderOutput, reduced: Bool)
    do {
      made = try PreviewOrientation.makeReaderOutput(
        track: track, settings: settings, bound: bound, url: url, wait: wait
      )
    } catch {
      interruption = error
      return
    }
    let (newOutput, reduced) = made
    newOutput.alwaysCopiesSampleData = false
    guard newReader.canAdd(newOutput) else { return }
    newReader.add(newOutput)
    // A trim can start on the last picture of a slow clip. Start far enough
    // back to see that picture even if the reader would skip a partial sample.
    let slow = (usualInterval ?? 0) > ExportSampleHold.normalEndGrace
    let begin = seconds - (slow ? max(leadIn, ExportSampleHold.maximumHold) : leadIn)
    if begin > 0.05 {
      newReader.timeRange = CMTimeRange(
        start: CMTime(seconds: begin, preferredTimescale: 600),
        duration: .positiveInfinity
      )
    }
    guard newReader.startReading() else {
      failure = newReader.error?.localizedDescription
      return
    }
    videoTrack = track
    reader = newReader
    output = newOutput
    isReduced = reduced
  }

  func close() {
    reader?.cancelReading()
    videoTrack = nil
    reader = nil; output = nil; pending = nil
  }

  /// Only a possible hole needs a pass over the sample times. Do it once for
  /// this reader, without decoding any pictures or trusting the stated rate.
  private func measureSpacing(ifGap interval: Double?) {
    guard hold.usualInterval == nil, let videoTrack, let interval,
          interval > ExportSampleHold.normalEndGrace else { return }
    hold.usualInterval = ExportVideoTrack.pictureLength(of: videoTrack)
  }

  /// The next picture on the way to `target`, or nil when there is no newer one for
  /// it. A picture counts as due `slack` seconds before its time.
  func next(for target: Double, slack: Double = 1.0 / 120.0) -> ClipPicture? {
    guard let reader, let output, hold.ending == .none else { return nil }
    while true {
      guard let sample = pending ?? output.copyNextSampleBuffer() else {
        measureSpacing(ifGap: hold.interval)
        hold.markEnded(failed: reader.status != .completed)
        failure = reader.error?.localizedDescription
        return nil
      }
      pending = nil
      let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
      // Time without pictures can be announced by an empty sample, or before the
      // first picture by a black one that the system made up.
      guard pts.isFinite, CMSampleBufferGetNumSamples(sample) > 0,
            hold.lastPTS != nil || pts >= firstPictureStart - 0.001 else { continue }
      guard hold.mayShow(pts: pts, at: target, slack: slack) else {
        pending = sample // a later picture; the next call looks at it again
        if let last = hold.lastPTS { measureSpacing(ifGap: pts - last) }
        hold.nextPTS = pts
        return nil
      }
      lastTime = min(pts, target)
      let duration = CMSampleBufferGetDuration(sample).seconds
      hold.recordSample(pts: pts, duration: duration.isFinite ? duration : nil)
      return ClipPicture(
        pixels: CMSampleBufferGetImageBuffer(sample),
        shownFrom: pts > target + slack ? target : pts
      )
    }
  }

  /// The newest picture for `target` that was not handed out before. Moves forward;
  /// only a jump back opens the clip again.
  func newest(for target: Double) -> ClipPicture? {
    if !isUnreadable, reader == nil || target < lastTime - 0.001 { open(at: target) }
    var newest: ClipPicture?
    while let picture = next(for: target) { newest = picture }
    return newest
  }

  /// Why the clip has no picture for `target`, once `next` has gone there; nil when
  /// the last picture is still valid.
  func loss(at target: Double) -> ExportSourceLoss? {
    if isUnreadable { return .unreadable }
    let loss = hold.loss(at: target)
    // Opened behind the first picture, a wait for the next one is no late start.
    return loss == .notStarted && position > firstPictureStart + 0.001 ? .hole : loss
  }

  /// The black stretch before the next picture, once that picture has been read.
  var hole: Range<Double>? {
    guard hold.ending == .none, let next = hold.nextPTS else { return nil }
    let start: Double
    if hold.lastPTS != nil {
      guard let end = hold.coverageEnd else { return nil }
      start = end
    } else if position <= firstPictureStart + 0.001 {
      start = 0
    } else {
      // The picture before the opened position is not known and could still be valid.
      start = position + ExportSampleHold.fallbackInterval + ExportSampleHold.normalEndGrace
    }
    return next > start + 0.001 ? start..<next : nil
  }
}

/// The pictures of one clip for an export, each turned into a `Picture`: an image
/// for the processor path or a texture for the graphics path.
nonisolated private final class SequentialExportDecoder<Picture>: @unchecked Sendable {
  private let reader: ClipPictureReader
  private let convert: (CVPixelBuffer) -> Picture?
  private var current: Picture?
  /// Why the last `picture(at:)` call had no valid picture, if it was a loss of
  /// coverage rather than a picture that could not be converted.
  private(set) var loss: ExportSourceLoss?
  /// What the reader reported when it could not open or finish the clip.
  var failure: String? { reader.failure }
  var interruption: Error? { reader.interruption }

  init(url: URL, settings: [String: Any], wait: ExportWait?, convert: @escaping (CVPixelBuffer) -> Picture?) {
    // Opened in the middle of a clip with this lead, the decoder holds the same
    // picture as one that has read all of it, also just after the clip's last sample.
    reader = ClipPictureReader(url: url, settings: settings, leadIn: 0.5, wait: wait)
    self.convert = convert
  }

  /// The picture at `target` seconds. Returns nil, with `loss` set, where the clip
  /// has none.
  func picture(at target: Double) -> Picture? {
    if let newest = reader.newest(for: target) {
      // A picture that cannot be converted leaves none, rather than the previous one.
      current = newest.pixels.flatMap(convert)
    }
    loss = reader.loss(at: target)
    return loss == nil ? current : nil
  }

  func tearDown() {
    reader.close()
    current = nil
  }
}

nonisolated private enum ExportImage {
  static func make(from pixelBuffer: CVPixelBuffer) -> CGImage? {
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
  /// The clip's samples ran out; `at` is where the last one ended, without the
  /// hold. Nil when the clip had ended before the first requested time.
  case ended(at: Double?)
  /// The reader failed part-way (truncated or damaged media) after `at`; nil when
  /// it gave no sample at all.
  case failed(at: Double?)
  /// The clip's first picture comes later than a normal hold covers.
  case notStarted
  /// The clip goes on later: its next picture comes after the last one has run out.
  case hole
  /// A sample was decoded but could not be turned into a picture.
  case notConverted

  /// Name in the evidence manifest.
  var reason: String {
    switch self {
    case .unreadable: return "unreadable"
    case .ended: return "ended"
    case .failed: return "failed"
    case .notStarted: return "not_started"
    case .hole: return "hole"
    case .notConverted: return "not_converted"
    }
  }
}

/// The picture track of a clip, for a reader.
nonisolated enum ExportVideoTrack {
  /// The track, the seconds that pass before its first picture (a track that starts
  /// late begins with empty segments), and how long a picture lasts on average.
  typealias Found = (track: AVAssetTrack, firstPictureStart: Double, usualInterval: Double?)

  /// Blocks while the file is read: call it from a decode or export thread.
  static func load(from asset: AVURLAsset, wait: ExportWait?) throws -> Found? {
    try BlockingLoad.value(.videoTrack, of: asset.url, within: wait) { await find(in: asset) }
  }

  static func find(in asset: AVAsset) async -> Found? {
    guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
    let segments = (try? await track.load(.segments)) ?? []
    let leading = segments.prefix { $0.isEmpty }.last?.timeMapping.target.end.seconds ?? 0
    let rate = Double((try? await track.load(.nominalFrameRate)) ?? 0)
    return (track, leading.isFinite ? leading : 0, rate > 0 ? 1 / rate : nil)
  }

  /// A cursor reads the timing table in display order, including samples on
  /// either side of a trim. Bound the work even on a damaged table.
  static func pictureLength(of track: AVAssetTrack) -> Double {
    pictureTiming(of: track)?.usual ?? ExportSampleHold.fallbackInterval
  }

  static func pictureTiming(of track: AVAssetTrack) -> (last: Double, usual: Double)? {
    guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else { return nil }
    var previous = cursor.presentationTimeStamp.seconds
    var steps: [Double] = []
    for _ in 0..<(600 * 240) {
      guard cursor.stepInPresentationOrder(byCount: 1) == 1 else { break }
      let current = cursor.presentationTimeStamp.seconds
      steps.append(current - previous)
      previous = current
    }
    return (previous, ExportSampleHold.pictureLength(steps: steps))
  }
}

/// When a decoded sample may stay on screen. While a clip is being read, the
/// newest sample is held until the next one arrives (normal playback of any
/// frame rate). Before a hole, at the end of the clip and after a failure, the
/// last sample covers only its own duration, so a short, truncated or failed
/// camera never shows a stale picture past its real coverage.
nonisolated struct ExportSampleHold {
  enum Ending: Equatable { case none, ended, failed }

  /// Hold used when a sample has no duration and no neighbour to measure:
  /// the slowest accepted export rate (12 fps).
  static let fallbackInterval = 1.0 / 12.0

  /// Normal end grace (fixtures/domain/end_grace.json): once a clip ends or
  /// fails, or before a hole, its last sample is held this much longer as an
  /// ordinary hold, so per-camera duration differences of tens of milliseconds
  /// never show a black frame. Past it the cell is black and the interval is reported.
  static let normalEndGrace = 0.25
  static let longestInterval = 1.0
  static let maximumHold = longestInterval + normalEndGrace

  /// Whether `target` has reached the exclusive `end`.
  static func reaches(_ target: Double, end: Double) -> Bool {
    if target >= end { return true }
    // An inferred length such as 7.65 - 7.6 can round an end just above the moment it stands for.
    return target.isFinite && end.isFinite && end - target <= 4 * end.ulp
  }

  /// The lower middle spacing of distinct pictures. A long gap must never
  /// become the usual spacing, even when there are more gaps than short steps.
  static func pictureLength(steps: [Double]) -> Double {
    let usual = steps.filter { $0 > 0 && $0 <= longestInterval + 0.001 }.sorted()
    guard !usual.isEmpty else { return fallbackInterval }
    return min(usual[(usual.count - 1) / 2], longestInterval)
  }

  private(set) var lastPTS: Double?
  private(set) var interval: Double?
  /// Time between the last two samples.
  private var spacing: Double?
  private(set) var ending: Ending = .none
  /// Measured from the whole track when the reader encounters a possible hole.
  var usualInterval: Double?
  /// The sample after the last one, once it has been read.
  var nextPTS: Double?

  /// Whether the sample at `pts` is the picture for `target`. The first sample is
  /// also shown a little early, by no more than the grace at the end of a clip, so
  /// a small offset at its start is no black flash.
  func mayShow(pts: Double, at target: Double, slack: Double = 1.0 / 120.0) -> Bool {
    if pts <= target + 0.000001 { return true }
    guard let lastPTS else { return pts <= Self.normalEndGrace }
    // Frame rounding is safe between adjacent pictures. It must never pull
    // the first picture after a gap back into the gap.
    return pts <= target + slack && pts - lastPTS <= Self.normalEndGrace
  }

  mutating func recordSample(pts: Double, duration: Double?) {
    if let duration, duration.isFinite, duration > 0 {
      interval = duration
    } else if let lastPTS, pts > lastPTS {
      interval = pts - lastPTS
    }
    if let lastPTS, pts > lastPTS, pts - lastPTS <= Self.longestInterval { spacing = pts - lastPTS }
    lastPTS = pts
    nextPTS = nil
  }

  mutating func markEnded(failed: Bool) {
    ending = failed ? .failed : .ended
  }

  /// How long the last sample is the picture of its own time. A file can state any
  /// length for it, above all before a hole or in a damaged clip. It lasts no longer
  /// than a picture normally does in this clip.
  private var lastLength: Double {
    if ending != .none, let interval, interval <= Self.normalEndGrace { return interval }
    if let usualInterval {
      if ending == .none { return usualInterval }
      // Keep a real end that differs a little from the usual length.
      if let interval, interval <= min(usualInterval + Self.normalEndGrace, Self.longestInterval) + 0.001 {
        return min(interval, Self.longestInterval)
      }
      return usualInterval
    }
    let longest = spacing.map { max($0, Self.fallbackInterval) } ?? Self.fallbackInterval
    return min(interval ?? Self.fallbackInterval, longest)
  }

  /// Where the last sample ended; nil while still reading or without a sample.
  var streamEnd: Double? {
    guard ending != .none, let lastPTS else { return nil }
    return lastPTS + lastLength
  }

  /// Seconds up to which the held sample is valid; nil without a sample, and while
  /// no end or hole is known after it.
  var coverageEnd: Double? {
    guard let lastPTS else { return nil }
    let end = lastPTS + lastLength + Self.normalEndGrace
    if ending == .none, nextPTS.map({ $0 <= end + 0.001 }) ?? true { return nil }
    return end
  }

  func covers(_ target: Double) -> Bool {
    guard lastPTS != nil else { return false }
    guard let end = coverageEnd else { return true }
    return target < end && !Self.reaches(target, end: end)
  }

  func loss(at target: Double) -> ExportSourceLoss? {
    if covers(target) { return nil }
    switch ending {
    case .none: return lastPTS == nil ? .notStarted : .hole
    case .ended: return .ended(at: streamEnd)
    case .failed: return .failed(at: streamEnd)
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

  /// Why the plan already leaves a camera black, and from which second of the clip set
  /// on; nil when it expects pictures to the end of the set.
  static func planned(
    in set: ClipSet, camera: Camera, tolerance: Double = ExportSampleHold.normalEndGrace
  ) -> (reason: Reason, from: Double)? {
    if set.files[camera] == nil { return (reason: .absent, from: 0) }
    if set.unreadableCameras.contains(camera) { return (reason: .unreadable, from: 0) }
    guard let duration = set.cameraDurations[camera], duration < set.duration - tolerance else { return nil }
    return (reason: .ended, from: max(0, duration) + tolerance)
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
      guard let black = Self.planned(in: set, camera: camera, tolerance: tolerance) else { continue }
      let from = max(localStart, black.from)
      guard localEnd > from + 0.001 else { continue }
      result.append(ExportCoverageGap(
        camera: camera,
        start: renderStart + (from - localStart),
        end: renderStart + (localEnd - localStart),
        reason: black.reason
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

/// A decoded picture as a texture without a copy. The texture is only valid while
/// `retainedTexture` lives.
nonisolated struct DecodedMetalFrame {
  let texture: MTLTexture
  let retainedTexture: CVMetalTexture

  init?(_ pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache) {
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    guard width > 0, height > 0 else { return nil }
    var made: CVMetalTexture?
    let status = CVMetalTextureCacheCreateTextureFromImage(
      kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &made
    )
    guard status == kCVReturnSuccess, let made, let texture = CVMetalTextureGetTexture(made) else { return nil }
    self.texture = texture
    retainedTexture = made
  }
}

/// Owns everything the GPU reads or writes for one composited frame: the input
/// texture wrappers, the target wrapper and the command buffer. Core Video may
/// recycle a texture's backing store once its wrapper is released, so the
/// wrappers live exactly as long as this object, and releasing it waits for the
/// command buffer. That makes cancellation, errors and teardown safe without
/// every exit path having to remember to wait.
nonisolated private final class PendingMetalComposite: @unchecked Sendable {
  let commandBuffer: MTLCommandBuffer
  /// The cameras with a picture in this frame.
  let cameras: Set<Camera>
  private var retainedTextures: [CVMetalTexture]
  private var retainedTarget: CVMetalTexture?
  private let injectedFailure: Bool

  init(
    commandBuffer: MTLCommandBuffer, cameras: Set<Camera>, retainedTextures: [CVMetalTexture],
    retainedTarget: CVMetalTexture, injectedFailure: Bool = false
  ) {
    self.commandBuffer = commandBuffer
    self.cameras = cameras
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

/// GPU export compositor: decodes each camera to a zero-copy Metal texture and
/// composites the grid into the output pixel buffer with a single Metal render
/// pass — replacing the CoreGraphics per-frame CPU composite. Decode (hardware
/// VideoToolbox), composite (GPU), and encode (hardware HEVC) are all off the
/// CPU; only the small HUD text overlay stays on CoreGraphics.
nonisolated private final class MetalExportCompositor: @unchecked Sendable {
  static var decodeModeDescription: String {
    "serial"
  }

  private let commandQueue: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let sampler: MTLSamplerState
  private let vertexBuffer: MTLBuffer
  private let textureCache: CVMetalTextureCache
  private let decodeActivity = DecodeActivity()
  /// Most cameras read at the same time so far.
  var peakConcurrentDecodes: Int { decodeActivity.peak }
  private var decoders: [URL: SequentialExportDecoder<DecodedMetalFrame>] = [:]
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

    self.commandQueue = queue
    self.pipeline = pipeline
    self.sampler = sampler
    self.vertexBuffer = vertexBuffer
    self.textureCache = cache
  }

  /// Composites the requested cameras into `outputBuffer`. Returns nil if the
  /// buffer can't be wrapped, in which case the caller uses the CPU path.
  /// Cameras with no valid picture (unreadable, not started, in a hole, ended, failed) are left as
  /// black cells and reported through `onSourceBlack`; any other missing frame
  /// returns nil so the CPU path can try.
  func composite(
    requests: [FrameImageRequest],
    into outputBuffer: CVPixelBuffer,
    wait: ExportWait?,
    injectFailure: Bool = false,
    onSourceBlack: (FrameImageRequest, ExportSourceLoss, String?) -> Void = { _, _, _ in }
  ) throws -> PendingMetalComposite? {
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

    let decoderRequests: [(decoder: SequentialExportDecoder<DecodedMetalFrame>, request: FrameImageRequest)] = requests.map { request in
      let decoder = decoders[request.url] ?? {
        let d = SequentialExportDecoder(
          url: request.url, settings: ClipPictureReader.metalSettings, wait: wait
        ) { [textureCache] in
          DecodedMetalFrame($0, cache: textureCache)
        }
        decoders[request.url] = d
        return d
      }()
      return (decoder, request)
    }

    var draws: [(index: Int, frame: DecodedMetalFrame, viewport: MTLViewport)] = []
    draws.reserveCapacity(decoderRequests.count)

    func makeDraw(index: Int, item: (decoder: SequentialExportDecoder<DecodedMetalFrame>, request: FrameImageRequest)) -> (index: Int, frame: DecodedMetalFrame, viewport: MTLViewport)? {
      decodeActivity.begin()
      defer { decodeActivity.end() }
      guard let frame = item.decoder.picture(at: item.request.seconds) else { return nil }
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
        // A camera with no valid picture (unreadable, in a hole, ended or failed) is a
        // black cell on the CPU path too, so sending the whole grid there every
        // frame would only double the decoders. Keep the grid on the GPU and
        // say which source lost coverage; never hold its last picture.
        if let interruption = item.decoder.interruption { throw interruption }
        if let loss = item.decoder.loss {
          onSourceBlack(item.request, loss, item.decoder.failure)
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
      cameras: Set(draws.map { decoderRequests[$0.index].request.camera }),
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
  /// Most buffers ever in flight (pending + encoder backlog).
  static let poolMaximumBuffers = 12
  /// What the buffers in flight may take together. The largest canvas is about
  /// 110 MiB per buffer, too much for an iPhone twelve times over.
  static let poolByteBudget = 600 * 1024 * 1024
  /// How long a wait without any buffer lasts before the cap grows by one.
  static let poolGrowthWait: TimeInterval = 1

  /// Cap on buffers in flight for a BGRA canvas. Allocation waits for a buffer to
  /// come back instead of growing past it.
  static func poolAllocationThreshold(width: Int, height: Int) -> Int {
    let bytesPerBuffer = max(1, width * height * 4)
    return min(poolMaximumBuffers, max(poolMinimumBuffers, poolByteBudget / bytesPerBuffer))
  }
}

/// The cap of one export. It is soft: the encoder holds frames back before it
/// returns the first, to reorder them, and a cap below that number would leave the
/// render waiting for a buffer that never comes back.
nonisolated struct FramePoolCap: Equatable {
  private(set) var buffers: Int
  private(set) var growth = 0
  /// How much of the current wait has already been answered with a buffer more.
  private var answeredWait: TimeInterval = 0

  init(buffers: Int) {
    self.buffers = buffers
  }

  init(width: Int, height: Int) {
    self.init(buffers: ExportMemoryPolicy.poolAllocationThreshold(width: width, height: height))
  }

  /// Call before waiting for the next buffer.
  mutating func startWait() {
    answeredWait = 0
  }

  /// Adds one buffer when the wait has lasted long enough since it began or since
  /// the last step, and says whether it did. The larger cap stays for the export.
  mutating func grow(after wait: FrameBufferWait) -> Bool {
    guard buffers < ExportMemoryPolicy.poolMaximumBuffers,
          wait.waited - answeredWait >= ExportMemoryPolicy.poolGrowthWait else { return false }
    answeredWait = wait.waited
    buffers += 1
    growth += 1
    return true
  }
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

/// A stretch of the movie in which a camera is black although its clip should
/// have covered it (#13), found while rendering.
nonisolated struct ExportSourceLossRecord: Equatable {
  let camera: Camera
  let setTimestamp: String
  let loss: ExportSourceLoss
  /// End of the clip's expected coverage, in seconds from the clip set's start.
  let expectedEnd: Double
  /// The first time in the clip that had no picture.
  let clipSeconds: Double
  /// What the reader reported, if anything.
  var detail: String?
  /// The black stretch on the movie's own clock.
  let start: Double
  var end: Double

  private var span: String { "from \(ExportCoverageGap.clock(start)) to \(ExportCoverageGap.clock(end))" }

  /// For the log: clip, moment in the clip and the interval in the movie.
  var message: String {
    let clip = "\(camera.displayName) camera in clip \(setTimestamp)"
    let what: String
    switch loss {
    case .unreadable:
      what = "could not be read"
    case .ended(let at?):
      what = String(format: "ended at %.1fs of %.1fs", at, expectedEnd)
    case .ended(nil):
      what = String(format: "had already ended before %.1fs of %.1fs", clipSeconds, expectedEnd)
    case .failed(let at?):
      what = String(format: "stopped decoding after %.1fs of %.1fs (damaged or truncated media)", at, expectedEnd)
    case .failed(nil):
      what = String(format: "could not be decoded at %.1fs of %.1fs", clipSeconds, expectedEnd)
    case .notStarted:
      what = String(format: "had no picture yet at %.1fs", clipSeconds)
    case .hole:
      what = String(format: "has a gap and no picture at %.1fs", clipSeconds)
    case .notConverted:
      what = String(format: "had a picture at %.1fs that could not be used", clipSeconds)
    }
    return "\(clip) \(what); black in the video \(span)."
  }

  /// For the result, where nobody has the log at hand.
  var summaryLine: String {
    let cause: String
    switch loss {
    case .unreadable: cause = "its recording could not be read"
    case .ended: cause = "its recording ended early"
    case .failed: cause = "its recording is damaged"
    case .notStarted: cause = "its recording started late"
    case .hole: cause = "its recording has a gap"
    case .notConverted: cause = "its picture could not be used"
    }
    return "\(camera.displayName): black \(span), \(cause)."
  }
}

nonisolated extension [ExportSourceLossRecord] {
  /// Most black stretches of one clip that the log gives a line each.
  static var maximumLogged: Int { 20 }

  /// Adds one black frame of a clip. It extends the stretch before it only when it
  /// follows at once and has the same cause, so a stretch never covers a picture the
  /// movie shows. All stretches are kept, because the evidence manifest lists them.
  /// The length of the clip bounds them: two stretches have a shown frame or another
  /// cause between them.
  mutating func note(_ loss: ExportSourceLossRecord) {
    guard let index = lastIndex(where: { $0.camera == loss.camera }) else {
      append(loss)
      return
    }
    let last = self[index]
    let tolerance = (loss.end - loss.start) / 2
    // A frame that is drawn a second time is already in the list.
    if loss.start < last.end - tolerance { return }
    if loss.start <= last.end + tolerance, loss.loss.reason == last.loss.reason {
      self[index].end = loss.end
    } else {
      append(loss)
    }
  }

  /// The stretches of a movie that ends at `movieSeconds`, for example because it was stopped.
  func within(movieSeconds: Double) -> [ExportSourceLossRecord] {
    filter { $0.start < movieSeconds - 0.001 }.map { record in
      var record = record
      record.end = Swift.min(record.end, movieSeconds)
      return record
    }
  }

  /// One line for the log about the stretches after the first `maximumLogged`.
  var unloggedMessage: String? {
    let rest = dropFirst(Self.maximumLogged)
    guard let first = rest.first, let last = rest.last else { return nil }
    let seconds = rest.reduce(0) { $0 + $1.end - $1.start }
    return "\(first.camera.displayName) camera in clip \(first.setTimestamp) has no picture in \(rest.count) more places, "
      + String(format: "%.1fs in all, ", seconds)
      + "between \(ExportCoverageGap.clock(first.start)) and \(ExportCoverageGap.clock(last.end)) in the video."
  }
}

/// Counters for one export, used for the log and for tests.
nonisolated struct ExportRenderStats: Equatable, Sendable {
  var metalFrames = 0
  var cpuFrames = 0
  /// Frames that went to the CPU because Metal decoding or texture wrapping failed.
  var decodeFallbackFrames = 0
  /// Frames whose GPU command buffer finished in error and were redrawn on the CPU.
  var gpuFailureFrames = 0
  var unreadableSources = Set<URL>()
  /// The black stretches of each clip that did not cover what it should have.
  var sourceLosses: [URL: [ExportSourceLossRecord]] = [:]
  var writerWaits = 0
  var writerWaitSeconds: Double = 0
  /// Most full-size decoded images held at once by the CPU path.
  var peakRetainedImages = 0
  /// Clips whose telemetry was read for the panel, and the most of them kept at once.
  var telemetrySourcesRead = 0
  var peakCachedTelemetrySources = 0
  /// Clips whose telemetry was wanted for the panel and is missing or stops early.
  var telemetryProblems: [TelemetryProblem] = []
  /// Clip readers of the CPU path that were still open after the last frame, and
  /// the most that were open for one.
  var openCPUDecoders = 0
  var peakOpenCPUDecoders = 0
  /// A telemetry message version newer than this app knows (the first one met).
  var unknownTelemetryVersion: UInt32?
  var poolWaits = 0
  /// Steps by which the cap on frame buffers grew, and the cap it ended at.
  var poolGrowth = 0
  var poolCap = 0
  /// Most cameras the GPU path read at the same time.
  var peakConcurrentDecodes = 0

  var summary: String {
    "perf fallback metal_frames=\(metalFrames) cpu_frames=\(cpuFrames) decode_fallback_frames=\(decodeFallbackFrames) gpu_failure_frames=\(gpuFailureFrames) unreadable_sources=\(unreadableSources.count) lost_sources=\(sourceLosses.count) writer_waits=\(writerWaits) writer_wait_ms=\(String(format: "%.1f", writerWaitSeconds * 1000)) pool_waits=\(poolWaits) pool_growth=\(poolGrowth) pool_cap=\(poolCap) peak_retained_images=\(peakRetainedImages)\n"
  }
}

/// Test seam: forces the failure paths that real hardware rarely takes.
nonisolated struct ExportFaultInjection: Sendable {
  /// Frame indexes (in composition order) whose GPU command buffer reports an error.
  var failGPUFrames = Set<Int>()
  /// Compose every frame on the CPU, as when no Metal device exists.
  var forceCPUComposite = false
  /// Make the CPU redraw after a GPU failure fail too.
  var failCPUFallback = false
  /// Cameras whose picture the CPU path cannot decode.
  var failCPUDecode = Set<Camera>()
  /// Once this many frames are appended the writer reports not-ready until the
  /// export is cancelled, as a stalled disk would.
  var writerNotReadyAfterFrames: Int?
  /// The writer fails for lack of space when it is given the frame after this many.
  var driveFullAfterFrames: Int?
  /// The writer takes every frame and fails for lack of space when it closes the file.
  var driveFullAtFinish = false
  /// A disposable home for the recovery notes of a test.
  var noteDirectory: URL?
  /// A source deadline and the grace period after Stop. Tests shorten them.
  var loadLimit = Duration.seconds(60)
  var stopGrace = Duration.seconds(15)
  /// Runs before a load of the export answers.
  var holdLoad: (@Sendable (ExportLoad, URL) async -> Void)?
  /// Takes the writer's answer that the file is finished, to give it late or never.
  var holdFinish: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
  /// Take a software encoder where the computer has no hardware one, as a virtual
  /// Mac does. The app itself always asks for hardware.
  var allowSoftwareEncoder = false
  /// The frame buffer pool never returns a buffer, so the render waits for one.
  var withholdPoolBuffers = false
  /// The cap the frame buffer pool starts at, instead of the one for the canvas.
  var initialPoolCap: Int?
  /// Called each time the render starts waiting on the pool (once per buffer).
  var onPoolWait: (@Sendable () -> Void)?
  /// Called before the telemetry of a clip is read for the engraved panel.
  var onTelemetryRead: (@Sendable (URL) -> Void)?
  /// Called when such a read ended early because the export was stopped.
  var onTelemetryReadStopped: (@Sendable (URL) -> Void)?
}

nonisolated private final class TimelineFrameComposer: @unchecked Sendable {
  let layout: TimelineFrameLayout
  let enabledCameras: Set<Camera>
  let overlayOptions: ExportOverlayOptions
  /// Only an engraved export needs a clock in the footage's time zone.
  private let engravedClock: EngravedClock?
  private var exportDecoders: [URL: SequentialExportDecoder<CGImage>] = [:]
  /// After a fallback the CPU decoders stay open for this many frames of the GPU
  /// path, so that failures in a row do not open the clips again each time.
  private static let framesBeforeRelease = 12
  private var framesSinceFallback = 0
  var stats = ExportRenderStats()
  var wait: ExportWait?
  var faults = ExportFaultInjection() {
    didSet {
      guard let start = faults.initialPoolCap else { return }
      poolCap = FramePoolCap(buffers: start)
      stats.poolCap = start
    }
  }
  private var poolCap: FramePoolCap
  /// Told the new cap each time it grows, for the export log.
  var onPoolGrowth: ((Int) -> Void)?
  /// Asked during every wait and during the read of a clip's telemetry. Once it is
  /// true, the frame ends with `NativeMovieWriter.Cancelled`.
  var shouldCancel: () -> Bool = { false }
  /// Clips that failed and were looked up on disk, and the first one that is gone.
  private var checkedSources = Set<URL>()
  private var missingSource: URL?
  private var composedFrames = 0
  // GPU compositor — composites the camera grid on the GPU. nil when no Metal
  // device is available, in which case the CoreGraphics CPU path is used.
  private let metalCompositor: MetalExportCompositor?
  private var telemetryCache: [URL: TelemetryTimeline] = [:]
  private var telemetryFailures: [URL: TelemetryProblem.Reason] = [:]
  /// Fonts and laid-out rows kept across frames of one export.
  private let telemetryPanel = TelemetryPanelRenderer()
  private let pixelBufferPool: CVPixelBufferPool?
  /// Notes every clip the render asks a frame from (for the evidence manifest).
  private let usage: EvidenceSourceUsage?

  init(
    layout: TimelineFrameLayout,
    enabledCameras: Set<Camera>,
    overlayOptions: ExportOverlayOptions = ExportOverlayOptions(),
    timeZone: TimeZone,
    usage: EvidenceSourceUsage? = nil
  ) {
    self.usage = usage
    self.engravedClock = overlayOptions.telemetryHUD ? EngravedClock(timeZone: timeZone) : nil
    self.layout = layout
    self.enabledCameras = enabledCameras
    self.overlayOptions = overlayOptions
    self.metalCompositor = MetalExportCompositor()
    let width = Int(layout.canvasSize.width.rounded(.up))
    let height = Int(layout.canvasSize.height.rounded(.up))
    let poolCap = FramePoolCap(width: width, height: height)
    self.poolCap = poolCap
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
    stats.poolCap = poolCap.buffers
  }

  var pipelineDescription: String {
    if metalCompositor != nil {
      return "composite=metal decode=\(MetalExportCompositor.decodeModeDescription)"
    }
    return "composite=coregraphics decode=cpu"
  }

  /// `endTime` is when the movie shows the next frame.
  func makePendingFrameBuffer(
    at localSeconds: Double,
    set: ClipSet?,
    presentationTime: CMTime,
    endTime: CMTime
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
      poolCap.startWait()
      var wait = FrameBufferWait()
      var announcedWait = false
      repeat {
        if faults.withholdPoolBuffers {
          status = kCVReturnWouldExceedAllocationThreshold
        } else {
          let auxiliary = [kCVPixelBufferPoolAllocationThresholdKey as String: poolCap.buffers] as CFDictionary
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
        if poolCap.grow(after: wait) {
          stats.poolGrowth = poolCap.growth
          stats.poolCap = poolCap.buffers
          onPoolGrowth?(poolCap.buffers)
        }
      } while true
    } else {
      status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
    }
    guard status == kCVReturnSuccess, let buffer else {
      throw NSError(domain: "Tescam", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate frame buffer."])
    }

    let imageRequests = frameImageRequests(set: set, localSeconds: localSeconds)

    // GPU path: composite the camera grid with Metal (no CPU pixel work), then
    // draw only the overlay (small HUD/timestamp text) with CoreGraphics.
    let metalRequests = imageRequests.map { request in
      FrameImageRequest(
        camera: request.camera,
        url: request.url,
        seconds: request.seconds,
        rect: layout.metalBoundsByCamera[request.camera] ?? request.rect
      )
    }

    let frameNumber = composedFrames
    composedFrames += 1
    // Both times are on the writer's clock, so a lost frame ends where the next one starts.
    let movieSpan = presentationTime.seconds..<endTime.seconds

    if !faults.forceCPUComposite, let metalCompositor {
      defer { stats.peakConcurrentDecodes = metalCompositor.peakConcurrentDecodes }
      if let composite = try metalCompositor.composite(
        requests: metalRequests,
        into: buffer,
        wait: wait,
        injectFailure: faults.failGPUFrames.contains(frameNumber),
        onSourceBlack: { [weak self] request, loss, detail in
          self?.recordSourceLoss(request, loss, detail: detail, set: set, movieSpan: movieSpan)
        }
      ) {
        if let missingSource {
          composite.drain()
          throw ExportSourceMissing(url: missingSource)
        }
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
                set: set, localSeconds: localSeconds, movieSpan: movieSpan, required: composite.cameras
              )
              return
            }
            self.stats.metalFrames += 1
            self.releaseCPUDecodersAfterFallback()
            if set != nil, self.overlayOptions.telemetryHUD {
              try self.withCGContext(for: buffer, width: width, height: height) { context in
                try self.drawOverlay(in: context, set: set, localSeconds: localSeconds)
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
      set: set, localSeconds: localSeconds, movieSpan: movieSpan
    )
    return PendingFrameBuffer(buffer: buffer, presentationTime: presentationTime, complete: {})
  }

  /// The plan already reports missing or unreadable cameras and the time
  /// beyond an indexed end. Keep every other black stretch in the result.
  fileprivate func recordSourceLoss(
    _ request: FrameImageRequest, _ loss: ExportSourceLoss, detail: String?, set: ClipSet?, movieSpan: Range<Double>
  ) {
    switch loss {
    case .unreadable, .failed:
      // A clip that is damaged stays a black cell. One that is gone stops the
      // render: its drive was disconnected, and the rest would be black as well.
      if checkedSources.insert(request.url).inserted, !ExportSourceMissing.isReachable(request.url) {
        missingSource = request.url
      }
    case .ended, .notStarted, .hole, .notConverted:
      break
    }
    if loss == .unreadable { stats.unreadableSources.insert(request.url) }
    // The index can round the end of a clip by a fraction of a millisecond.
    if let set, let planned = ExportCoverageGap.planned(in: set, camera: request.camera),
       request.seconds >= planned.from - 0.001 { return }
    let expectedEnd = set.map { $0.duration(for: request.camera) ?? $0.duration } ?? 0
    stats.sourceLosses[request.url, default: []].note(ExportSourceLossRecord(
      camera: request.camera,
      setTimestamp: set?.timestamp ?? "?",
      loss: loss,
      expectedEnd: expectedEnd,
      clipSeconds: request.seconds,
      detail: detail,
      start: movieSpan.lowerBound,
      end: movieSpan.upperBound
    ))
  }

  private func releaseCPUDecodersAfterFallback() {
    guard !exportDecoders.isEmpty else { return }
    framesSinceFallback += 1
    guard framesSinceFallback >= Self.framesBeforeRelease else { return }
    exportDecoders.values.forEach { $0.tearDown() }
    exportDecoders = [:]
    stats.openCPUDecoders = 0
  }

  /// `required` are cameras whose picture is known to exist. A frame without one of
  /// them would show a black cell for a recording that is fine, so it throws.
  private func renderOnCPU(
    buffer: CVPixelBuffer, width: Int, height: Int, imageRequests: [FrameImageRequest],
    set: ClipSet?, localSeconds: Double, movieSpan: Range<Double>,
    required: Set<Camera> = []
  ) throws {
    stats.cpuFrames += 1
    framesSinceFallback = 0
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

    let images = try images(for: imageRequests, set: set, movieSpan: movieSpan)
    stats.openCPUDecoders = exportDecoders.count
    if let missingSource { throw ExportSourceMissing(url: missingSource) }
    if let lost = imageRequests.first(where: { required.contains($0.camera) && images[$0.camera] == nil }) {
      throw NSError(domain: "Tescam", code: 8, userInfo: [
        NSLocalizedDescriptionKey: "The graphics processor failed, and the \(lost.camera.displayName) camera could not be drawn without it."
      ])
    }
    for request in imageRequests {
      guard let image = images[request.camera] else { continue }
      let fitted = AVMakeRect(aspectRatio: CGSize(width: image.width, height: image.height), insideRect: request.rect)
      context.draw(image, in: fitted)
    }
    try drawOverlay(in: context, set: set, localSeconds: localSeconds)
  }

  /// The per-camera frame requests for `set` at `localSeconds`. Cameras whose clip
  /// has ended by `localSeconds` are dropped (rendered black), and so are clips the
  /// scan could not read: the preview and the plan show those black, also when the
  /// file can be read again by now. Such a clip still counts as used.
  private func frameImageRequests(set: ClipSet?, localSeconds: Double) -> [FrameImageRequest] {
    guard let set else { return [] }
    var requests: [FrameImageRequest] = []
    requests.reserveCapacity(layout.cameraOrder.count)
    for camera in layout.cameraOrder {
      guard enabledCameras.contains(camera),
            let rect = layout.boundsByCamera[camera],
            let url = set.file(for: camera) else { continue }
      if let duration = set.duration(for: camera),
         ExportSampleHold.reaches(localSeconds, end: duration + ExportSampleHold.normalEndGrace) { continue }
      usage?.record(url: url, camera: camera, clipStart: set.date)
      if set.unreadableCameras.contains(camera) {
        stats.unreadableSources.insert(url)
        continue
      }
      requests.append(FrameImageRequest(camera: camera, url: url, seconds: localSeconds, rect: rect))
    }
    return requests
  }

  private func drawOverlay(in context: CGContext, set: ClipSet?, localSeconds: Double) throws {
    guard let set, let engravedClock else { return }
    // The same source choice as the preview and the evidence files.
    let choice = TelemetrySource.choose(for: set)
    _ = usage?.recordOverlaySource(for: set)
    let timeline = try choice.flatMap { try telemetryTimeline(for: $0.url) }
    let reading = TelemetryReading.resolve(timeline: timeline, source: choice, localSeconds: localSeconds)
    if let choice {
      let reason = telemetryFailures[choice.url] ?? (timeline?.stopped(before: localSeconds) == true ? .endedEarly : nil)
      if let reason, !stats.telemetryProblems.contains(where: { $0.url == choice.url }) {
        stats.telemetryProblems.append(TelemetryProblem(choice, clipStart: set.date, reason: reason))
      }
    }
    let rows = TelemetryPanelRow.rows(
      reading: reading,
      timestampText: engravedClock.text(set.date.addingTimeInterval(max(0, localSeconds))),
      mode: overlayOptions.telemetryHUDMode,
      speedUnit: overlayOptions.speedUnit
    )
    telemetryPanel.draw(rows: rows, canvas: layout.canvasSize, in: context)
  }

  /// Runs `body` with a CoreGraphics context bound to `buffer` (locked for the
  /// duration), for drawing the overlay on top of the GPU-composited frame.
  /// Throws when there is none: a frame without its overlay must not pass as complete.
  private func withCGContext(for buffer: CVPixelBuffer, width: Int, height: Int, _ body: (CGContext) throws -> Void) throws {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let baseAddress = CVPixelBufferGetBaseAddress(buffer),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
            data: baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ) else {
      throw NSError(domain: "Tescam", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create drawing context."])
    }
    try body(context)
  }

  /// Nil when the clip's telemetry cannot be read. A read that the user stopped throws:
  /// it says nothing about the clip, so nothing of it is kept.
  private func telemetryTimeline(for url: URL) throws -> TelemetryTimeline? {
    if let cached = telemetryCache[url] {
      return cached
    }
    if telemetryFailures[url] != nil {
      return nil
    }
    faults.onTelemetryRead?(url)
    do {
      let timeline = try TelemetryParser.parseTimeline(url: url, shouldStop: shouldCancel)
      // Export time only moves forward through clips, so earlier timelines are
      // dead weight; keep just the source being drawn.
      telemetryCache = [url: timeline]
      stats.telemetrySourcesRead += 1
      if stats.unknownTelemetryVersion == nil { stats.unknownTelemetryVersion = timeline.unknownVersion }
      stats.peakCachedTelemetrySources = max(stats.peakCachedTelemetrySources, telemetryCache.count)
      return timeline
    } catch TelemetryParserError.stopped {
      faults.onTelemetryReadStopped?(url)
      throw NativeMovieWriter.Cancelled()
    } catch {
      telemetryFailures[url] = TelemetryProblem.Reason(error)
      return nil
    }
  }

  private func images(
    for requests: [FrameImageRequest], set: ClipSet?, movieSpan: Range<Double>
  ) throws -> [Camera: CGImage] {
    // Release decoders for clips the render has advanced past, also where every
    // camera has ended and nothing is asked for.
    let activeURLs = Set(requests.map(\.url))
    for url in exportDecoders.keys where !activeURLs.contains(url) {
      exportDecoders.removeValue(forKey: url)?.tearDown()
    }
    guard !requests.isEmpty else { return [:] }

    // Decode each unique clip URL once (cameras in a frame share one time),
    // creating decoders up front so the worker closures never mutate the map.
    var secondsByURL: [URL: Double] = [:]
    var camerasByURL: [URL: [Camera]] = [:]
    for request in requests {
      secondsByURL[request.url] = max(0, request.seconds)
      camerasByURL[request.url, default: []].append(request.camera)
      if exportDecoders[request.url] == nil {
        exportDecoders[request.url] = SequentialExportDecoder(
          url: request.url, settings: ClipPictureReader.pixelSettings, wait: wait, convert: ExportImage.make
        )
      }
    }
    stats.peakOpenCPUDecoders = max(stats.peakOpenCPUDecoders, exportDecoders.count)

    let group = DispatchGroup()
    let decoded = LockedBox<[URL: CGImage]>([:])
    for (url, seconds) in secondsByURL {
      guard let decoder = exportDecoders[url] else { continue }
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        if let image = decoder.picture(at: seconds) { decoded.update { $0[url] = image } }
        group.leave()
      }
    }
    group.wait()
    // Before any loss is recorded: a load that was given up is not a missing picture.
    if let interruption = exportDecoders.values.lazy.compactMap(\.interruption).first { throw interruption }
    let imageByURL = decoded.value
    var lossByURL: [URL: (loss: ExportSourceLoss, detail: String?)] = [:]
    for url in secondsByURL.keys {
      // No valid picture: the cell stays black. The previous frame is never
      // carried over a decode miss or past the end of the clip.
      if imageByURL[url] == nil, let decoder = exportDecoders[url] {
        lossByURL[url] = (decoder.loss ?? .notConverted, decoder.failure)
      }
    }
    stats.peakRetainedImages = max(stats.peakRetainedImages, imageByURL.count)
    for request in requests {
      if let lost = lossByURL[request.url] {
        recordSourceLoss(request, lost.loss, detail: lost.detail, set: set, movieSpan: movieSpan)
      }
    }

    var results: [Camera: CGImage] = [:]
    for (url, cameras) in camerasByURL {
      guard let image = imageByURL[url] else { continue }
      for camera in cameras where !faults.failCPUDecode.contains(camera) { results[camera] = image }
    }
    return results
  }
}

/// The burned-in clock is the footage's own (index-time) zone, not the device's
/// current one, so it matches the evidence files after a zone change. The offset
/// tells the two passes of the hour apart that comes twice in autumn.
nonisolated struct EngravedClock {
  private let formatter: DateFormatter

  init(timeZone: TimeZone) {
    formatter = TelemetryClock.formatter("yyyy-MM-dd  HH:mm:ss xxx", timeZone: timeZone)
  }

  func text(_ date: Date) -> String {
    formatter.string(from: date)
  }
}

/// What the movie writer asks of the video encoder. It opens no encoder, so the tests
/// can read the settings of every platform on any Mac.
nonisolated enum MovieEncoderSettings {
  nonisolated enum Platform: CaseIterable {
    case mac, mobile, simulator

    static var current: Platform {
      #if os(macOS)
      return .mac
      #elseif targetEnvironment(simulator)
      return .simulator
      #else
      return .mobile
      #endif
    }
  }

  /// A Mac must encode in hardware: without one of these encoders the export fails instead
  /// of falling back to a slow one. An iPhone or iPad chooses its encoder by itself.
  static func specification(on platform: Platform, allowSoftwareEncoder: Bool) -> [String: Any]? {
    guard platform == .mac, !allowSoftwareEncoder else { return nil }
    return [
      kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
    ]
  }

  static func output(
    size: CGSize, preset: ExportPreset, frameRate: Double, allowSoftwareEncoder: Bool, platform: Platform = .current
  ) -> [String: Any] {
    let codec: AVVideoCodecType
    switch preset {
    case .maxQualityHEVC: codec = .hevc
    case .maxQualityH264: codec = .h264
    }

    var settings: [String: Any] = [
      AVVideoCodecKey: codec.rawValue,
      AVVideoWidthKey: Int(size.width.rounded(.up)),
      AVVideoHeightKey: Int(size.height.rounded(.up)),
      // Tag the output as Rec.709 SDR. The composited frames are sRGB-ish BGRA;
      // without explicit color properties the stream is untagged
      // and players guess, producing washed-out or oversaturated playback.
      AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
      ],
      AVVideoCompressionPropertiesKey: preset.nativeCompressionProperties(for: size, frameRate: frameRate)
    ]
    // The SDK has this key for the Mac only.
    #if os(macOS)
    if let specification = Self.specification(on: platform, allowSoftwareEncoder: allowSoftwareEncoder) {
      settings[AVVideoEncoderSpecificationKey] = specification
    }
    #endif
    return settings
  }
}

/// Not locked: only the export thread uses it.
nonisolated private final class NativeMovieWriter {
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private let frameRate: Double
  /// Keep the encoder alive until its callback, even when Stop has already
  /// returned. The callback can release its own writer and do nothing else.
  private static let finishing = LockedBox<[UUID: NativeMovieWriter]>([:])
  private var isStalled = false

  /// The movie is written in pieces of this length, so that a file that is cut off,
  /// because the drive is full or the system stopped the encoder, still plays up to
  /// its last whole piece. Finishing joins them into an ordinary movie. Shorter
  /// pieces slow down an external drive.
  static let pieceSeconds = 10.0
  static let firstPieceSeconds = 2.0

  init(
    outputURL: URL, size: CGSize, preset: ExportPreset, frameRate: Double = 30.0,
    allowSoftwareEncoder: Bool = false, metadata: [AVMetadataItem] = []
  ) throws {
    self.frameRate = frameRate
    writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
    writer.metadata = metadata
    writer.movieFragmentInterval = CMTime(seconds: Self.pieceSeconds, preferredTimescale: 600)
    writer.initialMovieFragmentInterval = CMTime(seconds: Self.firstPieceSeconds, preferredTimescale: 600)

    let settings = MovieEncoderSettings.output(
      size: size, preset: preset, frameRate: frameRate, allowSoftwareEncoder: allowSoftwareEncoder
    )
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

  /// Whether the encoder this writer would use takes a picture of this size.
  static func canEncode(_ preset: ExportPreset, width: Int32, height: Int32) -> Bool {
    let specification = MovieEncoderSettings.specification(on: .current, allowSoftwareEncoder: false)
    var created: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: nil, width: width, height: height,
      codecType: preset == .maxQualityH264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
      encoderSpecification: specification as CFDictionary?, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &created
    )
    guard status == noErr, let session = created else { return false }
    defer { VTCompressionSessionInvalidate(session) }
    // An iPad starts a session with any size, and only the first picture fails.
    let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
    var made: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, Int(width), Int(height), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &made
    )
    guard let picture = made, VTCompressionSessionPrepareToEncodeFrames(session) == noErr else { return false }
    let isEncoded = AtomicFlag()
    let sent = VTCompressionSessionEncodeFrame(
      session, imageBuffer: picture, presentationTimeStamp: .zero, duration: .invalid, frameProperties: nil, infoFlagsOut: nil
    ) { status, _, sample in
      if status == noErr, sample != nil { isEncoded.value = true }
    }
    guard sent == noErr else { return false }
    return VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr && isEncoded.value
  }

  func start() throws {
    guard writer.startWriting() else {
      throw NSError(domain: "Tescam", code: 6, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Failed to start writer."])
    }
    writer.startSession(atSourceTime: .zero)
  }

  struct Cancelled: Error {}
  /// The file was not finished in the time Stop allows.
  nonisolated struct Stalled: LocalizedError {
    var errorDescription: String? {
      "The encoder did not finish in time. Tescam left the unfinished file in its temporary folder."
    }
  }

  /// Whether the file can still be finished: true until the writer fails or is cancelled.
  var isWriting: Bool { writer.status == .writing }
  var failure: Error? { writer.error }

  /// Test seams: report not-ready after this many appends, and say when the
  /// first wait begins and when the hold does.
  var testHoldAfterAppends: Int?
  var onWait: (() -> Void)?
  var onHold: (() -> Void)?
  /// Test seams: the drive is full after this many appends, or when the file is closed.
  var testDriveFullAfterAppends: Int?
  var testDriveFullAtFinish = false
  var testHoldFinish: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
  private var appendedFrames = 0

  /// Leaves the writer as a full drive does: it takes nothing more, and its file ends
  /// where the writing stopped. Cancelling deletes the file, so it is put back.
  private func failForFullDrive() -> Error {
    let manager = FileManager.default
    if Double(appendedFrames) > (Self.firstPieceSeconds + 1) * frameRate {
      // The first piece is due. What was appended reaches the file a moment later.
      let deadline = Date().addingTimeInterval(20)
      while NativeExportController.movieDuration(at: writer.outputURL) == nil, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.05)
      }
    }
    let cutOff = writer.outputURL.appendingPathExtension("cut")
    try? manager.copyItem(at: writer.outputURL, to: cutOff)
    writer.cancelWriting()
    try? manager.moveItem(at: cutOff, to: writer.outputURL)
    return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
  }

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
    if let limit = testDriveFullAfterAppends, appendedFrames >= limit { throw failForFullDrive() }
    let waitStarted = ContinuousClock.now
    var waited = false
    var interval = 0.0005
    while !isReady {
      if writer.status == .failed || writer.status == .cancelled {
        throw NSError(domain: "Tescam", code: 7, userInfo: [NSLocalizedDescriptionKey: writer.error?.localizedDescription ?? "Writer stopped before accepting the next frame."])
      }
      if shouldCancel() { throw Cancelled() }
      if !waited {
        onWait?()
        if let hold = testHoldAfterAppends, appendedFrames >= hold { onHold?() }
      }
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

  /// Without Stop it takes as long as it takes.
  func finishWriting(wait: ExportWait) throws {
    if testDriveFullAtFinish { throw failForFullDrive() }
    input.markAsFinished()
    let finished = DispatchSemaphore(value: 0)
    let id = UUID()
    Self.finishing.update { $0[id] = self }
    let answer: @Sendable () -> Void = {
      NativeMovieWriter.finishing.update { $0[id] = nil }
      finished.signal()
    }
    let hold = testHoldFinish
    writer.finishWriting {
      if let hold { hold(answer) } else { answer() }
    }
    if wait.expiry(of: finished, limit: nil) != nil {
      isStalled = true
      throw Stalled()
    }
    if let error = writer.error { throw error }
  }

  /// Tears the writer down on failure, releasing the encoder session and
  /// discarding the incomplete file. Safe to call from any state.
  func cancel() {
    if !isStalled, writer.status == .writing {
      writer.cancelWriting()
    }
  }
}
