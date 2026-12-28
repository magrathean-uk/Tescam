import AVFoundation
import Foundation
import ImageIO
import SwiftUI
import ObjectiveC

#if canImport(AppKit)
import AppKit
#endif

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Platform File Access

/// Abstraction over file/folder picking and revealing across macOS and iPadOS.
/// macOS uses NSOpenPanel / NSSavePanel / NSWorkspace.
/// iPad uses SwiftUI fileImporter / fileExporter modals and UIActivityViewController.
enum PlatformFileAccess {

  // MARK: Bookmark options

  #if os(macOS)
  static let bookmarkCreationOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
  static let bookmarkResolutionOptions: URL.BookmarkResolutionOptions = [.withSecurityScope]
  #else
  static let bookmarkCreationOptions: URL.BookmarkCreationOptions = []
  static let bookmarkResolutionOptions: URL.BookmarkResolutionOptions = []
  #endif

  // MARK: Choose folder (macOS)

  #if os(macOS)
  static func chooseFolder(
    title: String = "Select Dashcam Files/Folders",
    directoryURL: URL?,
    completion: @escaping ([URL]) -> Void
  ) {
    NSApp.activate(ignoringOtherApps: true)
    let panel = NSOpenPanel()
    panel.title = title
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Choose"
    panel.directoryURL = directoryURL

    presentOpenPanel(panel) { urls in
      completion(urls)
    }
  }

