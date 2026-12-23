import Foundation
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

  // MARK: Reveal in Finder / Share on iPad

  #if os(macOS)
  static func revealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }
  #else
  /// On iPad, "reveal" is not available. Use share sheet instead.
  static func shareFile(_ url: URL, from viewController: UIViewController? = nil) {
    shareFiles([url], from: viewController)
  }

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
  /// copies it made, which is the confirmation; dismissing it changes nothing.
  static func saveToFiles(
    _ urls: [URL],
    from viewController: UIViewController? = nil,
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
    let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
    let delegate = DocumentPickerResult(completion: completion)
    picker.delegate = delegate
    // The picker keeps its delegate weakly.
    objc_setAssociatedObject(picker, &DocumentPickerResult.associationKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    presenter.present(picker, animated: true)
  }

  private final class DocumentPickerResult: NSObject, UIDocumentPickerDelegate {
    nonisolated(unsafe) static var associationKey: UInt8 = 0
    private let completion: (ExportTransferOutcome) -> Void
    init(completion: @escaping (ExportTransferOutcome) -> Void) { self.completion = completion }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      completion(.savedToFiles(count: urls.count, folder: urls.first?.deletingLastPathComponent().lastPathComponent))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
      completion(.cancelled)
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

// MARK: - UTType helpers

import UniformTypeIdentifiers

extension PlatformFileAccess {
  static func contentTypes(for preset: ExportPreset) -> [UTType] {
    preset.defaultExtension == "mov" ? [.movie] : [.mpeg4Movie]
  }
}
