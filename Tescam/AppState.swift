import Foundation
import TescamTelemetry
import Combine
import CoreGraphics
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#endif

struct TimelineStore {
  private(set) var clipSets: [ClipSet] = []
  private(set) var minDate: Date?
  private(set) var maxDate: Date?
  private(set) var selectedStart: Date = Date()
  private(set) var selectedEnd: Date = Date()
  private(set) var trimStartSeconds: Double = 0
  private(set) var trimEndSeconds: Double = 0
  private(set) var isDraggingTrim: Bool = false
  private(set) var totalDuration: Double = 0
  /// Recorded duration, clock span and the clock jumps between covered
  /// intervals (the joins the compressed timeline hides).
  private(set) var clockCoverage = ClockCoverage.empty

  private var coverage = TimelineCoverageMap(sets: [])

  mutating func clear() {
    clipSets = []
    minDate = nil
    maxDate = nil
    selectedStart = Date()
    selectedEnd = Date()
    trimStartSeconds = 0
    trimEndSeconds = 0
    isDraggingTrim = false
    totalDuration = 0
    clockCoverage = .empty
    coverage = TimelineCoverageMap(sets: [])
  }

  mutating func load(sets: [ClipSet], minDate: Date? = nil, maxDate: Date? = nil) {
    guard !sets.isEmpty else {
      clear()
      return
    }

    clipSets = sets
    coverage = TimelineCoverageMap(sets: sets)
    totalDuration = coverage.totalDuration
    clockCoverage = ClockCoverage(sets: sets)
    self.minDate = minDate ?? coverage.date(forGlobalSeconds: 0)
    self.maxDate = maxDate ?? coverage.date(forGlobalSeconds: totalDuration)
    setTrimRange(startSeconds: 0, endSeconds: totalDuration)
  }

  mutating func setDragging(_ dragging: Bool) {
    isDraggingTrim = dragging
  }

  mutating func setFullRange() {
    setTrimRange(startSeconds: 0, endSeconds: totalDuration)
  }

  /// The minute under the playhead: a deliberate whole-minute choice.
  mutating func setCurrentMinuteRange(currentSeconds: Double) {
    guard totalDuration > 0 else { return }
    let range = TrimRules.currentMinuteRange(currentSeconds: currentSeconds, totalDuration: totalDuration)
    setTrimRange(startSeconds: range.start, endSeconds: range.end)
  }

  /// The `minutes` around the playhead, exactly that long (or all of the timeline
  /// when it is shorter). It never widens to whole minutes.
  mutating func setRangeAroundPlayhead(minutes: Int, currentSeconds: Double) {
    guard totalDuration > 0 else { return }
    let range = TrimRules.centredRange(minutes: minutes, currentSeconds: currentSeconds, totalDuration: totalDuration)
    setTrimRange(startSeconds: range.start, endSeconds: range.end)
  }

  /// An explicit edit (typed time, set at playhead): applied exactly when valid,
  /// otherwise rejected with the selection left as it was.
  @discardableResult
  mutating func applyTrimEdit(startSeconds: Double, endSeconds: Double) -> TrimEdit {
    guard !clipSets.isEmpty else { return .rejected(.notANumber) }
    let result = TrimRules.validate(start: startSeconds, end: endSeconds, totalDuration: totalDuration)
    if case .accepted(let start, let end) = result {
      setTrimRange(startSeconds: start, endSeconds: end)
    }
    return result
  }

  /// `snapToMinute` widens the range outward to whole minutes. It exists for a
  /// deliberately requested snap; drags, typed times, playhead edits and presets
  /// all leave it off so the accepted range is exactly what was chosen.
  mutating func setTrimRange(startSeconds: Double, endSeconds: Double, snapToMinute: Bool = false) {
    guard !clipSets.isEmpty else { return }
    let upperBound = max(totalDuration, 1 / 30)
    let clampedStart = max(0, min(startSeconds, upperBound))
    let clampedEnd = max(clampedStart, min(endSeconds, upperBound))

    var normalizedStart = clampedStart
    var normalizedEnd = max(clampedEnd, normalizedStart + (1 / 30))

    if snapToMinute {
      normalizedStart = snappedTrimBoundary(clampedStart, roundsUp: false)
      normalizedEnd = snappedTrimBoundary(clampedEnd, roundsUp: true)
      normalizedEnd = max(normalizedEnd, normalizedStart + 1)
      normalizedEnd = min(normalizedEnd, upperBound)
      if normalizedEnd <= normalizedStart {
        normalizedEnd = min(upperBound, normalizedStart + 1)
      }
    }

    trimStartSeconds = normalizedStart
    trimEndSeconds = normalizedEnd
    let bounds = clockBounds(startSeconds: normalizedStart, endSeconds: normalizedEnd)
    selectedStart = bounds?.start ?? date(forGlobalSeconds: normalizedStart)
    selectedEnd = bounds?.end ?? date(forGlobalSeconds: normalizedEnd)
  }

  /// Clock bounds are derived from the selected intervals (earliest recorded
  /// start, latest recorded end), so a range that ends at a clip boundary or
  /// starts inside an overlapping recording still reads as what was chosen.
  /// Worked out once for each range, because views read them often.
  var trimStartDate: Date { selectedStart }

  var trimEndDate: Date { selectedEnd }

  func clockBounds(startSeconds: Double, endSeconds: Double) -> (start: Date, end: Date)? {
    SelectedClipInterval.clockBounds(of: selectedIntervals(startSeconds: startSeconds, endSeconds: endSeconds), sets: clipSets)
  }

  var selectedTrimDuration: Double {
    max(0, trimEndSeconds - trimStartSeconds)
  }

  /// The clips the selection passes through, in displayed order, each with its
  /// local in/out. Identity, not wall-clock date, decides membership.
  var selectedIntervals: [SelectedClipInterval] {
    selectedIntervals(startSeconds: trimStartSeconds, endSeconds: trimEndSeconds)
  }

  func selectedIntervals(startSeconds: Double, endSeconds: Double) -> [SelectedClipInterval] {
    coverage.selectedIntervals(startSeconds: startSeconds, endSeconds: endSeconds)
  }

  var selectedSetsForExport: [ClipSet] {
    sets(for: selectedIntervals)
  }

  func sets(for intervals: [SelectedClipInterval]) -> [ClipSet] {
    let byID = Dictionary(clipSets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return intervals.compactMap { byID[$0.clipID] }
  }

  func date(forGlobalSeconds seconds: Double) -> Date {
    coverage.date(forGlobalSeconds: seconds) ?? Date()
  }

  func globalSeconds(for date: Date) -> Double {
    coverage.globalSeconds(for: date)
  }

  func clipStartOffset(at index: Int) -> Double {
    coverage.clipStartOffset(at: index)
  }

  func activeClipIndex(at globalSeconds: Double) -> Int? {
    coverage.activeClipIndex(at: globalSeconds)
  }

  func playbackSegment(at globalSeconds: Double) -> TimelinePlaybackSegment {
    coverage.playbackSegment(at: globalSeconds)
  }

  private func snappedTrimBoundary(_ seconds: Double, roundsUp: Bool) -> Double {
    let minute = 60.0
    let clamped = max(0, min(seconds, totalDuration))
    let rounded = roundsUp
      ? ceil(clamped / minute) * minute
      : floor(clamped / minute) * minute
    return max(0, min(rounded, totalDuration))
  }
}

struct ExportStore {
  var fileManager: FileManager = .default

  func defaultFilename(
    sets: [ClipSet],
    preset: ExportPreset,
    trimStartDate: Date,
    trimEndDate: Date,
    timeZone: TimeZone
  ) -> String {
    guard !sets.isEmpty else {
      return "tescam_\(preset.outputLabel).\(preset.defaultExtension)"
    }
    let suffix = "\(filenameStamp(trimStartDate, timeZone))_to_\(filenameStamp(trimEndDate, timeZone))"
    return "tescam_\(suffix)_\(preset.outputLabel).\(preset.defaultExtension)"
  }

  /// The folder for copies of the original clips, named after their range.
  func originalsFolderName(start: Date, end: Date, timeZone: TimeZone) -> String {
    "tescam_originals_\(filenameStamp(start, timeZone))_to_\(filenameStamp(end, timeZone))"
  }

  /// "tescam_2026-06-01_10-00-12_left-pillar.png": the recorded time and the camera.
  func pictureFilename(camera: Camera, date: Date, timeZone: TimeZone) -> String {
    let name = camera.displayName.lowercased().replacingOccurrences(of: " ", with: "-")
    return "tescam_\(filenameStamp(date, timeZone))_\(name).png"
  }

  func resolvedOutputURL(
    chosenURL: URL,
    preferredFilename: String,
    preset: ExportPreset
  ) -> URL {
    var outputURL = chosenURL
    if (try? chosenURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
      outputURL = uniqueAvailableOutputURL(for: chosenURL.appendingPathComponent(preferredFilename))
    }

    let expectedExtension = preset.defaultExtension
    if outputURL.pathExtension.lowercased() != expectedExtension {
      outputURL.deletePathExtension()
      outputURL.appendPathExtension(expectedExtension)
    }
    return uniqueAvailableOutputURL(for: outputURL)
  }

  func makeRequest(
    sets: [ClipSet],
    chosenURL: URL,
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
    evidenceTimeZone: TimeZone = .current,
    preserveChosenFileURL: Bool = false
  ) -> ExportRequest? {
    guard !sets.isEmpty else { return nil }
    let recorded = Set(sets.flatMap { $0.files.keys })
    return ExportRequest(
      sets: sets,
      outputURL: preserveChosenFileURL ? chosenURL : resolvedOutputURL(
        chosenURL: chosenURL,
        preferredFilename: defaultFilename(
          sets: sets,
          preset: preset,
          trimStartDate: trimStartDate,
          trimEndDate: trimEndDate,
          timeZone: evidenceTimeZone
        ),
        preset: preset
      ),
      useSixCam: CameraLayoutPlan.layoutKind(requestedProfile: layoutRequest, cameras: recorded) == .sixUp,
      preset: preset,
      enabledCameras: enabledCameras,
      layoutRequest: layoutRequest,
      overlayOptions: overlayOptions,
      trimStartSeconds: trimStartSeconds,
      trimEndSeconds: trimEndSeconds,
      trimStartDate: trimStartDate,
      trimEndDate: trimEndDate,
      intervals: intervals,
      selectedRangeText: selectedRangeText,
      partialClipCount: partialClipCount,
      cameraTrack: cameraTrack,
      isPreviewSample: isPreviewSample,
      evidenceFiles: evidenceFiles,
      evidenceTelemetry: evidenceTelemetry,
      evidenceSourceRoots: evidenceSourceRoots,
      evidenceTimeZone: evidenceTimeZone
    )
  }

  private func uniqueAvailableOutputURL(for preferredURL: URL) -> URL {
    guard fileManager.fileExists(atPath: preferredURL.path) else {
      return preferredURL
    }

    let directory = preferredURL.deletingLastPathComponent()
    let baseName = preferredURL.deletingPathExtension().lastPathComponent
    let pathExtension = preferredURL.pathExtension

    for suffix in 2...999 {
      var candidate = directory.appendingPathComponent("\(baseName)-\(suffix)")
      if !pathExtension.isEmpty {
        candidate.appendPathExtension(pathExtension)
      }
      if !fileManager.fileExists(atPath: candidate.path) {
        return candidate
      }
    }

    var fallback = directory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(8))")
    if !pathExtension.isEmpty {
      fallback.appendPathExtension(pathExtension)
    }
    return fallback
  }

  private func filenameStamp(_ date: Date, _ timeZone: TimeZone) -> String {
    ClockText.timeOfDay(date, timeZone: timeZone, withDate: true)
      .replacingOccurrences(of: ":", with: "-")
      .replacingOccurrences(of: " ", with: "_")
  }
}

final class AppState: ObservableObject {
  private enum DebugEnvironment {
    static let source = "TESCAM_DEBUG_SOURCE"
    static let exportDirectory = "TESCAM_DEBUG_EXPORT_DIR"
    static let uiTestMode = "TESCAM_UI_TEST_MODE"
    static let xCTestConfiguration = "XCTestConfigurationFilePath"
  }

  let debugLog = DebugLogSink()
  let playbackUI = PlaybackUIState()
  /// The In and Out fields: what is typed there and not applied yet.
  let timeEntry = TrimTimeEntry()

