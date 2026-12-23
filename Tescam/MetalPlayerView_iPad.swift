#if os(iOS)
import SwiftUI
import UIKit
import AVFoundation
import MetalKit

struct MetalPlayerView: UIViewRepresentable {
  @ObservedObject var playback: MultiCamPlaybackController
  var cameraOrder: [Camera]
  var layoutRequest: CameraLayoutRequest = .auto
  var previewLayoutMode: PreviewLayoutMode = .grid
  var focusedCamera: Camera?
  var naturalSizes: [Camera: CGSize] = [:]
  /// A modal export owns the device: the preview stops drawing until it ends.
  var suspendForExport = false
  @Environment(\.scenePhase) private var scenePhase

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeUIView(context: Context) -> MTKView {
    let view = MTKView()
    view.backgroundColor = UIColor.black
    view.enableSetNeedsDisplay = true
    view.isPaused = true
    view.preferredFramesPerSecond = 30

    if let renderer = MetalRenderer(mtkView: view) {
      context.coordinator.renderer = renderer
      applyState(to: renderer)
      view.delegate = renderer
      renderer.handle(.contentChanged)
    }

    return view
  }

  func updateUIView(_ uiView: MTKView, context: Context) {
    guard let renderer = context.coordinator.renderer else { return }
    applyState(to: renderer)
    renderer.handle(.playing(playback.isPlaying))
    renderer.handle(.foreground(scenePhase == .active))
    renderer.handle(.exporting(suspendForExport))
    renderer.handle(.contentChanged)
  }

  static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
    uiView.delegate = nil
    coordinator.renderer = nil
  }

  private func applyState(to renderer: MetalRenderer) {
    renderer.cameraOrder = cameraOrder
    renderer.layoutRequest = layoutRequest
    renderer.previewLayoutMode = previewLayoutMode
    renderer.focusedCamera = focusedCamera
    renderer.naturalSizes = naturalSizes
    renderer.snapshotProvider = { [playback] in playback.snapshot() }
    renderer.onStatesChange = { [playback] in playback.onCameraStates?($0) }
    renderer.cadenceHint = (playback.cameraFrameRates.values.max(), playback.playbackRate)
  }

  final class Coordinator: NSObject {
    var renderer: MetalRenderer?
  }
}
#endif
