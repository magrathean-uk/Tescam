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
  private let six: Set<Camera> = [.front, .back, .left, .right, .left_pillar, .right_pillar]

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
    let p = plan(recorded: six)
    #expect(p.rows == 2 && p.columns == 3)
    #expect(position(p, .front) == [0, 0])
    #expect(position(p, .back) == [0, 1])
    #expect(position(p, .left) == [0, 2])
    #expect(position(p, .right) == [1, 0])
    #expect(position(p, .left_pillar) == [1, 1])
    #expect(position(p, .right_pillar) == [1, 2])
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

  @Test func mixedFootageListsHiddenRepeatersAndGivesThemNoSwitch() {
    let p = plan(recorded: six.union([.left_repeater, .right_repeater]))
    #expect(p.layoutName == "6-camera layout")
    #expect(p.omittedByProfile == [.left_repeater, .right_repeater])
    #expect(p.control(for: .left_repeater) == nil)
    #expect(p.control(for: .right_repeater) == nil)
    #expect(p.controls.count == 6)
    let omitted = p.notes.first { $0.kind == .omitted }
    #expect(omitted?.text.contains("Left Repeater") == true)
    #expect(omitted?.text.contains("Right Repeater") == true)
  }

  @Test func selectedCameraOutsideThePlanIsNeverCountedAsExported() {
    let p = plan(recorded: six.union([.left_repeater]), selected: [.front, .left_repeater])
    #expect(p.exported == [.front])
    #expect(!p.exported.contains(.left_repeater))
    #expect(p.excludedFromExport.count == 5)
  }

  @Test func forcedFourCameraProfileOmitsSixCameraSources() {
    let p = plan(request: .legacy4, recorded: six)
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
    let p = plan(recorded: recorded, selected: [.front, .left])
    #expect(p.excludedFromExport == [.back])
    #expect(p.missingRecordings == [.right, .left_pillar, .right_pillar])
    #expect(p.omittedByProfile == [.left_repeater])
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
}
