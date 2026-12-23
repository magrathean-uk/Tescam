import CoreGraphics
import Foundation
import Testing
@testable import Tescam

struct CameraControlPlanTests {
  private func plan(
    request: CameraLayoutRequest = .auto,
    recorded: Set<Camera>,
    selected: Set<Camera>? = nil,
    sizes: [Camera: CGSize] = [:]
  ) -> CameraControlPlan {
    let layout = CameraLayoutPlan.build(
      requestedProfile: request,
      detectedCameras: recorded,
      enabledCameras: recorded,
      naturalSizes: sizes
    )
    return CameraControlPlan.make(layout: layout, recorded: recorded, selected: selected ?? recorded)
  }

  private func position(_ plan: CameraControlPlan, _ camera: Camera) -> [Int]? {
    plan.control(for: camera).map { [$0.row, $0.column] }
  }

  private let four: Set<Camera> = [.front, .back, .left_repeater, .right_repeater]
  private let six: Set<Camera> = [.front, .back, .left_repeater, .right_repeater, .left_pillar, .right_pillar]
  /// Older folders name the side cameras without "repeater".
  private let plainSix: Set<Camera> = [.front, .back, .left, .right, .left_pillar, .right_pillar]

  @Test func fourCameraControlsSitWhereThePictureCellsAre() {
    let p = plan(recorded: four)
    #expect(p.rows == 2 && p.columns == 2)
    #expect(position(p, .front) == [0, 0])
    #expect(position(p, .back) == [0, 1])
    #expect(position(p, .left_repeater) == [1, 0])
    #expect(position(p, .right_repeater) == [1, 1])
    #expect(p.controls.map(\.camera) == Camera.hw3ClassicOrder)
  }

  @Test func sixCameraControlsSitWhereThePictureCellsAre() {
    for (recorded, left, right) in [(six, Camera.left_repeater, Camera.right_repeater), (plainSix, Camera.left, Camera.right)] {
      let p = plan(recorded: recorded)
      #expect(p.rows == 2 && p.columns == 3)
      #expect(position(p, .front) == [0, 0])
      #expect(position(p, .back) == [0, 1])
      #expect(position(p, left) == [0, 2])
      #expect(position(p, right) == [1, 0])
      #expect(position(p, .left_pillar) == [1, 1])
      #expect(position(p, .right_pillar) == [1, 2])
      #expect(Set(p.exported) == recorded)
      #expect(p.omittedByProfile.isEmpty)
    }
  }

  @Test func eachSideCellShowsTheCameraThatWasRecorded() {
    let p = plan(recorded: [.front, .left_repeater, .right, .left_pillar])
    #expect(position(p, .left_repeater) == [0, 2])
    #expect(position(p, .right) == [1, 0])
    #expect(p.missingRecordings == [.back, .right_pillar])
  }

