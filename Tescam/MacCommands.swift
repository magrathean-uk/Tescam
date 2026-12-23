import Foundation
import SwiftUI

/// The app's own menu commands (the standard Edit and Window items are handled
/// by the responder chain and are not listed here). The iPad menu asks the same rules.
nonisolated enum MacCommand: CaseIterable {
  case openFolder, leaveDemo, reload
  case exportRange, cancelExport, revealLastExport
  case togglePlay, stepBack, stepForward, previousEvent, nextEvent, restart
  case setRangeStart, setRangeEnd, chooseRange
  case toggleEventBrowser, findEvents, chooseCamera, showLogs
}

/// Everything the menu needs to know, gathered once per validation.
nonisolated struct MacCommandContext: Equatable {
  var hasClips = false
  var isDemo = false
  var hasSource = false
  var isExporting = false
  var isIndexing = false
  /// The export plan has a problem that Export would refuse.
  var isExportBlocked = false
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

  /// Space, the arrows, I, O and Restart reach playback only when nothing else is
  /// using the keys: not while a field is being edited, not under a sheet or an
  /// export, not when another window is key. Disabled, the menu leaves the key to
  /// the field.
  var transportKeysAvailable: Bool {
    isWorkspaceAvailable && isMainWindowKey && !isTextEditing
  }

  /// A recording is open and nothing covers it.
  var isWorkspaceAvailable: Bool {
    hasClips && !isSheetPresented && !isExporting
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
      return !context.isSheetPresented && availability.canExport && !context.isExportBlocked
    case .togglePlay, .stepBack, .stepForward, .restart, .setRangeStart, .setRangeEnd:
      return context.transportKeysAvailable
    case .previousEvent:
      return context.transportKeysAvailable && context.canGoToPreviousEvent
    case .nextEvent:
      return context.transportKeysAvailable && context.canGoToNextEvent
    case .toggleEventBrowser:
      return context.hasClips && !context.isSheetPresented
    case .chooseRange, .findEvents, .chooseCamera:
      return context.isWorkspaceAvailable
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

  /// The job whose files to show: `requested` if its files still exist, else the
  /// newest history entry that has files, else nil.
  static func resolve<Job>(requested: Job?, history: [Job], savedFiles: (Job) -> [URL]) -> Job? {
    if let requested, !savedFiles(requested).isEmpty { return requested }
    return newest(in: history, savedFiles: savedFiles)
  }
}

/// Which finished jobs the export history keeps: only those with an output that
/// still exists. A blocked, failed or cancelled job that left nothing behind is
/// not history, and an entry whose file was moved or deleted is dropped the next
/// time the history is touched.
nonisolated enum ExportHistoryPolicy {
  /// `history` is newest first; `job` is a job that just reached a terminal state.
  static func updated<Job: Identifiable>(
    history: [Job], adding job: Job?, savedFiles: (Job) -> [URL]
  ) -> [Job] {
    var result = history.filter { entry in
      entry.id != job?.id && !savedFiles(entry).isEmpty
    }
    if let job, !savedFiles(job).isEmpty { result.insert(job, at: 0) }
    return result
  }
}

/// Where the app sends people for help, and what it tells them about itself.
nonisolated enum AppHelp {
  static let supportAddress = "contact+tescam@magrathean.uk"
  static let supportURL = URL(string: "mailto:contact+tescam@magrathean.uk")!
  static let websiteURL = URL(string: "https://magrathean.uk/solutions/tescam/")!
  static let privacyURL = URL(string: "https://magrathean.uk/solutions/tescam/privacy/")!

  /// Version and build as the support page asks for them, for example "2027.1.1 (15)".
  static func versionText(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
    let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
    let build = info?["CFBundleVersion"] as? String ?? "unknown"
    return "\(version) (\(build))"
  }

  /// The bundled licence texts, split at blank lines so that only the visible part is laid out.
  static func licenceParagraphs(in bundle: Bundle = .main) -> [String] {
    guard let url = bundle.url(forResource: "LICENSES", withExtension: "md"),
          let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.components(separatedBy: "\n\n").filter { !$0.isEmpty }
  }
}

/// Support and the privacy notice, for the start screen, the source menu and the iPad Help menu.
struct AppHelpLinks: View {
  let state: AppState
  /// Room for a finger where the links stand on a page instead of in a menu.
  var minHeight: CGFloat?

  var body: some View {
    #if os(iOS)
    Button {
      state.isSupportPresented = true
    } label: {
      label("Support", systemImage: "questionmark.circle")
    }
    .accessibilityIdentifier("support")
    #else
    Link(destination: AppHelp.supportURL) {
      label("Support", systemImage: "questionmark.circle")
    }
    .help(AppHelp.supportAddress)
    .accessibilityIdentifier("support")
    #endif
    Link(destination: AppHelp.privacyURL) {
      label("Privacy Notice", systemImage: "hand.raised")
    }
    .accessibilityIdentifier("privacy-notice")
  }

  private func label(_ title: String, systemImage: String) -> some View {
    Label(title, systemImage: systemImage)
      .frame(minHeight: minHeight)
      .contentShape(Rectangle())
  }
}

/// The licence texts that have to accompany the app, as they are in the bundled file.
struct AcknowledgementsView: View {
  @State private var paragraphs: [String] = []

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: TescamTheme.Spacing.m) {
        ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
          Text(verbatim: paragraph)
            .font(.callout)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding(TescamTheme.Spacing.l)
    }
    .onAppear { paragraphs = AppHelp.licenceParagraphs() }
    .accessibilityIdentifier("acknowledgements")
  }
}
