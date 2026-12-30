#if os(macOS)
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
  private var window: NSWindow?
  private var logWindow: NSWindow?
  private var acknowledgementsWindow: NSWindow?
  /// Filled when it opens, with the cameras of the recording shown then.
  private let camerasMenu = NSMenu(title: "Cameras")
  private let state = AppState()
  private var didLaunch = false
  private var isTerminatingAfterExport = false
  private var isAskingToWait = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    launchIfNeeded()
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    TescamTelemetry.sceneBecameActive()
  }

  fileprivate func launchIfNeeded() {
    guard !didLaunch else { return }
    didLaunch = true
    TescamTelemetry.start()
    // The app can be active before it has finished launching, and that activation came too early to be counted.
    if NSApp.isActive { TescamTelemetry.sceneBecameActive() }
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
    // The size that an interface test sets is not the user's.
    if !AppState.isInterfaceTest { window.setFrameAutosaveName(frameName) }

    NSApp.setActivationPolicy(.regular)

    self.window = window
    // Once: later calls would pull the app to the front again and steal focus.
    showMainWindow()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // A second Quit while the first is still waiting for the export to settle.
    if isTerminatingAfterExport { return .terminateLater }
    if state.exporter.isExporting {
      return terminateAfterStoppingExport(sender)
    }
    if state.isWritingOriginals {
      let prompt = ExportQuitPrompt.copying
      guard asks(prompt, first: prompt.stopLabel, second: prompt.keepLabel) else { return .terminateCancel }
      return terminateAfterStoppingCopy(sender)
    }
    state.shutdownForTermination()
    if sender.modalWindow != nil {
      sender.abortModal()
    }
    return .terminateNow
  }

  private func asks(_ prompt: ExportQuitPrompt, first: String, second: String) -> Bool {
    window?.makeKeyAndOrderFront(nil)
    return answer(to: prompt, first: first, second: second) == .alertFirstButtonReturn
  }

  private func answer(to prompt: ExportQuitPrompt, first: String, second: String) -> NSApplication.ModalResponse {
    let alert = NSAlert()
    alert.messageText = prompt.title
    alert.informativeText = prompt.message
    alert.alertStyle = .warning
    alert.addButton(withTitle: first)
    alert.addButton(withTitle: second)
    return alert.runModal()
  }

  /// A copy of original clips takes its unfinished folder away before the app ends.
  /// A drive that does not answer holds Quit up for ten seconds at most; the name of
  /// the folder then says that it is incomplete.
  private func terminateAfterStoppingCopy(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard state.isWritingOriginals else {
      state.shutdownForTermination()
      return .terminateNow
    }
    isTerminatingAfterExport = true
    finishCopy { [weak self] in
      self?.isTerminatingAfterExport = false
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  private func finishCopy(then done: @escaping () -> Void) {
    var isDone = false
    let once = {
      guard !isDone else { return }
      isDone = true
      done()
    }
    state.stopCopyingOriginals(then: once)
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { once() }
  }

  /// Quit during an export: ask first, say what a stop keeps, then stop the job,
  /// show the stopping state and quit only once the writer has settled, so the
  /// destination holds a partial movie or nothing, never a half-written file.
  private func terminateAfterStoppingExport(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let job = state.exporter.currentJob
    let prompt = ExportQuitPrompt.make(
      phaseLabel: job?.phaseLabel ?? "exporting",
      progressPercent: Int(((job?.progress ?? 0) * 100).rounded()),
      writesEvidence: job?.request.evidenceFiles ?? false,
      writesTelemetry: job?.request.evidenceTelemetry ?? false,
      movieIsComplete: job?.movieIsComplete ?? false
    )
    guard asks(prompt, first: prompt.stopLabel, second: prompt.keepLabel) else { return .terminateCancel }

    // The export may have finished while the alert was up.
    guard state.exporter.isExporting else { return terminateAfterStoppingCopy(sender) }
    isTerminatingAfterExport = true
    state.cancelExport()
    state.exporter.isStatusPresented = true
    var replied = false
    let reply = { [weak self] in
      guard !replied else { return }
      replied = true
      let quit = {
        self?.isTerminatingAfterExport = false
        sender.reply(toApplicationShouldTerminate: true)
      }
      if let self { self.finishCopy(then: quit) } else { quit() }
    }
    state.exporter.whenSettled { [weak self] in
      // A partial movie under the name of the whole one is offered its own name first.
      DispatchQueue.main.async {
        guard let state = self?.state else { return reply() }
        state.offerPartialName(for: state.exporter.currentJob, then: reply)
      }
      // The question whether to wait any longer has answered itself. The alert looks
      // at its answer only after an event, so it gets one.
      if self?.isAskingToWait == true {
        NSApp.stopModal(withCode: .abort)
        if let event = NSEvent.otherEvent(
          with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
          windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        ) { NSApp.postEvent(event, atStart: true) }
      }
    }
    askAgainWhenOverdue(quit: reply)
    return .terminateLater
  }

  /// A writer that never settles must not leave Quit hanging for good, and the
  /// promised partial movie must not be given up without a word.
  private func askAgainWhenOverdue(quit: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
      guard let self, self.state.exporter.isExporting else { return }
      let job = self.state.exporter.currentJob
      let prompt = ExportQuitPrompt.overdue(
        movieIsComplete: job?.movieIsComplete ?? false, writesTelemetry: job?.request.evidenceTelemetry ?? false
      )
      self.isAskingToWait = true
      let answer = self.answer(to: prompt, first: prompt.keepLabel, second: prompt.stopLabel)
      self.isAskingToWait = false
      switch answer {
      case .alertSecondButtonReturn: quit()
      case .alertFirstButtonReturn: self.askAgainWhenOverdue(quit: quit)
      default: break // The export has settled, which quits by itself.
      }
    }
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
    // Another window can still be open while the main window is closed. One that
    // was minimised on purpose stays in the Dock as long as another is visible.
    let isMainWindowClosed = window.map { !$0.isVisible && !$0.isMiniaturized } ?? false
    if !flag || isMainWindowClosed {
      showMainWindow()
    }
    return true
  }

  @objc private func showMainWindow() {
    guard let window else { return }
    if window.isMiniaturized { window.deminiaturize(nil) }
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
    func own(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = []) {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = modifiers
      item.target = self
    }

    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu(title: appName)
    standard(appMenu, "About \(appName)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
    own(appMenu, "Acknowledgements", #selector(showAcknowledgements))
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
    editMenu.addItem(NSMenuItem.separator())
    own(editMenu, "Find Events…", #selector(findEvents), "f", [.command])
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
    let camerasItem = viewMenu.addItem(withTitle: "Cameras", action: nil, keyEquivalent: "")
    camerasMenu.delegate = self
    camerasItem.submenu = camerasMenu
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

    let rangeMenuItem = NSMenuItem()
    mainMenu.addItem(rangeMenuItem)
    let rangeMenu = NSMenu(title: "Range")
    own(rangeMenu, "Set In at Playhead", #selector(setRangeStart), "i")
    own(rangeMenu, "Set Out at Playhead", #selector(setRangeEnd), "o")
    rangeMenu.addItem(NSMenuItem.separator())
    own(rangeMenu, "Whole Timeline", #selector(chooseWholeTimeline))
    own(rangeMenu, "Minute at Playhead", #selector(chooseCurrentMinute))
    own(rangeMenu, "5 Minutes Around Playhead", #selector(choose5Minutes))
    own(rangeMenu, "15 Minutes Around Playhead", #selector(choose15Minutes))
    rangeMenuItem.submenu = rangeMenu

    let windowMenuItem = NSMenuItem()
    mainMenu.addItem(windowMenuItem)
    let windowMenu = NSMenu(title: "Window")
    standard(windowMenu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
    standard(windowMenu, "Zoom", #selector(NSWindow.performZoom(_:)))
    windowMenu.addItem(NSMenuItem.separator())
    own(windowMenu, "Show Main Window", #selector(showMainWindow))
    standard(windowMenu, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
    windowMenuItem.submenu = windowMenu

    let helpMenuItem = NSMenuItem()
    mainMenu.addItem(helpMenuItem)
    let helpMenu = NSMenu(title: "Help")
    own(helpMenu, "Support", #selector(openSupport))
    own(helpMenu, "Privacy Notice", #selector(openPrivacyNotice))
    helpMenuItem.submenu = helpMenu

    NSApp.mainMenu = mainMenu
    // The system adds and maintains the list of open windows here.
    NSApp.windowsMenu = windowMenu
    NSApp.helpMenu = helpMenu
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === camerasMenu else { return }
    menu.removeAllItems()
    let all = menu.addItem(withTitle: "All Cameras", action: #selector(showAllCameras), keyEquivalent: "")
    all.target = self
    all.state = state.inspectedCamera == nil ? .on : .off
    guard !state.clipSets.isEmpty else { return }
    menu.addItem(NSMenuItem.separator())
    for camera in state.gridPreviewCameras {
      let item = menu.addItem(withTitle: camera.displayName, action: #selector(showCamera(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = camera.rawValue
      item.state = state.inspectedCamera == camera ? .on : .off
    }
  }

  @objc private func showAllCameras() {
    state.showAllCameras()
  }

  @objc private func showCamera(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String, let camera = Camera(rawValue: name) else { return }
    state.inspectCamera(camera)
  }

  @objc private func setRangeStart() {
    state.setTrimStartAtPlayhead()
  }

  @objc private func setRangeEnd() {
    state.setTrimEndAtPlayhead()
  }

  @objc private func chooseWholeTimeline() {
    state.setFullRange()
  }

  @objc private func chooseCurrentMinute() {
    state.setCurrentMinuteRange()
  }

  @objc private func choose5Minutes() {
    state.setRangeAroundPlayhead(minutes: 5)
  }

  @objc private func choose15Minutes() {
    state.setRangeAroundPlayhead(minutes: 15)
  }

  @objc private func findEvents() {
    showMainWindow()
    let wasHidden = !state.isEventBrowserVisible
    state.isEventBrowserVisible = true
    // The search field takes the cursor only once its column has opened.
    DispatchQueue.main.asyncAfter(deadline: .now() + (wasHidden ? 0.4 : 0)) { [state] in
      state.isEventSearchRequested = true
    }
  }

  @objc private func openSupport() {
    NSWorkspace.shared.open(AppHelp.supportURL)
  }

  @objc private func openPrivacyNotice() {
    NSWorkspace.shared.open(AppHelp.privacyURL)
  }

  @objc private func openFolder() {
    // The panel belongs to the window that will show the recording.
    showMainWindow()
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
    showMainWindow()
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

  @objc private func showAcknowledgements() {
    if acknowledgementsWindow == nil {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
        styleMask: [.titled, .closable, .resizable, .miniaturizable],
        backing: .buffered,
        defer: false
      )
      window.title = "Acknowledgements"
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: AcknowledgementsView().frame(minWidth: 480, minHeight: 320))
      window.center()
      acknowledgementsWindow = window
    }

    acknowledgementsWindow?.makeKeyAndOrderFront(nil)
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(toggleEventBrowser) {
      menuItem.title = MacCommandAvailability.eventBrowserTitle(isVisible: state.isEventBrowserVisible)
    }
    guard let command = command(for: menuItem.action) else { return true }
    return MacCommandAvailability.isEnabled(command, in: commandContext(for: command))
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
    case #selector(setRangeStart): return .setRangeStart
    case #selector(setRangeEnd): return .setRangeEnd
    case #selector(chooseWholeTimeline), #selector(chooseCurrentMinute),
         #selector(choose5Minutes), #selector(choose15Minutes):
      return .chooseRange
    case #selector(findEvents): return .findEvents
    case #selector(showAllCameras), #selector(showCamera(_:)): return .chooseCamera
    default: return nil
    }
  }

  private func commandContext(for command: MacCommand) -> MacCommandContext {
    MacCommandContext(state: state, mainWindow: window, keyWindow: NSApp.keyWindow, for: command)
  }
}

extension MacCommandContext {
  /// A command needs only its own event or export lookup. Omit it to check the whole menu.
  @MainActor
  init(state: AppState, mainWindow: NSWindow?, keyWindow: NSWindow?, for command: MacCommand? = nil) {
    self.init(
      hasClips: !state.clipSets.isEmpty,
      isDemo: state.isDemo,
      hasSource: !state.sourceURLs.isEmpty,
      isExporting: state.exporter.isExporting,
      isIndexing: state.isIndexing,
      isExportBlocked: state.exportPlanBlocker != nil,
      hasRevealableExport: (command == nil || command == .revealLastExport) && state.revealableExport != nil,
      canGoToPreviousEvent: (command == nil || command == .previousEvent) && state.canJumpToEvent(direction: -1),
      canGoToNextEvent: (command == nil || command == .nextEvent) && state.canJumpToEvent(direction: 1),
      isEventBrowserVisible: state.isEventBrowserVisible,
      // The field editor is an editable NSText while a search or time field has focus.
      isTextEditing: (keyWindow?.firstResponder as? NSText)?.isEditable == true,
      isMainWindowKey: keyWindow != nil && keyWindow === mainWindow,
      isSheetPresented: mainWindow?.attachedSheet != nil
    )
  }
}

@main
struct MainApp {
  private static var delegate: AppDelegate?

  static func main() {
    let app = NSApplication.shared
    #if DEBUG
    // Hosted unit tests need the AppKit run loop. Opening the workspace would
    // activate a window and start recovery of the user's earlier exports.
    if ProcessInfo.processInfo.environment["TESCAM_UNIT_TEST_HOST"] == "1" {
      app.setActivationPolicy(.accessory)
      app.run()
      return
    }
    #endif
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
  /// The export log of an earlier launch, read once; an export replaces it.
  @State private var earlierLog = ""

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
    .onAppear { earlierLog = exporter.shownLogText }
  }

  private var logText: String {
    var sections: [String] = []
    let appEvents = logSink.events.map { event in
      "\(TescamFormatters.fullDateTime.string(from: event.timestamp)) [\(event.category)] \(event.message)"
    }
    sections.append(appEvents.isEmpty ? "Application log\nNo events yet." : "Application log\n" + appEvents.joined(separator: "\n"))
    let exportLog = exporter.log.isEmpty ? earlierLog : exporter.log
    sections.append(exportLog.isEmpty ? "Export log\nNo export log yet." : "Export log\n" + exportLog)
    return sections.joined(separator: "\n\n")
  }
}
#endif