  @Test func controlPositionsFollowCellGeometryForUnevenSources() {
    let sizes: [Camera: CGSize] = [
      .front: CGSize(width: 1280, height: 960),
      .back: CGSize(width: 640, height: 480),
      .left_repeater: CGSize(width: 640, height: 480),
      .right_repeater: CGSize(width: 960, height: 540)
    ]
    let layout = CameraLayoutPlan.build(
      requestedProfile: .auto, detectedCameras: four, enabledCameras: four, naturalSizes: sizes
    )
    let p = CameraControlPlan.make(layout: layout, recorded: four, selected: four)
    for control in p.controls {
      let cell = layout.cellByCamera[control.camera]!
      // Left-to-right, top-to-bottom: the interface direction never reorders the picture.
      for other in p.controls where other.camera != control.camera {
        let otherCell = layout.cellByCamera[other.camera]!
        if other.column < control.column { #expect(otherCell.minX < cell.minX) }
        if other.row < control.row { #expect(otherCell.minY < cell.minY) }
      }
    }
  }

  @Test func partialRecordingKeepsItsCellsAndSaysNoRecording() {
    let p = plan(recorded: [.front, .back])
    #expect(p.controls.count == 4)
    #expect(p.missingRecordings == [.left_repeater, .right_repeater])
    #expect(p.control(for: .left_repeater)?.canToggle == false)
    #expect(p.control(for: .left_repeater)?.detail == "No recording")
    #expect(p.exported == [.front, .back])
    #expect(p.notes.contains { $0.kind == .missing && $0.text.contains("Left Repeater") })
    #expect(!p.notes.contains { $0.kind == .excluded })
  }

  @Test func mixedFootageListsTheHiddenSideCamerasAndGivesThemNoSwitch() {
    let p = plan(recorded: six.union([.left, .right]))
    #expect(p.layoutName == "6-camera layout")
    #expect(p.omittedByProfile == [.left, .right])
    #expect(p.control(for: .left) == nil)
    #expect(p.control(for: .right) == nil)
    #expect(p.controls.count == 6)
    let omitted = p.notes.first { $0.kind == .omitted }
    #expect(omitted?.text.contains("Left, Right") == true)
  }

  @Test func selectedCameraOutsideThePlanIsNeverCountedAsExported() {
    let p = plan(recorded: six.union([.left]), selected: [.front, .left])
    #expect(p.exported == [.front])
    #expect(!p.exported.contains(.left))
    #expect(p.excludedFromExport.count == 5)
  }

  @Test func forcedFourCameraProfileOmitsSixCameraSources() {
    let p = plan(request: .legacy4, recorded: plainSix)
    #expect(p.layoutName == "4-camera layout")
    #expect(p.exported == [.front, .back])
    #expect(p.missingRecordings == [.left_repeater, .right_repeater])
    #expect(p.omittedByProfile == [.left, .right, .left_pillar, .right_pillar])
  }

  @Test func disabledCameraIsAnExportExclusionNotAMissingRecording() {
    let p = plan(recorded: four, selected: [.front, .left_repeater, .right_repeater])
    #expect(p.excludedFromExport == [.back])
    #expect(p.missingRecordings.isEmpty)
    #expect(p.control(for: .back)?.detail == "Not exported")
    #expect(p.control(for: .back)?.canToggle == true)
    let exported = p.notes.first { $0.kind == .exported }
    #expect(exported?.text.hasPrefix("Export shows 3 of 4 cells") == true)
    let excluded = p.notes.first { $0.kind == .excluded }
    #expect(excluded?.text.contains("Back") == true)
    #expect(excluded?.text.contains("preview") == true)
  }

  @Test func reasonsStaySeparateWhenAllThreeApply() {
    let recorded: Set<Camera> = [.front, .back, .left, .left_repeater]
    let p = plan(recorded: recorded, selected: [.front, .left_repeater])
    #expect(p.excludedFromExport == [.back])
    #expect(p.missingRecordings == [.right_repeater])
    #expect(p.omittedByProfile == [.left])
    #expect(Set(p.notes.map(\.kind)) == [.exported, .excluded, .missing, .omitted])
  }

  @Test func lastExportedCameraCannotBeSwitchedOffAndNothingElseTurnsOn() {
    let selected: Set<Camera> = [.back]
    let p = plan(recorded: four, selected: selected)
    #expect(p.control(for: .back)?.isLastIncluded == true)
    #expect(p.control(for: .back)?.canToggle == false)
    #expect(p.selection(afterSetting: .back, enabled: false, from: selected) == selected)
    #expect(p.selection(afterSetting: .front, enabled: true, from: selected) == [.back, .front])
  }

  @Test func switchingOffAndOnRoundTripsAndIgnoresCamerasWithoutControls() {
    let all = four
    let p = plan(recorded: four)
    let off = p.selection(afterSetting: .back, enabled: false, from: all)
    #expect(off == [.front, .left_repeater, .right_repeater])
    #expect(p.selection(afterSetting: .back, enabled: true, from: off) == all)
    let partial = plan(recorded: [.front, .back])
    #expect(partial.selection(afterSetting: .left_repeater, enabled: true, from: [.front]) == [.front])
    #expect(partial.selection(afterSetting: .left, enabled: true, from: [.front]) == [.front])
  }

  @Test func emptyEffectiveSelectionFallsBackToEveryRecordedCell() {
    let p = plan(recorded: four, selected: [.left])
    #expect(p.exported == Camera.hw3ClassicOrder)
    #expect(p.excludedFromExport.isEmpty)
  }

  @Test func nothingRecordedInTheLayoutSaysSo() {
    let layout = CameraLayoutPlan.build(
      requestedProfile: .legacy4, detectedCameras: [.left], enabledCameras: [.left], naturalSizes: [:]
    )
    let p = CameraControlPlan.make(layout: layout, recorded: [.left], selected: [.left])
    #expect(p.exported.isEmpty)
    #expect(p.notes.first?.text.hasPrefix("Nothing to export") == true)
  }

  // MARK: Single-camera inspection

  @Test func inspectionOnlyAcceptsRecordedCameras() {
    #expect(CameraInspection.resolved(.back, recorded: [.front, .back]) == .back)
    #expect(CameraInspection.resolved(.left, recorded: [.front, .back]) == nil)
    #expect(CameraInspection.resolved(nil, recorded: [.front]) == nil)
  }

  @Test func inspectionHeaderNamesTheCameraAndWhyItIsBlack() {
    #expect(CameraInspection.headerText(camera: .front, state: .live) == "Front")
    #expect(CameraInspection.headerText(camera: .left_pillar, state: .ended) == "Left Pillar · Clip ended")
    #expect(CameraInspection.headerText(camera: .back, state: .absent) == "Back · No footage")
  }

  @Test func normalizedCellsTileTheWholePicture() throws {
    for recorded in [four, six] {
      let layout = CameraLayoutPlan.build(
        requestedProfile: .auto, detectedCameras: recorded, enabledCameras: recorded, naturalSizes: [:]
      )
      var area = 0.0
      for camera in layout.renderOrder {
        let rect = try #require(CameraInspection.normalizedCell(for: camera, in: layout))
        #expect(rect.minX >= 0 && rect.maxX <= 1.0001 && rect.minY >= 0 && rect.maxY <= 1.0001)
        area += Double(rect.width * rect.height)
      }
      #expect(abs(area - 1) < 0.0001)
    }
  }

  @Test func expandingACameraChangesNothingButTheView() {
    let state = AppState()
    state.camerasDetected = [.front, .back, .left_repeater, .right_repeater]
    state.selectedExportCameras = [.front, .back]
    state.focusedCamera = .back
    state.currentSeconds = 12
    state.playbackRate = 2
    let selectedBefore = state.selectedExportCameras
    let activeBefore = state.activeExportCameras
    let trackBefore = state.cameraTrack

    for camera in state.camerasDetected {
      state.inspectCamera(camera)
      #expect(state.inspectedCamera == camera)
      #expect(state.currentSeconds == 12)
      #expect(state.playbackRate == 2)
      #expect(state.selectedExportCameras == selectedBefore)
      #expect(state.activeExportCameras == activeBefore)
      #expect(state.focusedCamera == .back)
      #expect(state.cameraTrack == trackBefore)
      #expect(state.gridPreviewCameras == Camera.hw3ClassicOrder)
      state.showAllCameras()
      #expect(state.inspectedCamera == nil)
    }
  }

  @Test func inspectingAnUnrecordedCameraIsIgnored() {
    let state = AppState()
    state.camerasDetected = [.front, .back]
    state.inspectCamera(.left)
    #expect(state.inspectedCamera == nil)
    state.inspectCamera(.front)
    state.camerasDetected = [.back]
    #expect(state.inspectedCamera == nil)
  }

  @Test func appStateKeepsTheLastExportedCameraSwitchedOn() {
    let state = AppState()
    state.camerasDetected = [.front, .back, .left_repeater, .right_repeater]
    state.selectedExportCameras = Set(state.camerasDetected)
    state.toggleExportCamera(.front, isEnabled: false)
    state.toggleExportCamera(.back, isEnabled: false)
    state.toggleExportCamera(.left_repeater, isEnabled: false)
    #expect(state.activeExportCameras == [.right_repeater])
    state.toggleExportCamera(.right_repeater, isEnabled: false)
    #expect(state.activeExportCameras == [.right_repeater])
    #expect(state.cameraControlPlan.excludedFromExport == [.front, .back, .left_repeater])
    // Disabling keeps the preview: every recorded camera is still in the grid.
    #expect(state.gridPreviewCameras == Camera.hw3ClassicOrder)
  }

  @Test func aSixCameraMinuteWithoutOnePillarMissesOnlyThatCamera() {
    let cameras = six.subtracting([.right_pillar])
    let set = ClipSet(
      timestamp: "a", date: Date(timeIntervalSince1970: 0), duration: 60,
      files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\($0.rawValue).mp4")) })
    )
    let summary = TelemetryProcessor.buildHealthSummary(from: [set], layoutProfile: .hw4SixCam)
    #expect(summary.sixCameraSetCount == 1 && summary.fourCameraSetCount == 0)
    #expect(summary.missingCameraCounts == [.right_pillar: 1])
  }

  // MARK: The selected range decides

  /// One minute of a four-camera car and, ten minutes later, one of an older six-camera folder.
  @MainActor private func mixedLibrary() -> AppState {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let size = CGSize(width: 1280, height: 960)
    let state = AppState()
    state.clipSets = [(0.0, four), (600.0, plainSix)].map { offset, cameras in
      ClipSet(
        timestamp: "set-\(Int(offset))", date: start.addingTimeInterval(offset), duration: 60,
        files: Dictionary(uniqueKeysWithValues: cameras.map { ($0, URL(fileURLWithPath: "/tmp/\(Int(offset))-\($0.rawValue).mp4")) }),
        cameraDurations: Dictionary(uniqueKeysWithValues: cameras.map { ($0, 60.0) }),
        naturalSizes: Dictionary(uniqueKeysWithValues: cameras.map { ($0, size) })
      )
    }
    state.minDate = start
    state.maxDate = start.addingTimeInterval(660)
    state.camerasDetected = Camera.mixedOrder
    state.selectedExportCameras = Set(Camera.mixedOrder)
    state.rebuildTimelineForTesting()
    return state
  }

  @MainActor private func exportPlan(of state: AppState) throws -> ExportPlan {
    let request = try #require(state.prepareExport(previewOnly: false))
    state.exporter.releaseSourceAccess(for: request)
    return try ExportPlan(request: request)
  }

  @Test @MainActor func aFourCameraRangeOfAMixedLibraryKeepsItsRepeaters() throws {
    let state = mixedLibrary()
    #expect(state.applyTrimEdit(startSeconds: 0, endSeconds: 60))
    let plan = try exportPlan(of: state)
    #expect(plan.cameraOrder == Camera.hw3ClassicOrder)
    #expect(!plan.useSixCam)
    #expect(plan.cameraControls.exported == Camera.hw3ClassicOrder)
    #expect(plan.cameraControls.omittedByProfile.isEmpty)
    // The switches and the preview describe the movie that is written.
    #expect(state.cameraControlPlan == plan.cameraControls)
    #expect(state.gridPreviewCameras == plan.cameraOrder)
    #expect(state.partialSelectedSetCount == 0)

    // Switching a camera of the other minute off changes nothing here.
    state.selectedExportCameras.subtract([.left, .right, .left_pillar, .right_pillar])
    #expect(try exportPlan(of: state).cameraOrder == Camera.hw3ClassicOrder)
    #expect(state.cameraControlPlan.exported == Camera.hw3ClassicOrder)
  }

  @Test @MainActor func completeSixCameraMinutesOfAMixedLibraryAreNotCalledIncomplete() throws {
    let state = mixedLibrary()
    #expect(state.applyTrimEdit(startSeconds: 60, endSeconds: 120))
    #expect(state.partialSelectedSetCount == 0)
    let plan = try exportPlan(of: state)
    #expect(plan.useSixCam)
    #expect(Set(plan.cameraControls.exported) == plainSix)
    #expect(state.cameraControlPlan == plan.cameraControls)
  }

  @Test @MainActor func aRangeWithoutAnySwitchedOnCameraExportsWhatTheSwitchesShow() throws {
    let state = mixedLibrary()
    state.selectedExportCameras = [.left_pillar]
    #expect(state.applyTrimEdit(startSeconds: 0, endSeconds: 60))
    let plan = try exportPlan(of: state)
    #expect(state.cameraControlPlan.exported == Camera.hw3ClassicOrder)
    #expect(plan.enabledCameras.isSuperset(of: Camera.hw3ClassicOrder))
    // Each of those switches works from what it shows.
    state.toggleExportCamera(.back, isEnabled: false)
    #expect(state.cameraControlPlan.exported == [.front, .left_repeater, .right_repeater])
  }
}