  static func presentOpenPanel(_ panel: NSOpenPanel, completion: @escaping ([URL]) -> Void) {
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window) { response in
        guard response == .OK else { return }
        completion(panel.urls)
      }
      return
    }

    if panel.runModal() == .OK {
      completion(panel.urls)
    }
  }
  #endif

  // MARK: Destination folder

  /// Asks for a folder to put copies in; `completion` gets nil when nothing was chosen.
  static func chooseDestinationFolder(completion: @escaping (URL?) -> Void) {
    #if os(macOS)
    let panel = NSOpenPanel()
    panel.title = "Copy Original Clips"
    panel.message = "Choose where to put the folder with the copies."
    panel.prompt = "Copy Here"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window) { completion($0 == .OK ? panel.url : nil) }
    } else {
      completion(panel.runModal() == .OK ? panel.url : nil)
    }
    #else
    guard let presenter = presentingController(from: nil) else {
      completion(nil)
      return
    }
    present(UIDocumentPickerViewController(forOpeningContentTypes: [.folder]), from: presenter) { completion($0?.first) }
    #endif
  }

  // MARK: Save panel (macOS)

  #if os(macOS)
  static func presentSavePanel(
    title: String = "Save Export",
    nameFieldStringValue: String,
    allowedContentTypes: [UTType],
    directoryURL: URL?,
    onCancel: @escaping () -> Void = {},
    completion: @escaping (URL) -> Void
  ) {
    let panel = NSSavePanel()
    panel.title = title
    panel.nameFieldStringValue = nameFieldStringValue
    panel.canCreateDirectories = true
    panel.allowedContentTypes = allowedContentTypes
    panel.directoryURL = directoryURL

    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let url = panel.url else {
          onCancel()
          return
        }
        completion(url)
      }
      return
    }

    if panel.runModal() == .OK, let url = panel.url {
      completion(url)
    } else {
      onCancel()
    }
  }
  #endif

  // MARK: Share on iPhone and iPad

  #if !os(macOS)
  /// Presents the share sheet from `viewController` (the screen the request came
  /// from, in its own scene) or, without one, from the foreground scene.
  /// `completion` says whether an activity ran, never where the files went.
  static func shareFiles(
    _ urls: [URL],
    from viewController: UIViewController? = nil,
    sourceView: UIView? = nil,
    completion: ((ExportTransferOutcome) -> Void)? = nil
  ) {
    guard let presenter = presentingController(from: viewController) else {
      completion?(.failed("There is no window to present from."))
      return
    }
    let activityVC = UIActivityViewController(activityItems: urls, applicationActivities: nil)
    let anchor = sourceView ?? viewController?.view ?? presenter.view
    activityVC.popoverPresentationController?.sourceView = anchor
    activityVC.popoverPresentationController?.sourceRect = anchor.map {
      CGRect(x: $0.bounds.midX, y: $0.bounds.midY, width: 0, height: 0)
    } ?? .zero
    activityVC.completionWithItemsHandler = { activity, completed, _, error in
      if let error {
        completion?(.failed(error.localizedDescription))
      } else if completed {
        completion?(.shared(activity: activity.map(activityName)))
      } else {
        completion?(.cancelled)
      }
    }
    presenter.present(activityVC, animated: true)
  }

  /// Offers a copy of `urls` to a folder chosen in Files. The picker returns the
  /// copies it made, and their sizes are checked before they count as saved;
  /// dismissing it changes nothing. `checking` runs as soon as there are copies.
  static func saveToFiles(
    _ urls: [URL],
    from viewController: UIViewController? = nil,
    checking: @escaping () -> Void = {},
    completion: @escaping (ExportTransferOutcome) -> Void
  ) {
    guard !urls.isEmpty else {
      completion(.failed("There is nothing to save."))
      return
    }
    guard let presenter = presentingController(from: viewController) else {
      completion(.failed("There is no window to present from."))
      return
    }
    present(UIDocumentPickerViewController(forExporting: urls, asCopy: true), from: presenter) { copies in
      guard let copies else { return completion(.cancelled) }
      checking()
      // A copy can be large or with a file provider, so it is read off the main thread.
      Task {
        completion(await Task.detached(priority: .userInitiated) { savedOutcome(originals: urls, copies: copies) }.value)
      }
    }
  }

  /// `completion` gets the chosen URLs, or nil when the picker was dismissed.
  private static func present(
    _ picker: UIDocumentPickerViewController, from presenter: UIViewController, completion: @escaping ([URL]?) -> Void
  ) {
    let delegate = DocumentPickerResult(completion: completion)
    picker.delegate = delegate
    // The picker keeps its delegate weakly.
    objc_setAssociatedObject(picker, &DocumentPickerResult.associationKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    presenter.present(picker, animated: true)
  }

  private final class DocumentPickerResult: NSObject, UIDocumentPickerDelegate {
    nonisolated(unsafe) static var associationKey: UInt8 = 0
    private let completion: ([URL]?) -> Void
    init(completion: @escaping ([URL]?) -> Void) { self.completion = completion }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      completion(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
      completion(nil)
    }
  }

  private static func activityName(_ type: UIActivity.ActivityType) -> String {
    switch type.rawValue {
    case "com.apple.UIKit.activity.AirDrop": return "AirDrop"
    case "com.apple.UIKit.activity.Message": return "Messages"
    case "com.apple.UIKit.activity.Mail": return "Mail"
    case "com.apple.UIKit.activity.CopyToPasteboard": return "Copy"
    default: return "another app"
    }
  }

  /// The view controller to present from: the given one (and whatever it
  /// already presents), otherwise the key window of the foreground scene.
  private static func presentingController(from viewController: UIViewController?) -> UIViewController? {
    var top = viewController ?? foregroundWindowScene()?.windows.first(where: \.isKeyWindow)?.rootViewController
    while let presented = top?.presentedViewController, !presented.isBeingDismissed {
      top = presented
    }
    return top
  }

  /// A scene the user is looking at, not merely the first one that is connected.
  private static func foregroundWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive }
      ?? scenes.first { $0.activationState == .foregroundInactive }
      ?? scenes.first
  }
  #endif

  // MARK: Check saved copies

  /// Whether the copies the picker returned are as large as the files given to it.
  /// Files may rename or reorder them, so the sizes are compared as a whole.
  nonisolated static func savedOutcome(
    originals: [URL], copies: [URL], size: (URL) -> Int64? = PlatformFileAccess.fileSize(of:)
  ) -> ExportTransferOutcome {
    let folder = copies.first?.deletingLastPathComponent().lastPathComponent
    let wanted = originals.compactMap(size)
    let found = copies.compactMap(size)
    guard !originals.isEmpty, wanted.count == originals.count, found.count == copies.count,
          wanted.sorted() == found.sorted() else {
      return .copyNotConfirmed(folder: folder)
    }
    return .savedToFiles(count: copies.count, folder: folder)
  }

  /// The size of a file, also of one outside the app's own folders; nil when it cannot be read.
  nonisolated static func fileSize(of url: URL) -> Int64? {
    let isScoped = url.startAccessingSecurityScopedResource()
    defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
    var fresh = url
    fresh.removeAllCachedResourceValues()
    return (try? fresh.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
  }

  // MARK: Activate app

  #if os(macOS)
  static func activateApp() {
    NSApp.activate(ignoringOtherApps: true)
  }
  #else
  static func activateApp() {
    // No-op on iPad; app is always active when in foreground.
  }
  #endif
}

// MARK: - Camera picture