  @Published var rootURL: URL?
  @Published var sourceURLs: [URL] = []
  /// The built-in sample timeline is showing. It has no recording behind it.
  @Published private(set) var isDemo = false
  /// The event browser as a sidebar (Mac, wide iPad). Narrow screens use a sheet.
  @Published var isEventBrowserVisible = true
  @Published var isEventBrowserPresented = false
  /// Set by Edit > Find Events; the sidebar moves the cursor to its search field and clears it.
  @Published var isEventSearchRequested = false
  /// The About and Support sheet on iPhone and iPad.
  @Published var isSupportPresented = false
  @Published var clipSets: [ClipSet] = [] {
    didSet { clipSetsRevision &+= 1 }
  }
  @Published var isIndexing: Bool = false
  @Published var indexStatus: String = ""
  @Published var scanStage: ScanStage = .scanningNestedFolders
  /// Not published: it changes many times during a scan and no view shows it.
  private(set) var scanDiscoveredClipCount: Int = 0
  let scanStatus = ScanStatus()
  /// Set when opening several folders, or the remembered ones, did not open everything.
  @Published private(set) var restorationReport: RestorationReport?
  @Published var minDate: Date?
  @Published var maxDate: Date?
  @Published var selectedStart: Date = Date()
  @Published var selectedEnd: Date = Date()
  @Published var trimStartSeconds: Double = 0
  @Published var trimEndSeconds: Double = 0
  @Published var isDraggingTrim: Bool = false
  @Published var currentIndex: Int = 0
  @Published var totalDuration: Double = 0
  @Published var clockCoverage = ClockCoverage.empty
  /// The planned export beside the Export button; recalculated by `refreshExportPlan()`.
  @Published private(set) var exportPlan: ExportPlanResult?
  /// Raised when free space can have changed although no setting has.
  @Published private var exportPlanRevision = 0
  /// Which exports an earlier launch left unfinished, for one message at launch.
  @Published var unfinishedExportNotice: String?
  private var hasCheckedEarlierExports = false
  @Published var errorMessage: String = ""
  @Published var showError: Bool = false
  @Published var camerasDetected: [Camera] = []
  @Published var duplicatePolicy: DuplicateClipPolicy = .mergeByTime
  @Published var selectedExportCameras: Set<Camera> = Set(Camera.allCases)
  @Published var exportPreset: ExportPreset = .maxQualityHEVC
  @Published var healthSummary: ExportHealthSummary?
  @Published var layoutProfile: CameraLayoutProfile = .mixedUnknown
  @Published var duplicateSummary = DuplicateResolutionSummary(
    duplicateFileCount: 0,
    duplicateTimestampCount: 0,
    overlapSeconds: 0
  )
  /// What the last scan left out or could not be sure about.
  @Published private(set) var scanNotes = ScanNotes()
  /// Whether the vehicle readings are on screen. Clips are read for them only
  /// then; an export reads its own telemetry.
  @Published var showsVehicleReadings = false {
    didSet {
      guard showsVehicleReadings != oldValue, !isDemo else { return }
      let set = currentSegmentClipIndex.flatMap { clipSets.indices.contains($0) ? clipSets[$0] : nil }
      loadTelemetry(for: set)
      refreshTelemetryOverlay()
    }
  }
  @Published var eventSummaries: [TescamEventSummary] = [] {
    didSet { eventsRevision &+= 1 }
  }
  @Published var eventSearchText: String = ""
  @Published var eventReasonFilter: String = "all"
  @Published var eventSortMode: TescamEventSortMode = .oldestFirst
  @Published var currentEvent: TescamEventSummary?
  @Published var previewLayoutMode: PreviewLayoutMode = .grid
  @Published var layoutRequest: CameraLayoutRequest = .auto
  @Published var focusedCamera: Camera?
  /// The camera the viewer has expanded to inspect. Viewing only: independent
  /// of `focusedCamera` and the camera track (which shape the export), of the
  /// export switches, the clock, rate and trim.
  @Published private(set) var inspectedCameraRequest: Camera?
  @Published var cameraTrack: CameraTrack = .empty
  @Published var clipHealthFacts: [ClipHealthFact] = []
  @Published var layoutPresetStatus: String = ""
  @Published var playbackRate: Double = 1.0 {
    didSet {
      // Snap to an allowed rate, but only write back when the value actually
      // changes. An unconditional write re-enters this observer through the
      // @Published wrapper and recursed until the stack overflowed (TESCAM-1).
      let snapped = Self.snappedPlaybackRate(playbackRate)
      if snapped != playbackRate {
        playbackRate = snapped
        return
      }
      playback.playbackRate = playbackRate
    }
  }
  @Published var privacyMode: Bool = false {
    didSet {
      let local = max(0, currentSeconds - currentSegmentStartSeconds)
      updateOverlayAndTelemetry(
        globalSeconds: currentSeconds,
        clipIndex: currentSegmentClipIndex,
        localSeconds: local
      )
    }
  }
  // Keep telemetry engraving opt-in, but the default export itself stays the
  // regular encoded grid video users expect from the app.
  @Published var exportOverlayOptions = ExportOverlayOptions(
    telemetryHUD: false,
    routeMap: false,
    privacyMask: false,
    includeReport: false,
    includeScreenshot: false,
    telemetryHUDMode: TelemetryPanelDefaults.mode(),
    speedUnit: TelemetryPanelDefaults.speedUnit()
  ) {
    didSet { TelemetryPanelDefaults.store(exportOverlayOptions, replacing: oldValue) }
  }
  /// Opt-in evidence files (a manifest with SHA-256 hashes) written next to each
  /// export. Persisted; off by default.
  @Published var evidenceFilesEnabled: Bool = UserDefaults.standard.bool(forKey: AppState.evidenceFilesDefaultsKey) {
    didSet { UserDefaults.standard.set(evidenceFilesEnabled, forKey: Self.evidenceFilesDefaultsKey) }
  }
  static let evidenceFilesDefaultsKey = "tescam.exportEvidenceFiles"
  /// Adds the telemetry CSV and GPX track, which hold the route and driving data,
  /// to the evidence files. A choice of its own; persisted, off by default.
  @Published var evidenceTelemetryEnabled: Bool = UserDefaults.standard.bool(forKey: AppState.evidenceTelemetryDefaultsKey) {
    didSet { UserDefaults.standard.set(evidenceTelemetryEnabled, forKey: Self.evidenceTelemetryDefaultsKey) }
  }
  static let evidenceTelemetryDefaultsKey = "tescam.exportEvidenceTelemetry"

  /// Shown with the evidence options: clip names hold no time zone.
  var evidenceTimeZoneNote: String {
    "Times assume \(EvidenceFormat.zoneText(indexTimeZone, at: trimStartDate)), this device's time zone when the footage was opened."
  }

  let playback = MultiCamPlaybackController()
  let exporter: NativeExportController
  static let allowedPlaybackRates: [Double] = [0.25, 0.5, 1.0, 1.5, 2.0, 4.0]

  /// The allowed playback rate nearest to `rate`; 1.0 for a non-finite value.
  static func snappedPlaybackRate(_ rate: Double) -> Double {
    guard rate.isFinite else { return 1.0 }
    return allowedPlaybackRates.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 1.0
  }

  private var timelineStore = TimelineStore()
  private(set) var indexTimeZone = TimeZone.current {
    didSet { overlayClock = TelemetryClock.formatter("yyyy-MM-dd HH:mm:ss", timeZone: indexTimeZone) }
  }
  /// Clip clock shown over the preview: the footage's own zone, as in evidence.
  private var overlayClock = TelemetryClock.formatter("yyyy-MM-dd HH:mm:ss", timeZone: .current)
  private let exportStore = ExportStore()
  typealias ScanRunner = ([URL], DuplicateClipPolicy, @escaping (Int) -> Void, @escaping (Result<ClipIndex, Error>) -> Void) -> Void
  private let sourceStore: SourceStore
  /// Replaces the indexer in tests.
  private let scanRunner: ScanRunner?
  private let clipDetails = ClipDetailsCache()
  /// The scan whose result will be shown. Only one is wanted at a time; a report
  /// or result of any other is ignored.
  private(set) var activeScan: SourceScan?
  /// Orders the choices of a source, which can resolve later than they were made.
  private var selectionGeneration = 0
  /// A remembered folder is not in the timeline, so a reload looks for it again.
  private var sourcesAreIncomplete = false
  private var observers: Set<AnyCancellable> = []
  private var currentSegmentStartSeconds: Double = 0
  private var currentSegmentClipIndex: Int?
  private var isUserSeeking = false
  private var wasPlayingBeforeSeek = false
  private var telemetryTimeline: TelemetryTimeline?
  private var telemetryURL: URL?
  private var telemetryChoice: TelemetrySource.Choice?
  private var telemetryIsLoading = false
  private var telemetryTask: Task<Void, Never>?
  /// Bumped whenever telemetry is cleared or reloaded, so a parse that finishes
  /// for retired footage (even at an identical path) cannot publish.
  private var telemetryLoadToken = 0
  /// Set when a new index is adopted: the controller still holds the previous
  /// recording's files, which must be replaced even if the first segment looks
  /// identical (same index, offset and duration).
  private var playbackNeedsReload = false
  private var eventsRevision = 0
  private var clipSetsRevision = 0
  private let derived = DerivedBrowsingCache()
  #if os(macOS)
  private var offeredPartialJob: UUID?
  private var isNamingPartial = false
  private var partialNameWaiters: [() -> Void] = []
  #endif
  /// Recomputation counts of the derived collections (test seam).
  var derivedWorkCounters: DerivedWorkCounters { derived.counters }

