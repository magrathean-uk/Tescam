#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import Metal
import MetalKit
import Testing
@testable import Tescam

/// The real preview renderer: when it draws, and where it puts the pictures.
@MainActor
@Suite(.enabled(if: TestHardware.hasMetal, TestHardware.needsMetal))
struct PreviewDrawTests {
  // MARK: When

  @Test func theViewDrawsByTimerOnRequestOrNotAtAll() throws {
    let view = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
    let renderer = try #require(MetalRenderer(mtkView: view))
    func isTimed() -> Bool { !view.isPaused && !view.enableSetNeedsDisplay }
    func isOnRequest() -> Bool { view.isPaused && view.enableSetNeedsDisplay }

    renderer.handle(.contentChanged)
    #expect(isOnRequest())
    renderer.handle(.playing(true))
    #expect(isTimed())
    renderer.handle(.visible(false))
    #expect(isOnRequest())
    let hidden = renderer.drawCounters
    renderer.draw(in: view)
    #expect(renderer.drawCounters.suppressed == hidden.suppressed + 1)
    #expect(renderer.drawCounters.submitted == hidden.submitted)

    renderer.handle(.visible(true))
    #expect(isTimed(), "playback goes on when the window returns")
    let visible = renderer.drawCounters
    renderer.draw(in: view)
    let drawn = renderer.drawCounters
    #expect(drawn.suppressed == visible.suppressed)
    #expect(drawn.submitted + drawn.deferred == visible.submitted + visible.deferred + 1)

    renderer.handle(.exporting(true))
    #expect(isOnRequest())
    renderer.handle(.exporting(false))
    #expect(isTimed())
    renderer.handle(.playing(false))
    #expect(isOnRequest())
  }

  /// Under memory pressure the system can refuse any of the Metal objects. That leaves
  /// no preview instead of ending the app, and the next attempt works.
  @Test(arguments: PreviewResources.Part.allCases)
  func aRefusedMetalObjectLeavesNoPreviewAndTheNextAttemptWorks(part: PreviewResources.Part) throws {
    let view = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
    #expect(MetalRenderer(mtkView: view, refused: part) == nil)
    let renderer = try #require(MetalRenderer(mtkView: view))
    renderer.handle(.contentChanged)
    renderer.draw(in: view)
    #expect(renderer.drawCounters.submitted + renderer.drawCounters.deferred == 1)
  }

  @Test func theViewReportsThatItsWindowIsNotShown() throws {
    let view = PlayerMTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
    let renderer = try #require(MetalRenderer(mtkView: view))
    view.onVisibilityChange = { [weak renderer] in renderer?.handle(.visible($0)) }
    #expect(renderer.redrawPolicy.isVisible)
    // A window that was never put on the screen.
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(view)
    #expect(!renderer.redrawPolicy.isVisible)
    #expect(renderer.redrawPolicy.mode == .suspended)
  }

  /// Serves one plain picture and counts who still holds it.
  nonisolated private final class OnePicture: PreviewFrameCaching {
    final class Owner {}
    var shown: PreviewFrame?
    func frame(for camera: Camera, snapshot: PlaybackSnapshot, onReady: @escaping @MainActor @Sendable () -> Void) -> PreviewFrame? { shown }
    func releaseMemory(keepingShown: Bool, keepingReaders: Bool) {}
  }

