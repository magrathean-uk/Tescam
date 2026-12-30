import AVFoundation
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
  }

  /// Without `encoderAccepts` every size is taken, so a fixed layout does not
  /// depend on the encoder of the computer that runs the test.
  private func build(
    sets: [ClipSet],
    enabled: Set<Camera>? = nil,
    preset: ExportPreset = .maxQualityHEVC,
    overlay: ExportOverlayOptions = ExportOverlayOptions(),
    evidence: Bool = false,
    evidenceTelemetry: Bool = false,
    encoderAccepts: (ExportPreset, CGSize) -> Bool = { _, _ in true }
  ) throws -> Built {
    let detected = Set(sets.flatMap { $0.files.keys })
    let selected = enabled ?? detected
    let end = sets.map { $0.date.addingTimeInterval($0.duration) }.max() ?? start
    let request = ExportRequest(
      sets: sets,
      outputURL: URL(fileURLWithPath: "/tmp/plan.\(preset.defaultExtension)"),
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
    return Built(plan: try ExportPlan(request: request, encoderAccepts: encoderAccepts))
  }

  /// The codec is named after the preset of the plan, as the app does it.
  private func summary(
    _ built: Built,
    environment: ExportPlanEnvironment = ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: .max)
  ) -> ExportPlanSummary {
    ExportPlanSummary.make(
      plan: built.plan,
      timeZone: utc,
      codecLabel: built.plan.preset == .maxQualityH264 ? "H.264" : "H.265",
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
    #expect(plan.warningLine == nil)
    #expect(plan.headline == "10 s · 2560 × 1920 · H.265 · 4 of 4 cameras")
  }

  @Test func sixCameraPlanUsesThreeByTwoGrid() throws {
    let built = try build(sets: [clipSet(six, duration: 20)], preset: .maxQualityH264)
    let plan = summary(built)

    #expect(value(plan, "Output") == "3840 × 1920 px · 3 × 2 grid · H.264 · .mp4")
    #expect(plan.headline.contains("H.264") && plan.headline.contains("6 of 6"))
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
    // Four cells: Back is switched off, Right Repeater was never recorded, and
    // Left has no cell because Left Repeater takes the one on that side.
    let recorded: [Camera] = [.front, .back, .left_repeater, .left]
    let built = try build(sets: [clipSet(recorded)], enabled: [.front, .left_repeater, .left])
    let plan = summary(built)

    #expect(value(plan, "Cameras") == "Front, Left Repeater")
    #expect(value(plan, "Switched off")?.hasPrefix("Back:") == true)
    #expect(value(plan, "No recording")?.hasPrefix("Right Repeater:") == true)
    #expect(value(plan, "Left out")?.hasPrefix("Left:") == true)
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

  // MARK: Cell sizes

  @Test func aDamagedOrSmallerFirstClipDoesNotShrinkACamera() throws {
    let large = CGSize(width: 2896, height: 1876)
    let small = CGSize(width: 1448, height: 938)
    func sizes(front: CGSize) -> [Camera: CGSize] {
      Dictionary(uniqueKeysWithValues: four.map { ($0, $0 == .front ? front : small) })
    }
    let good = clipSet(four, offset: 10, sizes: sizes(front: large))
    let expected = try build(sets: [good]).plan.canvasSize
    #expect(expected == CGSize(width: 4344, height: 2814))

    // The index gives a clip it cannot read a made-up 1280 x 960.
    let damaged = clipSet(four, sizes: sizes(front: tile), unreadable: [.front])
    #expect(try build(sets: [damaged, good]).plan.canvasSize == expected)
    let smaller = clipSet(four, sizes: sizes(front: small))
    #expect(try build(sets: [smaller, good]).plan.canvasSize == expected)
  }

  // MARK: Encoder limit

  @Test func canvasIsScaledToTheEncoderLimitLikeInTheCommandLine() throws {
    struct Fixture: Decodable {
      struct Case: Decodable {
        let name: String
        let sizes: [String: [Double]]
        let canvas: [Double]
        let fullCanvas: [Double]?
        enum CodingKeys: String, CodingKey {
          case name, sizes, canvas
          case fullCanvas = "full_canvas"
        }
      }
      let maxSide: Int
      let cases: [Case]
      enum CodingKeys: String, CodingKey {
        case maxSide = "max_side"
        case cases
      }
    }
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("fixtures/domain/canvas_limit.json")
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    #expect(ExportPreset.maxQualityHEVC.maximumCanvasSide == fixture.maxSide)
    for item in fixture.cases {
      var sizes: [Camera: CGSize] = [:]
      for (name, size) in item.sizes {
        sizes[try #require(Camera(rawValue: name))] = CGSize(width: size[0], height: size[1])
      }
      let plan = try build(sets: [clipSet(Array(sizes.keys), sizes: sizes)]).plan
      #expect([Double(plan.canvasSize.width), Double(plan.canvasSize.height)] == item.canvas, "\(item.name)")
      #expect(plan.fullCanvasSize.map { [Double($0.width), Double($0.height)] } == item.fullCanvas, "\(item.name)")
    }
  }

  @Test func aFractionalDisplayedSizeGetsTheCellOfTheCommandLine() throws {
    // 64 pixels at 4:3 show as 85.33, which the command line plans as 85. A half goes to the even number.
    for (shown, cell) in [(85.33, 86.0), (84.33, 84.0), (84.5, 84.0), (85.5, 86.0)] {
      let sizes = Dictionary(uniqueKeysWithValues: four.map { ($0, CGSize(width: shown, height: 48)) })
      let plan = try build(sets: [clipSet(four, sizes: sizes)]).plan
      #expect(plan.canvasSize == CGSize(width: cell * 2, height: 96), "\(shown)")
      #expect(plan.fullCanvasSize == nil)
    }
  }

  @Test func sixCamerasWithALargerFrontCameraExportAndThePlanSaysItIsScaled() throws {
    let sizes = Dictionary(uniqueKeysWithValues: six.map {
      ($0, $0 == .front ? CGSize(width: 2896, height: 1876) : CGSize(width: 1448, height: 938))
    })
    let built = try build(sets: [clipSet(six, sizes: sizes)])
    let plan = summary(built)

    #expect(!plan.isBlocked)
    #expect(value(plan, "Output")?.hasPrefix("8190 × 3536 px · 3 × 2 grid") == true)
    let scaled = try #require(value(plan, "Scaled down"))
    #expect(scaled.contains("8688 × 3752") && scaled.contains("H.265") && scaled.contains("8192"))
    #expect(value(plan, "Cameras") == six.map(\.displayName).joined(separator: ", "))
    let preflight = ExportPreflight(fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: .max)).summary(for: built.plan)
    #expect(preflight.canExport)
  }

  @Test func aSizeThatTheEncoderRefusesIsScaledDownAndThePlanWarns() throws {
    let sizes = Dictionary(uniqueKeysWithValues: six.map {
      ($0, $0 == .front ? CGSize(width: 2896, height: 1876) : CGSize(width: 1448, height: 938))
    })
    for (preset, codec) in [(ExportPreset.maxQualityHEVC, "H.265"), (.maxQualityH264, "H.264")] {
      let built = try build(
        sets: [clipSet(six, sizes: sizes)], preset: preset, encoderAccepts: { max($1.width, $1.height) <= 4096 }
      )
      let plan = summary(built)
      let scaled = try #require(value(plan, "Scaled down"))
      #expect(scaled.contains("8688 × 3752") && scaled.contains(codec))

      #expect(built.plan.canvasSize == CGSize(width: 4092, height: 1768))
      #expect(value(plan, "Output")?.contains("4092 × 1768") == true)
      #expect(value(plan, "Cameras") == six.map(\.displayName).joined(separator: ", "))
      let preflight = ExportPreflight(fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: .max)).summary(for: built.plan)
      #expect(preflight.canExport)
      #expect(preflight.warnings.contains { $0.message.contains("8688 × 3752") && $0.message.contains(codec) })
    }
  }

  @Test(arguments: [
    (CGSize(width: 2896, height: 1876), CGSize(width: 4096, height: 2652)),
    (CGSize(width: 1876, height: 2896), CGSize(width: 2652, height: 4096))
  ])
  func aLimitedEncoderKeepsEveryCameraInItsCellAndUpright(picture: CGSize, canvas: CGSize) throws {
    let sets = [clipSet(four, sizes: Dictionary(uniqueKeysWithValues: four.map { ($0, picture) }))]
    let plan = try build(sets: sets, encoderAccepts: { max($1.width, $1.height) <= 4096 }).plan

    #expect(plan.canvasSize == canvas)
    #expect(plan.fullCanvasSize == CGSize(width: picture.width * 2, height: picture.height * 2))
    #expect(plan.cameraOrder == four)
    // Counted from the lower left corner.
    let cell = CGSize(width: canvas.width / 2, height: canvas.height / 2)
    #expect(plan.boundsByCamera == [
      .front: CGRect(origin: CGPoint(x: 0, y: cell.height), size: cell),
      .back: CGRect(origin: CGPoint(x: cell.width, y: cell.height), size: cell),
      .left_repeater: CGRect(origin: .zero, size: cell),
      .right_repeater: CGRect(origin: CGPoint(x: cell.width, y: 0), size: cell)
    ])
  }

  /// The encoder of this computer decides the size here. Whatever it answers, the
  /// plan takes the first size it accepts and keeps the grid. The full canvas is
  /// above the limit of the preset, so it is scaled down everywhere.
  @Test(arguments: [ExportPreset.maxQualityHEVC, .maxQualityH264])
  func theGridFollowsTheAnswerOfTheRealEncoder(preset: ExportPreset) throws {
    let picture = CGSize(width: 2896, height: 1876)
    let sets = [clipSet(six, sizes: Dictionary(uniqueKeysWithValues: six.map { ($0, picture) }))]
    var refused: [CGSize] = []
    var accepted: [CGSize] = []
    let plan = try build(sets: sets, preset: preset, encoderAccepts: { preset, size in
      let isAccepted = VideoEncoderCheck.accepts(preset, size)
      if isAccepted { accepted.append(size) } else { refused.append(size) }
      return isAccepted
    }).plan

    #expect(accepted == [plan.canvasSize])
    #expect(refused.allSatisfy { $0.width > plan.canvasSize.width })
    #expect(max(plan.canvasSize.width, plan.canvasSize.height) <= 8192)
    #expect(plan.fullCanvasSize == CGSize(width: 8688, height: 3752))
    #expect(plan.cameraOrder == six)
    let cell = CGSize(width: plan.canvasSize.width / 3, height: plan.canvasSize.height / 2)
    #expect(abs(cell.width / cell.height - picture.width / picture.height) < 0.01)
    for (index, camera) in six.enumerated() {
      let corner = CGPoint(x: CGFloat(index % 3) * cell.width, y: index < 3 ? cell.height : 0)
      #expect(plan.boundsByCamera[camera] == CGRect(origin: corner, size: cell), "\(camera)")
    }
  }

  // MARK: Overlapping recordings

  @Test func overlappingRecordingsWarnThatTheClockGoesBack() throws {
    let overlapping = try build(sets: [clipSet(four, duration: 60), clipSet(four, offset: 40, duration: 60)])
    let plan = summary(overlapping)
    let notice = try #require(plan.notices.first { $0.kind == .clockGoesBack })
    #expect(notice.severity == .warning)
    #expect(notice.message.contains("The clock goes back 20 s at 1:00.0 in the video."))
    #expect(value(plan, "Footage")?.contains("2 min of footage · 1 min 40 s on the clock") == true)
    let preflight = ExportPreflight(fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: .max))
    #expect(preflight.summary(for: overlapping.plan).warnings.contains { $0.message.contains("goes back 20 s") })

    // Clips that meet, or overlap by less than a second, are ordinary.
    let ordinary = summary(try build(sets: [clipSet(four, duration: 60), clipSet(four, offset: 59.5, duration: 60)]))
    #expect(ordinary.isClean)
  }

  // MARK: Warnings

  @Test func fullDestinationIsBlockingOnPhoneAndAWarningWithSavePanelOnMac() throws {
    let built = try build(sets: [clipSet(four, duration: 60)], preset: .maxQualityH264)
    let low: Int64 = 1100 * 1024 * 1024

    let phone = summary(built, environment: ExportPlanEnvironment(destination: .temporaryStorage, availableBytes: low))
    let mac = summary(built, environment: ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: low))

    let phoneNotice = try #require(phone.notices.first { $0.kind == .destinationFull })
    #expect(phoneNotice.severity == .blocking)
    #expect(phoneNotice.remedy?.hasPrefix("Free up space on this device") == true)
    #expect(phoneNotice.remedy?.contains("save panel") == false)

    let macNotice = try #require(mac.notices.first { $0.kind == .destinationFull })
    #expect(macNotice.severity == .warning)
    #expect(macNotice.remedy?.hasPrefix("Choose another folder in the save panel") == true)
    // H.265 needs less than the free space here, so the codec switch is a real correction.
    #expect(macNotice.remedy?.contains("switch the codec to H.265") == true)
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
    #expect(vanished.remedy?.isEmpty == false)
    #expect(plan.blankSpans.first?.contains("could not be read") == true)
    // The line under Export names the camera, and says that this is not all.
    #expect(plan.warningLine?.contains(Camera.back.displayName) == true)
    #expect(plan.warningLine?.contains("1 more") == true)
  }

  @Test func probeNamesFilesThatCannotBeOpenedAndReadsCapacity() {
    let marked = clipSet(four, unreadable: [.right_repeater])
    let repeated = clipSet(four, offset: 60, unreadable: [.right_repeater])
    let cameras = Set(four)
    let cases: [([ClipSet], Set<Camera>)] = [([marked], cameras), ([marked, repeated], cameras), ([], cameras), ([marked], [])]
    for (sets, enabled) in cases {
      var asked: [String] = []
      let environment = ExportPlanEnvironmentProbe.probe(
        sets: sets, cameras: enabled, destination: .chosenInSavePanel, destinationFolder: URL(fileURLWithPath: "/tmp"),
        fileAccess: PlanStubFileAccess(canWrite: true, availableCapacity: 42),
        isReadable: {
          asked.append($0.lastPathComponent)
          return !["back.mp4", "right_repeater.mp4"].contains($0.lastPathComponent)
        }
      )
      let hasInput = !sets.isEmpty && !enabled.isEmpty
      #expect(asked.sorted() == (hasInput ? ["back.mp4", "front.mp4", "left_repeater.mp4"] : []))
      #expect(environment.unreadableNow == (hasInput ? ["back.mp4"] : []))
      #expect(environment.availableBytes == 42)
    }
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
  }

  @Test func telemetryPlacementIsTheIndicativeBoundsFromTheTopLeft() throws {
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
    for height in [180.0, 141, 140, 120, 60] {
      let canvas = CGSize(width: 320, height: height)
      for mode in [ExportTelemetryHUDMode.detailed, .minimal] {
        let placement = try #require(ExportPlanSummary.telemetryPlacement(canvas: canvas, mode: mode))
        #expect(placement.minX >= 0 && placement.minY >= 0 && placement.maxX <= 1 && placement.maxY <= 1, "\(height) \(mode): \(placement)")
      }
    }
    // Only rows above the bottom margin and below the top edge are visible.
    let shortCanvas = CGSize(width: 320, height: 120)
    let short = try #require(ExportPlanSummary.telemetryPlacement(canvas: shortCanvas, mode: .detailed))
    let visible = shortCanvas.height - TelemetryPanelGeometry.margin(canvas: shortCanvas, viewing: .phoneLandscape)
    #expect(short.minY == 0 && abs(short.height * shortCanvas.height - visible) < 1e-6)
  }

  // MARK: Settings recalculate

  @Test @MainActor func changingSettingsChangesThePlanAndItsKey() throws {
    let sets = [clipSet(four, duration: 30)]
    // One setting at a time, so that each has to be heeded on its own.
    let before = summary(try build(sets: sets))
    let otherCodec = summary(try build(sets: sets, preset: .maxQualityH264))
    let fewer = summary(try build(sets: sets, enabled: [.front, .back]))

    #expect(before.headline.contains("H.265") && before.headline.contains("4 of 4"))
    #expect(otherCodec.headline.contains("H.264") && otherCodec.headline.contains("4 of 4"))
    #expect(fewer.headline.contains("H.265") && fewer.headline.contains("2 of 4"))

    let state = AppState()
    defer { state.shutdownForTermination() }
    state.clipSets = sets
    state.camerasDetected = four
    state.selectedExportCameras = Set(four)
    state.rebuildTimelineForTesting()
    state.exportPreset = .maxQualityHEVC
    let key = state.exportPlanKey

    state.exportPreset = .maxQualityH264
    #expect(state.exportPlanKey != key)
    state.exportPreset = .maxQualityHEVC
    #expect(state.exportPlanKey == key)
    state.toggleExportCamera(.back, isEnabled: false)
    #expect(state.exportPlanKey.cameras == Set(four).subtracting([.back]))
    #expect(state.exportPlanKey != key)
    state.toggleExportCamera(.back, isEnabled: true)
    #expect(state.exportPlanKey == key)
    #expect(state.applyTrimEdit(startSeconds: 0, endSeconds: 20))
    #expect(state.exportPlanKey != key)
    var evidence = key
    evidence.evidence.toggle()
    #expect(key != evidence)
  }

  @Test func requiredSpaceFollowsTheBitRateOfTheCanvas() {
    let fourCameras = CGSize(width: 2560, height: 1920)
    let sixCameras = CGSize(width: 4344, height: 1876)
    // An hour at 89.8 Mbit/s is 40.4 GB.
    #expect(ExportPreflight.requiredBytes(preset: .maxQualityHEVC, canvas: fourCameras, seconds: 3600) > 40_390_000_000)
    for canvas in [fourCameras, sixCameras] {
      for preset in [ExportPreset.maxQualityHEVC, .maxQualityH264] {
        let required = ExportPreflight.requiredBytes(preset: preset, canvas: canvas, seconds: 60)
        let bitRate = preset.nativeCompressionProperties(for: canvas)[AVVideoAverageBitRateKey] as? Int ?? .max
        #expect(Double(required) >= Double(bitRate) / 8 * 60)
        #expect(abs(ExportPreflight.fittingSeconds(preset: preset, canvas: canvas, availableBytes: required) - 60) < 0.001)
      }
    }
    #expect(ExportPreflight.fittingSeconds(preset: .maxQualityHEVC, canvas: fourCameras, availableBytes: 1) == 0)
  }

  /// FAT32 holds at most 4 GiB minus one byte in a file: 6 min 23 s at 89.8 Mbit/s.
  @Test func aMovieLargerThanTheDriveTakesIsBlockedAndACloseOneWarns() throws {
    let limit: Int64 = 4_294_967_295
    func issues(_ duration: Double) throws -> (preflight: ExportPreflightSummary, plan: ExportPlanSummary) {
      let built = try build(sets: [clipSet(four, duration: duration)])
      let access = PlanStubFileAccess(canWrite: true, availableCapacity: .max, largestFile: limit)
      let environment = ExportPlanEnvironment(destination: .chosenInSavePanel, availableBytes: .max, maximumFileBytes: limit)
      return (ExportPreflight(fileAccess: access).summary(for: built.plan), summary(built, environment: environment))
    }
    let long = try issues(600)
    #expect(!long.preflight.canExport)
    #expect(long.preflight.blockingIssues.first?.message.contains("Choose another drive, or shorten the range") == true)
    // Another drive can still be chosen in the save panel.
    #expect(long.plan.notices.map(\.kind) == [.fileTooLarge] && !long.plan.isBlocked)

    let close = try issues(370)
    #expect(close.preflight.canExport)
    #expect(close.preflight.warnings.contains { $0.message.contains("close to") })

    let short = try issues(300)
    #expect(short.preflight.warnings.isEmpty && short.plan.isClean)
  }
}

private struct PlanStubFileAccess: ExportPreflightFileAccess {
  var canWrite: Bool
  var availableCapacity: Int64?
  var largestFile: Int64?
  func canWrite(to outputURL: URL) -> Bool { canWrite }
  func availableCapacity(forWritingTo outputURL: URL) -> Int64? { availableCapacity }
  func maximumFileSize(forWritingTo outputURL: URL) -> Int64? { largestFile }
}
