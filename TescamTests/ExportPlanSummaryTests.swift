import CoreGraphics
import Foundation
import Testing
@testable import Tescam

/// The plan shown beside Export before anything renders (#27): every planned
/// blank or omission is explained, each warning is distinct and offers only a
/// correction the controls can perform, and the canvas follows what is exported.
struct ExportPlanSummaryTests {
  private let start = Date(timeIntervalSince1970: 1_700_000_000)
  private let utc = TimeZone(identifier: "UTC")!
  private let tile = CGSize(width: 1280, height: 960)
  private let four: [Camera] = Camera.hw3ClassicOrder
  private let six: [Camera] = Camera.hw4SixCamOrder

  private func files(_ cameras: [Camera]) -> [Camera: URL] {
    Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) })
  }

  private func clipSet(
    _ cameras: [Camera],
    offset: Double = 0,
    duration: Double = 10,
    sizes: [Camera: CGSize]? = nil,
    unreadable: Set<Camera> = [],
    durations: [Camera: Double]? = nil
  ) -> ClipSet {
    ClipSet(
      timestamp: "set-\(offset)",
      date: start.addingTimeInterval(offset),
      duration: duration,
      files: files(cameras),
      cameraDurations: durations ?? Dictionary(uniqueKeysWithValues: cameras.map { ($0, duration) }),
      naturalSizes: sizes ?? Dictionary(uniqueKeysWithValues: cameras.map { ($0, tile) }),
      unreadableCameras: unreadable
    )
  }

  private struct Built {
    let plan: ExportPlan
    let controls: CameraControlPlan
    let coverage: ClockCoverage
  }

  private func build(
    sets: [ClipSet],
    enabled: Set<Camera>? = nil,
    preset: ExportPreset = .maxQualityHEVC,
    overlay: ExportOverlayOptions = ExportOverlayOptions(),
    evidence: Bool = false,
    evidenceTelemetry: Bool = false
  ) throws -> Built {
    let detected = Set(sets.flatMap { $0.files.keys })
    let selected = enabled ?? detected
    let end = sets.map { $0.date.addingTimeInterval($0.duration) }.max() ?? start
    let request = ExportRequest(
      sets: sets,
      outputURL: URL(fileURLWithPath: "/tmp/plan.\(preset.defaultExtension)"),
      useSixCam: detected.count > 4,
      preset: preset,
      enabledCameras: selected,
      overlayOptions: overlay,
      trimStartSeconds: 0,
      trimEndSeconds: end.timeIntervalSince(start),
      trimStartDate: start,
      trimEndDate: end,
      selectedRangeText: "range",
      partialClipCount: 0,
      evidenceFiles: evidence,
      evidenceTelemetry: evidenceTelemetry
    )
    let plan = try ExportPlan(request: request)
    let layout = CameraLayoutPlan.build(
      requestedProfile: .auto,
      detectedCameras: detected,
      enabledCameras: selected,
      naturalSizes: sets.first?.naturalSizes ?? [:]
    )
    return Built(
      plan: plan,
      controls: CameraControlPlan.make(layout: layout, recorded: detected, selected: selected),
      coverage: ClockCoverage(sets: sets)
    )
  }

  private func summary(
    _ built: Built,
    codec: String = "H.265",
    environment: ExportPlanEnvironment = ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: .max)
  ) -> ExportPlanSummary {
    ExportPlanSummary.make(
      plan: built.plan,
      cameras: built.controls,
      coverage: built.coverage,
      timeZone: utc,
      codecLabel: codec,
      environment: environment
    )
  }

  private func value(_ summary: ExportPlanSummary, _ title: String) -> String? {
    summary.rows.first { $0.title == title }?.value
  }

  // MARK: Four, six and mixed cameras

  @Test func fourCameraPlanStatesFootageOutputAndCamerasAndIsClean() throws {
    let built = try build(sets: [clipSet(four, duration: 10)])
    let plan = summary(built)

    #expect(value(plan, "Output") == "2560 × 1920 px · 2 × 2 grid · H.265 · .mp4")
    #expect(value(plan, "Footage")?.contains("10 s of footage") == true)
    #expect(value(plan, "Cameras") == four.map(\.displayName).joined(separator: ", "))
    #expect(value(plan, "Switched off") == nil && value(plan, "No recording") == nil)
    #expect(plan.blankSpans.isEmpty)
    #expect(plan.isClean && !plan.isBlocked)
    #expect(plan.headline == "10 s · 2560 × 1920 · H.265 · 4 of 4 cameras")
  }

  @Test func sixCameraPlanUsesThreeByTwoGrid() throws {
    let built = try build(sets: [clipSet(six, duration: 20)])
    let plan = summary(built, codec: "H.264")

    #expect(value(plan, "Output") == "3840 × 1920 px · 3 × 2 grid · H.264 · .mp4")
    #expect(plan.headline.hasSuffix("6 of 6 cameras"))
    #expect(plan.isClean)
  }

  @Test func mixedCameraRangeExplainsEveryBlackSpan() throws {
    // The second span has no right pillar and its back camera ends 4 s early.
    let sets = [
      clipSet(six, offset: 0, duration: 10),
      clipSet(
        six.filter { $0 != .right_pillar },
        offset: 10,
        duration: 10,
        durations: Dictionary(uniqueKeysWithValues: six.filter { $0 != .right_pillar }.map { ($0, $0 == .back ? 6.0 : 10.0) })
      )
    ]
    let plan = summary(try build(sets: sets))

    let pillar = plan.blankSpans.first { $0.hasPrefix(Camera.right_pillar.displayName) }
    #expect(pillar?.contains("black for 10 s") == true)
    #expect(pillar?.contains("no clip") == true)
    let back = plan.blankSpans.first { $0.hasPrefix(Camera.back.displayName) }
    #expect(back?.contains("ended early") == true)
    // Every camera that goes black is listed; the others are not.
    #expect(plan.blankSpans.count == 2)
  }

  @Test func switchedOffUnrecordedAndOmittedCamerasEachGetTheirOwnReason() throws {
    // A 4-camera layout (auto) with a recorded Left Pillar that has no cell would be six-up,
    // so use the classic order: Back switched off, Right Repeater never recorded.
    let recorded: [Camera] = [.front, .back, .left_repeater]
    let built = try build(sets: [clipSet(recorded)], enabled: [.front, .left_repeater])
    let plan = summary(built)

    #expect(value(plan, "Cameras") == "Front, Left Repeater")
    #expect(value(plan, "Switched off")?.contains("Back") == true)
    #expect(value(plan, "Switched off")?.contains("Switch them on in Cameras") == true)
    #expect(value(plan, "No recording")?.contains("Right Repeater") == true)
    #expect(plan.headline.hasSuffix("2 of 4 cameras"))
  }

  // MARK: Canvas follows what is exported

  @Test func switchingOffTheLargestCameraShrinksTheCanvas() throws {
    var sizes = Dictionary(uniqueKeysWithValues: four.map { ($0, tile) })
    sizes[.back] = CGSize(width: 2560, height: 1920)
    let sets = [clipSet(four, sizes: sizes)]

    let all = try build(sets: sets).plan
    let withoutBack = try build(sets: sets, enabled: [.front, .left_repeater, .right_repeater]).plan

    #expect(all.canvasSize.width > withoutBack.canvasSize.width)
    // The black cell takes the size of the cameras that are exported.
    #expect(withoutBack.canvasSize == CGSize(width: 2560, height: 1920))
    #expect(withoutBack.tileSize == tile)
  }

  // MARK: Warnings

  @Test func oversizedCanvasIsBlockingAndOffersOnlyTheCameraSwitchThatWorks() throws {
    var sizes = Dictionary(uniqueKeysWithValues: four.map { ($0, tile) })
    sizes[.back] = CGSize(width: 9000, height: 960)
    let built = try build(sets: [clipSet(four, sizes: sizes)])
    let plan = summary(built)

    let notice = try #require(plan.notices.first { $0.kind == .oversizedOutput })
    #expect(notice.severity == .blocking)
    #expect(plan.isBlocked)
    #expect(notice.remedy == "Switch off Back in Cameras to bring it under the limit.")
    // Neither text offers a preset the controls do not have.
    #expect(!(notice.message + (notice.remedy ?? "")).contains("ProRes"))
    // Doing exactly that clears it.
    let fixed = summary(try build(sets: [clipSet(four, sizes: sizes)], enabled: [.front, .left_repeater, .right_repeater]))
    #expect(fixed.notices.allSatisfy { $0.kind != .oversizedOutput })
  }

  @Test func oversizedCanvasWithNoWorkingCorrectionOffersNone() throws {
    let sizes: [Camera: CGSize] = [.front: CGSize(width: 9000, height: 2400)]
    let plan = summary(try build(sets: [clipSet([.front], sizes: sizes)]))

    let notice = try #require(plan.notices.first { $0.kind == .oversizedOutput })
    #expect(notice.remedy == nil)
    let preflight = ExportPreflight(fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: .max))
    let message = preflight.summary(for: try build(sets: [clipSet([.front], sizes: sizes)]).plan).blockingIssues.first?.message
    #expect(message?.hasSuffix("No camera or codec setting brings it under the limit.") == true)
  }

  @Test func preflightMessageNamesTheCameraSwitchThatBringsTheCanvasUnderTheLimit() throws {
    var sizes = Dictionary(uniqueKeysWithValues: four.map { ($0, tile) })
    sizes[.back] = CGSize(width: 9000, height: 960)
    let plan = try build(sets: [clipSet(four, sizes: sizes)]).plan
    let preflight = ExportPreflight(fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: .max))

    let message = preflight.summary(for: plan).blockingIssues.first?.message

    #expect(message?.hasSuffix("Switch off Back in Cameras to bring it under the limit.") == true)
    #expect(message?.contains("ProRes") == false)
  }

  @Test func fullDestinationIsBlockingOnPhoneAndAWarningWithSavePanelOnMac() throws {
    let built = try build(sets: [clipSet(four, duration: 60)], preset: .maxQualityH264)
    let low: Int64 = 800 * 1024 * 1024

    let phone = summary(built, codec: "H.264", environment: ExportPlanEnvironment(destination: .temporaryStorage, availableBytes: low))
    let mac = summary(built, codec: "H.264", environment: ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: low))

    let phoneNotice = try #require(phone.notices.first { $0.kind == .destinationFull })
    #expect(phoneNotice.severity == .blocking)
    #expect(phoneNotice.remedy?.hasPrefix("Free up space on this device") == true)
    #expect(phoneNotice.remedy?.contains("save panel") == false)

    let macNotice = try #require(mac.notices.first { $0.kind == .destinationFull })
    #expect(macNotice.severity == .warning)
    #expect(macNotice.remedy?.hasPrefix("Choose another folder in the save panel") == true)
    // H.265 needs less than the free space here, so the codec switch is a real correction.
    #expect(macNotice.remedy?.contains("switch the codec to H.265") == true)
    #expect(macNotice.message.contains("needs about"))
  }

  @Test func shorteningIsOnlyOfferedWhenAShorterMovieFits() throws {
    let built = try build(sets: [clipSet(four, duration: 600)])
    let some = summary(built, environment: ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: 1500 * 1024 * 1024))
    let none = summary(built, environment: ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: 100 * 1024 * 1024))

    #expect(some.notices.first { $0.kind == .destinationFull }?.remedy?.contains("shorten the range to about") == true)
    #expect(none.notices.first { $0.kind == .destinationFull }?.remedy?.contains("shorten") == false)
  }

  @Test func uncertainCapacityIsItsOwnWarningWithACorrectionOnlyOnTheMac() throws {
    let built = try build(sets: [clipSet(four)])
    let mac = summary(built, environment: ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: nil))
    let phone = summary(built, environment: ExportPlanEnvironment(destination: .temporaryStorage, availableBytes: nil))

    #expect(mac.notices.map(\.kind) == [.capacityUnknown])
    #expect(mac.notices.first?.severity == .warning)
    #expect(mac.notices.first?.remedy?.contains("save panel") == true)
    #expect(phone.notices.map(\.kind) == [.capacityUnknown])
    #expect(phone.notices.first?.remedy == nil)
    #expect(!mac.isBlocked && !phone.isBlocked)
  }

  @Test func unreadableClipsAndVanishedFilesAreDistinctWarnings() throws {
    let sets = [clipSet(four, unreadable: [.back])]
    let environment = ExportPlanEnvironment(
      destination: .chosenInSavePanel, availableBytes: .max, unreadableNow: ["front.mp4"]
    )
    let plan = summary(try build(sets: sets), environment: environment)

    let kinds = plan.notices.map(\.kind)
    #expect(kinds.contains(.unreadableClips))
    #expect(kinds.contains(.sourceFilesUnavailable))
    #expect(kinds.contains(.capacityUnknown) == false)
    let scanned = try #require(plan.notices.first { $0.kind == .unreadableClips })
    #expect(scanned.message.contains("Back"))
    #expect(scanned.remedy == nil)
    let vanished = try #require(plan.notices.first { $0.kind == .sourceFilesUnavailable })
    #expect(vanished.message.contains("front.mp4"))
    #expect(vanished.remedy == "Reconnect the drive, then reload the source.")
    #expect(plan.blankSpans.first?.contains("could not be read") == true)
  }

  @Test func probeNamesFilesThatCannotBeOpenedAndReadsCapacity() throws {
    let sets = [clipSet(four, unreadable: [.right_repeater])]
    let environment = ExportPlanEnvironmentProbe.probe(
      sets: sets,
      cameras: Set(four),
      destination: .chosenInSavePanel,
      destinationFolder: URL(fileURLWithPath: "/tmp"),
      fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: 42),
      isReadable: { $0.lastPathComponent != "back.mp4" }
    )

    // Known-unreadable clips are reported by the index, not counted twice.
    #expect(environment.unreadableNow == ["back.mp4"])
    #expect(environment.availableBytes == 42)
  }

  // MARK: Telemetry and evidence options

  @Test func telemetryAndEvidenceOptionsAreStated() throws {
    let off = summary(try build(sets: [clipSet(four)]))
    #expect(value(off, "Telemetry") == "Not engraved.")
    #expect(value(off, "Evidence files") == "Off.")

    var overlay = ExportOverlayOptions()
    overlay.telemetryHUD = true
    let on = summary(try build(sets: [clipSet(four)], overlay: overlay, evidence: true, evidenceTelemetry: true))
    #expect(value(on, "Telemetry")?.hasPrefix("Engraved in the top left corner, up to") == true)
    #expect(value(on, "Evidence files")?.contains("telemetry CSV and GPX track where the clips carry telemetry and GPS") == true)
    #expect(value(on, "Evidence files")?.contains("folder you name") == true)

    let hashesOnly = summary(try build(sets: [clipSet(four)], evidence: true))
    #expect(value(hashesOnly, "Evidence files")?.contains("without route or driving data") == true)
    #expect(value(hashesOnly, "Evidence files")?.contains("UTC+00:00") == true)

    var privacy = ExportOverlayOptions()
    privacy.privacyMask = true
    let masked = summary(try build(sets: [clipSet(four)], overlay: privacy, evidence: true, evidenceTelemetry: true))
    #expect(value(masked, "Telemetry") == "Not engraved: privacy mode is on.")
    #expect(value(masked, "Evidence files")?.contains("no telemetry CSV or GPX") == true)
  }

  @Test func telemetryPlacementIsTheIndicativeBoundsFromTheTopLeft() {
    let canvas = CGSize(width: 3840, height: 1920)
    let detailed = ExportPlanSummary.telemetryPlacement(canvas: canvas, mode: .detailed)
    let minimal = ExportPlanSummary.telemetryPlacement(canvas: canvas, mode: .minimal)

    let bounds = TelemetryPanelGeometry.indicativeBounds(canvas: canvas, rowCount: 6)
    let margin = TelemetryPanelGeometry.margin(canvas: canvas, viewing: .phoneLandscape)
    #expect(detailed != nil && minimal != nil)
    if let detailed, let minimal {
      #expect(abs(detailed.minX - margin / canvas.width) < 1e-9)
      #expect(abs(detailed.minY - margin / canvas.height) < 1e-9)
      #expect(abs(detailed.width - bounds.width / canvas.width) < 1e-9)
      #expect(abs(detailed.height - bounds.height / canvas.height) < 1e-9)
      #expect(minimal.height < detailed.height)
      #expect(detailed.maxX <= 1 && detailed.maxY <= 1)
    }
    #expect(ExportPlanSummary.telemetryPlacement(canvas: .zero, mode: .detailed) == nil)
  }

  // MARK: Settings recalculate

  @Test func changingSettingsChangesThePlanAndItsKey() throws {
    let sets = [clipSet(four, duration: 30)]
    let before = summary(try build(sets: sets), codec: "H.265")
    let fewer = summary(try build(sets: sets, enabled: [.front, .back]), codec: "H.264")

    #expect(before.headline != fewer.headline)
    #expect(fewer.headline.contains("H.264") && fewer.headline.hasSuffix("2 of 4 cameras"))

    let key = ExportPlanKey(
      clipSetsRevision: 1, trimStartSeconds: 0, trimEndSeconds: 30, cameras: Set(four),
      preset: .maxQualityHEVC, overlay: ExportOverlayOptions(), evidence: false, layout: .auto, hasCameraTrack: false
    )
    var moved = key
    moved.trimEndSeconds = 20
    var switched = key
    switched.preset = .maxQualityH264
    var evidence = key
    evidence.evidence = true
    #expect(key == key)
    #expect(key != moved && key != switched && key != evidence)
  }

  @Test func requiredBytesAndFittingSecondsAgree() {
    let required = ExportPreflight.requiredBytes(preset: .maxQualityHEVC, seconds: 60)
    let fits = ExportPreflight.fittingSeconds(preset: .maxQualityHEVC, availableBytes: required)
    #expect(abs(fits - 60) < 0.001)
    #expect(ExportPreflight.fittingSeconds(preset: .maxQualityHEVC, availableBytes: 1) == 0)
  }
}

private struct PlanStubFileAccess: ExportPreflightFileAccess {
  var canWrite: Bool
  var availableCapacity: Int64?
  func canWrite(to outputURL: URL) -> Bool { canWrite }
  func availableCapacity(forWritingTo outputURL: URL) -> Int64? { availableCapacity }
}