  private func plain(_ grey: UInt8, sample: Int, owner: AnyObject, device: MTLDevice) throws -> PreviewFrame {
    let width = 640, height = 480
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    let texture = try #require(device.makeTexture(descriptor: descriptor))
    let pixels = [UInt8](repeating: grey, count: width * height * 4)
    texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 4)
    return PreviewFrame(texture: texture, sampleTime: Double(sample) / 10, sampleIndex: sample, owner: owner)
  }

  /// A paused small tile whose second picture meets a draw that cannot be submitted. The
  /// draw after it must show the second picture and not what the first one left behind.
  @Test(arguments: [MetalRenderer.DrawFault.drawable, .commandBuffer, .renderEncoder, .completion])
  func aPausedPictureIsRightAfterAFailedDraw(fault: MetalRenderer.DrawFault) async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let size = CGSize(width: 160, height: 120)
    let view = AskedView(frame: CGRect(origin: .zero, size: size), device: device)
    view.autoResizeDrawable = false
    view.drawableSize = size
    let cache = OnePicture()
    let renderer = try #require(MetalRenderer(mtkView: view, frameCache: cache))
    renderer.cameraOrder = [.front]
    renderer.previewLayoutMode = .focus
    renderer.focusedCamera = .front
    renderer.handle(.contentChanged)
    view.delegate = renderer
    /// The middle of the chain that the small tile is drawn from.
    func level() throws -> Int {
      let chain = try read(try #require(renderer.mipTextures[.front]), device: device)
      return chain.level(chain.width / 2, chain.height / 2)
    }
    func settles(on grey: Int) async throws -> Bool {
      for _ in 0..<40 {
        if try abs(level() - grey) <= 2 { return true }
        try await Task.sleep(nanoseconds: 50_000_000)
      }
      return false
    }

    var owner: OnePicture.Owner? = OnePicture.Owner()
    weak var held = owner
    cache.shown = try plain(60, sample: 1, owner: try #require(owner), device: device)
    view.draw()
    try #require(renderer.drawCounters.submitted == 1, "the view gave no surface to draw on")
    #expect(try await settles(on: 60))

    cache.shown = try plain(200, sample: 2, owner: try #require(owner), device: device)
    renderer.drawFault = fault
    view.asked = 0
    // More early returns than the gate has places. Each must give its place back.
    if fault == .completion {
      view.draw()
      try #require(renderer.drawCounters.submitted == 2)
    } else {
      for _ in 0..<5 { view.draw() }
      #expect(renderer.drawCounters.submitted == 1)
      #expect(renderer.drawCounters.deferred >= 5)
    }
    let builds = renderer.mipLedger.builds
    for _ in 0..<100 where view.asked == 0 || renderer.drawCounters.deferred == 0 {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    try #require(view.asked > 0 && renderer.drawCounters.deferred > 0, "a failed draw asks for another")
    renderer.drawFault = nil
    view.draw()
    #expect(renderer.drawCounters.submitted == (fault == .completion ? 3 : 2))
    #expect(renderer.mipLedger.builds > builds)
    #expect(try await settles(on: 200))

    // A new picture supersedes the pending retry and requests an immediate draw.
    renderer.drawFault = .drawable
    renderer.draw(in: view)
    let previous = view.asked
    renderer.handle(.contentChanged)
    #expect(view.asked > previous && !renderer.retries.isPending)
    renderer.drawFault = nil

    // Nothing holds the pictures any longer than the GPU needs them.
    owner = nil
    cache.shown = nil
    view.draw()
    for _ in 0..<40 where held != nil { try await Task.sleep(nanoseconds: 50_000_000) }
    #expect(held == nil)
  }

  /// Counts how often the renderer asks for a draw.
  private final class AskedView: MTKView {
    var asked = 0
    override var needsDisplay: Bool {
      get { super.needsDisplay }
      set {
        if newValue { asked += 1 }
        super.needsDisplay = newValue
      }
    }
  }

  // MARK: Where

  /// Dark, with a white mark in every corner but the lower right one.
  private func markedClip(_ name: String, size: CGSize, in folder: URL) async throws -> URL {
    let url = folder.appendingPathComponent(name)
    let width = Int(size.width), height = Int(size.height), mark = 40
    try await makeVideo(at: url, duration: 1, size: size, fill: 60) { _, pixels, bytesPerRow in
      for y in 0..<height where y < mark || y >= height - mark {
        let row = pixels.advanced(by: y * bytesPerRow)
        memset(row, 235, mark * 4)
        if y < mark { memset(row.advanced(by: (width - mark) * 4), 235, mark * 4) }
      }
    }
    return url
  }

  /// The smallest rectangle around the marks of one cell, which is the picture in it.
  private func picture(in cell: CGRect, of frame: MoviePicture) -> CGRect {
    var left = Int.max, top = Int.max, right = -1, bottom = -1
    for y in Int(cell.minY)..<Int(cell.maxY) {
      for x in Int(cell.minX)..<Int(cell.maxX) where frame.level(x, y) > 150 {
        left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
      }
    }
    return right < 0 ? .zero : CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
  }

  private func read(_ texture: MTLTexture, device: MTLDevice) throws -> MoviePicture {
    let width = texture.width, height = texture.height
    let bytesPerRow = (width * 4 + 255) / 256 * 256
    let buffer = try #require(device.makeBuffer(length: bytesPerRow * height, options: .storageModeShared))
    let commands = try #require(device.makeCommandQueue()?.makeCommandBuffer())
    let blit = try #require(commands.makeBlitCommandEncoder())
    blit.copy(
      from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
      sourceSize: MTLSize(width: width, height: height, depth: 1),
      to: buffer, destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * height
    )
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    var bgra: [UInt8] = []
    bgra.reserveCapacity(width * height * 4)
    for row in 0..<height {
      bgra.append(contentsOf: UnsafeRawBufferPointer(start: buffer.contents().advanced(by: row * bytesPerRow), count: width * 4))
    }
    return MoviePicture(width: width, height: height, seconds: 0, bgra: bgra)
  }

  /// A wide and a tall picture through the preview and through the export.
  @Test func previewAndExportPutThePicturesInTheSamePlaces() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let sizes: [Camera: CGSize] = [.front: CGSize(width: 320, height: 240), .back: CGSize(width: 240, height: 320)]
    var files: [Camera: URL] = [:]
    for (camera, size) in sizes {
      files[camera] = try await markedClip("\(camera.rawValue).mov", size: size, in: root.url)
    }
    let set = ClipSet(
      timestamp: "a", date: Date(timeIntervalSince1970: 1_775_650_200), duration: 1, files: files,
      cameraDurations: files.mapValues { _ in 1 }, naturalSizes: sizes, cameraFrameRates: files.mapValues { _ in 10 }
    )
    let output = root.url.appendingPathComponent("out.mp4")
    let export = try TestExport(sets: [set], cameras: Set(sizes.keys), from: 0, to: 0.5, output: output)
    #expect(try await export.run().phase == .completed)
    let exported = try #require(try await MovieReader.pictures(of: output) { $0 }.last)
    let canvas = export.plan.canvasSize

    // The preview at the size of the movie, with both pictures decoded before its one draw.
    let device = try #require(MTLCreateSystemDefaultDevice())
    let view = MTKView(frame: CGRect(origin: .zero, size: canvas), device: device)
    view.autoResizeDrawable = false
    view.drawableSize = canvas
    let cache = PreviewFrameCache(textureLoader: MTKTextureLoader(device: device), device: nil)
    let renderer = try #require(MetalRenderer(mtkView: view, frameCache: cache))
    let snapshot = PlaybackSnapshot(
      loadEpoch: 1, seekGeneration: 1, itemSeconds: 0.45, files: files,
      cameraDurations: set.cameraDurations, cameraFrameRates: set.cameraFrameRates
    )
    renderer.cameraOrder = [.front, .back]
    renderer.naturalSizes = sizes
    renderer.snapshotProvider = { snapshot }
    func decoded(_ camera: Camera) -> Bool { cache.frame(for: camera, snapshot: snapshot, onReady: {})?.isFullQuality == true }
    for _ in 0..<400 {
      let front = decoded(.front), back = decoded(.back)
      if front && back { break }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    let drawable = try #require(view.currentDrawable, "the view gave no surface to draw on")
    renderer.draw(in: view)
    #expect(renderer.drawCounters.submitted == 1 && renderer.drawCounters.missingInput == 0)
    // Another queue reads the surface, so it can be there before the picture is.
    let backCell = try export.cell(.back)
    var preview = try read(drawable.texture, device: device)
    for _ in 0..<40 where picture(in: backCell, of: preview) == .zero {
      try await Task.sleep(nanoseconds: 50_000_000)
      preview = try read(drawable.texture, device: device)
    }

    for (camera, size) in sizes {
      let cell = try export.cell(camera)
      let inMovie = picture(in: cell, of: exported), inPreview = picture(in: cell, of: preview)
      #expect(abs(inMovie.width - size.width) <= 2 && abs(inMovie.height - size.height) <= 2, "\(camera): \(inMovie)")
      for (a, b) in [(inMovie.minX, inPreview.minX), (inMovie.minY, inPreview.minY),
                     (inMovie.maxX, inPreview.maxX), (inMovie.maxY, inPreview.maxY)] {
        #expect(abs(a - b) <= 2, "\(camera): \(inMovie) in the movie, \(inPreview) in the preview")
      }
      // Neither turned nor mirrored: the corner without a mark is the lower right one.
      for frame in [exported, preview] {
        #expect(frame.level(Int(inMovie.maxX) - 20, Int(inMovie.maxY) - 20) < 110, "\(camera)")
        #expect(frame.level(Int(inMovie.minX) + 20, Int(inMovie.minY) + 20) > 180, "\(camera)")
      }
    }
  }
}

/// The menu bar's view of the app, filled from the app state and the real windows.
@MainActor
struct MacMenuContextTests {
  private func window() -> NSWindow {
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true
    )
    window.isReleasedWhenClosed = false
    return window
  }

  @Test func theContextFollowsTheState() {
    let state = AppState()
    func context() -> MacCommandContext { MacCommandContext(state: state, mainWindow: nil, keyWindow: nil) }
    #expect(context() == MacCommandContext(isMainWindowKey: false))

    state.sourceURLs = [URL(fileURLWithPath: "/tmp/recordings")]
    #expect(context() == MacCommandContext(hasSource: true, isMainWindowKey: false))
    state.isIndexing = true
    #expect(context() == MacCommandContext(hasSource: true, isIndexing: true, isMainWindowKey: false))
    state.isIndexing = false
    state.isEventBrowserVisible = false
    #expect(context() == MacCommandContext(hasSource: true, isEventBrowserVisible: false, isMainWindowKey: false))

    state.loadDemoTimeline()
    let demo = context()
    #expect(demo.hasClips && demo.isDemo && !demo.hasSource && !demo.isExporting)
    #expect(demo.canGoToPreviousEvent == state.canJumpToEvent(direction: -1))
    #expect(demo.canGoToNextEvent == state.canJumpToEvent(direction: 1))
    #expect(demo.canGoToNextEvent && !demo.canGoToPreviousEvent)
  }

  @Test func typingInAFieldKeepsTheKeysFromPlayback() {
    let state = AppState()
    state.loadDemoTimeline()
    let main = window()
    let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 24))
    main.contentView?.addSubview(field)

    #expect(main.makeFirstResponder(nil))
    let idle = MacCommandContext(state: state, mainWindow: main, keyWindow: main)
    #expect(!idle.isTextEditing && idle.isMainWindowKey && !idle.isSheetPresented)
    #expect(MacCommandAvailability.isEnabled(.togglePlay, in: idle))

    #expect(main.makeFirstResponder(field))
    let typing = MacCommandContext(state: state, mainWindow: main, keyWindow: main)
    #expect(typing.isTextEditing)
    #expect(!MacCommandAvailability.isEnabled(.togglePlay, in: typing))

    // Another window has the keys.
    let other = MacCommandContext(state: state, mainWindow: main, keyWindow: window())
    #expect(!other.isMainWindowKey && !other.isTextEditing)
    #expect(!MacCommandAvailability.isEnabled(.togglePlay, in: other))
  }
}
#endif
