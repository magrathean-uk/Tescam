#if os(macOS)
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
  private var window: NSWindow?
  private var mainContentController: NSViewController?
  private var logWindow: NSWindow?
  private let state = AppState()
  private var didLaunch = false
  private var isTerminatingAfterExport = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    launchIfNeeded()
  }

  fileprivate func launchIfNeeded() {
    guard !didLaunch else { return }
    didLaunch = true
    TescamTelemetry.start()
    installMainMenu()

    let content = ContentView().environmentObject(state)
    // Full-size content lets the event browser run the full window height as the
    // system's floating sidebar, under the unified toolbar.
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
      styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.center()
    window.title = "Tescam"
    window.identifier = NSUserInterfaceItemIdentifier("Tescam.MainWindow")
    window.isRestorable = false
    window.isReleasedWhenClosed = false
    let hostingController = NSHostingController(rootView: content)
    window.contentViewController = hostingController
    // Reopen where the user left the window if that is still on a screen; the
    // default 1440 x 900 otherwise. AppKit saves the frame under this name.
    let frameName = "Tescam.MainWindow"
    var saved: CGRect?
    if window.setFrameUsingName(frameName) { saved = window.frame }
    window.setFrame(
      MacWindowGeometry.openingFrame(saved: saved, screens: NSScreen.screens.map(\.visibleFrame)),
      display: false
    )
    window.setFrameAutosaveName(frameName)

    NSApp.setActivationPolicy(.regular)

    self.window = window
    self.mainContentController = hostingController
    // Once: later calls would pull the app to the front again and steal focus.
    showMainWindow()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // A second Quit while the first is still waiting for the export to settle.
    if isTerminatingAfterExport { return .terminateLater }
    if state.exporter.isExporting {
      return terminateAfterStoppingExport(sender)
    }
    state.shutdownForTermination()
    if sender.modalWindow != nil {
      sender.abortModal()
    }
    return .terminateNow
  }

  /// Quit during an export: ask first, say what a stop keeps, then stop the job,
  /// show the stopping state and quit only once the writer has settled, so the
  /// destination holds a partial movie or nothing, never a half-written file.
  private func terminateAfterStoppingExport(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let job = state.exporter.currentJob
    let prompt = ExportQuitPrompt.make(
      phaseLabel: job?.phaseLabel ?? "exporting",
      progressPercent: Int(((job?.progress ?? 0) * 100).rounded()),
      queuedCount: state.exporter.queuedRequests.count,
      writesEvidence: job?.request.evidenceFiles ?? false,
      movieIsComplete: job?.movieIsComplete ?? false
    )
    window?.makeKeyAndOrderFront(nil)
    let alert = NSAlert()
    alert.messageText = prompt.title
    alert.informativeText = prompt.message
    alert.alertStyle = .warning
    alert.addButton(withTitle: prompt.stopLabel)
    alert.addButton(withTitle: prompt.keepLabel)
    guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

    // The export may have finished while the alert was up.
    guard state.exporter.isExporting else {
      state.shutdownForTermination()
      return .terminateNow
    }
    isTerminatingAfterExport = true
    state.cancelExport()
    state.exporter.isStatusPresented = true
    var replied = false
    let reply = { [weak self] in
      guard !replied else { return }
      replied = true
      self?.isTerminatingAfterExport = false
      sender.reply(toApplicationShouldTerminate: true)
    }
    state.exporter.whenSettled(reply)
    // A writer that never settles must not leave Quit hanging for good.
    DispatchQueue.main.asyncAfter(deadline: .now() + 90) { reply() }
    return .terminateLater
  }

  func applicationWillTerminate(_ notification: Notification) {
    state.shutdownForTermination()
  }

  func application(_ sender: NSApplication, openFiles filenames: [String]) {
    let urls = filenames.map { URL(fileURLWithPath: $0) }
    let selection = urls.isEmpty ? nil : state.reserveSourceSelection()
    if !urls.isEmpty {
      if let selection {
        state.ingestDroppedURLs(urls, selection: selection)
      }
      NSApp.activate(ignoringOtherApps: true)
      window?.makeKeyAndOrderFront(nil)
    }
    sender.reply(toOpenOrPrint: urls.isEmpty || selection != nil ? .success : .failure)
    if selection == nil, !urls.isEmpty, let reason = state.sourceMenuState.chooseUnavailableReason {
      // The export sheet is up, so the window's own alert could not show.
      let alert = NSAlert()
      alert.messageText = "Recordings not opened"
      alert.informativeText = reason
      alert.runModal()
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      showMainWindow()
    }
    return true
  }

  private func showMainWindow() {
    guard let window else { return }
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
  }

  private func installMainMenu() {
    let appName = ProcessInfo.processInfo.processName
    let mainMenu = NSMenu()

    // Standard items address the responder chain (nil target), so a text field,
    // selectable log text or the window itself receives them. Titles only, no icons.
    func standard(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
    }

    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu(title: appName)
    standard(appMenu, "About \(appName)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
    appMenu.addItem(NSMenuItem.separator())
    standard(appMenu, "Hide \(appName)", #selector(NSApplication.hide(_:)), "h")
    standard(appMenu, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
    standard(appMenu, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
    appMenu.addItem(NSMenuItem.separator())
    standard(appMenu, "Quit \(appName)", #selector(NSApplication.terminate(_:)), "q")
    appMenuItem.submenu = appMenu

    let fileMenuItem = NSMenuItem()
    mainMenu.addItem(fileMenuItem)
    let fileMenu = NSMenu(title: "File")
    let openItem = fileMenu.addItem(withTitle: "Open Folder…", action: #selector(openFolder), keyEquivalent: "o")
    openItem.target = self
    let reloadItem = fileMenu.addItem(withTitle: "Reload", action: #selector(reloadSources), keyEquivalent: "r")
    reloadItem.target = self
    let leaveDemoItem = fileMenu.addItem(withTitle: "Return from Demo", action: #selector(leaveDemo), keyEquivalent: "")
    leaveDemoItem.target = self
    fileMenu.addItem(NSMenuItem.separator())
    let exportItem = fileMenu.addItem(withTitle: "Export Range…", action: #selector(exportRange), keyEquivalent: "e")
    exportItem.target = self
    let cancelItem = fileMenu.addItem(withTitle: "Cancel Export", action: #selector(cancelExport), keyEquivalent: ".")
    cancelItem.target = self
    let revealItem = fileMenu.addItem(withTitle: "Reveal Last Export", action: #selector(revealLastExport), keyEquivalent: "R")
    revealItem.target = self
    fileMenu.addItem(NSMenuItem.separator())
    standard(fileMenu, "Close Window", #selector(NSWindow.performClose(_:)), "w")
    fileMenuItem.submenu = fileMenu

    let editMenuItem = NSMenuItem()
    mainMenu.addItem(editMenuItem)
    let editMenu = NSMenu(title: "Edit")
    standard(editMenu, "Undo", Selector(("undo:")), "z")
    standard(editMenu, "Redo", Selector(("redo:")), "z", [.command, .shift])
    editMenu.addItem(NSMenuItem.separator())
    standard(editMenu, "Cut", #selector(NSText.cut(_:)), "x")
    standard(editMenu, "Copy", #selector(NSText.copy(_:)), "c")
    standard(editMenu, "Paste", #selector(NSText.paste(_:)), "v")
    standard(editMenu, "Select All", #selector(NSText.selectAll(_:)), "a")
    editMenuItem.submenu = editMenu

    let viewMenuItem = NSMenuItem()
    mainMenu.addItem(viewMenuItem)
    let viewMenu = NSMenu(title: "View")
    let browserItem = viewMenu.addItem(
      withTitle: MacCommandAvailability.eventBrowserTitle(isVisible: true),
      action: #selector(toggleEventBrowser),
      keyEquivalent: "s"
    )
    browserItem.keyEquivalentModifierMask = [.command, .control]
    browserItem.target = self
    viewMenu.addItem(NSMenuItem.separator())
    let logItem = viewMenu.addItem(withTitle: "Application Logs", action: #selector(showLogWindow), keyEquivalent: "l")
    logItem.target = self
    viewMenu.addItem(NSMenuItem.separator())
    standard(viewMenu, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
    viewMenuItem.submenu = viewMenu

    // Playback menu — the macOS app previously had no keyboard transport at all.
    let playbackMenuItem = NSMenuItem()
    mainMenu.addItem(playbackMenuItem)
    let playbackMenu = NSMenu(title: "Playback")
    let leftArrow = String(utf16CodeUnits: [unichar(NSLeftArrowFunctionKey)], count: 1)
    let rightArrow = String(utf16CodeUnits: [unichar(NSRightArrowFunctionKey)], count: 1)

    let playItem = playbackMenu.addItem(withTitle: "Play/Pause", action: #selector(togglePlay), keyEquivalent: " ")
    playItem.keyEquivalentModifierMask = []
    playItem.target = self
    let backItem = playbackMenu.addItem(withTitle: "Back 5s", action: #selector(stepBack), keyEquivalent: leftArrow)
    backItem.keyEquivalentModifierMask = [.command]
    backItem.target = self
    let fwdItem = playbackMenu.addItem(withTitle: "Forward 5s", action: #selector(stepForward), keyEquivalent: rightArrow)
    fwdItem.keyEquivalentModifierMask = [.command]
    fwdItem.target = self
    playbackMenu.addItem(NSMenuItem.separator())
    let prevEventItem = playbackMenu.addItem(withTitle: "Previous Event", action: #selector(previousEvent), keyEquivalent: leftArrow)
    prevEventItem.keyEquivalentModifierMask = [.command, .shift]
    prevEventItem.target = self
    let nextEventItem = playbackMenu.addItem(withTitle: "Next Event", action: #selector(nextEvent), keyEquivalent: rightArrow)
    nextEventItem.keyEquivalentModifierMask = [.command, .shift]
    nextEventItem.target = self
    let restartItem = playbackMenu.addItem(withTitle: "Restart", action: #selector(restartPlayback), keyEquivalent: "0")
    restartItem.keyEquivalentModifierMask = [.command]
    restartItem.target = self
    playbackMenuItem.submenu = playbackMenu

    let windowMenuItem = NSMenuItem()
    mainMenu.addItem(windowMenuItem)
    let windowMenu = NSMenu(title: "Window")
    standard(windowMenu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
    standard(windowMenu, "Zoom", #selector(NSWindow.performZoom(_:)))
    windowMenu.addItem(NSMenuItem.separator())
    standard(windowMenu, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
    windowMenuItem.submenu = windowMenu

    NSApp.mainMenu = mainMenu
    // The system adds and maintains the list of open windows here.
    NSApp.windowsMenu = windowMenu
  }

  @objc private func openFolder() {
    state.chooseFolder()
  }

  @objc private func reloadSources() {
    state.reloadSources()
  }

  @objc private func toggleEventBrowser() {
    state.isEventBrowserVisible.toggle()
  }

  @objc private func leaveDemo() {
    state.leaveDemo()
  }

  @objc private func exportRange() {
    state.exportRange()
  }

  @objc private func cancelExport() {
    state.cancelExport()
  }

  @objc private func revealLastExport() {
    state.revealLastExport()
  }

  @objc private func togglePlay() {
    state.togglePlay()
  }

  @objc private func stepBack() {
    state.stepPlayback(by: -5)
  }

  @objc private func stepForward() {
    state.stepPlayback(by: 5)
  }

  @objc private func previousEvent() {
    state.jumpToNextEvent(direction: -1)
  }

  @objc private func nextEvent() {
    state.jumpToNextEvent(direction: 1)
  }

  @objc private func restartPlayback() {
    state.restart()
  }

  @objc private func showLogWindow() {
    if logWindow == nil {
      let logView = ApplicationLogView(logSink: state.debugLog, exporter: state.exporter)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
        styleMask: [.titled, .closable, .resizable, .miniaturizable],
        backing: .buffered,
        defer: false
      )
      window.title = "Application Logs"
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: logView)
      logWindow = window
    }

    logWindow?.center()
    logWindow?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(toggleEventBrowser) {
      menuItem.title = MacCommandAvailability.eventBrowserTitle(isVisible: state.isEventBrowserVisible)
    }
    guard let command = command(for: menuItem.action) else { return true }
    return MacCommandAvailability.isEnabled(command, in: commandContext())
  }

  private func command(for action: Selector?) -> MacCommand? {
    switch action {
    case #selector(openFolder): return .openFolder
    case #selector(leaveDemo): return .leaveDemo
    case #selector(reloadSources): return .reload
    case #selector(exportRange): return .exportRange
    case #selector(cancelExport): return .cancelExport
    case #selector(revealLastExport): return .revealLastExport
    case #selector(togglePlay): return .togglePlay
    case #selector(stepBack): return .stepBack
    case #selector(stepForward): return .stepForward
    case #selector(previousEvent): return .previousEvent
    case #selector(nextEvent): return .nextEvent
    case #selector(restartPlayback): return .restart
    case #selector(toggleEventBrowser): return .toggleEventBrowser
    case #selector(showLogWindow): return .showLogs
    default: return nil
    }
  }

  private func commandContext() -> MacCommandContext {
    let keyWindow = NSApp.keyWindow
    return MacCommandContext(
      hasClips: !state.clipSets.isEmpty,
      isDemo: state.isDemo,
      hasSource: !state.sourceURLs.isEmpty,
      isExporting: state.exporter.isExporting,
      isIndexing: state.isIndexing,
      hasRevealableExport: state.revealableExport != nil,
      canGoToPreviousEvent: state.canJumpToEvent(direction: -1),
      canGoToNextEvent: state.canJumpToEvent(direction: 1),
      isEventBrowserVisible: state.isEventBrowserVisible,
      // The field editor is an editable NSText while a search or time field has focus.
      isTextEditing: (keyWindow?.firstResponder as? NSText)?.isEditable == true,
      isMainWindowKey: keyWindow != nil && keyWindow === window,
      isSheetPresented: window?.attachedSheet != nil
    )
  }
}

@main
struct MainApp {
  private static var delegate: AppDelegate?

  static func main() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    Self.delegate = delegate
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
      app.run()
    }
  }
}

private struct ApplicationLogView: View {
  @ObservedObject var logSink: DebugLogSink
  @ObservedObject var exporter: NativeExportController

  var body: some View {
    // The window title names the view; the log reads as one selectable text area.
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.m) {
      GroupBox {
        ScrollView {
          Text(logText)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
      }

      HStack {
        Button("Reveal Export Log") {
          exporter.revealLog()
        }

        Spacer()
      }
    }
    .padding(TescamTheme.Spacing.l)
    .frame(minWidth: 720, minHeight: 520)
  }

  private var logText: String {
    var sections: [String] = []
    let appEvents = logSink.events.map { event in
      "\(TescamFormatters.fullDateTime.string(from: event.timestamp)) [\(event.category)] \(event.message)"
    }
    sections.append(appEvents.isEmpty ? "Application log\nNo events yet." : "Application log\n" + appEvents.joined(separator: "\n"))
    sections.append(exporter.log.isEmpty ? "Export log\nNo export log yet." : "Export log\n" + exporter.log)
    return sections.joined(separator: "\n\n")
  }
}
#endif
