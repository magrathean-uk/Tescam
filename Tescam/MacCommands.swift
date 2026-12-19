import Foundation

/// The app's own menu commands (the standard Edit and Window items are handled
/// by the responder chain and are not listed here).
nonisolated enum MacCommand: CaseIterable {
  case openFolder, leaveDemo, reload
  case exportRange, cancelExport, revealLastExport
  case togglePlay, stepBack, stepForward, previousEvent, nextEvent, restart
  case toggleEventBrowser, showLogs
}

/// Everything the menu needs to know, gathered once per validation.
nonisolated struct MacCommandContext: Equatable {
  var hasClips = false
  var isDemo = false
  var hasSource = false
  var isExporting = false
  var isIndexing = false
  /// A saved or existing export output the Reveal command could select.
  var hasRevealableExport = false
  var canGoToPreviousEvent = false
  var canGoToNextEvent = false
  var isEventBrowserVisible = true
  /// A text field is being edited in the key window (search, a time field).
  var isTextEditing = false
  /// The key window is the main workspace window, not a sheet or the log window.
  var isMainWindowKey = true
  /// A sheet (export status) is attached to the main window.
  var isSheetPresented = false

  var sourceMenu: SourceMenuState {
    SourceMenuState(isDemo: isDemo, hasSource: hasSource, isExporting: isExporting, isIndexing: isIndexing)
  }

  /// Space, the arrows and Restart reach playback only when nothing else is using
  /// the keys: not while a field is being edited, not under a sheet, not when
  /// another window is key. Disabled, the menu leaves the key to the field.
  var transportKeysAvailable: Bool {
    hasClips && isMainWindowKey && !isSheetPresented && !isTextEditing
  }
}

nonisolated enum MacCommandAvailability {
  static func isEnabled(_ command: MacCommand, in context: MacCommandContext) -> Bool {
    switch command {
    case .showLogs:
      return true
    case .cancelExport:
      return context.isExporting
    case .revealLastExport:
      return context.hasRevealableExport
    case .openFolder:
      return !context.isSheetPresented && context.sourceMenu.canChooseSource
    case .leaveDemo:
      return !context.isSheetPresented && context.sourceMenu.canReturnFromDemo
    case .reload:
      return !context.isSheetPresented && context.sourceMenu.canReload
    case .exportRange:
      let availability = ExportAvailability(hasClips: context.hasClips, isDemo: context.isDemo, isExporting: context.isExporting)
      return !context.isSheetPresented && availability.canExport
    case .togglePlay, .stepBack, .stepForward, .restart:
      return context.transportKeysAvailable
    case .previousEvent:
      return context.transportKeysAvailable && context.canGoToPreviousEvent
    case .nextEvent:
      return context.transportKeysAvailable && context.canGoToNextEvent
    case .toggleEventBrowser:
      return context.hasClips && !context.isSheetPresented
    }
  }

  static func eventBrowserTitle(isVisible: Bool) -> String {
    isVisible ? "Hide Event Browser" : "Show Event Browser"
  }
}

/// Which export Reveal in Finder should select: the newest history entry whose
/// output still exists. A failed or cancelled job, or one whose file was moved
/// or deleted, is skipped; with none left the command is disabled.
nonisolated enum RevealTarget {
  /// `history` is newest first. `savedFiles` returns the job's outputs that exist now.
  static func newest<Job>(in history: [Job], savedFiles: (Job) -> [URL]) -> Job? {
    history.first { !savedFiles($0).isEmpty }
  }
}
