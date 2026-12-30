#if os(macOS)
import SwiftUI
import AppKit
import AVFoundation
import MetalKit

struct MetalPlayerView: NSViewRepresentable {
  @ObservedObject var playback: MultiCamPlaybackController
  var cameraOrder: [Camera]
  var previewLayoutMode: PreviewLayoutMode = .grid
  var focusedCamera: Camera?
  var naturalSizes: [Camera: CGSize] = [:]
  /// A modal export owns the machine: the preview stops drawing until it ends.
  var suspendForExport = false
  /// Says, once per view, whether the preview could be set up.
  var onSetUp: @MainActor (_ isAvailable: Bool) -> Void = { _ in }
  @Environment(\.scenePhase) private var scenePhase

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeNSView(context: Context) -> MTKView {
    let view = PlayerMTKView()
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.black.cgColor
    view.enableSetNeedsDisplay = true
    view.isPaused = true
    view.preferredFramesPerSecond = 30

    if let renderer = MetalRenderer(mtkView: view) {
      context.coordinator.renderer = renderer
      applyState(to: renderer)
      view.delegate = renderer
      view.onVisibilityChange = { [weak renderer] visible in renderer?.handle(.visible(visible)) }
      renderer.handle(.visible(view.isReallyVisible))
      renderer.handle(.contentChanged)
    }
    // The state of a view may not change while the view is being made.
    let isAvailable = context.coordinator.renderer != nil
    DispatchQueue.main.async { [onSetUp] in onSetUp(isAvailable) }

    return view
  }

  func updateNSView(_ nsView: MTKView, context: Context) {
    guard let renderer = context.coordinator.renderer else { return }
    applyState(to: renderer)
    renderer.handle(.playing(playback.isPlaying))
    renderer.handle(.foreground(scenePhase != .background))
    renderer.handle(.exporting(suspendForExport))
    // A seek, layout or source change reaches here through the observed
    // playback state; a paused view draws once, a suspended one when it returns.
    renderer.handle(.contentChanged)
  }

  static func dismantleNSView(_ nsView: MTKView, coordinator: Coordinator) {
    nsView.delegate = nil
    coordinator.renderer = nil
  }

  private func applyState(to renderer: MetalRenderer) {
    renderer.cameraOrder = cameraOrder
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

/// MTKView that reports whether it can be seen at all (window occluded,
/// minimised, app hidden, or view hidden), so hidden footage costs nothing.
final class PlayerMTKView: MTKView {
  var onVisibilityChange: ((Bool) -> Void)?
  private var observers: [NSObjectProtocol] = []

  var isReallyVisible: Bool {
    guard let window, !isHiddenOrHasHiddenAncestor else { return false }
    return window.occlusionState.contains(.visible) && !window.isMiniaturized
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    if let window {
      let names: [Notification.Name] = [
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.didMiniaturizeNotification,
        NSWindow.didDeminiaturizeNotification
      ]
      observers = names.map { name in
        NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
          // The queue is the main one.
          MainActor.assumeIsolated {
            guard let self else { return }
            self.onVisibilityChange?(self.isReallyVisible)
          }
        }
      }
    }
    onVisibilityChange?(isReallyVisible)
  }

  override func viewDidHide() { super.viewDidHide(); onVisibilityChange?(isReallyVisible) }
  override func viewDidUnhide() { super.viewDidUnhide(); onVisibilityChange?(isReallyVisible) }

  isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}
#endif
