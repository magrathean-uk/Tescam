import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Tescam

/// The pictures of the event list when a folder is reloaded and the files at the same
/// paths have changed.
@MainActor
struct EventPictureTests {
  private typealias Source = EventRowPicture.Source

  private func image(red: CGFloat = 0, blue: CGFloat = 0) throws -> CGImage {
    let context = try #require(CGContext(
      data: nil, width: 112, height: 84, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 112, height: 84))
    return try #require(context.makeImage())
  }

  private func write(_ image: CGImage, to url: URL) throws {
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
  }

  // MARK: what a row shows

  @Test func aPictureCountsOnlyForTheScanItWasReadFor() throws {
    let file = URL(fileURLWithPath: "/tmp/event/thumb.png")
    let first = Source(file: file, eventsRevision: 1)
    let reloaded = Source(file: file, eventsRevision: 2)
    var picture = EventRowPicture()
    #expect(picture.image(for: first) == nil)
    #expect(picture.hasPlace(for: first))

    let red = try image(red: 1)
    picture.finish(red, for: first)
    #expect(picture.image(for: first) === red)
    #expect(picture.image(for: reloaded) == nil)
    #expect(picture.hasPlace(for: reloaded))
  }

  @Test func aFailureCountsOnlyForTheScanItHappenedIn() throws {
    let file = URL(fileURLWithPath: "/tmp/event/thumb.png")
    let damaged = Source(file: file, eventsRevision: 1)
    let repaired = Source(file: file, eventsRevision: 2)
    var picture = EventRowPicture()
    picture.finish(nil, for: damaged)
    #expect(!picture.hasPlace(for: damaged))
    #expect(picture.hasPlace(for: repaired))

    let blue = try image(blue: 1)
    picture.finish(blue, for: repaired)
    #expect(picture.image(for: repaired) === blue)
    #expect(!picture.hasPlace(for: Source(file: nil, eventsRevision: 3)))
    #expect(picture.image(for: Source(file: nil, eventsRevision: 3)) == nil)
  }

  // MARK: what a reload changes

  @Test func onlyAReloadThatIsTakenOverAsksForThePicturesAgain() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let folder = root.url.appendingPathComponent("drive", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("clip".utf8).write(to: folder.appendingPathComponent("synthetic.mp4"))
    let suite = "TescamTests.eventPictures.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SourceStore(userDefaults: defaults, bookmarkCreationOptions: [], bookmarkResolutionOptions: [])
    var completions: [(Result<ClipIndex, Error>) -> Void] = []
    let state = AppState(sourceStore: store, scanRunner: { _, finish in completions.append(finish) })
    defer { state.shutdownForTermination() }

    state.indexSources([folder])
    completions[0](.success(index(folder)))
    await drainCallbacks()
    let opened = state.eventsRevision
    let events = state.eventSummaries
    #expect(events.count == 1)

    state.reloadSources()
    #expect(state.eventsRevision == opened) // The old list stays while the scan runs.
    try #require(completions.count == 2)
    completions[1](.failure(ClipIndexError.noClipsFound))
    await drainCallbacks()
    #expect(state.eventSummaries == events)
    #expect(state.eventsRevision == opened)

    // The same events at the same paths, but the files behind them may be new.
    state.reloadSources()
    try #require(completions.count == 3)
    completions[2](.success(index(folder)))
    await drainCallbacks()
    #expect(state.eventSummaries == events)
    #expect(state.eventsRevision != opened)
  }

  private func index(_ folder: URL) -> ClipIndex {
    let start = Date(timeIntervalSince1970: 100)
    let set = ClipSet(timestamp: "drive", date: start, duration: 60, files: [.front: folder.appendingPathComponent("synthetic.mp4")])
    return ClipIndex(
      sets: [set], minDate: start, maxDate: set.endDate, totalDuration: 60,
      camerasFound: [.front], layoutProfile: .mixedUnknown,
      duplicateSummary: DuplicateResolutionSummary(duplicateFileCount: 0, duplicateTimestampCount: 0, overlapSeconds: 0),
      events: [event(picture: folder.appendingPathComponent("thumb.png"))]
    )
  }

  private func drainCallbacks() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  private func event(picture: URL?) -> TescamEventSummary {
    TescamEventSummary(
      id: "drive", clipIndex: 0, timestamp: Date(timeIntervalSince1970: 100), folderURL: nil, thumbnailURL: picture,
      city: "", street: "", reason: "saved", camera: "", coordinate: nil
    )
  }

  // MARK: the row itself

  private enum Shown: Equatable { case red, blue, neither }

  /// The colour of the picture in the drawn row; the words beside it are grey.
  private func shown(in view: NSView) -> Shown {
    view.layoutSubtreeIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return .neither }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    var red = 0, blue = 0
    for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
      for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
        guard let colour = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), colour.alphaComponent > 0.9 else { continue }
        if colour.redComponent > 0.6, colour.blueComponent < 0.4 { red += 1 }
        if colour.blueComponent > 0.6, colour.redComponent < 0.4 { blue += 1 }
      }
    }
    if red > 20, blue == 0 { return .red }
    if blue > 20, red == 0 { return .blue }
    return .neither
  }

  private func waitUntil(_ expected: Shown, in view: NSView) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      if shown(in: view) == expected { return true }
      try await Task.sleep(for: .milliseconds(50))
    }
    return false
  }

  @Test func aRowReadsItsPictureAgainAfterAReload() async throws {
    let root = try TemporaryDirectory.make()
    defer { try? root.remove() }
    let file = root.url.appendingPathComponent("thumb.png")
    func row(_ revision: Int, picture: URL?) -> EventBrowserRow {
      EventBrowserRow(
        event: event(picture: picture), eventsRevision: revision, timeText: "10:00",
        timeZone: .gmt, isOutsideClips: false
      )
    }

    try write(image(red: 1), to: file)
    let view = NSHostingView(rootView: row(1, picture: file))
    view.frame = CGRect(x: 0, y: 0, width: 300, height: 60)
    let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.orderBack(nil)
    defer { window.close() }
    #expect(try await waitUntil(.red, in: view))

    // Replaced, damaged, repaired, missing and back, always at the same path.
    try write(image(blue: 1), to: file)
    view.rootView = row(2, picture: file)
    #expect(try await waitUntil(.blue, in: view))

    try Data("not a picture".utf8).write(to: file)
    view.rootView = row(3, picture: file)
    #expect(try await waitUntil(.neither, in: view))

    try write(image(red: 1), to: file)
    view.rootView = row(4, picture: file)
    #expect(try await waitUntil(.red, in: view))

    try FileManager.default.removeItem(at: file)
    view.rootView = row(5, picture: nil)
    #expect(try await waitUntil(.neither, in: view))

    try write(image(blue: 1), to: file)
    view.rootView = row(6, picture: file)
    #expect(try await waitUntil(.blue, in: view))
  }
}
