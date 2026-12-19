import Foundation

/// What the source menu offers, and the plain reason when something is unavailable.
/// Every loaded arrangement shows the same menu, so one rule decides it.
nonisolated struct SourceMenuState: Equatable {
  var isDemo: Bool
  /// A folder (not Demo) is loaded and can be scanned again.
  var hasSource: Bool
  var isExporting: Bool
  var isIndexing: Bool

  /// Choosing another folder stays possible while a scan runs (the newer choice
  /// supersedes it), but never during an export.
  var canChooseSource: Bool { !isExporting }
  var canReload: Bool { reloadUnavailableReason == nil }
  var canReturnFromDemo: Bool { isDemo && !isExporting && !isIndexing }

  var chooseUnavailableReason: String? {
    isExporting ? "Source changes are unavailable while an export is running." : nil
  }

  var reloadUnavailableReason: String? {
    if isExporting { return "Reload is unavailable while an export is running." }
    if isIndexing { return "Reload is unavailable while a scan is running." }
    if isDemo { return "Demo has no folder to reload. Open dashcam recordings instead." }
    if !hasSource { return "No folder is loaded." }
    return nil
  }

  var returnFromDemoUnavailableReason: String? {
    guard isDemo else { return "Demo is not showing." }
    if isExporting { return "Unavailable while an export is running." }
    if isIndexing { return "Unavailable while a scan is running." }
    return nil
  }

  /// The menu's own title: what is loaded, in a few words.
  static func title(isDemo: Bool, folderName: String?, sourceCount: Int) -> String {
    if isDemo { return "Demo" }
    guard let folderName, !folderName.isEmpty else { return "Source" }
    return sourceCount > 1 ? "\(folderName) + \(sourceCount - 1) more" : folderName
  }
}
