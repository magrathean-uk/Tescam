import Foundation
import Testing
import TescamTelemetry
@testable import Tescam

/// Telemetry source choice, validity and timing shared by the preview, the
/// native HUD and the evidence files (#30).
struct TelemetryReadingTests {
  private let anchor = Date(timeIntervalSince1970: 1_775_650_200)

  private func set(_ cameras: [Camera], unreadable: Set<Camera> = [], id: String = "a") -> ClipSet {
    var files: [Camera: URL] = [:]
    for camera in cameras {
      files[camera] = URL(fileURLWithPath: "/tmp/\(id)-\(camera.rawValue).mov")
    }
    return ClipSet(
      timestamp: id, date: anchor, duration: 60, files: files, unreadableCameras: unreadable
    )
  }

  private func sei(speedMps: Float = 10, latitude: Double = 51.5, longitude: Double = -0.12) -> SeiMetadata {
    var value = SeiMetadata()
    value.vehicleSpeedMps = speedMps
    value.latitudeDeg = latitude
    value.longitudeDeg = longitude
    value.headingDeg = 90
    return value
  }

  private func timeline(_ times: [Double], estimated: Bool = false, speedMps: Float = 10) -> TelemetryTimeline {
    TelemetryTimeline(frames: times.map {
      TelemetryFrame(timestampMs: $0 * 1000, sei: sei(speedMps: speedMps), isTimeEstimated: estimated)
    })
  }

  // MARK: Source choice

  @Test func sideCameraOnlySetsChooseTheSameCameraEveryTime() {
    // Front and back missing: the camera is decided by the fixed order, not by
    // dictionary iteration order.
    let cameras: [Camera] = [.right_pillar, .left_pillar, .right, .left, .right_repeater, .left_repeater]
    for rotation in 0..<cameras.count {
      let rotated = Array(cameras[rotation...] + cameras[..<rotation])
      let choice = TelemetrySource.choose(for: set(rotated))
      #expect(choice?.camera == .left_repeater)
    }
    #expect(TelemetrySource.choose(for: set([.right, .left_pillar]))?.camera == .right)
  }

  @Test func frontThenBackAreStillPreferred() {
    #expect(TelemetrySource.choose(for: set([.back, .left, .front]))?.camera == .front)
    #expect(TelemetrySource.choose(for: set([.left, .back]))?.camera == .back)
  }

  @Test func unreadableCamerasAreSkippedUnlessNothingElseIsLeft() {
    #expect(TelemetrySource.choose(for: set([.front, .left], unreadable: [.front]))?.camera == .left)
    #expect(TelemetrySource.choose(for: set([.front, .left], unreadable: [.front, .left]))?.camera == .front)
    #expect(TelemetrySource.choose(for: set([])) == nil)
  }

  @Test func evidenceAndPreviewUseTheSameSource() {
    let side = set([.right_pillar, .left_repeater, .right])
    #expect(EvidenceExporter.telemetrySourceURL(for: side) == TelemetrySource.choose(for: side)?.url)
    #expect(EvidenceExporter.telemetrySourceURL(for: side) == side.files[.left_repeater])
  }

  // MARK: Statuses

  @Test func readingStatusesAreDistinguishable() {
    let choice = TelemetrySource.choose(for: set([.left_repeater]))
    let current = TelemetryReading.resolve(timeline: timeline([0, 1, 2]), source: choice, localSeconds: 1.02)
    let estimated = TelemetryReading.resolve(timeline: timeline([0, 1, 2], estimated: true), source: choice, localSeconds: 1)
    let stale = TelemetryReading.resolve(timeline: timeline([0, 30]), source: choice, localSeconds: 15)
    let pending = TelemetryReading.resolve(timeline: nil, source: choice, localSeconds: 1, isLoading: true)
    let missing = TelemetryReading.resolve(timeline: nil, source: nil, localSeconds: 1)
    let unreadable = TelemetryReading.resolve(timeline: nil, source: choice, localSeconds: 1)
    let empty = TelemetryReading.resolve(timeline: TelemetryTimeline(frames: []), source: choice, localSeconds: 1)

    #expect(current.status == .current)
    #expect(estimated.status == .estimated)
    #expect(stale.status == .stale)
    #expect(pending.status == .pending)
    #expect(missing.status == .unavailable)
    #expect(unreadable.status == .unreadable)
    #expect(empty.status == .unavailable)
    #expect(current.caveat == nil)
    let caveats = [estimated, stale, pending, missing, unreadable].compactMap(\.caveat)
    #expect(Set(caveats).count == 5)
    #expect(current.hasValues && estimated.hasValues && stale.hasValues)
    #expect(!pending.hasValues && !missing.hasValues && !unreadable.hasValues)
    #expect(pending.locationLabel == "Loading")
    #expect(current.locationLabel == "51.50000, -0.12000")
    #expect(current.source?.camera == .left_repeater)
  }