  init(sourceStore: SourceStore = SourceStore(), scanRunner: ScanRunner? = nil) {
    self.sourceStore = sourceStore
    self.scanRunner = scanRunner
    exporter = NativeExportController(
      beginSourceAccess: { sourceStore.beginScanAccess(for: $0) },
      endSourceAccess: { sourceStore.endScanAccess($0) }
    )
    exporter.debugLog = debugLog
    exporter.onPartialNeedsName = { [weak self] job in
      DispatchQueue.main.async { self?.offerPartialName(for: job) }
    }
    // Of the exporter only the start and end of a job, its sheet and the finished
    // results reach the whole UI. The export sheet observes the progress itself.
    exporter.$currentJob
      .map { ExportActivity($0) }
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] activity in
        self?.objectWillChange.send()
        // The movie took up space, so the plan for the next one is worked out again.
        if activity.hasEnded { self?.recheckExportPlan() }
      }
      .store(in: &observers)
    exporter.$isStatusPresented
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &observers)
    exporter.$exportHistory
      .dropFirst()
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &observers)
    // Only play/pause reaches the whole UI. Seeks and ticks are presented by the
    // player view and the leaf views that observe `playbackUI`; forwarding them
    // here rebuilt unrelated browsing and selection views at 12 Hz.
    playback.$isPlaying
      .dropFirst()
      .removeDuplicates()
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &observers)
    // The clock, current event and clip handover depend on these callbacks, so
    // they are wired with the controller, not when a view first appears.
    configurePlaybackCallbacks()
  }

  private static func indexer(for scan: SourceScan, clipDetails: ClipDetailsCache) -> ScanRunner {
    return { urls, policy, progress, completion in
      let scanTimeZone = TimeZone.current
      DispatchQueue.global(qos: .userInitiated).async {
        let result = Result {
          try ClipIndexer.index(
            inputURLs: urls, duplicatePolicy: policy, timeZone: scanTimeZone,
            phase: { scan.send($0) }, clipDetails: clipDetails, isCancelled: { scan.isCancelled },
            progress: progress
          )
        }
        completion(result)
        // Also after a cancelled scan: the next one need not open these clips again.
        clipDetails.save()
      }
    }
  }

  var currentSeconds: Double {
    get { playbackUI.currentSeconds }
    set { playbackUI.currentSeconds = newValue }
  }

  /// Changes with playback time; lives on `playbackUI` so ticks reach only the
  /// views that show it, not every view observing `AppState`.
  var telemetryModel: TelemetryDisplayModel? {
    get { playbackUI.telemetryModel }
    set { playbackUI.telemetryModel = newValue }
  }

  /// The sample behind `telemetryModel` with its camera, source instant and
  /// status (pending, unavailable, estimated, stale or current).
  var telemetryReading: TelemetryReading {
    get { playbackUI.telemetryReading }
    set { playbackUI.telemetryReading = newValue }
  }

  var overlayText: String {
    get { playbackUI.overlayText }
    set { playbackUI.overlayText = newValue }
  }

  var telemetryText: String {
    get { playbackUI.telemetryText }
    set { playbackUI.telemetryText = newValue }
  }

  func onAppear() {
    configurePlaybackCallbacks()
    debug("launch")
    checkEarlierExports()
    guard clipSets.isEmpty, sourceURLs.isEmpty, !isIndexing else { return }
#if DEBUG
    if applyDebugLaunchModeIfNeeded() {
      return
    }
#endif
    // Re-open the folder(s) the user picked last time so they don't have to
    // re-pick on every launch. No-op (falls through to onboarding) when no
    // bookmarks are persisted or none currently resolve.
    restoreLastSourcesAtLaunch()
  }

  /// Once for each launch: tidies up after exports that the app did not live to
  /// finish, and offers finished movies again that were never saved.
  private func checkEarlierExports() {
    guard !hasCheckedEarlierExports else { return }
    hasCheckedEarlierExports = true
    #if os(iOS)
    exporter.restoreTemporaryResults()
    #endif
    exporter.removeLeftovers { [weak self] interrupted in
      self?.unfinishedExportNotice = ExportLeftovers.message(for: interrupted)
    }
  }

  private func configurePlaybackCallbacks() {
    playback.onTimeUpdate = { [weak self] seconds in
      self?.updateCurrentSeconds(localSeconds: seconds)
    }
    playback.onFinished = { [weak self] in
      self?.advanceToNextTimelineSegment()
    }
    playback.onCameraStates = { [weak self] states in
      self?.playbackUI.cameraStates = states
    }
  }

  var previewTimelineState: PreviewTimelineState {
    PreviewTimelineState(
      currentGlobalSeconds: currentSeconds,
      activeClipSetIndex: currentIndex,
      playing: playback.isPlaying
    )
  }

  var trimSelection: TimelineTrimSelection {
    TimelineTrimSelection(
      startSeconds: trimStartSeconds,
      endSeconds: trimEndSeconds,
      isDragging: isDraggingTrim
    )
  }

  /// On iPad this is a no-op; the view layer uses SwiftUI `.fileImporter`.
  @Published var isFileImporterPresented: Bool = false
  /// On iPad, set when the user needs to pick an export destination.
  @Published var isFileExporterPresented: Bool = false
  /// iPad export scratch URL for sharing.
  @Published var pendingExportScratchURL: URL?

  func chooseFolder() {
    guard !exporter.isExporting else { return }
    #if os(macOS)
    PlatformFileAccess.activateApp()
    PlatformFileAccess.chooseFolder(
      directoryURL: sourceURLs.first?.deletingLastPathComponent() ?? rootURL
    ) { [weak self] urls in
      self?.indexSources(urls)
    }
    #else
    isFileImporterPresented = true
    #endif
  }

  func loadDemoTimeline() {
    guard !exporter.isExporting else { return }
    selectionGeneration += 1
    stopScan()
    indexStatus = ""
    scanStage = .scanningNestedFolders
    scanDiscoveredClipCount = 0
    errorMessage = ""
    showError = false
    loadSampleTimeline()
    debug("demo timeline loaded", category: "demo")
  }

  /// Leaves the sample timeline for the empty start screen, where a folder can be opened.
  func leaveDemo() {
    guard sourceMenuState.canReturnFromDemo else { return }
    selectionGeneration += 1
    playback.stop()
    playbackNeedsReload = true
    clearTelemetry()
    isDemo = false
    isEventBrowserPresented = false
    currentEvent = nil
    eventSummaries = []
    eventSearchText = ""
    eventReasonFilter = "all"
    clipHealthFacts = []
    healthSummary = nil
    scanNotes = ScanNotes()
    camerasDetected = []
    cameraTrack = .empty
    layoutPresetStatus = ""
    sourceURLs = []
    rootURL = nil
    clipSets = []
    minDate = nil
    maxDate = nil
    currentIndex = 0
    rebuildTimeline()
    currentSeconds = 0
    debug("demo left", category: "demo")
  }

  func indexFolder(_ url: URL) {
    indexSources([url])
  }

  /// Reserve ordering when a selection is accepted, before asynchronous providers
  /// resolve. A running scan goes on until the new selection turns out to be usable.
  func reserveSourceSelection() -> Int? {
    guard !exporter.isExporting else { return nil }
    selectionGeneration += 1
    return selectionGeneration
  }

  private static let unopenedSourceMessage = "Couldn't open the selected folder. Choose the dashcam folder again."

  func sourceImportFailed() {
    guard reserveSourceSelection() != nil else { return }
    reportSourceError(Self.unopenedSourceMessage)
  }

  /// Says why a folder that arrives during an export is not opened.
  func reportSourceChangeUnavailable() {
    guard let reason = sourceMenuState.chooseUnavailableReason else { return }
    errorMessage = reason
    showError = true
  }

  private func reportSourceError(_ message: String) {
    var message = message
    if !clipSets.isEmpty { message += " The current timeline is unchanged." }
    if isIndexing { message += " The scan that was already running continues." }
    errorMessage = message
    showError = true
  }

  func indexSources(_ urls: [URL]) {
    guard let selection = reserveSourceSelection() else {
      reportSourceChangeUnavailable()
      return
    }
    openSelection(urls, unavailableNames: [], selection: selection)
  }

  /// `unavailableNames`: items of the same choice that could not be opened at all.
  private func openSelection(_ urls: [URL], unavailableNames: [String], selection: Int) {
    guard selection == selectionGeneration else { return }
    guard !exporter.isExporting else {
      reportSourceChangeUnavailable()
      return
    }
    let survey = sourceStore.survey(urls)
    guard !survey.found.isEmpty else {
      reportSourceError(Self.unopenedSourceMessage)
      debug("index failed: selected source was unreadable", category: "index")
      return
    }
    guard survey.found.contains(where: { sourceStore.mayHoldRecordings($0) }) else {
      reportSourceError(SourceFailure.noRecordings.message(names: survey.found.map(\.lastPathComponent)))
      debug("index failed: the selected files are not recordings", category: "index")
      return
    }
    startScan(survey.found, purpose: .choice, missingNames: unavailableNames + survey.missingNames)
  }

  /// Ends the running scan, if any: its reports and its result reach nobody, and
  /// the indexer stops at the next clip.
  private func stopScan() {
    activeScan?.cancel()
    activeScan = nil
    sourceStore.abandonOpening()
    scanStatus.progress = nil
    isIndexing = false
    indexStatus = clipSets.isEmpty ? "" : "Ready"
  }

  func cancelScan() {
    guard isIndexing else { return }
    stopScan()
    debug("scan cancelled", category: "index")
  }

  /// Why a scan runs. Only a choice replaces the remembered folders: a reload or a
  /// restoration may find only some of them, and the others must be able to come back.
  private enum ScanPurpose { case choice, reload, restoration }

  /// `missingNames`: what belongs to the same request but is not there to be scanned.
  private func startScan(_ normalizedSources: [URL], purpose: ScanPurpose, missingNames: [String]) {
    let replacesRunningScan = activeScan != nil
    stopScan()
    // Nobody is asked before a restoration, so a crash in it must not repeat itself.
    if purpose == .restoration { sourceStore.beginOpening() }
    debug("index start: \(normalizedSources.map { $0.lastPathComponent }.joined(separator: ", "))", category: "index")

    let scanAccess = sourceStore.beginScanAccess(for: normalizedSources)

    isIndexing = true
    indexStatus = "Putting the timeline together"
    scanStage = .scanningNestedFolders
    scanDiscoveredClipCount = 0
    let scan = SourceScan()
    activeScan = scan
    scanStatus.progress = .starting
    scan.setHandler { [weak self, weak scan] progress in
      DispatchQueue.main.async {
        guard let self, let scan, self.activeScan === scan else { return }
        self.scanStatus.progress = progress
      }
    }
    // The current timeline and its derived state are deliberately NOT cleared
    // here: a failed scan (ejected card, unreadable folder) must leave the
    // working session intact. Derived state is reset in the success path
    // below — atomically, just before the freshly-scanned index is applied.

    let policy = duplicatePolicy
    let runner = scanRunner ?? Self.indexer(for: scan, clipDetails: clipDetails)
    runner(normalizedSources, policy, { scanned in
      DispatchQueue.main.async {
        guard self.activeScan === scan else { return }
        self.scanDiscoveredClipCount = scanned
      }
    }, { result in
      DispatchQueue.main.async {
        guard self.activeScan === scan else {
          self.sourceStore.endScanAccess(scanAccess)
          return
        }
        self.activeScan = nil // Ignore progress delivered after the terminal callback.
        self.scanStatus.progress = nil
        // An ejected source can disappear after the indexer has collected its files.
        let sourcesStillExist = self.normalizeSources(normalizedSources).count == normalizedSources.count
        let checkedResult: Result<ClipIndex, Error>
        if case .success(let index) = result {
          // Sample the first and last indexed sets while their staged grant is held.
          // This catches a removed recording without another full directory scan.
          let samples = [index.sets.first, index.sets.last].compactMap { $0?.files.values.sorted { $0.path < $1.path }.first }
          let mediaStillExists = !samples.isEmpty && samples.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
          checkedResult = sourcesStillExist && mediaStillExists ? result : .failure(SourceFailure.disappeared)
        } else {
          checkedResult = sourcesStillExist ? result : .failure(SourceFailure.disappeared)
        }
        switch checkedResult {
        case .success(let index):
          self.sourceStore.adoptScanAccess(scanAccess)
          self.scanStage = .parsingTimestamps
          let isReopening = purpose == .restoration && (self.clipSets.isEmpty || self.isDemo)
          // Reset per-source derived/UI state now that a fresh index succeeded.
          // (Previously done up front; moved here so a failed scan keeps the
          // old session intact — see the prologue note above.)
          self.currentEvent = nil
          self.inspectedCameraRequest = nil
          // Retire the previous recording's frames and telemetry together: the
          // controller drops its files and cached frames (new load epoch), and
          // the telemetry timeline and in-flight parses go too.
          self.playback.stop()
          self.playbackNeedsReload = true
          self.clearTelemetry()
          self.eventSearchText = ""
          self.eventReasonFilter = "all"
          self.cameraTrack = .empty
          self.layoutPresetStatus = ""
          self.isDemo = false
          self.rootURL = normalizedSources.first
          self.sourceURLs = normalizedSources
          self.scanNotes = index.notes
          self.clipSets = index.sets
          self.indexTimeZone = index.timeZone
          self.minDate = index.minDate
          self.maxDate = index.maxDate
          self.currentIndex = 0
          self.layoutProfile = index.layoutProfile
          self.camerasDetected = self.orderCameras(Array(index.camerasFound), profile: index.layoutProfile)
          self.selectedExportCameras = Set(self.camerasDetected)
          self.healthSummary = self.buildHealthSummary(from: index.sets)
          self.clipHealthFacts = self.buildClipHealthFacts(from: index.sets)
          self.eventSummaries = index.events
          self.duplicateSummary = index.duplicateSummary
          let openedNames = normalizedSources.map(\.lastPathComponent)
          switch purpose {
          case .choice:
            self.rememberLastSources(normalizedSources)
            self.sourcesAreIncomplete = false
            self.restorationReport = RestorationReport.make(restored: openedNames, missing: missingNames, cause: .opening)
          case .reload, .restoration:
            self.sourcesAreIncomplete = !missingNames.isEmpty
            // A reload cannot bring back what never opened, so that notice stays.
            if !missingNames.isEmpty || self.restorationReport?.cause != .opening {
              self.restorationReport = RestorationReport.make(restored: openedNames, missing: missingNames)
            }
          }
          if missingNames.isEmpty, self.scanRunner == nil {
            let clipDetails = self.clipDetails
            DispatchQueue.global(qos: .utility).async {
              clipDetails.keepOnlyUsed()
              clipDetails.save()
            }
          }
          // The first clip is opened next. Should it stop the app, the next launch
          // must not open it again by itself.
          self.sourceStore.beginOpening()
          self.scanStage = .mergingClips
          self.rebuildTimeline()
          self.setTrimRange(
            startSeconds: 0,
            endSeconds: self.totalDuration
          )
          let playhead = isReopening ? self.restoreSession() : 0
          self.currentSeconds = playhead
          self.seekToGlobalTime(playhead, exact: true)
          self.scanStage = .preparingTimeline
          self.isIndexing = false
          self.indexStatus = "Ready"
          self.debug(
            "index ready: sets=\(index.sets.count) cameras=\(self.camerasDetected.map { $0.rawValue }.joined(separator: ",")) profile=\(index.layoutProfile.rawValue) clock jumps=\(self.clockCoverage.jumps.count)",
            category: "index"
          )
          let unreadableEventFiles = index.events.filter(\.isEventFileUnreadable).count
          if unreadableEventFiles > 0 {
            self.debug("event files that could not be read: \(unreadableEventFiles)", category: "event")
          }
          for item in index.notes.unreadableItems.prefix(50) {
            self.debug("could not read \(item.url.path): \(item.reason)", category: "index")
          }
        case .failure(let error):
          self.sourceStore.endScanAccess(scanAccess)
          self.sourceStore.abandonOpening()
          self.isIndexing = false
          self.indexStatus = self.clipSets.isEmpty ? "" : "Ready"
          let names = normalizedSources.map(\.lastPathComponent)
          if purpose == .restoration && self.clipSets.isEmpty {
            // Nobody asked for this scan just now: the start screen says what became of it.
            self.restorationReport = RestorationReport(
              restoredNames: [], missingNames: missingNames, unloadedNames: names
            )
          } else {
            self.reportSourceError(
              SourceFailure(error).message(names: names)
                + (replacesRunningScan ? " The scan that was running before was stopped." : "")
            )
          }
          self.debug("index failed: \(error.localizedDescription)", category: "index")
        }
      }
    })
  }

  /// Scans the open folders again, together with remembered ones that were missing
  /// so far. A folder that is not there now is named in the notice.
  func reloadSources() {
    guard !sourceURLs.isEmpty, reserveSourceSelection() != nil else { return }
    var wanted = sourceURLs
    var missingNames: [String] = []
    if sourcesAreIncomplete {
      let remembered = restoreBookmarks()
      missingNames = remembered.missingNames
      wanted = remembered.urls + sourceStore.normalize(sourceURLs).filter { open in
        !remembered.urls.contains { SourceStore.isSamePlace($0, open) }
      }
    }
    let survey = sourceStore.survey(wanted)
    guard !survey.found.isEmpty else {
      reportSourceError(SourceFailure.disappeared.message(names: sourceURLs.map(\.lastPathComponent)))
      return
    }
    startScan(survey.found, purpose: .reload, missingNames: missingNames + survey.missingNames)
  }

  func togglePlay() {
    if playback.isPlaying {
      playback.pause()
    } else {
      // At the end of the recording Play starts over from the beginning;
      // otherwise it continues from the current position.
      let start = PlaybackBoundary.playStart(currentSeconds: currentSeconds, totalDuration: totalDuration)
      if totalDuration > 0,
         (playback.currentDuration <= 0 || currentSegmentClipIndex == nil || start != currentSeconds) {
        seekToGlobalTime(start, exact: true)
      }
      playback.play()
    }
  }

  func setPlaybackRate(_ rate: Double) {
    playbackRate = rate
  }

  func refreshTelemetryOverlay() {
    let local = max(0, currentSeconds - currentSegmentStartSeconds)
    updateOverlayAndTelemetry(
      globalSeconds: currentSeconds,
      clipIndex: currentSegmentClipIndex,
      localSeconds: local
    )
  }

  func cyclePlaybackRate() {
    let rates = Self.allowedPlaybackRates
    guard let index = rates.firstIndex(of: playbackRate) else {
      setPlaybackRate(1.0)
      return
    }
    setPlaybackRate(rates[(index + 1) % rates.count])
  }

  func stepPlayback(by seconds: Double) {
    guard totalDuration > 0 else { return }
    seekToGlobalTime(currentSeconds + seconds, exact: true, autoplay: playback.isPlaying)
  }

  /// Every event's trigger, resolved once per events/timeline change. Row
  /// highlight, row activation, playback and the previous/next commands read this.
  var eventTriggers: EventTriggerTable {
    derived.triggerTable(for: eventSummaries, revision: eventsRevision, timelineRevision: clipSetsRevision) { events in
      EventTriggerTable.build(events: events) { index in
        clipSets[safe: index].map {
          EventTrigger.Clip(timelineStart: clipStartOffset(at: index), date: $0.date, duration: $0.duration)
        }
      }
    }
  }

  func jumpToEvent(_ event: TescamEventSummary) {
    guard clipSets.indices.contains(event.clipIndex) else { return }
    let seconds = eventTriggers.seconds(for: event) ?? clipStartOffset(at: event.clipIndex)
    seekToGlobalTime(seconds, exact: true, autoplay: playback.isPlaying)
    currentEvent = event
    debug("event jump \(event.id) -> \(String(format: "%.1f", seconds))s", category: "event")
  }

  /// The event the previous/next commands would go to: the neighbouring row of the
  /// browser as it is shown now (search, type filter and sort applied).
  func eventTarget(direction: Int) -> TescamEventSummary? {
    EventNavigation.target(
      visible: filteredEventSummaries,
      triggers: eventTriggers,
      current: currentEvent,
      playhead: currentSeconds,
      direction: direction
    )
  }

  func canJumpToEvent(direction: Int) -> Bool {
    eventTarget(direction: direction) != nil
  }

  func jumpToNextEvent(direction: Int = 1) {
    guard let target = eventTarget(direction: direction) else { return }
    jumpToEvent(target)
  }

  /// Puts the footage around an event's trigger in the export range; the trim
  /// controls can still change it. Nothing happens without an event.
  func selectEventRange(_ event: TescamEventSummary?) {
    guard let event, let seconds = eventTriggers.seconds(for: event) else { return }
    let range = EventTrigger.exportRange(around: seconds, totalDuration: totalDuration, jumps: clockCoverage.jumps)
    setTrimRange(startSeconds: range.start, endSeconds: range.end)
  }

  func restart() {
    guard !clipSets.isEmpty else { return }
    currentIndex = 0
    seekToGlobalTime(0, exact: true, autoplay: playback.isPlaying)
  }

  func normalizeRange() {
    setTrimRange(startSeconds: trimStartSeconds, endSeconds: trimEndSeconds)
  }

  func setFullRange() {
    timelineStore.setFullRange()
    publishTrim()
  }

  func setCurrentMinuteRange() {
    timelineStore.setCurrentMinuteRange(currentSeconds: currentSeconds)
    publishTrim()
  }

  func setRangeAroundPlayhead(minutes: Int) {
    timelineStore.setRangeAroundPlayhead(minutes: minutes, currentSeconds: currentSeconds)
    publishTrim()
  }

  /// Why the last explicit trim edit was refused, or nil. The range itself is
  /// unchanged when this is set.
  @Published var trimEditMessage: String?

  @discardableResult
  func applyTrimEdit(startSeconds: Double, endSeconds: Double) -> Bool {
    let result = timelineStore.applyTrimEdit(startSeconds: startSeconds, endSeconds: endSeconds)
    switch result {
    case .accepted:
      publishTrim()
      return true
    case .rejected(let reason):
      trimEditMessage = reason.message
      return false
    }
  }

  @discardableResult
  func setTrimStartAtPlayhead() -> Bool {
    guard totalDuration > 0 else { return false }
    return applyTrimEdit(startSeconds: currentSeconds, endSeconds: trimEndSeconds)
  }

  @discardableResult
  func setTrimEndAtPlayhead() -> Bool {
    guard totalDuration > 0 else { return false }
    return applyTrimEdit(startSeconds: trimStartSeconds, endSeconds: currentSeconds)
  }

  func toggleExportCamera(_ camera: Camera, isEnabled: Bool) {
    selectedExportCameras = cameraControlPlan.selection(
      afterSetting: camera,
      enabled: isEnabled,
      from: selectedExportCameras
    )
  }

  /// One plan for the picture cells and the switches, from the cameras of the
  /// selected range like the export itself.
  var cameraControlPlan: CameraControlPlan {
    makeCameraControlPlan(recorded: exportRangeCameras)
  }

  private func makeCameraControlPlan(recorded: Set<Camera>) -> CameraControlPlan {
    let layout = CameraLayoutPlan.build(
      requestedProfile: layoutRequest,
      detectedCameras: recorded,
      enabledCameras: [],
      naturalSizes: currentPreviewNaturalSizes
    )
    return CameraControlPlan.make(layout: layout, recorded: recorded, selected: selectedExportCameras)
  }

  /// The cameras recorded in the selected range; all of them while nothing is selected.
  private var exportRangeCameras: Set<Camera> {
    let recorded = selectionSummary.recordedCameras
    return recorded.isEmpty ? Set(camerasDetected) : recorded
  }

  /// The expanded camera, nil while the grid shows.
  var inspectedCamera: Camera? {
    CameraInspection.resolved(inspectedCameraRequest, recorded: camerasDetected)
  }

  func inspectCamera(_ camera: Camera) {
    guard CameraInspection.resolved(camera, recorded: camerasDetected) != nil else { return }
    inspectedCameraRequest = camera
  }

  func showAllCameras() {
    inspectedCameraRequest = nil
  }

  func setFocusedCamera(_ camera: Camera?) {
    focusedCamera = camera
    if camera != nil {
      previewLayoutMode = .focus
    }
  }

  func addCameraTrackCut(camera: Camera? = nil) {
    let selected = camera ?? focusedCamera ?? activePreviewCameras.first ?? camerasDetected.first
    guard let selected else { return }
    cameraTrack = cameraTrack.addingCut(seconds: currentSeconds, camera: selected)
    focusedCamera = selected
    previewLayoutMode = .focus
    debug("camera track cut \(selected.rawValue) at \(String(format: "%.1f", currentSeconds))s", category: "camera-track")
  }

  func clearCameraTrack() {
    cameraTrack = .empty
    debug("camera track cleared", category: "camera-track")
  }

  func cameraForTrack(at seconds: Double) -> Camera? {
    cameraTrack.camera(at: seconds)
  }

  func exportPreviewSample() {
    exportRange(previewOnly: true, queued: false)
  }

  func queueExportRange() {
    exportRange(previewOnly: false, queued: true)
  }

  func currentLayoutPresetData() throws -> Data {
    let preset = CustomLayoutPreset(
      name: "Tescam Layout",
      layoutRequest: layoutRequest,
      previewLayoutMode: previewLayoutMode,
      focusedCamera: focusedCamera,
      overlayOptions: exportOverlayOptions,
      cameraTrack: cameraTrack
    )
    return try CustomLayoutPresetCodec.encode(preset)
  }

  func applyLayoutPreset(data: Data) throws {
    let preset = try CustomLayoutPresetCodec.decode(data)
    layoutRequest = preset.layoutRequest
    previewLayoutMode = preset.previewLayoutMode
    focusedCamera = preset.focusedCamera
    exportOverlayOptions = preset.overlayOptions
    cameraTrack = preset.cameraTrack.normalized
    layoutPresetStatus = "Layout loaded"
  }

  func exportRange() {
    exportRange(previewOnly: false, queued: false)
  }

  private func exportRange(previewOnly: Bool, queued: Bool) {
    guard !clipSets.isEmpty else { return }
    // Demo has no recording behind it: no export, whichever control asked.
    guard !isDemo else { return }
    guard queued || !exporter.isExporting else { return }
    // The range on screen is the range exported: a time still being typed counts,
    // and one that is refused stops here, with the reason beside its field.
    guard applyTypedTimes() else { return }
    normalizeRange()
    debug("export open save panel: \(selectedRangeDescription)", category: "export")

#if DEBUG
    let isAutomatedTest = ProcessInfo.processInfo.environment[DebugEnvironment.uiTestMode] != nil
    if isAutomatedTest, let debugOutputURL = debugOutputURL() {
      exportRange(to: debugOutputURL, previewOnly: previewOnly, queued: queued)
      return
    }
#endif

    #if os(macOS)
    // The sandbox only grants the URL the save panel returns. With Evidence
    // files on, the panel names an export folder instead and the video and its
    // evidence files are written inside it, where the app may create them all.
    let exportsFolder = evidenceFilesEnabled && !previewOnly
    // A scan can finish while the panel is open, so what is exported is fixed now.
    guard let prepared = prepareExport(previewOnly: previewOnly) else {
      reportEmptyExportRange()
      return
    }
    PlatformFileAccess.presentSavePanel(
      title: exportsFolder ? "Save Export Folder" : "Save Export",
      nameFieldStringValue: exportsFolder
        ? (defaultExportFilename() as NSString).deletingPathExtension
        : defaultExportFilename(),
      allowedContentTypes: exportsFolder ? [] : PlatformFileAccess.contentTypes(for: effectiveExportPreset),
      directoryURL: rootURL?.deletingLastPathComponent() ?? sourceURLs.first?.deletingLastPathComponent(),
      onCancel: { [weak self] in self?.exporter.releaseSourceAccess(for: prepared) }
    ) { [weak self] url in
      guard let self else { return }
      var prepared = prepared
      if exportsFolder {
        prepared.createdOutputFolder = !FileManager.default.fileExists(atPath: url.path)
        do {
          try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
          self.exporter.releaseSourceAccess(for: prepared)
          self.errorMessage = "Could not create the export folder: \(error.localizedDescription)"
          self.showError = true
          return
        }
      }
      self.startPreparedExport(prepared, at: url, inFolder: exportsFolder, queued: queued)
    }
    #else
    // On iPad, export to app scratch space, then offer share.
    let scratchDir = NativeExportController.temporaryResultsFolder
    try? FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
    let filename = previewOnly ? "preview_\(defaultExportFilename())" : defaultExportFilename()
    let outputURL = scratchDir.appendingPathComponent(filename)
    exportRange(to: outputURL, previewOnly: previewOnly, queued: queued)
    #endif
  }

  func cancelExport() {
    debug("export cancel requested", category: "export")
    exporter.cancelExport()
  }

  /// On the Mac a save panel grants only the name chosen for the whole movie. A
  /// partial movie that had to take it is offered its own name, once;
  /// `completion` runs when the panel has closed, or at once without one.
  func offerPartialName(for job: ExportJobSnapshot?, then completion: @escaping () -> Void = {}) {
    #if os(macOS)
    guard let job, let name = job.suggestedPartialName else { return completion() }
    guard offeredPartialJob != job.id else {
      if isNamingPartial { partialNameWaiters.append(completion) } else { completion() }
      return
    }
    offeredPartialJob = job.id
    isNamingPartial = true
    partialNameWaiters.append(completion)
    let finish: () -> Void = { [weak self] in
      guard let self else { return }
      self.isNamingPartial = false
      let waiters = self.partialNameWaiters
      self.partialNameWaiters = []
      waiters.forEach { $0() }
    }
    PlatformFileAccess.presentSavePanel(
      title: "Save Partial Video",
      nameFieldStringValue: name,
      allowedContentTypes: PlatformFileAccess.contentTypes(for: job.request.preset),
      directoryURL: job.outputURL.deletingLastPathComponent(),
      onCancel: finish
    ) { [weak self] url in
      do {
        try self?.exporter.movePartial(job, to: url)
      } catch {
        self?.errorMessage = "The partial video could not be renamed: \(error.localizedDescription)"
        self?.showError = true
      }
      finish()
    }
    #else
    completion()
    #endif
  }

  /// The newest finished export whose output file still exists. A failed or
  /// cancelled job, or one whose file was moved or deleted, is skipped.
  var revealableExport: ExportJobSnapshot? {
    RevealTarget.newest(in: exporter.exportHistory, savedFiles: { $0.savedOutputURLs })
  }

  func revealLastExport() {
    guard let job = revealableExport else { return }
    exporter.revealOutput(for: job)
  }

  /// What the system said about the last Save to Files / Share of each result.
  @Published private(set) var exportTransfers: [UUID: ExportTransferOutcome] = [:]
  /// The last copy of each result that Files confirmed. A later attempt that is
  /// cancelled or fails does not undo it.
  @Published private(set) var confirmedExportCopies: [UUID: ExportTransferOutcome] = [:]

  func recordExportTransfer(_ outcome: ExportTransferOutcome, for jobID: UUID) {
    exportTransfers[jobID] = outcome
    if case .savedToFiles = outcome { confirmedExportCopies[jobID] = outcome }
  }

  /// Every result whose files are still there, newest first.
  var openableExports: [ExportJobSnapshot] {
    exporter.exportHistory.filter { !$0.savedOutputURLs.isEmpty }
  }

  /// Opens a result again without rendering.
  func reopenExportResult(_ job: ExportJobSnapshot) {
    exporter.presentResult(job)
  }

  // MARK: Picture of one camera

  /// The opened camera shows a picture of the recording that can be saved.
  var canSaveCameraPicture: Bool {
    guard !isDemo, !isSavingPicture, let camera = inspectedCamera else { return false }
    let snapshot = playback.snapshot()
    return CameraPreviewState.resolve(
      hasFile: snapshot.files[camera] != nil,
      isUnreadable: snapshot.unreadableCameras.contains(camera),
      seconds: snapshot.itemSeconds,
      duration: snapshot.cameraDurations[camera]
    ) == .live
  }

  @Published private(set) var isSavingPicture = false

  /// Saves the frame the opened camera shows now, at its full recorded size.
  func saveCameraPicture() {
    guard canSaveCameraPicture, let camera = inspectedCamera,
          let index = currentSegmentClipIndex, clipSets.indices.contains(index) else { return }
    let snapshot = playback.snapshot()
    guard let clip = snapshot.files[camera] else { return }
    let clipStart = clipSets[index].date
    let zone = indexTimeZone
    isSavingPicture = true
    Task { [weak self] in
      do {
        let picture = try await CameraPicture.read(
          from: clip, at: snapshot.itemSeconds,
          frameRate: snapshot.cameraFrameRates[camera], duration: snapshot.cameraDurations[camera]
        )
        guard let self else { return }
        let name = self.exportStore.pictureFilename(
          camera: camera, date: clipStart.addingTimeInterval(picture.seconds), timeZone: zone
        )
        try self.offerPicture(picture.image, name: name)
      } catch {
        self?.reportPictureError(error.localizedDescription)
      }
      self?.isSavingPicture = false
    }
  }

  private func offerPicture(_ image: CGImage, name: String) throws {
    #if os(macOS)
    PlatformFileAccess.presentSavePanel(
      title: "Save Picture",
      nameFieldStringValue: name,
      allowedContentTypes: [.png],
      directoryURL: nil
    ) { [weak self] url in
      guard let self else { return }
      // The car keeps a picture of its own beside the clips of an event.
      if FileManager.default.fileExists(atPath: url.path),
         OriginalClips.isInside(url.deletingLastPathComponent(), sources: OriginalClips.folders(of: self.sourceURLs)) {
        self.reportPictureError("The file to replace is in the folder of the recordings. Choose another name or folder.")
        return
      }
      do {
        try CameraPicture.writePNG(image, to: url)
      } catch {
        self.reportPictureError(error.localizedDescription)
      }
    }
    #else
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("tescam_picture_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try CameraPicture.writePNG(image, to: url)
    PlatformFileAccess.saveToFiles([url]) { [weak self] outcome in
      if case .failed(let reason) = outcome { self?.reportPictureError(reason) }
      try? FileManager.default.removeItem(at: folder)
    }
    #endif
  }

  private func reportPictureError(_ reason: String) {
    errorMessage = "The picture was not saved. \(reason)"
    showError = true
  }

  // MARK: Original clips

  /// A copy of the original clips that runs, or how the last one ended.
  @Published private(set) var originalsCopy: OriginalsCopyStatus?
  private var originalsCopyCancel: AtomicFlag?
  private var afterCopyingOriginals: [() -> Void] = []

  /// Also true while the place for the copy is being chosen.
  var isCopyingOriginals: Bool { originalsCopyCancel != nil }

  /// Files are being copied now.
  var isWritingOriginals: Bool {
    if case .running? = originalsCopy { return true }
    return false
  }

  /// Copies the unchanged files of the selected range, from every camera, into a
  /// new folder at a place the user chooses.
  func copyOriginalClips() {
    guard !isDemo, !sourceURLs.isEmpty, !selectedSetsForExport.isEmpty, !isCopyingOriginals else { return }
    let sets = selectedSetsForExport
    let sources = sourceURLs
    let name = exportStore.originalsFolderName(start: trimStartDate, end: trimEndDate, timeZone: indexTimeZone)
    let cancel = AtomicFlag()
    originalsCopyCancel = cancel
    originalsCopy = nil
    // A scan can finish while the panel is open or the copy runs, so the copy
    // holds its own access to the recordings.
    let access = sourceStore.beginScanAccess(for: sources)
    PlatformFileAccess.chooseDestinationFolder { [weak self] destination in
      guard let self else { return }
      guard let destination else {
        self.finishCopyingOriginals(nil, access: access)
        return
      }
      self.originalsCopy = .running(done: 0, total: sets.reduce(0) { $0 + $1.files.count })
      DispatchQueue.global(qos: .userInitiated).async {
        let status = Self.copyOriginals(of: sets, sources: sources, into: destination, named: name, cancel: cancel) { done, total in
          DispatchQueue.main.async {
            guard self.originalsCopyCancel === cancel else { return }
            self.originalsCopy = .running(done: done, total: total)
          }
        }
        DispatchQueue.main.async { self.finishCopyingOriginals(status, access: access) }
      }
    }
  }

  func cancelCopyingOriginals() {
    originalsCopyCancel?.value = true
  }

  /// Cancels the copy and calls `handler` once its folder is gone.
  func stopCopyingOriginals(then handler: @escaping () -> Void) {
    guard isWritingOriginals else { return handler() }
    afterCopyingOriginals.append(handler)
    cancelCopyingOriginals()
  }

  private func finishCopyingOriginals(_ status: OriginalsCopyStatus?, access: [URL]) {
    sourceStore.endScanAccess(access)
    originalsCopyCancel = nil
    originalsCopy = status
    let handlers = afterCopyingOriginals
    afterCopyingOriginals = []
    handlers.forEach { $0() }
  }

  /// Runs in the background. Returns nil when the copy was cancelled and the new
  /// folder is gone.
  nonisolated private static func copyOriginals(
    of sets: [ClipSet], sources: [URL], into destination: URL, named name: String, cancel: AtomicFlag,
    progress: @escaping (Int, Int) -> Void
  ) -> OriginalsCopyStatus? {
    func failure(_ message: String) -> OriginalsCopyStatus { .finished(message: message, isComplete: false) }
    let scoped = destination.startAccessingSecurityScopedResource()
    defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
    guard !OriginalClips.isInside(destination, sources: sources) else {
      return failure("Nothing was copied. Choose a folder outside the open recordings.")
    }
    let files = OriginalClips.files(of: sets, sources: sources)
    if let missing = OriginalClips.missingBytes(for: files, in: destination) {
      let size = ByteCountFormatter.string(fromByteCount: missing, countStyle: .file)
      return failure("Nothing was copied. The chosen place needs \(size) more free space.")
    }
    progress(0, files.count)
    do {
      let folder = try OriginalClips.makeFolder(named: name, in: destination)
      let failed: [OriginalClips.File]
      do {
        failed = try OriginalClips.copy(files, to: folder, onFile: { progress($0, files.count) }, isCancelled: { cancel.value })
      } catch {
        try? FileManager.default.removeItem(at: folder)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return failure("The copy was stopped, but “\(folder.lastPathComponent)” could not be removed.")
      }
      let isComplete = failed.isEmpty
      let place = isComplete ? try OriginalClips.finish(folder, as: name) : folder
      let result = "\(files.count - failed.count) of \(files.count) files copied to “\(place.lastPathComponent)” and checked."
      guard !isComplete else { return .finished(message: result, isComplete: true) }
      return failure("\(result) Not copied: \(ExportEvidenceNotes.clipList(failed.map { $0.source.lastPathComponent })).")
    } catch {
      return failure("Nothing was copied. \(error.localizedDescription)")
    }
  }

  func dismissExportStatus() {
    let job = exporter.currentJob
    exporter.dismissStatus()
    // Files has confirmed its copies, so those in temporary storage only take up space.
    if let job, case .savedToFiles(let count, _)? = confirmedExportCopies[job.id], count >= job.savedOutputURLs.count {
      deleteExportResult(job)
    }
  }

  /// Deletes a movie that waits in temporary storage on iPhone and iPad, never a
  /// file anywhere else.
  func deleteExportResult(_ job: ExportJobSnapshot) {
    guard !exporter.isExporting else { return }
    if exporter.deleteTemporaryResult(job) {
      exportTransfers[job.id] = nil
      confirmedExportCopies[job.id] = nil
    } else {
      errorMessage = "The video could not be deleted from temporary storage. Try again."
      showError = true
    }
    recheckExportPlan()
  }

  func beginTrimDrag() {
    timelineStore.setDragging(true)
    publishTrim()
  }

  func updateTrimRange(startSeconds: Double, endSeconds: Double, snapToMinute: Bool = false) {
    setTrimRange(startSeconds: startSeconds, endSeconds: endSeconds, snapToMinute: snapToMinute)
  }

  func endTrimDrag(startSeconds: Double, endSeconds: Double) {
    timelineStore.setDragging(false)
    // A drag is an exact edit: release keeps what the handles showed.
    setTrimRange(startSeconds: startSeconds, endSeconds: endSeconds)
  }

  func updateTrimStart(from date: Date) {
    setTrimRange(
      startSeconds: globalSeconds(for: date),
      endSeconds: trimEndSeconds
    )
  }

  func updateTrimEnd(from date: Date) {
    setTrimRange(
      startSeconds: trimStartSeconds,
      endSeconds: globalSeconds(for: date)
    )
  }

  @discardableResult
  func applyTrimStartInput(_ text: String) -> Bool {
    guard let seconds = timelineSeconds(typed: text) else { return false }
    return applyTrimEdit(startSeconds: seconds, endSeconds: trimEndSeconds)
  }

  @discardableResult
  func applyTrimEndInput(_ text: String) -> Bool {
    guard let seconds = timelineSeconds(typed: text) else { return false }
    return applyTrimEdit(startSeconds: trimStartSeconds, endSeconds: seconds)
  }

  func beginSeek() {
    guard !isUserSeeking else { return }
    wasPlayingBeforeSeek = playback.isPlaying
    playback.pause()
    isUserSeeking = true
    debug("seek begin at \(String(format: "%.2f", currentSeconds))s", category: "seek")
  }

  func endSeek() {
    guard isUserSeeking else { return }
    isUserSeeking = false
    seekToGlobalTime(currentSeconds, exact: true)
    if wasPlayingBeforeSeek { playback.play() }
    debug("seek end at \(String(format: "%.2f", currentSeconds))s", category: "seek")
  }

  /// iPhone and iPad may end the app at any time once it has left the foreground.
  /// A drag that was under way gets no end of its own, so it ends here.
  func leaveForeground() {
    endSeek()
    if isDraggingTrim { endTrimDrag(startSeconds: trimStartSeconds, endSeconds: trimEndSeconds) }
    saveSession()
  }

  private func saveSession() {
    guard !isDemo, !clipSets.isEmpty, !sourceURLs.isEmpty else { return }
    let isWholeRecording = trimStartSeconds <= 0.001 && trimEndSeconds >= totalDuration - 0.001
    let selected = isWholeRecording ? [] : selectedIntervalsForExport
    let segment = timelineSegment(at: currentSeconds)
    sourceStore.savedSession = SavedSession(
      sourcePaths: SourceStore.places(of: sourceURLs),
      rangeStart: selected.first.map { .init(clipID: $0.clipID, seconds: $0.localStart) },
      rangeEnd: selected.last.map { .init(clipID: $0.clipID, seconds: $0.localEnd) },
      playhead: segment.clipIndex.map {
        .init(clipID: clipSets[$0].id, seconds: max(0, currentSeconds - segment.startSeconds))
      },
      camerasOff: camerasDetected.filter { !selectedExportCameras.contains($0) },
      exportPreset: exportPreset.rawValue,
      engravesTelemetry: exportOverlayOptions.telemetryHUD
    )
  }

  /// Brings back the range and settings that were saved for exactly the open
  /// folders. Returns where the playhead stood, or the start.
  private func restoreSession() -> Double {
    guard let session = sourceStore.savedSession,
          session.sourcePaths == SourceStore.places(of: sourceURLs) else { return 0 }
    let cameras = Set(camerasDetected).subtracting(session.camerasOff)
    if !cameras.isEmpty { selectedExportCameras = cameras }
    if let preset = ExportPreset(rawValue: session.exportPreset) { exportPreset = preset }
    exportOverlayOptions.telemetryHUD = session.engravesTelemetry
    if let start = session.rangeStart.flatMap(globalSeconds(of:)),
       let end = session.rangeEnd.flatMap(globalSeconds(of:)), end > start {
      setTrimRange(startSeconds: start, endSeconds: end)
    }
    return session.playhead.flatMap(globalSeconds(of:)) ?? 0
  }

  /// Nil when the clip is gone or has become shorter than the position.
  private func globalSeconds(of position: SavedSession.Position) -> Double? {
    guard let index = clipSets.firstIndex(where: { $0.id == position.clipID }),
          position.seconds >= 0, position.seconds <= clipSets[index].duration + 0.05 else { return nil }
    return clipStartOffset(at: index) + min(position.seconds, clipSets[index].duration)
  }

  func liveSeek(to seconds: Double) {
    guard isUserSeeking else { return }
    seekToGlobalTime(seconds, exact: false)
  }

  /// `unavailableNames`: dropped items that did not arrive (empty name: unknown).
  func ingestDroppedURLs(_ urls: [URL], selection: Int, unavailableNames: [String] = []) {
    guard selection == selectionGeneration else { return }
    debug("drop ingest: \(urls.map { $0.lastPathComponent }.joined(separator: ", "))", category: "index")
    openSelection(urls, unavailableNames: unavailableNames, selection: selection)
  }

  var sourceSummary: String {
    guard !sourceURLs.isEmpty else { return "" }
    if sourceURLs.count == 1 {
      return sourceURLs[0].path
    }
    return "\(sourceURLs.count) inputs • \(sourceURLs[0].lastPathComponent) + \(sourceURLs.count - 1) more"
  }

  var sourceMenuState: SourceMenuState {
    SourceMenuState(isDemo: isDemo, hasSource: !sourceURLs.isEmpty, isExporting: exporter.isExporting, isIndexing: isIndexing)
  }

  var canReloadSources: Bool {
    sourceMenuState.canReload
  }

  var exportAvailability: ExportAvailability {
    ExportAvailability(hasClips: !clipSets.isEmpty, isDemo: isDemo, isExporting: exporter.isExporting)
  }

  var canExport: Bool {
    exportAvailability.canExport
  }

  var eventReasonOptions: [String] {
    let reasons = Set(eventSummaries.map { $0.reasonTitle }.filter { !$0.isEmpty })
    return ["All"] + reasons.sorted()
  }

  var filteredEventSummaries: [TescamEventSummary] {
    derived.filteredEvents(
      eventSummaries,
      key: EventFilterKey(revision: eventsRevision, query: eventSearchText, reason: eventReasonFilter, mode: eventSortMode, timeZone: indexTimeZone)
    )
  }

  var scanDateRangeSummary: String {
    guard let minDate, let maxDate else { return "Detecting date range" }
    return SourceText.dateRange(from: minDate, to: maxDate, timeZone: indexTimeZone)
  }

  var scanDurationSummary: String {
    ClockText.duration(totalDuration)
  }

  var selectedSetsForExport: [ClipSet] {
    timelineStore.selectedSetsForExport
  }

  var selectedIntervalsForExport: [SelectedClipInterval] {
    timelineStore.selectedIntervals
  }

  var totalMergedFileCount: Int {
    clipSets.reduce(0) { $0 + $1.files.count }
  }

  var duplicateSummaryText: String {
    var parts: [String] = []
    if duplicateSummary.duplicateFileCount > 0 {
      parts.append("\(duplicateSummary.duplicateFileCount) duplicate file\(duplicateSummary.duplicateFileCount == 1 ? "" : "s")")
    }
    if duplicateSummary.duplicateTimestampCount > 0 {
      parts.append("\(duplicateSummary.duplicateTimestampCount) timestamp collision\(duplicateSummary.duplicateTimestampCount == 1 ? "" : "s")")
    }
    if duplicateSummary.overlapSeconds > 0 {
      parts.append("\(ClockText.duration(duplicateSummary.overlapSeconds)) recorded twice")
    }
    return parts.joined(separator: " • ")
  }

  var selectedRangeDescription: String {
    guard !clipSets.isEmpty else { return "No clips selected" }
    let start = ClockText.timeOfDay(trimStartDate, timeZone: indexTimeZone, withDate: true)
    let end = ClockText.timeOfDay(trimEndDate, timeZone: indexTimeZone, withDate: true)
    return "\(start)  ->  \(end)"
  }

  /// The selection in the indexed time zone: clock bounds (dates when it spans
  /// midnight or a clock change), footage length and the jumps inside it.
  var selectionClockLine: String {
    guard !clipSets.isEmpty else { return "No clips selected" }
    return ClockText.selectionLine(
      start: trimStartDate,
      end: trimEndDate,
      footageSeconds: selectedTrimDuration,
      jumpsInside: selectionSummary.clockJumps,
      timeZone: indexTimeZone
    )
  }

  /// Whole-timeline wording: recorded duration versus clock span.
  var clockCoverageLine: String {
    ClockText.coverageLine(clockCoverage)
  }

  func jumpLabel(_ jump: ClockJump) -> String {
    ClockText.jumpLabel(jump, timeZone: indexTimeZone)
  }

  var partialSelectedSetCount: Int { selectionSummary.partialSetCount }

  /// Selected spans, partial coverage and hidden cameras; recomputed only when
  /// the selection, the index or the enabled cameras change.
  var selectionSummary: SelectionSummary {
    let enabled = activeExportCameras
    let key = SelectionSummaryKey(
      clipSetsRevision: clipSetsRevision,
      trimStartSeconds: trimStartSeconds,
      trimEndSeconds: trimEndSeconds,
      enabledCameras: enabled,
      detectedCameras: camerasDetected,
      layoutRequest: layoutRequest
    )
    return derived.selectionSummary(key: key) {
      let selected = ResolvedClipInterval.resolve(selectedIntervalsForExport, sets: clipSets)
      let recorded = Set(selected.flatMap { $0.set.files.keys })
      // Only a camera that has a cell and is switched on can be missing from a span.
      let plan = makeCameraControlPlan(recorded: recorded)
      // A camera that misses the whole selection is missing as well. The Demo has no files at all.
      let absent = recorded.isEmpty ? [] : plan.missingRecordings.filter {
        enabled.contains($0) && camerasDetected.contains($0)
      }
      // The same rule as the export plan, so the two never contradict each other.
      let gaps = selected.map {
        ExportCoverageGap.gaps(
          in: $0.set, cameras: plan.exported + absent, localStart: $0.localStart, localEnd: $0.localEnd, renderStart: 0
        ).map(\.reason)
      }
      return SelectionSummary(
        selectedSpanCount: selected.count,
        partialSetCount: gaps.filter { $0.contains(.absent) }.count,
        hiddenCameraCount: plan.excludedFromExport.count,
        unreadableClipCount: gaps.joined().filter { $0 == .unreadable }.count,
        endedEarlyCount: gaps.joined().filter { $0 == .ended }.count,
        repeatedTimeCount: selected.filter { scanNotes.repeatedTimeSetIDs.contains($0.set.id) }.count,
        recordedCameras: recorded,
        clockRewinds: ClockRewind.all(in: selected),
        clockJumps: ClockJump.all(in: selected)
      )
    }
  }

  var trimStartDate: Date {
    timelineStore.trimStartDate
  }

  var trimEndDate: Date {
    timelineStore.trimEndDate
  }

  var selectedTrimDuration: Double {
    timelineStore.selectedTrimDuration
  }

  /// Everything the planned export depends on. The plan is recomputed when it changes.
  var exportPlanKey: ExportPlanKey {
    ExportPlanKey(
      clipSetsRevision: clipSetsRevision,
      trimStartSeconds: trimStartSeconds,
      trimEndSeconds: trimEndSeconds,
      cameras: activeExportCameras,
      preset: effectiveExportPreset,
      overlay: effectiveExportOverlayOptions,
      evidence: evidenceFilesEnabled,
      evidenceTelemetry: evidenceTelemetryEnabled,
      layout: layoutRequest,
      hasCameraTrack: !cameraTrack.isEmpty,
      revision: exportPlanRevision
    )
  }

  /// Works the plan out again with unchanged settings: after an export, and when
  /// the app is back on screen, because space can have been freed in between.
  func recheckExportPlan() {
    exportPlanRevision += 1
  }

  /// The plan for the current settings, or nil while it is being worked out.
  var currentExportPlan: ExportPlanSummary? {
    guard let exportPlan, exportPlan.key == exportPlanKey else { return nil }
    return exportPlan.summary
  }

  /// A blocking problem found before rendering; Export stays disabled until it is fixed.
  var exportPlanBlocker: String? {
    guard let summary = currentExportPlan, summary.isBlocked else { return nil }
    return summary.blockingNotices.map { [$0.message, $0.remedy].compactMap { $0 }.joined(separator: " ") }.joined(separator: " ")
  }

  /// Waits for the controls to stop changing (a trim drag changes the key every
  /// frame), then refreshes. SwiftUI cancels the wait when the key changes again.
  func refreshExportPlanAfterSettling() async {
    try? await Task.sleep(for: .milliseconds(250))
    guard !Task.isCancelled else { return }
    await refreshExportPlan()
  }

  /// Builds the plan off the main thread from the same `ExportPlan` the renderer
  /// uses, plus the file-system facts only a probe can give. Called by the view
  /// whenever `exportPlanKey` changes; a stale result is dropped.
  func refreshExportPlan() async {
    let key = exportPlanKey
    guard !clipSets.isEmpty, !isDemo else {
      exportPlan = nil
      return
    }
    let probeURL = FileManager.default.temporaryDirectory.appendingPathComponent("tescam_plan.\(effectiveExportPreset.defaultExtension)")
    guard let request = makeExportRequest(for: probeURL, preserveChosenFileURL: true) else {
      exportPlan = ExportPlanResult(key: key, summary: nil)
      return
    }
    let zone = indexTimeZone
    let codec = exportCodecLabel
    #if os(macOS)
    let destination = ExportPlanEnvironment.Destination.chosenInSavePanel
    let folderSource = rootURL ?? sourceURLs.first
    #else
    let destination = ExportPlanEnvironment.Destination.temporaryStorage
    let folderSource: URL? = FileManager.default.temporaryDirectory
    #endif
    let summary: ExportPlanSummary? = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        guard let plan = try? ExportPlan(request: request) else {
          continuation.resume(returning: nil)
          return
        }
        var folder = folderSource
        if let candidate = folder,
           (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
          folder = candidate.deletingLastPathComponent()
        }
        let environment = ExportPlanEnvironmentProbe.probe(
          sets: plan.sets,
          cameras: plan.enabledCameras,
          destination: destination,
          destinationFolder: folder
        )
        continuation.resume(returning: ExportPlanSummary.make(
          plan: plan,
          timeZone: zone,
          codecLabel: codec,
          environment: environment
        ))
      }
    }
    guard key == exportPlanKey else { return }
    exportPlan = ExportPlanResult(key: key, summary: summary)
  }

  var exportWarningsPreview: [String] {
    var warnings: [String] = []
    if partialSelectedSetCount > 0 {
      warnings.append("\(partialSelectedSetCount) selected \(partialSelectedSetCount == 1 ? "clip is" : "clips are") missing one or more enabled cameras and will use black placeholders.")
    }
    if !hiddenExportCameraNames.isEmpty {
      warnings.append("Hidden cameras will export as black tiles: \(hiddenExportCameraNames.joined(separator: ", ")).")
    }
    return warnings
  }

  /// Recorded cameras the user switched off: black cells in the export.
  var hiddenExportCameraNames: [String] {
    cameraControlPlan.excludedFromExport.map(\.displayName)
  }

  var activeExportCameras: Set<Camera> {
    let detected = Set(camerasDetected)
    let filtered = selectedExportCameras.intersection(detected)
    if !filtered.isEmpty {
      return filtered
    }
    return detected.isEmpty ? Set(Camera.allCases) : detected
  }

  var effectiveExportOverlayOptions: ExportOverlayOptions {
    var options = exportOverlayOptions
    if privacyMode {
      options.telemetryHUD = false
      options.routeMap = false
      options.privacyMask = true
      options.includeReport = false
    }
    return options
  }

  /// The codec the export will adopt from the source footage: the first
  /// readable camera's codec across the sets selected for export, preferring a
  /// concrete H.264/HEVC over `.other`, defaulting to `.hevc` when unknown.
  var dominantSourceCodec: VideoCodec {
    for set in selectedSetsForExport {
      if let codec = set.dominantCodec, codec == .hevc || codec == .h264 {
        return codec
      }
    }
    for set in clipSets {
      if let codec = set.dominantCodec, codec == .hevc || codec == .h264 {
        return codec
      }
    }
    return .hevc
  }

  /// Whether the export will composite + re-encode (vs. lossless passthrough
  /// mux).
  var exportWillReencode: Bool {
    effectiveExportPreset != .originalTracksMOV
  }

  /// Human-readable codec label for the active export mode.
  var exportCodecLabel: String {
    switch effectiveExportPreset {
    case .maxQualityH264:
      return "H.264"
    case .maxQualityHEVC, .fastHEVC, .socialShareHEVC, .proxyHEVC:
      return "H.265"
    case .editFriendlyProRes:
      return "ProRes"
    case .originalTracksMOV:
      return dominantSourceCodec.displayName
    }
  }

  /// Caption beneath the export cluster.
  var exportModeCaption: String {
    exportWillReencode
      ? "Grid export · \(exportCodecLabel)"
      : "Muxed · originals preserved"
  }

  var effectiveExportPreset: ExportPreset {
    resolvedExportPreset(
      requested: exportPreset,
      overlayOptions: effectiveExportOverlayOptions,
      cameraTrack: cameraTrack
    )
  }

  var activePreviewCameras: [Camera] {
    let ordered = camerasForCurrentLayout()
    switch previewLayoutMode {
    case .focus:
      if let focusedCamera, ordered.contains(focusedCamera) {
        return [focusedCamera]
      }
      return Array(ordered.prefix(1))
    case .frontRear:
      let pair = [.front, .back].filter { ordered.contains($0) }
      return pair.isEmpty ? Array(ordered.prefix(2)) : pair
    case .horizontal, .pictureInPicture, .grid:
      return ordered
    }
  }

  var gridPreviewCameras: [Camera] {
    camerasForCurrentLayout()
  }

  var currentPreviewNaturalSizes: [Camera: CGSize] {
    guard clipSets.indices.contains(currentIndex) else { return [:] }
    return clipSets[currentIndex].naturalSizes
  }

  var timelineStartOffsetForCurrentClip: Double {
    currentSegmentStartSeconds
  }

  func shutdownForTermination() {
    selectionGeneration += 1
    stopScan()
    cancelCopyingOriginals()
    playback.stop()
    exporter.cancelExport()
    deactivateSecurityScopedAccess()
  }

  private func updateCurrentSeconds(localSeconds: Double) {
    guard !isUserSeeking else { return }
    let local = max(0, localSeconds)
    let global = min(totalDuration, currentSegmentStartSeconds + local)
    currentSeconds = global
    updateOverlayAndTelemetry(globalSeconds: global, clipIndex: currentSegmentClipIndex, localSeconds: local)
  }

  private func rebuildTimeline() {
    guard !clipSets.isEmpty else {
      timelineStore.clear()
      publishTimeline()
      currentSegmentStartSeconds = 0
      currentSegmentClipIndex = nil
      return
    }

    timelineStore.load(sets: clipSets, minDate: minDate, maxDate: maxDate)
    publishTimeline()
    debug("timeline rebuilt: duration=\(Int(totalDuration)) clock jumps=\(clockCoverage.jumps.count)", category: "timeline")
    currentSegmentStartSeconds = 0
    currentSegmentClipIndex = clipSets.isEmpty ? nil : 0
  }

  func rebuildTimelineForTesting() {
    rebuildTimeline()
  }

  /// Publishes a rebuilt or cleared timeline. Caches and the export plan depend on
  /// `clipSetsRevision`, so a trim edit only calls `publishTrim`.
  private func publishTimeline() {
    clipSets = timelineStore.clipSets
    minDate = timelineStore.minDate
    maxDate = timelineStore.maxDate
    totalDuration = timelineStore.totalDuration
    clockCoverage = timelineStore.clockCoverage
    publishTrim()
  }

  /// Publishes what an accepted range changed. A refusal of an earlier edit no
  /// longer describes the range on screen, nor does the result of a copy.
  private func publishTrim() {
    if selectedStart != timelineStore.selectedStart { selectedStart = timelineStore.selectedStart }
    if selectedEnd != timelineStore.selectedEnd { selectedEnd = timelineStore.selectedEnd }
    if trimStartSeconds != timelineStore.trimStartSeconds { trimStartSeconds = timelineStore.trimStartSeconds }
    if trimEndSeconds != timelineStore.trimEndSeconds { trimEndSeconds = timelineStore.trimEndSeconds }
    if isDraggingTrim != timelineStore.isDraggingTrim { isDraggingTrim = timelineStore.isDraggingTrim }
    if trimEditMessage != nil { trimEditMessage = nil }
    if case .finished = originalsCopy { originalsCopy = nil }
    timeEntry.show(start: trimStartSeconds, end: trimEndSeconds)
  }

  private func setTrimRange(startSeconds: Double, endSeconds: Double, snapToMinute: Bool = false) {
    timelineStore.setTrimRange(startSeconds: startSeconds, endSeconds: endSeconds, snapToMinute: snapToMinute)
    publishTrim()
  }

  func date(forGlobalSeconds seconds: Double) -> Date {
    timelineStore.date(forGlobalSeconds: seconds)
  }

  func globalSeconds(for date: Date) -> Double {
    timelineStore.globalSeconds(for: date)
  }

  private func clipStartOffset(at index: Int) -> Double {
    timelineStore.clipStartOffset(at: index)
  }

  private func activeClipIndex(at globalSeconds: Double) -> Int? {
    timelineStore.activeClipIndex(at: globalSeconds)
  }

  private func timelineSegment(at globalSeconds: Double) -> TimelinePlaybackSegment {
    timelineStore.playbackSegment(at: globalSeconds)
  }

  /// Where playback goes when the loaded clip ends.
  private func nextTimelineSegment() -> PlaybackBoundary.Next {
    // The next segment starts exactly where this one ends (clock jumps are not
    // on the timeline, #22); no fraction is added, so its first frame is shown.
    PlaybackBoundary.next(
      after: PlaybackBoundary.SegmentID(clipIndex: currentSegmentClipIndex, startSeconds: currentSegmentStartSeconds),
      duration: playback.currentDuration,
      totalDuration: totalDuration,
      resolve: { [timelineStore] in
        let segment = timelineStore.playbackSegment(at: $0)
        return PlaybackBoundary.SegmentID(clipIndex: segment.clipIndex, startSeconds: segment.startSeconds)
      }
    )
  }

  /// Readable files of the clip that playback continues with, if there is one.
  private func upcomingClipFiles() -> [Camera: URL] {
    guard case .segment(let start) = nextTimelineSegment(),
          let index = timelineSegment(at: start).clipIndex, clipSets.indices.contains(index) else { return [:] }
    let set = clipSets[index]
    return set.files.filter { !set.unreadableCameras.contains($0.key) }
  }

  private func advanceToNextTimelineSegment() {
    guard totalDuration > 0 else { return }
    guard case .segment(let nextStart) = nextTimelineSegment() else {
      currentSeconds = totalDuration
      updateOverlayAndTelemetry(
        globalSeconds: totalDuration,
        clipIndex: currentSegmentClipIndex,
        localSeconds: playback.currentDuration
      )
      return
    }
    seekToGlobalTime(nextStart, exact: true, autoplay: true)
  }

  private func seekToGlobalTime(_ time: Double, exact: Bool = true, autoplay: Bool = false) {
    guard !clipSets.isEmpty else { return }
    let upperBound = max(0, totalDuration - (1.0 / 30.0))
    let clamped = max(0, min(time, upperBound))
    let segment = timelineSegment(at: clamped)
    guard let clipIndex = segment.clipIndex, clipSets.indices.contains(clipIndex) else { return }
    let isNewRecording = playbackNeedsReload
    let segmentChanged = isNewRecording || playback.files != clipSets[clipIndex].files || !segment.matchesLoadedSegment(
      clipIndex: currentSegmentClipIndex,
      startSeconds: currentSegmentStartSeconds,
      duration: playback.currentDuration
    )
    playbackNeedsReload = false
    currentSegmentStartSeconds = segment.startSeconds
    currentSegmentClipIndex = clipIndex
    let local = max(0, min(clamped - segment.startSeconds, segment.duration))
    if currentIndex != clipIndex { currentIndex = clipIndex }

    if segmentChanged {
      playback.load(set: clipSets[clipIndex], startSeconds: local, sameRecording: !isNewRecording)
      playback.upcomingFiles = upcomingClipFiles()
      debug("seek \(exact ? "exact" : "live") clip \(clipIndex) local=\(String(format: "%.2f", local))", category: "seek")
      if exact || isDemo {
        loadTelemetry(for: clipSets[clipIndex])
      } else {
        clearTelemetry()
      }
    } else {
      if exact, telemetryURL != TelemetrySource.choose(for: clipSets[clipIndex])?.url {
        loadTelemetry(for: clipSets[clipIndex])
      }
      playback.seek(to: local, exact: exact)
    }

    currentSeconds = clamped
    updateOverlayAndTelemetry(globalSeconds: clamped, clipIndex: segment.clipIndex, localSeconds: local)

    if autoplay {
      playback.play()
    }
  }

  private func clearTelemetry() {
    telemetryTask?.cancel()
    telemetryLoadToken &+= 1
    telemetryTimeline = nil
    telemetryURL = nil
    telemetryChoice = nil
    telemetryIsLoading = false
    telemetryModel = nil
    telemetryReading = .unavailable(source: nil, requestedSeconds: 0)
    telemetryText = ""
  }

  private func loadTelemetry(for set: ClipSet?) {
    guard !isDemo else {
      // The demo clips have no files: each shows the same sample readings.
      clearTelemetry()
      telemetryTimeline = demoTelemetryTimeline()
      return
    }
    guard showsVehicleReadings else {
      clearTelemetry()
      // Nothing of the clip is read here, only its first picture.
      if set != nil { finishOpening(of: telemetryLoadToken) }
      return
    }
    telemetryTask?.cancel()
    // The shared source rule: the same camera the HUD and evidence files use.
    let choice = set.flatMap { TelemetrySource.choose(for: $0) }
    let url = choice?.url
    telemetryLoadToken &+= 1
    let loadToken = telemetryLoadToken
    telemetryTimeline = nil
    telemetryModel = nil
    telemetryURL = url
    telemetryChoice = choice
    telemetryIsLoading = url != nil
    telemetryReading = url == nil
      ? .unavailable(source: nil, requestedSeconds: 0)
      : .pending(source: choice, requestedSeconds: 0)
    telemetryText = ""
    guard let fileURL = url else {
      finishOpening(of: loadToken)
      return
    }
    debug("telemetry load \(fileURL.lastPathComponent)", category: "telemetry")
    telemetryTask = Task.detached(priority: .utility) { [weak self] in
      // Someone stepping through events skips most clips: wait until they stay on one.
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled else { return }
      let timeline = try? TelemetryParser.parseTimeline(url: fileURL, shouldStop: { Task.isCancelled })
      guard !Task.isCancelled else { return }
      await self?.finishTelemetryLoad(timeline, from: fileURL, token: loadToken)
    }
  }

  private func finishTelemetryLoad(_ timeline: TelemetryTimeline?, from fileURL: URL, token: Int) {
    guard telemetryURL == fileURL, telemetryLoadToken == token else { return }
    telemetryTimeline = timeline
    telemetryIsLoading = false
    finishOpening(of: token)
    debug(
      timeline == nil ? "telemetry unavailable for \(fileURL.lastPathComponent)" : "telemetry ready for \(fileURL.lastPathComponent)",
      category: "telemetry"
    )
    if let version = timeline?.unknownVersion {
      debug("telemetry message version \(version) is newer than this app knows", category: "telemetry")
    }
    refreshTelemetryOverlay()
  }

  /// The clip is open and its telemetry, where it is shown, has been read. After a
  /// moment, in which its first picture is normally decoded, the source counts as
  /// opened, and the next launch may open it again.
  private func finishOpening(of loadToken: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self, self.telemetryLoadToken == loadToken else { return }
      self.sourceStore.finishOpening()
    }
  }

  private func updateOverlayAndTelemetry(globalSeconds: Double, clipIndex: Int?, localSeconds: Double) {
    // Everything below is published only when it actually changed: a @Published
    // write invalidates every observer even for an equal value.
    let overlay = overlayClock.string(from: date(forGlobalSeconds: globalSeconds))
    if overlayText != overlay { overlayText = overlay }
    let triggers = eventTriggers
    let event = triggers.event(at: globalSeconds)
    // Two events can share one trigger, or lie closer than the tolerance: keep the one the user picked.
    var keepsSelection = false
    if let selected = currentEvent, let event,
       let selectedSeconds = triggers.seconds(for: selected), let eventSeconds = triggers.seconds(for: event) {
      keepsSelection = abs(selectedSeconds - eventSeconds) < 0.001 || abs(selectedSeconds - globalSeconds) < 0.5
    }
    if !keepsSelection, currentEvent?.id != event?.id { currentEvent = event }
    guard clipIndex != nil else {
      if telemetryModel != nil { telemetryModel = nil }
      let none = TelemetryReading.unavailable(source: nil, requestedSeconds: 0)
      if telemetryReading != none { telemetryReading = none }
      if !telemetryText.isEmpty { telemetryText = "" }
      return
    }
    if let trackCamera = cameraForTrack(at: globalSeconds), camerasDetected.contains(trackCamera) {
      if focusedCamera != trackCamera { focusedCamera = trackCamera }
      if previewLayoutMode != .focus { previewLayoutMode = .focus }
    }
    // Same lookup as the native HUD: nearest sample of the shared source, with
    // its status, at the instant `localSeconds` into the clip.
    let reading = TelemetryReading.resolve(
      timeline: telemetryTimeline,
      source: telemetryChoice,
      localSeconds: localSeconds,
      isLoading: telemetryIsLoading
    )
    if telemetryReading != reading { telemetryReading = reading }
    if telemetryModel != reading.model { telemetryModel = reading.model }
    let text = privacyMode ? "" : formatTelemetry(reading)
    if telemetryText != text { telemetryText = text }
  }

  private func expectedCoverageCameras(for set: ClipSet) -> Set<Camera> {
    TelemetryProcessor.expectedCoverageCameras(for: set, layoutProfile: layoutProfile)
  }

  private func formatTelemetry(_ reading: TelemetryReading) -> String {
    TelemetryProcessor.formatTelemetryDetailed(reading, unit: exportOverlayOptions.speedUnit)
  }

  private func orderCameras(_ cams: [Camera], profile: CameraLayoutProfile) -> [Camera] {
    let ordered = profile.orderedCameras.filter { cams.contains($0) }
    let leftovers = cams.filter { !ordered.contains($0) }
    return ordered + leftovers
  }

  private func normalizeSources(_ urls: [URL]) -> [URL] {
    sourceStore.normalize(urls)
  }

  private func rememberLastSources(_ urls: [URL]) {
    sourceStore.rememberBookmarks(for: urls)
  }

  private func restoreBookmarks() -> SourceStore.BookmarkRestoration {
    let restoration = sourceStore.restoreBookmarks()
    if restoration.failedRefreshCount > 0 {
      debug("could not refresh \(restoration.failedRefreshCount) outdated folder bookmark(s)", category: "index")
    }
    return restoration
  }

  func sceneMoved(toBackground isInBackground: Bool) {
    sourceStore.setInBackground(isInBackground)
  }

  /// Opens the remembered folders without being asked, unless the app stopped while
  /// it did so last time: then it only offers them.
  func restoreLastSourcesAtLaunch() {
    let restoration = restoreBookmarks()
    if sourceStore.stoppedWhileOpening {
      let names = restoration.urls.map(\.lastPathComponent) + restoration.missingNames
      restorationReport = RestorationReport.make(restored: [], missing: names, cause: .stoppedWhileOpening)
      debug("the last opening did not finish; folders not reopened", category: "index")
      return
    }
    reopen(restoration)
  }

  private func reopen(_ restoration: SourceStore.BookmarkRestoration) {
    let survey = sourceStore.survey(restoration.urls)
    let missingNames = restoration.missingNames + survey.missingNames
    guard !survey.found.isEmpty else {
      if clipSets.isEmpty || isDemo { restorationReport = RestorationReport.make(restored: [], missing: missingNames) }
      return
    }
    guard reserveSourceSelection() != nil else { return }
    startScan(survey.found, purpose: .restoration, missingNames: missingNames)
  }

  /// Looks for the remembered folders again (a drive that was unplugged may be back).
  /// The session stays as it is unless a folder has come back.
  func retryRestoration() {
    guard !exporter.isExporting, !isIndexing else { return }
    let restoration = restoreBookmarks()
    let nothingCameBack = restoration.urls.allSatisfy { url in
      sourceURLs.contains { SourceStore.isSamePlace($0, url) }
    }
    if !clipSets.isEmpty, !sourceURLs.isEmpty, nothingCameBack {
      // With an open folder gone too, the present notice still says what is loaded.
      if restoration.urls.count == sourceURLs.count {
        restorationReport = RestorationReport.make(restored: restoration.urls.map(\.lastPathComponent), missing: restoration.missingNames)
      }
      return
    }
    reopen(restoration)
  }

  func dismissRestorationReport() {
    restorationReport = nil
  }

  private func deactivateSecurityScopedAccess() {
    sourceStore.deactivateSecurityScope()
  }

  private func defaultExportFilename() -> String {
    exportStore.defaultFilename(
      sets: clipSets,
      preset: effectiveExportPreset,
      trimStartDate: trimStartDate,
      trimEndDate: trimEndDate,
      timeZone: indexTimeZone
    )
  }

  private func resolvedExportPreset(
    requested preset: ExportPreset,
    overlayOptions: ExportOverlayOptions,
    cameraTrack: CameraTrack
  ) -> ExportPreset {
    guard preset == .originalTracksMOV else { return preset }
    if overlayOptions.telemetryHUD
      || overlayOptions.routeMap
      || overlayOptions.privacyMask
      || overlayOptions.needsSidecars
      || !cameraTrack.isEmpty {
      return .maxQualityHEVC
    }
    return preset
  }

  /// The export as it is before the save panel opens, holding its own access to
  /// the recordings. Only the destination is missing: pass the result to
  /// `startPreparedExport`, or release its access if the user cancels.
  func prepareExport(previewOnly: Bool) -> ExportRequest? {
    let placeholder = FileManager.default.temporaryDirectory.appendingPathComponent(defaultExportFilename())
    guard var request = makeExportRequest(for: placeholder, previewOnly: previewOnly, preserveChosenFileURL: true) else {
      return nil
    }
    request.protectedRecordings = clipSets.flatMap { $0.files.values }
    exporter.holdSourceAccess(for: request)
    return request
  }

  /// `inFolder`: the panel named an export folder and the movie gets a free name
  /// in it. Otherwise it named the movie, and if that file exists the system has
  /// already asked whether to replace it.
  func startPreparedExport(_ prepared: ExportRequest, at chosenURL: URL, inFolder: Bool, queued: Bool) {
    var request = prepared
    if inFolder {
      request.outputURL = exportStore.resolvedOutputURL(
        chosenURL: chosenURL,
        preferredFilename: exportStore.defaultFilename(
          sets: request.sets,
          preset: request.preset,
          trimStartDate: request.trimStartDate,
          trimEndDate: request.trimEndDate,
          timeZone: request.evidenceTimeZone
        ),
        preset: request.preset
      )
    } else {
      request.outputURL = chosenURL
      request.replacesExistingFile = FileManager.default.fileExists(atPath: chosenURL.path)
    }
    // The source on screen may be another one by now; its recordings count too.
    request.protectedRecordings += clipSets.flatMap { $0.files.values }
    submitExport(request, queued: queued)
  }

  private func reportEmptyExportRange() {
    errorMessage = "No clips found in the selected range."
    showError = true
  }

  private func exportRange(to chosenURL: URL, previewOnly: Bool, queued: Bool) {
    guard let request = makeExportRequest(for: chosenURL, previewOnly: previewOnly) else {
      reportEmptyExportRange()
      return
    }
    submitExport(request, queued: queued)
  }

  private func submitExport(_ request: ExportRequest, queued: Bool) {
    let preflight = exporter.preflightSummary(request: request)
    if !preflight.canExport {
      exporter.export(request: request)
      return
    }
    debug("export request: preset=\(request.preset.rawValue) cameras=\(request.enabledCameras.map { $0.rawValue }.sorted().joined(separator: ",")) duration=\(String(format: "%.2f", request.totalDuration))", category: "export")
    if queued {
      exporter.enqueue(request: request)
    } else {
      exporter.export(request: request)
    }
  }

  private func debug(_ message: String, category: String = "app") {
    debugLog.record(message, category: category)
  }

  private func buildOutputURL(from chosenURL: URL) -> URL {
    exportStore.resolvedOutputURL(
      chosenURL: chosenURL,
      preferredFilename: defaultExportFilename(),
      preset: effectiveExportPreset
    )
  }

  func resolvedExportURL(forTesting chosenURL: URL) -> URL {
    buildOutputURL(from: chosenURL)
  }

  private func firstAvailableOutputURL(in directory: URL, preferredFilename: String) -> URL {
    exportStore.resolvedOutputURL(
      chosenURL: directory,
      preferredFilename: preferredFilename,
      preset: effectiveExportPreset
    )
  }

  private func uniqueAvailableOutputURL(for preferredURL: URL) -> URL {
    exportStore.resolvedOutputURL(
      chosenURL: preferredURL,
      preferredFilename: preferredURL.lastPathComponent,
      preset: effectiveExportPreset
    )
  }

  private func makeExportRequest(for chosenURL: URL, previewOnly: Bool = false, preserveChosenFileURL: Bool = false) -> ExportRequest? {
    let overlayOptions = effectiveExportOverlayOptions
    let preset = effectiveExportPreset
    let endSeconds: Double
    let rangeText: String
    if previewOnly {
      let duration = min(10, max(0.1, selectedTrimDuration))
      endSeconds = min(trimEndSeconds, trimStartSeconds + duration)
      rangeText = "Preview sample \(Int(duration.rounded()))s"
    } else {
      endSeconds = trimEndSeconds
      rangeText = selectedRangeDescription
    }
    let intervals = timelineStore.selectedIntervals(startSeconds: trimStartSeconds, endSeconds: endSeconds)
    let sets = timelineStore.sets(for: intervals)
    let bounds = SelectedClipInterval.clockBounds(of: intervals, sets: sets)
    let startDate = bounds?.start ?? trimStartDate
    let endDate = bounds?.end ?? (previewOnly ? startDate.addingTimeInterval(0.1) : trimEndDate)
    return exportStore.makeRequest(
      sets: sets,
      chosenURL: chosenURL,
      preset: preset,
      enabledCameras: activeExportCameras,
      layoutRequest: layoutRequest,
      overlayOptions: overlayOptions,
      trimStartSeconds: trimStartSeconds,
      trimEndSeconds: endSeconds,
      trimStartDate: startDate,
      trimEndDate: endDate,
      intervals: intervals,
      selectedRangeText: rangeText,
      partialClipCount: partialSelectedSetCount,
      cameraTrack: cameraTrack,
      isPreviewSample: previewOnly,
      evidenceFiles: evidenceFilesEnabled && !previewOnly,
      evidenceTelemetry: evidenceTelemetryEnabled,
      evidenceSourceRoots: sourceURLs.isEmpty ? (rootURL.map { [$0] } ?? []) : sourceURLs,
      evidenceTimeZone: indexTimeZone,
      preserveChosenFileURL: preserveChosenFileURL
    )
  }

  func setExportPreset(_ preset: ExportPreset) {
    exportPreset = preset
    switch preset {
    case .originalTracksMOV:
      exportOverlayOptions.telemetryHUD = false
      exportOverlayOptions.routeMap = false
      exportOverlayOptions.includeReport = false
      exportOverlayOptions.includeScreenshot = false
    case .maxQualityHEVC, .maxQualityH264, .fastHEVC, .socialShareHEVC, .proxyHEVC, .editFriendlyProRes:
      break
    }
  }

  private func buildHealthSummary(from sets: [ClipSet]) -> ExportHealthSummary {
    TelemetryProcessor.buildHealthSummary(from: sets, layoutProfile: layoutProfile)
  }

  private func buildClipHealthFacts(from sets: [ClipSet]) -> [ClipHealthFact] {
    TelemetryProcessor.buildClipHealthFacts(from: sets, layoutProfile: layoutProfile)
  }

  /// The preview shows the grid of the selected range, like the export.
  private func camerasForCurrentLayout() -> [Camera] {
    let recorded = exportRangeCameras
    let plan = CameraLayoutPlan.build(
      requestedProfile: layoutRequest,
      detectedCameras: recorded,
      enabledCameras: [],
      naturalSizes: [:]
    )
    let ordered = plan.renderOrder.filter { recorded.contains($0) }
    return ordered.isEmpty ? camerasDetected : ordered
  }

  #if DEBUG
  private func applyDebugLaunchModeIfNeeded() -> Bool {
    let environment = ProcessInfo.processInfo.environment
    let arguments = ProcessInfo.processInfo.arguments

    if let mode = debugLaunchMode(environment: environment, arguments: arguments)?.lowercased() {
      switch mode {
      case "blank":
        return true
      case "sample":
        loadDemoTimeline()
        return true
      default:
        break
      }
    }

    let rawSource = environment[DebugEnvironment.source] ?? ""
    // A UI test given a synthetic source (TESCAM_DEBUG_SOURCE) still loads it.
    if environment[DebugEnvironment.xCTestConfiguration] != nil, rawSource.isEmpty {
      return true
    }

    guard !rawSource.isEmpty else {
      return false
    }
    let raw = rawSource

    let urls = raw
      .split(separator: ":")
      .map { URL(fileURLWithPath: String($0)) }
    guard !urls.isEmpty else { return false }
    indexSources(urls)
    return true
  }

  private func debugLaunchMode(environment: [String: String], arguments: [String]) -> String? {
    if let mode = environment[DebugEnvironment.uiTestMode], !mode.isEmpty {
      return mode
    }

    if let index = arguments.firstIndex(of: "--tescam-ui-test-mode"),
       arguments.indices.contains(arguments.index(after: index)) {
      return arguments[arguments.index(after: index)]
    }

    let prefix = "--tescam-ui-test-mode="
    if let argument = arguments.first(where: { $0.hasPrefix(prefix) }) {
      return String(argument.dropFirst(prefix.count))
    }

    return nil
  }

  /// Starts the export of the 06-export-status screenshot scene into the debug
  /// export folder, never a save panel. Demo has no recording, so it does nothing
  /// there and the scene shows the workspace with its Demo explanation.
  func exportRangeForScreenshotScene() {
    guard !clipSets.isEmpty, !isDemo, !exporter.isExporting else { return }
    guard let url = debugOutputURL(requireUITestMode: false) else { return }
    normalizeRange()
    exportRange(to: url, previewOnly: false, queued: false)
  }

  private func debugOutputURL(requireUITestMode: Bool = true) -> URL? {
    let environment = ProcessInfo.processInfo.environment
    guard !requireUITestMode || environment[DebugEnvironment.uiTestMode] != nil else {
      return nil
    }
    let fileManager = FileManager.default
    let fallbackDirectory = fileManager.temporaryDirectory

    if let raw = environment[DebugEnvironment.exportDirectory], !raw.isEmpty {
      let candidate = URL(fileURLWithPath: raw, isDirectory: true)
      if ensureWritableDirectory(candidate, fileManager: fileManager) {
        return firstAvailableOutputURL(in: candidate, preferredFilename: defaultExportFilename())
      }
    }

    return firstAvailableOutputURL(in: fallbackDirectory, preferredFilename: defaultExportFilename())
  }

  private func ensureWritableDirectory(_ directory: URL, fileManager: FileManager) -> Bool {
    guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
      return false
    }
    let probeURL = directory.appendingPathComponent(".tescam-ui-test-\(UUID().uuidString)")
    let created = fileManager.createFile(atPath: probeURL.path, contents: Data())
    if created {
      try? fileManager.removeItem(at: probeURL)
    }
    return created
  }
  #endif

  #if os(macOS)
  private func presentOpenPanel(_ panel: NSOpenPanel, completion: @escaping ([URL]) -> Void) {
    PlatformFileAccess.presentOpenPanel(panel, completion: completion)
  }

  private func presentSavePanel(_ panel: NSSavePanel, completion: @escaping (URL) -> Void) {
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let url = panel.url else { return }
        completion(url)
      }
      return
    }

    if panel.runModal() == .OK, let url = panel.url {
      completion(url)
    }
  }
  #endif

  private func loadSampleTimeline() {
    let base = Date()
    let sampleSets = [
      ClipSet(timestamp: "sample_1", date: base, duration: 10, files: [:]),
      ClipSet(timestamp: "sample_2", date: base.addingTimeInterval(60), duration: 10, files: [:]),
      ClipSet(timestamp: "sample_3", date: base.addingTimeInterval(120), duration: 10, files: [:])
    ]
    sourceURLs = []
    isDemo = true
    clipSets = sampleSets
    minDate = sampleSets.first?.date
    maxDate = sampleSets.last?.endDate
    layoutProfile = .hw4SixCam
    camerasDetected = [.front, .back, .left, .right, .left_pillar, .right_pillar]
    selectedExportCameras = Set(camerasDetected)
    eventSummaries = demoEventSummaries(for: sampleSets)
    clipHealthFacts = buildClipHealthFacts(from: sampleSets)
    duplicateSummary = DuplicateResolutionSummary(
      duplicateFileCount: 0,
      duplicateTimestampCount: 0,
      overlapSeconds: 0
    )
    scanNotes = ScanNotes()
    currentEvent = eventSummaries.first
    eventSearchText = ""
    eventReasonFilter = "all"
    layoutPresetStatus = ""
    cameraTrack = .empty
    currentIndex = 0
    overlayText = formatDateTime(base)
    rebuildTimeline()
    setTrimRange(startSeconds: 0, endSeconds: totalDuration)
    currentSeconds = 0
    playbackNeedsReload = true
    seekToGlobalTime(0, exact: true)
  }

  private func demoEventSummaries(for sets: [ClipSet]) -> [TescamEventSummary] {
    let coordinates = demoCoordinates
    return sets.enumerated().map { index, set in
      #if DEBUG
      // Exercise a recorded trigger inside the second Drive clip in UI tests.
      let eventTimestamp = set.date.addingTimeInterval(index == 2 ? 4 : 0)
      #else
      let eventTimestamp = set.date
      #endif
      return TescamEventSummary(
        id: "demo-\(index)",
        clipIndex: index,
        timestamp: eventTimestamp,
        folderURL: nil,
        thumbnailURL: nil,
        city: "Demo",
        street: "Sample route",
        reason: index == 1 ? "sentry" : "drive",
        camera: Camera.front.rawValue,
        coordinate: coordinates[index % coordinates.count]
      )
    }
  }

  private func demoTelemetryTimeline() -> TelemetryTimeline {
    // One sample every half second across the 10 s demo clips, so a seek never
    // lands on a stale sample.
    TelemetryTimeline(frames: (0...20).map { index in
      TelemetryFrame(timestampMs: Double(index) * 500, sei: demoTelemetryMetadata())
    })
  }

  private func demoTelemetryMetadata() -> SeiMetadata {
    var metadata = SeiMetadata()
    metadata.gearState = .drive
    metadata.vehicleSpeedMps = 13.4
    metadata.acceleratorPedalPosition = 18
    metadata.steeringWheelAngle = -4
    metadata.autopilotState = .tacc
    metadata.latitudeDeg = demoCoordinates[0].latitude
    metadata.longitudeDeg = demoCoordinates[0].longitude
    metadata.headingDeg = 272
    return metadata
  }

  private var demoCoordinates: [TelemetryCoordinate] {
    [
      TelemetryCoordinate(latitude: 51.50740, longitude: -0.12780),
      TelemetryCoordinate(latitude: 51.50795, longitude: -0.13210),
      TelemetryCoordinate(latitude: 51.50860, longitude: -0.13620)
    ]
  }

}