/// One frame of a recording as a picture file, at the size the camera recorded.
nonisolated enum CameraPicture {
  nonisolated enum Problem: LocalizedError {
    case noPicture, unreadable, notWritten

    var errorDescription: String? {
      switch self {
      case .noPicture: return "The recording has no picture at this time."
      case .unreadable: return "The picture at this time could not be read from the recording."
      case .notWritten: return "The picture could not be written."
      }
    }
  }

  /// The frame the paused preview shows at `seconds`, and where in the clip it starts.
  /// The preview itself decides that, so where its tile is black nothing is saved.
  static func read(
    from clip: URL, at seconds: Double, frameRate: Double?, duration: Double?
  ) async throws -> (image: CGImage, seconds: Double) {
    let interval = PreviewFrameTiming.frameInterval(frameRate: frameRate)
    var index = PreviewFrameTiming.sampleIndex(at: seconds, interval: interval)
    if let duration { index = min(index, PreviewFrameTiming.lastSampleIndex(duration: duration, interval: interval)) }
    let wanted = PreviewFrameTiming.requestTime(forSample: index, interval: interval)

    let generator = PreviewImageGeneratorBox(asset: SourceAsset.open(clip))
    // The sample asked for lies inside the file. Whether the last picture is still held
    // depends on the time itself, because sound can go on after the video.
    if let videoEnd = await generator.videoEnd(), seconds >= videoEnd + ExportSampleHold.normalEndGrace {
      throw Problem.noPicture
    }
    switch await generator.image(at: wanted, interval: interval, maximumSize: .zero) {
    case .picture(let image, _, let recordedAt, _)?: return (image, recordedAt)
    case .gap?: throw Problem.noPicture
    case nil: throw Problem.unreadable
    }
  }

  static func writePNG(_ image: CGImage, to url: URL) throws {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
      throw Problem.notWritten
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw Problem.notWritten }
    try (data as Data).write(to: url, options: .atomic)
  }
}

// MARK: - UTType helpers

import UniformTypeIdentifiers

extension PlatformFileAccess {
  /// Every export is an MP4 file.
  static let exportContentTypes: [UTType] = [.mpeg4Movie]
}

// MARK: - Dropped sources

extension PlatformFileAccess {
  /// What the window takes in a drop. The Mac hands over file URLs. On iPhone and
  /// iPad a folder or movie has to be opened in place: the text of a file URL
  /// carries no permission there.
  #if os(macOS)
  static let droppedSourceTypes: [UTType] = [.fileURL]
  #else
  static let droppedSourceTypes: [UTType] = [.folder, .movie]
  #endif

  private static func droppedSourceIdentifier(of provider: NSItemProvider) -> String? {
    provider.registeredTypeIdentifiers.first { identifier in
      guard let type = UTType(identifier) else { return false }
      return droppedSourceTypes.contains { type.conforms(to: $0) }
    }
  }

  static func canOpenDroppedItem(_ provider: NSItemProvider) -> Bool {
    droppedSourceIdentifier(of: provider) != nil
  }

  /// Resolves dropped items in the order of the drop. `completion` runs on the main
  /// queue with the URLs and the names of the items that did not arrive (empty
  /// name: unknown). Access to the URLs ends when it returns.
  static func loadDroppedSources(
    _ providers: [NSItemProvider],
    completion: @escaping (_ urls: [URL], _ unavailableNames: [String]) -> Void
  ) {
    let group = DispatchGroup()
    let arrivals = DroppedSourceArrivals()
    for (position, provider) in providers.enumerated() {
      guard let identifier = droppedSourceIdentifier(of: provider) else { continue }
      group.enter()
      #if os(macOS)
      provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
        defer { group.leave() }
        guard let data,
              let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              url.isFileURL else { return }
        arrivals.add(url, holdsAccess: false, at: position)
      }
      #else
      provider.loadInPlaceFileRepresentation(forTypeIdentifier: identifier) { url, isInPlace, _ in
        defer { group.leave() }
        // Anything but the original is a temporary copy that is gone in a moment.
        guard let url, isInPlace else { return }
        arrivals.add(url, holdsAccess: url.startAccessingSecurityScopedResource(), at: position)
      }
      #endif
    }

    group.notify(queue: .main) {
      let arrived = providers.indices.compactMap { arrivals.item(at: $0) }
      let missing = providers.indices.filter { arrivals.item(at: $0) == nil }
      completion(arrived.map { $0.url }, missing.map { providers[$0].suggestedName ?? "" })
      for item in arrived where item.holdsAccess {
        item.url.stopAccessingSecurityScopedResource()
      }
    }
  }
}

/// Providers answer on their own queues and in any order.
nonisolated private final class DroppedSourceArrivals: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [Int: (url: URL, holdsAccess: Bool)] = [:]

  func add(_ url: URL, holdsAccess: Bool, at position: Int) {
    lock.withLock { items[position] = (url, holdsAccess) }
  }

  func item(at position: Int) -> (url: URL, holdsAccess: Bool)? {
    lock.withLock { items[position] }
  }
}