  @Test func staleAfterALargeGapButNotWithinTheThreshold() {
    let data = timeline([0, 0.5, 1, 4])
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: 1.9).status == .current)
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: 2.4).status == .stale)
    // Past the last sample.
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: 4.5).status == .current)
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: 9).status == .stale)
  }

  @Test func theReadingNamesTheSourceInstant() {
    let choice = TelemetrySource.choose(for: set([.left_repeater]))
    let clip = set([.left_repeater])
    let reading = TelemetryReading.resolve(timeline: timeline([0, 1, 2]), source: choice, localSeconds: 1.2)
    #expect(reading.sampleSeconds == 1)
    #expect(abs((reading.offsetSeconds ?? 9) - -0.2) < 1e-9)
    #expect(TelemetryClock.sourceInstant(of: clip, reading: reading) == anchor.addingTimeInterval(1))
  }

  @Test func trimBoundariesReadTheSampleAtTheBoundary() {
    let data = timeline([0, 0.5, 1])
    // First and last instant of a passage: samples exactly at the boundaries.
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: 0).sampleSeconds == 0)
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: 1).sampleSeconds == 1)
    // Negative or non-finite requests clamp to the clip start.
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: -3).requestedSeconds == 0)
    #expect(TelemetryReading.resolve(timeline: data, source: nil, localSeconds: .nan).requestedSeconds == 0)
  }

  // MARK: Validity and units

  @Test func aGenuineZeroStaysZero() {
    let reading = TelemetryReading.resolve(timeline: timeline([0], speedMps: 0), source: nil, localSeconds: 0)
    #expect(reading.model?.speedKmh == 0)
    #expect(reading.model?.speedText(unit: .kilometersPerHour) == "0.0 km/h")
    #expect(reading.speedLabel(unit: .milesPerHour) == "0.0 mph")
  }

  @Test func invalidNumbersAreMissingNotZero() {
    let reading = TelemetryReading.resolve(timeline: timeline([0], speedMps: .nan), source: nil, localSeconds: 0)
    #expect(reading.status == .current)
    #expect(reading.model?.speedKmh == nil)
    #expect(reading.model?.speedText(unit: .kilometersPerHour) == "--")
    #expect(reading.speedLabel(unit: .kilometersPerHour) == "--")
    var corrupt = sei()
    corrupt.steeringWheelAngle = .infinity
    corrupt.linearAccelY = .nan
    let model = TelemetryDisplayModel(sei: corrupt)
    #expect(model.steeringText == "--")
    #expect(model.gForceText == "0.00/--/0.00")
  }

  @Test func missingGPSIsNotAnOriginFix() {
    let none = TelemetryDisplayModel(sei: sei(latitude: 0, longitude: 0))
    #expect(none.coordinate == nil)
    #expect(none.locationText == "No GPS")
    let valid = TelemetryDisplayModel(sei: sei(latitude: 51.5074, longitude: -0.1278))
    #expect(valid.locationText == "51.50740, -0.12780")
  }

  /// A heading that the file left out reads as 0 and must not be shown as north.
  @Test func aHeadingWithoutAPositionIsMissing() {
    var parked = sei(latitude: 0, longitude: 0)
    parked.headingDeg = 0
    #expect(TelemetryDisplayModel(sei: parked).headingText == "--")
    #expect(EvidenceTelemetrySample(sei: parked, date: anchor).headingDeg == nil)
    #expect(TelemetryDisplayModel(sei: sei()).headingText == "90 deg")
    #expect(EvidenceTelemetrySample(sei: sei(), date: anchor).headingDeg == 90)
  }

  @Test func unknownGearAndAssistanceAreNamedAsUnknown() {
    var newer = sei()
    newer.gearState = .init(rawValue: 7)
    newer.autopilotState = .init(rawValue: 9)
    let model = TelemetryDisplayModel(sei: newer)
    #expect(model.gear == "Unknown")
    #expect(model.autopilot == "Unknown")
    #expect(EvidenceTelemetrySample(sei: newer, date: anchor).autopilotState == "unknown")
  }

  @Test func accelerationIsShownInG() {
    var braking = sei()
    braking.linearAccelX = -4.903325
    #expect(TelemetryDisplayModel(sei: braking).gForceText == "-0.50/0.00/0.00")
  }

  @Test func speedUnitsConvertFromMetresPerSecond() {
    let model = TelemetryDisplayModel(sei: sei(speedMps: 10))
    #expect(model.speedText(unit: .kilometersPerHour) == "36.0 km/h")
    #expect(model.speedText(unit: .milesPerHour) == "22.4 mph")
    let reading = TelemetryReading.resolve(timeline: timeline([0], speedMps: 10), source: nil, localSeconds: 0)
    #expect(reading.speedLabel(unit: .kilometersPerHour) == "36.0 km/h")
  }

  @Test func theFirstSpeedUnitFollowsTheRegionUntilOneIsChosen() throws {
    let suite = "telemetry-panel-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func unit(_ region: String) -> TelemetrySpeedUnit {
      TelemetryPanelDefaults.speedUnit(in: defaults, locale: Locale(identifier: region))
    }
    #expect(unit("en_GB") == .milesPerHour)
    #expect(unit("en_US") == .milesPerHour)
    #expect(unit("de_DE") == .kilometersPerHour)

    let old = ExportOverlayOptions(speedUnit: .milesPerHour)
    TelemetryPanelDefaults.store(ExportOverlayOptions(telemetryHUD: true, speedUnit: .milesPerHour), replacing: old, in: defaults)
    #expect(unit("de_DE") == .kilometersPerHour) // Not a choice of unit.

    TelemetryPanelDefaults.store(
      ExportOverlayOptions(telemetryHUDMode: .minimal, speedUnit: .kilometersPerHour), replacing: old, in: defaults
    )
    #expect(unit("en_GB") == .kilometersPerHour)
    #expect(TelemetryPanelDefaults.mode(in: defaults) == .minimal)
  }

  @Test func caveatsLeadTheFormattedLine() {
    let stale = TelemetryReading.resolve(timeline: timeline([0, 30]), source: nil, localSeconds: 15)
    #expect(TelemetryProcessor.formatTelemetryDetailed(stale).hasPrefix("[Stale"))
    #expect(stale.speedLabel(unit: .kilometersPerHour).hasSuffix("(stale)"))
    let estimated = TelemetryReading.resolve(timeline: timeline([0], estimated: true), source: nil, localSeconds: 0)
    #expect(estimated.speedLabel(unit: .kilometersPerHour).hasSuffix("(est.)"))
    let exact = TelemetryReading.resolve(timeline: timeline([0]), source: nil, localSeconds: 0)
    #expect(TelemetryProcessor.formatTelemetryDetailed(exact).hasPrefix("Speed:"))
    let pending = TelemetryReading.pending(source: nil, requestedSeconds: 0)
    #expect(TelemetryProcessor.formatTelemetryDetailed(pending) == "Telemetry loading")
  }

  // MARK: Clock

  @Test func engravedClockShowsTheZoneItIsGiven() {
    // 2026-04-08 12:30:00 UTC. The text the export engraves.
    let instant = Date(timeIntervalSince1970: 1_775_651_400)
    func text(_ zone: String) -> String {
      ExportOverlayDrawing.timestampText(instant, timeZone: TimeZone(identifier: zone)!)
    }
    #expect(text("UTC").hasPrefix("2026-04-08  12:30:00"))
    #expect(text("Europe/London").hasPrefix("2026-04-08  13:30:00"))
    #expect(text("America/New_York").hasPrefix("2026-04-08  08:30:00"))
    #expect(text("Asia/Tokyo").hasPrefix("2026-04-08  21:30:00"))
  }
}
