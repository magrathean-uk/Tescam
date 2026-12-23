import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

struct ContentView: View {
  @EnvironmentObject var state: AppState
  @State private var isDropTarget = false
  #if DEBUG
  @State private var screenshotSceneApplied = false
  #endif
  #if os(iOS)
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  #endif

  var body: some View {
    platformContent
      #if os(iOS)
      // Hide the status bar only in landscape (no room / no Dynamic Island reserve
      // needed there). In portrait, keep it visible so the system reserves the
      // Dynamic Island region and content is inset below it.
      .statusBarHidden(verticalSizeClass == .compact)
      #endif
      .onAppear {
        state.onAppear()
        #if DEBUG
        applyScreenshotSceneIfNeeded()
        #endif
      }
      #if DEBUG
      // Footage from TESCAM_DEBUG_SOURCE loads after the first appearance.
      .onChange(of: state.clipSets.isEmpty) { applyScreenshotSceneIfNeeded() }
      #endif
      .alert("Unable to continue", isPresented: $state.showError) {
        // A failed replacement leaves the working timeline in place; another
        // folder can still be chosen from here as well as from the source menu.
        Button(state.clipSets.isEmpty ? "Choose folder" : "Choose Another Folder…") { state.chooseFolder() }
        Button("OK", role: .cancel) {}
      } message: {
        Text(state.errorMessage)
      }
      .unfinishedExportAlert(state: state)
      .onDrop(of: PlatformFileAccess.droppedSourceTypes.map(\.identifier), isTargeted: $isDropTarget, perform: handleFileDrop(providers:))
      .overlay {
        if isDropTarget && !state.exporter.isExporting { DropTargetOverlay() }
      }
      // Drag feedback never outlives the drag: a drop, a cancel or a scan clears it.
      .onChange(of: state.isIndexing) { isDropTarget = false }
      .onOpenURL { url in
        state.indexSources([url])
      }
      #if os(iOS)
      .fileImporter(
        isPresented: $state.isFileImporterPresented,
        allowedContentTypes: [.folder],
        allowsMultipleSelection: false
      ) { result in
        switch result {
        case .success(let urls):
          state.indexSources(urls)
        case .failure(let error):
          let nsError = error as NSError
          guard nsError.code != NSUserCancelledError else { return }
          state.sourceImportFailed()
        }
      }
      #endif
  }

  @ViewBuilder
  private var platformContent: some View {
#if os(iOS)
    IOSContentView(state: state)
#else
    MacContentView(state: state)
#endif
  }

  private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
    isDropTarget = false
    guard !state.exporter.isExporting else { return false }
    let fileProviders = providers.filter { PlatformFileAccess.canOpenDroppedItem($0) }
    guard !fileProviders.isEmpty, let selection = state.reserveSourceSelection() else { return false }
    PlatformFileAccess.loadDroppedSources(fileProviders) { urls, unavailableNames in
      state.ingestDroppedURLs(urls, selection: selection, unavailableNames: unavailableNames)
    }
    return true
  }

  #if DEBUG
  private func applyScreenshotSceneIfNeeded() {
    guard !screenshotSceneApplied, !state.clipSets.isEmpty,
          let scene = ProcessInfo.processInfo.environment["TESCAM_SCREENSHOT_SCENE"] else { return }
    screenshotSceneApplied = true
    switch scene {
    case "02-playback":
      // Loaded footage needs a moment before the player takes the first frame.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { state.togglePlay() }
    case "03-cameras":
      // Show the camera choice: the front angle left out of the export.
      state.toggleExportCamera(.front, isEnabled: false)
    case "04-timeline":
      // The sample timeline is 30 seconds, shorter than every preset; trim a visible span.
      state.updateTrimRange(startSeconds: 8, endSeconds: 20)
    case "05-export":
      // Demo cannot export (#24): the scene shows the export controls and the Demo
      // explanation. With TESCAM_DEBUG_SOURCE footage the same scene is source-backed.
      state.setExportPreset(.maxQualityH264)
    case "06-export-status":
      // Source-backed only: exports into TESCAM_DEBUG_EXPORT_DIR (or the temporary
      // folder) without a save panel. In Demo it is a no-op.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { state.exportRangeForScreenshotScene() }
    default:
      break
    }
  }
  #endif
}

#if os(macOS)
/// Which screen fills the main window. A scan behind a loaded recording keeps that recording.
nonisolated enum MacScreen: Equatable {
  case indexing, start, loaded

  static func current(isIndexing: Bool, hasClips: Bool) -> MacScreen {
    if hasClips { return .loaded }
    return isIndexing ? .indexing : .start
  }
}

private struct MacContentView: View {
  @ObservedObject var state: AppState

  var body: some View {
    ZStack {
      TescamSceneBackground()

      Group {
        switch MacScreen.current(isIndexing: state.isIndexing, hasClips: !state.clipSets.isEmpty) {
        case .indexing:
          IndexingScreen(state: state, scan: state.scanStatus)
        case .start:
          OnboardingScreen(state: state)
        case .loaded:
          loadedScreen
        }
      }
      .disabled(state.exporter.isExporting)
      .safeAreaInset(edge: .top, spacing: 0) { LoadedSourceNotices(state: state) }
    }
    .frame(minWidth: MacWindowGeometry.minimumSize.width, minHeight: MacWindowGeometry.minimumSize.height)
    .exportStatusSheet(state: state)
  }

  private var loadedScreen: some View {
    MacLoadedWorkspace(
      state: state,
      playback: state.playback,
      playbackUI: state.playbackUI
    )
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("loaded-screen")
  }
}
#endif

#if os(iOS)
private struct IOSContentView: View {
  @ObservedObject var state: AppState
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  /// What the user last chose for this orientation; nil follows the orientation.
  @State private var fullScreenChoice: Bool?

  var body: some View {
    // The outer reader sits outside the navigation stack, so its size plus insets
    // is the whole window whether or not the navigation bar is showing. The
    // arrangement is decided from that, so hiding the bar cannot flip the choice.
    GeometryReader { window in
      NavigationStack {
        loadedContainer(
          decision: decision(in: window),
          keyboardOverlap: IOSWorkspaceSizing.keyboardOverlap(bottomInset: window.safeAreaInsets.bottom)
        )
      }
      .exportStatusSheet(state: state)
    }
  }

  private var pagePadding: CGFloat {
    horizontalSizeClass == .regular ? TescamTheme.Spacing.screen : TescamTheme.Spacing.screenCompact
  }

  /// Stacked or side column, by the fitted picture each leaves; see `IOSWorkspaceSizing`.
  private func decision(in window: GeometryProxy) -> IOSWorkspaceSizing.Decision {
    let insets = window.safeAreaInsets
    return IOSWorkspaceSizing.decide(
      window: CGSize(
        width: window.size.width + insets.leading + insets.trailing,
        height: window.size.height + insets.top + insets.bottom
      ),
      safeInsets: IOSWorkspaceSizing.Insets(
        top: insets.top, leading: insets.leading, bottom: insets.bottom, trailing: insets.trailing
      ),
      canvasAspect: state.gridCanvasAspect,
      pagePadding: pagePadding
    )
  }

  /// A phone held sideways shows the picture alone until the controls are asked for.
  private var prefersFullScreen: Bool { fullScreenChoice ?? (verticalSizeClass == .compact) }

  private func loadedContainer(decision: IOSWorkspaceSizing.Decision, keyboardOverlap: CGFloat) -> some View {
    GeometryReader { proxy in
      // `proxy` (no ignoresSafeArea) is already the usable size, below the
      // navigation bar and clear of the Dynamic Island. Hand it straight to the
      // workspace and let the scene background bleed behind via `.background()`'s
      // own ignoresSafeArea.
      let hidesNavigationBar = decision.arrangement.isSideColumn || prefersFullScreen
      Group {
        if state.isIndexing && state.clipSets.isEmpty {
          IndexingScreen(state: state, scan: state.scanStatus)
        } else if state.clipSets.isEmpty {
          OnboardingScreen(state: state)
        } else {
          IOSWorkspace(
            state: state,
            playback: state.playback,
            playbackUI: state.playbackUI,
            // The keyboard covers the controls; it does not shrink the picture.
            size: CGSize(width: proxy.size.width, height: proxy.size.height + keyboardOverlap),
            decision: decision,
            canvasAspect: state.previewCanvasAspect,
            horizontalSizeClass: horizontalSizeClass,
            prefersFullScreen: prefersFullScreen,
            fullScreenChoice: $fullScreenChoice
          )
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height)
      .disabled(state.exporter.isExporting)
      // The wide workspace and the full-screen picture take the whole height; the
      // portrait workspace and the empty states carry the system navigation bar.
      .toolbarVisibility(hidesNavigationBar && showsWorkspace ? .hidden : .automatic, for: .navigationBar)
    }
    .background(TescamSceneBackground())
    .navigationTitle("Tescam")
    .navigationSubtitle(navigationSubtitle)
    .navigationBarTitleDisplayMode(.inline)
  }

  private var showsWorkspace: Bool {
    !state.clipSets.isEmpty
  }

  private var navigationSubtitle: String {
    guard showsWorkspace else { return "" }
    let cams = state.camerasDetected.count
    return "\(cams) camera\(cams == 1 ? "" : "s") · \(formatHMS(state.totalDuration))"
  }
}

/// The single adaptive iOS/iPadOS workspace over the shared core. In the stacked
/// arrangement the player and transport stay on top and the controls scroll in a
/// grouped form below, with the export button in a bottom bar above the home
/// indicator. In the side arrangement a filling player stands on the left and the
/// same form is the control column on the right. Either way the picture can take
/// the whole screen. Safe areas are handled by the parent and the system
/// containers: no manual inset math lives here.
private struct IOSWorkspace: View {
  @ObservedObject var state: AppState
  @ObservedObject var playback: MultiCamPlaybackController
  @ObservedObject var playbackUI: PlaybackUIState
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  let size: CGSize
  let decision: IOSWorkspaceSizing.Decision
  let canvasAspect: CGFloat
  let horizontalSizeClass: UserInterfaceSizeClass?
  let prefersFullScreen: Bool
  @Binding var fullScreenChoice: Bool?
  @State private var showsFullScreenControls = true
  @State private var isScrubbing = false
  @State private var trimStartInput = ""
  @State private var trimEndInput = ""
  @FocusState private var focusedTrimField: TrimField?
  @State private var lastFocusedTrimField: TrimField?
  @AccessibilityFocusState private var exportActionFocused: Bool

  private var isWide: Bool { decision.arrangement.isSideColumn }

  /// Never over a time that is being typed.
  private var isFullScreen: Bool { prefersFullScreen && focusedTrimField == nil }

  /// A keyboard leaves room for little more than the field on a phone held
  /// sideways, and the stacked picture never fits above it.
  private var pinnedControlsStepAside: Bool {
    focusedTrimField != nil && (!isWide || verticalSizeClass == .compact)
  }

  var body: some View {
    Group {
      workspace
        .accessibilityHidden(isFullScreen)
        .overlay {
          if isFullScreen { fullScreenPlayer }
        }
    }
    .accessibilityIdentifier("loaded-screen")
    // The navigation bar carries the source menu and the events button; the wide
    // arrangement hides the bar and shows the same two controls above the transport.
    .toolbar {
      if !isWide {
        ToolbarItem(placement: .topBarLeading) { SourceMenuButton(state: state) }
        ToolbarItem(placement: .topBarTrailing) { eventsButton }
      }
      ToolbarItemGroup(placement: .keyboard) {
        Spacer()
        Button("Done") { focusedTrimField = nil }
          .accessibilityIdentifier("finish-time-entry")
      }
    }
    .sheet(isPresented: $state.isEventBrowserPresented) {
      EventBrowserSheet(state: state)
    }
    .onAppear(perform: syncTrimInputs)
    .onChange(of: state.exporter.isStatusPresented) { oldValue, newValue in
      if oldValue && !newValue { exportActionFocused = true }
    }
    .onChange(of: state.trimStartSeconds) {
      guard focusedTrimField != .start else { return }
      trimStartInput = formatPreciseHMS(state.trimStartSeconds)
    }
    .onChange(of: state.trimEndSeconds) {
      guard focusedTrimField != .end else { return }
      trimEndInput = formatPreciseHMS(state.trimEndSeconds)
    }
    .onChange(of: focusedTrimField) {
      let newValue = focusedTrimField
      if lastFocusedTrimField == .start, newValue != .start { commitTrimStartInput() }
      if lastFocusedTrimField == .end, newValue != .end { commitTrimEndInput() }
      lastFocusedTrimField = newValue
    }
    // Each orientation starts with its own view; a time being typed stays on screen.
    .onChange(of: verticalSizeClass) { fullScreenChoice = focusedTrimField == nil ? nil : false }
    .onChange(of: isFullScreen) { showsFullScreenControls = true }
  }

  // MARK: Layout

  /// One tree for both arrangements, so the form keeps its place, and a field its
  /// focus, when the window changes shape.
  private var workspace: some View {
    HStack(alignment: .top, spacing: 0) {
      if showsEventSidebar {
        EventBrowserSidebar(state: state)
          .frame(width: IOSWorkspaceSizing.eventSidebarWidth)
        Divider()
      }

      if isWide { sidePlayer }

      // The transport, and in the stacked arrangement the player above it, stay in a
      // top bar and the export button in a bottom bar; the form scrolls between them.
      controlsForm
        .safeAreaBar(edge: .top, spacing: 0) { pinnedTopControls }
        .safeAreaBar(edge: .bottom) {
          if !pinnedControlsStepAside { exportButton }
        }
        .frame(width: isWide ? controlColumnWidth : nil)
        .frame(maxHeight: .infinity, alignment: .top)
    }
  }

  @ViewBuilder
  private var pinnedTopControls: some View {
    if isWide {
      if !pinnedControlsStepAside {
        VStack(spacing: 0) {
          sourceBar
          transportSection
            .padding(.horizontal, TescamTheme.Spacing.m)
        }
      }
    } else {
      VStack(spacing: 0) {
        if !pinnedControlsStepAside {
          workspacePlayer(fixedHeight: stackedCanvas.height)
            .frame(width: stackedCanvas.width)
            .padding(.top, IOSWorkspaceSizing.pictureInset)
        }

        transportSection
      }
      .padding(.horizontal, pagePadding)
    }
  }

  /// The player alone fills the whole column, for the biggest possible cameras.
  /// Sized to the picture's own shape and centred, so a tall column does not
  /// letterbox the footage inside the card.
  private var sidePlayer: some View {
    workspacePlayer(fixedHeight: nil)
      .aspectRatio(canvasAspect, contentMode: .fit)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .padding(.leading, pagePadding)
      .padding(.vertical, IOSWorkspaceSizing.pictureInset)
  }

  /// The player inside the workspace. It keeps its place but draws nothing while
  /// the full-screen one shows, so the footage is decoded once.
  @ViewBuilder
  private func workspacePlayer(fixedHeight: CGFloat?) -> some View {
    if isFullScreen {
      Color.clear.frame(height: fixedHeight)
    } else {
      PreviewPanelCard(
        state: state,
        playbackUI: playbackUI,
        maxAvailableHeight: fixedHeight ?? 0,
        fixedHeight: fixedHeight,
        fillsContainer: fixedHeight == nil,
        showsCaptions: !playback.isPlaying
      )
    }
  }

  private var showsEventSidebar: Bool {
    decision.fitsEventSidebar && state.isEventBrowserVisible
  }

  // MARK: Full screen

  /// The picture over everything else, with the controls a tap shows and hides.
  private var fullScreenPlayer: some View {
    ZStack {
      Color.black
        .ignoresSafeArea()
        .onTapGesture(perform: toggleFullScreenControls)
        .accessibilityHidden(true)

      // Clear of the sensor housing at the sides: it would cover part of a camera.
      PreviewPanelCard(
        state: state,
        playbackUI: playbackUI,
        maxAvailableHeight: 0,
        fillsContainer: true,
        showsCaptions: !playback.isPlaying || showsFullScreenControls,
        onPictureTap: toggleFullScreenControls
      )
      .aspectRatio(canvasAspect, contentMode: .fit)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .ignoresSafeArea(edges: .vertical)

      if showsFullScreenControls || voiceOverEnabled {
        VStack(spacing: 0) {
          HStack {
            leaveFullScreenButton
            Spacer(minLength: TescamTheme.Spacing.s)
            if state.inspectedCamera != nil {
              SavePictureButton(state: state, playbackUI: playbackUI)
                .labelStyle(.iconOnly)
            }
            fullScreenCameraMenu
          }
          LoadedSourceNotices(state: state)
          Spacer(minLength: 0)
          fullScreenPlaybackBar
        }
        .padding(TescamTheme.Spacing.s)
        .transition(.opacity)
      }
    }
    // Always light controls on the black surround, whatever the system appearance.
    .environment(\.colorScheme, .dark)
    .statusBarHidden()
    .persistentSystemOverlays(showsFullScreenControls ? .automatic : .hidden)
    .task(id: [playback.isPlaying, showsFullScreenControls, isScrubbing]) {
      guard playback.isPlaying, showsFullScreenControls, !isScrubbing else { return }
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled else { return }
      withAnimation { showsFullScreenControls = false }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("full-screen-player")
  }

  private func toggleFullScreenControls() {
    withAnimation { showsFullScreenControls.toggle() }
  }

  private var leaveFullScreenButton: some View {
    Button {
      fullScreenChoice = false
    } label: {
      // Sideways on a phone there is nothing to go back to: this opens the controls.
      if verticalSizeClass == .compact {
        Label("Controls", systemImage: "slider.horizontal.3")
      } else {
        Label("Done", systemImage: "xmark")
      }
    }
    .overFootage()
    .controlSize(.large)
    .keyboardShortcut(.cancelAction)
    .accessibilityHint("Shows the timeline, range and export controls.")
    .accessibilityIdentifier("leave-full-screen")
  }

  private var fullScreenCameraMenu: some View {
    Menu {
      Picker("Camera", selection: inspectedCameraBinding) {
        Text("All cameras").tag(Camera?.none)
        ForEach(state.gridPreviewCameras, id: \.self) { camera in
          Text(camera.displayName).tag(Camera?.some(camera))
        }
      }
    } label: {
      Label(state.inspectedCamera?.displayName ?? "All cameras", systemImage: "square.grid.2x2")
    }
    .menuStyle(.button)
    .overFootage()
    .controlSize(.large)
    .accessibilityIdentifier("full-screen-camera")
  }

  private var fullScreenPlaybackBar: some View {
    VStack(spacing: TescamTheme.Spacing.xs) {
      RecordingClockLabel(state: state, playbackUI: playbackUI)
      HStack(spacing: TescamTheme.Spacing.s) {
        Text(formatHMS(playbackUI.currentSeconds))
        Slider(value: positionBinding, in: 0...max(state.totalDuration, 1)) { editing in
          isScrubbing = editing
          if editing { state.beginSeek() } else { state.endSeek() }
        }
        .accessibilityLabel("Position")
        .accessibilityValue(formatHMS(playbackUI.currentSeconds))
        .accessibilityIdentifier("full-screen-position")
        Text(formatHMS(state.totalDuration))
          .foregroundStyle(.secondary)
      }
      .font(.caption.monospacedDigit())
      transportRow
    }
    .padding(.horizontal, TescamTheme.Spacing.m)
    .padding(.top, TescamTheme.Spacing.s)
    .background(TescamTheme.Colors.captionBacking, in: .rect(cornerRadius: TescamTheme.Metrics.cardCorner))
    .frame(maxWidth: TescamTheme.Layout.contentMaxWidth)
  }

  private var inspectedCameraBinding: Binding<Camera?> {
    Binding(
      get: { state.inspectedCamera },
      set: { camera in
        if let camera { state.inspectCamera(camera) } else { state.showAllCameras() }
      }
    )
  }

  /// Follows a finger on the slider; a single step (VoiceOver) is a whole seek.
  private var positionBinding: Binding<Double> {
    Binding(
      get: { playbackUI.currentSeconds },
      set: { seconds in
        if !isScrubbing { state.beginSeek() }
        playbackUI.currentSeconds = seconds
        state.liveSeek(to: seconds)
        if !isScrubbing { state.endSeek() }
      }
    )
  }

  // MARK: Events and source

  /// Opens the event sheet, or shows and hides the sidebar where there is one.
  private var eventsButton: some View {
    Button {
      if decision.fitsEventSidebar {
        state.isEventBrowserVisible.toggle()
      } else {
        state.isEventBrowserPresented = true
      }
    } label: {
      Label("Events", systemImage: decision.fitsEventSidebar ? "sidebar.left" : "list.bullet")
    }
    .accessibilityIdentifier("toggle-event-browser")
  }

  private var sourceBar: some View {
    HStack {
      SourceMenuButton(state: state)
      Spacer(minLength: TescamTheme.Spacing.s)
      eventsButton
    }
    .labelStyle(.titleAndIcon)
    .padding(.horizontal, TescamTheme.Spacing.m)
    .padding(.top, TescamTheme.Spacing.s)
  }

  // MARK: Controls

  private var controlsForm: some View {
    ScrollViewReader { proxy in
      Form {
        noticeSection
        scrubberSection
        rangeSection
        cameraSection
        exportSection
      }
      .scrollContentBackground(.hidden)
      // The top bar holds the pinned player and transport, so content scrolling
      // under it takes the hard edge that HIG gives pinned content.
      .scrollEdgeEffectStyle(.hard, for: .top)
      .scrollDismissesKeyboard(.interactively)
      // The plan beside Export follows every setting that changes the movie.
      .task(id: state.exportPlanKey) { await state.refreshExportPlanAfterSettling() }
      // Once the keyboard is up, the row being typed in is the one on screen.
      .task(id: focusedTrimField) {
        guard let field = focusedTrimField else { return }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        withAnimation { proxy.scrollTo(field, anchor: .center) }
      }
      .onAppear {
        #if DEBUG
        guard let scene = ProcessInfo.processInfo.environment["TESCAM_SCREENSHOT_SCENE"] else { return }
        let name = scene.replacingOccurrences(of: #"^\d{2}-"#, with: "", options: .regularExpression)
        let anchor = name == "cameras" ? "export" : name
        DispatchQueue.main.async {
          var transaction = Transaction()
          transaction.disablesAnimations = true
          withTransaction(transaction) {
            // Slightly below the top, so a section header clears the bar's edge effect.
            proxy.scrollTo("screenshot-\(anchor)", anchor: UnitPoint(x: 0.5, y: 0.06))
          }
        }
        #endif
      }
    }
  }

  private var exportButton: some View {
    VStack(spacing: 0) {
      Button {
        state.exportRange()
      } label: {
        Label(exportButtonTitle, systemImage: "square.and.arrow.up")
      }
      .buttonStyle(.glassProminent)
      .controlSize(.large)
      .buttonSizing(.flexible)
      .disabled(!state.canExport || state.exportPlanBlocker != nil)
      .help(state.exportPlanBlocker ?? state.exportAvailability.unavailableReason ?? "")
      .accessibilityIdentifier("export-video")
      .accessibilityFocused($exportActionFocused)

      if state.isDemo {
        // Touch screens have no pointer help: say why Demo cannot be exported.
        Text(state.exportAvailability.unavailableReason ?? "")
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .frame(minHeight: TescamTheme.Metrics.touchTarget)
      } else {
        ExportPlanCaption(state: state)
      }
    }
    .frame(maxWidth: isWide ? .infinity : contentColumnWidth)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, isWide ? TescamTheme.Spacing.m : pagePadding)
    .padding(.top, TescamTheme.Spacing.s)
  }

  // MARK: Sections

  /// Restore and scan notices scroll with the controls, so they never take room
  /// from the picture, the transport or Export.
  @ViewBuilder
  private var noticeSection: some View {
    if state.restorationReport != nil || state.isIndexing {
      Section {
        LoadedSourceNotices(state: state)
          .listRowInsets(EdgeInsets())
          .listRowBackground(Color.clear)
      }
    }
  }

  private var transportSection: some View {
    VStack(spacing: 0) {
      // Recording time sits beside the picture, not on it.
      RecordingClockLabel(state: state, playbackUI: playbackUI)
        .frame(height: IOSWorkspaceSizing.captionHeight)
      transportRow
    }
  }

  private var transportRow: some View {
    HStack(spacing: 0) {
      // Both side slots are equally wide, so the transport cluster is centred.
      Group {
        if isFullScreen {
          Color.clear.frame(height: 1)
        } else {
          transportButton("arrow.up.left.and.arrow.down.right", label: "Full Screen", id: "enter-full-screen") {
            fullScreenChoice = true
          }
        }
      }
      .frame(width: 64)
      Spacer(minLength: 0)
      HStack(spacing: isWide ? TescamTheme.Spacing.m : TescamTheme.Spacing.l) {
        transportButton("gobackward.5", label: "Back 5 seconds", id: "step-back-5") { state.stepPlayback(by: -5) }
        transportButton(
          playback.isPlaying ? "pause.fill" : "play.fill",
          label: playback.isPlaying ? "Pause" : "Play",
          id: "toggle-playback",
          prominent: true
        ) { state.togglePlay() }
        transportButton("goforward.5", label: "Forward 5 seconds", id: "step-forward-5") { state.stepPlayback(by: 5) }
      }
      Spacer(minLength: 0)
      rateButton
        .frame(width: 64)
    }
    .padding(.vertical, TescamTheme.Spacing.s)
  }

  private var scrubberSection: some View {
    Section("Timeline") {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
        timelineTimes

        TimelineSelectionTrack(
          currentSeconds: playbackSecondsBinding,
          selectedStartSeconds: $state.trimStartSeconds,
          selectedEndSeconds: $state.trimEndSeconds,
          jumps: state.clockCoverage.jumps,
          totalDuration: max(state.totalDuration, 1),
          onSeekStart: { state.beginSeek() },
          onSeekChange: { state.liveSeek(to: $0) },
          onSeekEnd: { state.endSeek() },
          onDragStart: { state.beginTrimDrag() },
          onDragChange: { start, end in state.updateTrimRange(startSeconds: start, endSeconds: end) },
          onDragEnd: { start, end in state.endTrimDrag(startSeconds: start, endSeconds: end) },
          onAdjustRange: { start, end in state.updateTrimRange(startSeconds: start, endSeconds: end) }
        )
        .frame(height: 44)
      }
    }
  }

  @ViewBuilder
  private var timelineTimes: some View {
    if dynamicTypeSize.isAccessibilitySize {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
        timelineTime("Playhead", seconds: playbackUI.currentSeconds)
        timelineTime("Duration", seconds: state.totalDuration)
      }
    } else {
      HStack {
        Text(formatHMS(playbackUI.currentSeconds))
          .font(.title3.monospacedDigit().weight(.semibold))
          .lineLimit(1)
          .minimumScaleFactor(0.8)
        Spacer()
        Text(formatHMS(state.totalDuration))
          .font(.body.monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .minimumScaleFactor(0.8)
      }
    }
  }

  private func timelineTime(_ title: String, seconds: Double) -> some View {
    LabeledContent(title) {
      Text(formatHMS(seconds))
        .font(.body.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
  }

  private var rangeSection: some View {
    Section {
      HStack(spacing: TescamTheme.Spacing.s) {
        rangeButton("All", id: "range-whole-timeline") { state.setFullRange() }
        rangeButton("1m", id: "range-current-minute") { state.setCurrentMinuteRange() }
        rangeButton("5m", id: "range-last-5m") { state.setRecentRange(minutes: 5) }
        rangeButton("15m", id: "range-last-15m") { state.setRecentRange(minutes: 15) }
      }
      SelectEventButton(state: state)
      trimRow("In", text: $trimStartInput, field: .start)
      trimRow("Out", text: $trimEndInput, field: .end)
    } header: {
      Text("Export range")
    } footer: {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        Text("Selected \(formatHMS(state.selectedTrimDuration)) · \(state.selectionSummary.selectedSpanCount) \(state.selectionSummary.selectedSpanCount == 1 ? "span" : "spans")")
          .monospacedDigit()
        Text(state.selectionClockLine)
          .font(.caption.monospacedDigit())
          .accessibilityIdentifier("selection-clock")
        Text(state.clockCoverageLine)
          .font(.caption.monospacedDigit())
          .accessibilityIdentifier("timeline-clock-coverage")
        CoverageWarningLabel(report: state.coverageReport)
        if let message = state.trimEditMessage {
          Label(message, systemImage: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .foregroundStyle(TescamTheme.Colors.warning)
            .accessibilityIdentifier("trim-edit-message")
        }
      }
    }
  }

  private func trimRow(_ title: String, text: Binding<String>, field: TrimField) -> some View {
    let layout = dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: TescamTheme.Spacing.s))
      : AnyLayout(HStackLayout(spacing: TescamTheme.Spacing.s))
    return layout {
      trimField(title, text: text, field: field)
      Button("At playhead") {
        if field == .start { state.setTrimStartAtPlayhead() } else { state.setTrimEndAtPlayhead() }
      }
      .buttonStyle(.bordered)
      .disabled(state.clipSets.isEmpty)
      .accessibilityLabel(field == .start ? "Set export start to playhead" : "Set export end to playhead")
      .accessibilityIdentifier(field == .start ? "set-trim-start-at-playhead" : "set-trim-end-at-playhead")
    }
    .id(field)
  }

  private var cameraSection: some View {
    Section("Cameras") {
      MacCameraToggleGrid(state: state)
        // The cameras and export scenes start on the camera row, so both sections show in full.
        .id("screenshot-export")
    }
  }

  private var exportSection: some View {
    Section {
      Picker("Codec", selection: exportPresetBinding) {
        Text("H.265").tag(ExportPreset.maxQualityHEVC)
        Text("H.264").tag(ExportPreset.maxQualityH264)
      }
      .accessibilityLabel("Export codec")
      .accessibilityIdentifier("export-codec-picker")

      Toggle("Engrave telemetry", isOn: $state.exportOverlayOptions.telemetryHUD)
        .accessibilityIdentifier("engrave-telemetry-toggle")
        .accessibilityHint("Burns the telemetry HUD into the exported video.")

      if state.effectiveExportOverlayOptions.telemetryHUD, let plan = state.currentExportPlan {
        LabeledContent("Placement") {
          TelemetryPlacementDiagram(canvas: plan.canvas, mode: state.exportOverlayOptions.telemetryHUDMode, height: 40)
        }
        .accessibilityIdentifier("telemetry-placement")
      }
      if state.effectiveExportOverlayOptions.telemetryHUD {
        TelemetryPanelPickers(options: $state.exportOverlayOptions)
      }

      Toggle("Evidence files", isOn: $state.evidenceFilesEnabled)
        .accessibilityIdentifier("evidence-files-toggle")
        .accessibilityHint("Also saves a manifest with SHA-256 hashes next to the video.")

      if state.evidenceFilesEnabled {
        VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
          Toggle("Include route and driving data", isOn: $state.evidenceTelemetryEnabled)
            .accessibilityIdentifier("evidence-telemetry-toggle")
          Text("Adds a telemetry CSV and a GPX track: where the car was, its speed, pedals and steering. \(state.evidenceTimeZoneNote)")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      // A finished movie waits in temporary storage until it is saved or shared;
      // closing its sheet must not lose it.
      if !state.exporter.isExporting {
        ForEach(state.openableExports) { ExportResultRow(state: state, job: $0) }
      }

      OriginalClipsControl(state: state)
    } header: {
      Text("Export")
    } footer: {
      Text(state.exportModeCaption)
        .monospaced()
    }
  }

  // MARK: Reusable controls

  @ViewBuilder
  private func transportButton(_ system: String, label: String, id: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
    // System sizes only: Play one step up from the skip buttons, and one step down
    // in the narrow control column of the wide layout.
    let button = Button(action: action) {
      Label(label, systemImage: system)
        .labelStyle(.iconOnly)
        .font(prominent ? .title2 : .title3)
    }
    .buttonBorderShape(.circle)
    .controlSize(isWide ? (prominent ? .large : .regular) : (prominent ? .extraLarge : .large))
    .disabled(state.clipSets.isEmpty)
    .accessibilityLabel(label)
    .accessibilityIdentifier(id)

    if prominent {
      button.buttonStyle(.borderedProminent)
    } else {
      button.buttonStyle(.bordered)
    }
  }

  private var rateButton: some View {
    Button {
      state.cyclePlaybackRate()
    } label: {
      Text(rateText)
        .monospacedDigit()
    }
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
    .disabled(state.clipSets.isEmpty)
    .accessibilityLabel("Playback speed")
    .accessibilityValue(rateText)
  }

  private func rangeButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action)
      .buttonStyle(.bordered)
      .buttonSizing(.flexible)
      .disabled(state.clipSets.isEmpty)
      .accessibilityLabel(title)
      .accessibilityIdentifier(id)
  }

  private func trimField(_ title: String, text: Binding<String>, field: TrimField) -> some View {
    LabeledContent(title) {
      TextField(title, text: text)
        .keyboardType(.numbersAndPunctuation)
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
        .focused($focusedTrimField, equals: field)
        .accessibilityLabel(field == .start ? "Export start" : "Export end")
        .accessibilityHint("Enter hours, minutes and seconds.")
        .accessibilityIdentifier(field == .start ? "trim-start-input" : "trim-end-input")
        .onSubmit {
          if field == .start { commitTrimStartInput() } else { commitTrimEndInput() }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.72)
    }
  }

  // MARK: Derived values

  private var isPad: Bool { horizontalSizeClass == .regular }

  private var pagePadding: CGFloat {
    isPad ? TescamTheme.Spacing.screen : TescamTheme.Spacing.screenCompact
  }

  private var contentColumnWidth: CGFloat {
    isPad ? TescamTheme.Layout.contentMaxWidth : .infinity
  }

  /// Width of the control column in the wide (landscape / iPad) layout. The player
  /// takes all the rest, so keep this as narrow as the controls allow.
  private var controlColumnWidth: CGFloat {
    if case .sideColumn(let width) = decision.arrangement { return width }
    return IOSWorkspaceSizing.controlColumnWidth(usableWidth: size.width)
  }

  /// The stacked picture: the camera plan's canvas fitted into what the window
  /// leaves after transport, a first stretch of form and the Export bar.
  private var stackedCanvas: CGSize {
    IOSWorkspaceSizing.stackedCanvas(aspect: canvasAspect, usable: size, pagePadding: pagePadding)
  }

  private var rateText: String {
    let rate = state.playbackRate
    let value = (rate == rate.rounded()) ? String(Int(rate)) : String(format: "%g", rate)
    return value + "×"
  }

  private var exportButtonTitle: String {
    state.exporter.isExporting ? "Exporting…" : "Export video"
  }

  private var exportPresetBinding: Binding<ExportPreset> {
    Binding(
      get: { state.exportPreset == .maxQualityH264 ? .maxQualityH264 : .maxQualityHEVC },
      set: { state.setExportPreset($0) }
    )
  }

  private var playbackSecondsBinding: Binding<Double> {
    Binding(
      get: { playbackUI.currentSeconds },
      set: { playbackUI.currentSeconds = $0 }
    )
  }

  private func syncTrimInputs() {
    trimStartInput = formatPreciseHMS(state.trimStartSeconds)
    trimEndInput = formatPreciseHMS(state.trimEndSeconds)
  }

  // Leaving a field untouched must not re-parse its display text: that would
  // quietly replace an exact range with its rounded form.
  private func commitTrimStartInput() {
    if trimStartInput != formatPreciseHMS(state.trimStartSeconds) {
      _ = state.applyTrimStartInput(trimStartInput)
    }
    trimStartInput = formatPreciseHMS(state.trimStartSeconds)
  }

  private func commitTrimEndInput() {
    if trimEndInput != formatPreciseHMS(state.trimEndSeconds) {
      _ = state.applyTrimEndInput(trimEndInput)
    }
    trimEndInput = formatPreciseHMS(state.trimEndSeconds)
  }

  private enum TrimField: Hashable {
    case start
    case end
  }
}

#endif

private struct DemoVideoWallPlaceholder: View {
  let cameras: [Camera]
  let layoutRequest: CameraLayoutRequest
  let naturalSizes: [Camera: CGSize]

  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      let gap = TescamTheme.Spacing.xs
      let columns = displayCameras.count > 4 ? 3 : 2
      let rows = max(1, Int(ceil(Double(max(displayCameras.count, 1)) / Double(columns))))
      let cellWidth = (size.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
      let cellHeight = (size.height - CGFloat(rows - 1) * gap) / CGFloat(rows)

      ZStack {
        Rectangle().fill(Color.black.opacity(0.94))

        VStack(spacing: gap) {
          ForEach(0..<rows, id: \.self) { row in
            HStack(spacing: gap) {
              ForEach(0..<columns, id: \.self) { column in
                let index = row * columns + column
                if displayCameras.indices.contains(index) {
                  let camera = displayCameras[index]
                  DemoVideoWallTile(camera: camera)
                    .aspectRatio(normalizedAspectRatio(for: camera), contentMode: .fill)
                    .frame(width: cellWidth, height: cellHeight)
                    .clipped()
                } else {
                  Color.clear
                    .frame(width: cellWidth, height: cellHeight)
                }
              }
            }
          }
        }
      }
      .frame(width: size.width, height: size.height)
      .clipped()
    }
  }

  private var displayCameras: [Camera] {
    cameras.isEmpty ? Camera.hw3ClassicOrder : cameras
  }

  private var effectiveNaturalSizes: [Camera: CGSize] {
    var sizes = naturalSizes
    for camera in displayCameras where sizes[camera] == nil {
      sizes[camera] = defaultSize(for: camera)
    }
    return sizes
  }

  private func normalizedAspectRatio(for camera: Camera) -> CGFloat {
    let size = effectiveNaturalSizes[camera] ?? defaultSize(for: camera)
    let raw = size.height > 0 ? size.width / size.height : 16.0 / 9.0
    return raw > 1.45 ? 16.0 / 9.0 : 4.0 / 3.0
  }

  private func defaultSize(for _: Camera) -> CGSize {
    if usesHW4Layout {
      return CGSize(width: 1920, height: 1080)
    }
    return CGSize(width: 1280, height: 960)
  }

  private var usesHW4Layout: Bool {
    layoutRequest == .sixcam || !Set(displayCameras).isDisjoint(with: Set([.left, .right, .left_pillar, .right_pillar]))
  }
}

private struct DemoVideoWallTile: View {
  let camera: Camera

  var body: some View {
    ZStack {
      Rectangle()
        .fill(TescamTheme.Colors.surfaceElevated)

      VStack(alignment: .leading) {
        Spacer()

        HStack(spacing: TescamTheme.Spacing.xs) {
          ForEach(0..<18, id: \.self) { index in
            Rectangle()
              .fill(index % 5 == 0 ? TescamTheme.Colors.accent.opacity(0.34) : TescamTheme.Colors.stroke)
              .frame(width: 2, height: CGFloat(10 + (index % 4) * 6))
          }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .opacity(0.42)

        Spacer()
      }
      .padding(TescamTheme.Spacing.m)
    }
  }
}

#if os(macOS)
struct MacTimelineWorkspace: View {
  @ObservedObject var state: AppState
  @ObservedObject var playback: MultiCamPlaybackController
  @ObservedObject var playbackUI: PlaybackUIState
  let loadedContentMaxWidth: CGFloat

  var body: some View {
    // One layout sizes the picture from the camera plan's shape and the dock it
    // measures; nothing reserves height for the dock in advance.
    MacPlayerDockLayout(
      aspect: state.previewCanvasAspect,
      maxContentWidth: loadedContentMaxWidth,
      spacing: TescamTheme.Spacing.s
    ) {
      PreviewPanelCard(
        state: state,
        playbackUI: playbackUI,
        maxAvailableHeight: 0,
        fillsContainer: true
      )

      TimelineExportCard(
        state: state,
        playback: playback,
        playbackUI: playbackUI
      )
    }
    .padding(TescamTheme.Spacing.m)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
#endif

private struct OnboardingScreen: View {
  @ObservedObject var state: AppState

  var body: some View {
    VStack(spacing: 0) {
      if let report = state.restorationReport {
        RestorationBanner(state: state, report: report)
      }
      ContentUnavailableView {
        Label("Open dashcam recordings", systemImage: "externaldrive")
      } description: {
        #if os(iOS)
        Text("Plug the drive from your car into this device, then choose it in Files. You can also choose a copy of its folder. Tescam reads the RecentClips, SavedClips and SentryClips folders and keeps true clock time.")
        #else
        Text("Choose the folder from your dashcam drive, or drop it on this window. Tescam reads dashcam folders (RecentClips, SavedClips and SentryClips), a whole drive, or a copy on this device, and keeps true clock time.")
        #endif
      } actions: {
        Button("Open Dashcam Recordings…") { state.chooseFolder() }
          .buttonStyle(.borderedProminent)
          .disabled(state.exporter.isExporting)
          .accessibilityIdentifier("choose-folder")

        Button("Try the Demo") { state.loadDemoTimeline() }
          .buttonStyle(.bordered)
          .disabled(state.exporter.isExporting)
          .help("Sample footage to look around with. Demo is not a recording and cannot be exported.")
          .accessibilityIdentifier("load-demo")
      }
      .controlSize(.large)

      HStack(spacing: TescamTheme.Spacing.xl) {
        AppHelpLinks(state: state, minHeight: TescamTheme.Metrics.touchTarget)
      }
      .labelStyle(.titleOnly)
      .font(.callout)
      .padding(.bottom, TescamTheme.Spacing.s)
    }
    .accessibilityIdentifier("onboarding-screen")
  }
}

private struct IndexingScreen: View {
  let state: AppState
  @ObservedObject var scan: ScanStatus

  var body: some View {
    ContentUnavailableView {
      Label {
        Text(scan.progress?.title ?? ScanProgress.starting.title)
      } icon: {
        ProgressView()
          .controlSize(.large)
          .accessibilityLabel("Scanning recordings")
      }
    } description: {
      ScanProgressContent(progress: scan.progress)
    } actions: {
      Button("Cancel", role: .cancel) { state.cancelScan() }
        .buttonStyle(.bordered)
        .accessibilityLabel("Cancel Scan")
        .accessibilityIdentifier("cancel-scan")
    }
    .accessibilityIdentifier("indexing-screen")
  }
}

private struct PreviewPanelCard: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState
  let maxAvailableHeight: CGFloat
  /// When set, the card uses exactly this height (portrait, aspect-driven) instead
  /// of the landscape "fill the remaining space" math — avoids letterbox gaps.
  var fixedHeight: CGFloat? = nil
  /// When true, the card fills its container (used by the wide layout's player
  /// column); the video letterboxes inside. Overrides `fixedHeight`/`maxAvailableHeight`.
  var fillsContainer: Bool = false
  /// The camera names step back from moving footage; the caller says when.
  var showsCaptions = true
  /// Takes the tap on the picture instead of opening or closing a camera.
  var onPictureTap: (() -> Void)?
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { proxy in
      let height = fillsContainer ? proxy.size.height : (fixedHeight ?? previewHeight(for: proxy.size.width))

      ZStack(alignment: .topLeading) {
        RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous)
          .fill(TescamTheme.Colors.footage)
          .overlay(
            Group {
              if state.isDemo {
                if let camera = state.inspectedCamera {
                  DemoVideoWallTile(camera: camera)
                } else {
                  DemoVideoWallPlaceholder(
                    cameras: state.gridPreviewCameras,
                    layoutRequest: state.layoutRequest,
                    naturalSizes: state.currentPreviewNaturalSizes
                  )
                }
              } else {
                MetalPlayerView(
                  playback: state.playback,
                  cameraOrder: state.gridPreviewCameras,
                  layoutRequest: state.layoutRequest,
                  previewLayoutMode: state.inspectedCamera == nil ? .grid : .focus,
                  focusedCamera: state.inspectedCamera,
                  naturalSizes: state.currentPreviewNaturalSizes,
                  suspendForExport: state.exporter.isExporting
                )
              }
            }
            .growing(from: zoomOrigin, whenChanged: state.inspectedCamera)
            .clipShape(RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous))
          )

        cameraTileOverlay(size: CGSize(width: proxy.size.width, height: height))

        if state.isDemo {
          // "All cameras" has the trailing corner while one camera is open.
          DemoBadge()
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: state.inspectedCamera == nil ? .topTrailing : .topLeading)
        }
      }
      .frame(width: proxy.size.width, height: height)
      .clipShape(RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous)
          .stroke(TescamTheme.Colors.stroke, lineWidth: 0.5)
      )
    }
    .frame(maxWidth: .infinity, maxHeight: fillsContainer ? .infinity : nil)
    .frame(height: fillsContainer ? nil : (fixedHeight ?? maxAvailableHeight))
  }

  private var previewHeightFactor: CGFloat {
    switch state.camerasDetected.count {
    case 0...4:
      return 0.75
    case 5...6:
      return 0.66
    default:
      return 0.58
    }
  }

  /// Tap targets and camera names over the grid, placed from the same layout
  /// plan the renderer draws; or, with one camera expanded, its name and the
  /// way back. Viewing only: nothing here touches export inclusion, the clock or trim.
  @ViewBuilder
  private func cameraTileOverlay(size: CGSize) -> some View {
    let plan = state.cameraControlPlan
    if let camera = state.inspectedCamera {
      inspectedOverlay(camera: camera, plan: plan)
    } else {
      let layout = gridLayout
      ZStack(alignment: .topLeading) {
        ForEach(state.gridPreviewCameras, id: \.self) { camera in
          if let cell = CameraInspection.normalizedCell(for: camera, in: layout) {
            let isSmall = cell.width * size.width < Self.smallTileWidth
            ZStack(alignment: .bottomLeading) {
              Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .onTapGesture {
                  if let onPictureTap { onPictureTap() } else { state.inspectCamera(camera) }
                }
              Button {
                state.inspectCamera(camera)
              } label: {
                cameraChip(camera, plan: plan, systemImage: "arrow.up.left.and.arrow.down.right", isSmall: isSmall)
                  .opacity(captionsVisible ? 1 : 0)
                  .animation(.easeInOut(duration: 0.25), value: captionsVisible)
              }
              .buttonStyle(.plain)
              .padding(isSmall ? TescamTheme.Spacing.xs : TescamTheme.Spacing.s)
              .help("Expand \(camera.displayName)")
              .accessibilityLabel("Expand \(camera.displayName)")
              .accessibilityValue(
                [playbackUI.cameraStates[camera]?.label, isExcluded(camera, in: plan) ? "Not exported" : nil]
                  .compactMap { $0 }.joined(separator: ", ")
              )
              .accessibilityIdentifier("expand-camera-\(camera.rawValue)")
            }
            .frame(width: cell.width * size.width, height: cell.height * size.height)
            .offset(x: cell.minX * size.width, y: cell.minY * size.height)
          }
        }
      }
      .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
  }

  private func inspectedOverlay(camera: Camera, plan: CameraControlPlan) -> some View {
    // Read the clock so the header follows the camera ending mid-playback.
    _ = playbackUI.currentSeconds
    let snapshot = state.playback.snapshot()
    // Demo has no files behind it, which says nothing about its cameras.
    let previewState = state.isDemo ? .live : playbackUI.cameraStates[camera] ?? CameraPreviewState.resolve(
      hasFile: snapshot.files[camera] != nil,
      isUnreadable: snapshot.unreadableCameras.contains(camera),
      seconds: snapshot.itemSeconds,
      duration: snapshot.cameraDurations[camera]
    )
    return ZStack {
      // The tap that opened the camera also closes it.
      Color.clear
        .contentShape(Rectangle())
        .onTapGesture {
          if let onPictureTap { onPictureTap() } else { state.showAllCameras() }
        }
        .accessibilityHidden(true)
      VStack {
        // Full screen has its own camera menu in this place.
        if onPictureTap == nil {
          HStack {
            Spacer(minLength: 0)
            Button {
              state.showAllCameras()
            } label: {
              Label("All cameras", systemImage: "square.grid.2x2")
            }
            .overFootage()
            #if os(iOS)
            .controlSize(.large)
            #endif
            .keyboardShortcut(.cancelAction)
            .help("Show every camera again (Esc)")
            .accessibilityIdentifier("all-cameras")
          }
        }
        Spacer(minLength: 0)
        HStack {
          cameraChip(
            camera,
            plan: plan,
            systemImage: "viewfinder",
            state: previewState
          )
          // A reason for a black picture stays on it.
          .opacity(captionsVisible || previewState != .live ? 1 : 0)
          .animation(.easeInOut(duration: 0.25), value: captionsVisible)
          Spacer(minLength: 0)
          // Full screen has it beside its camera menu.
          if onPictureTap == nil { SavePictureButton(state: state, playbackUI: playbackUI) }
        }
      }
      .padding(TescamTheme.Spacing.l)
    }
  }

  /// Below this width a full caption would hide much of the tile.
  private static let smallTileWidth: CGFloat = 200

  private var captionsVisible: Bool { showsCaptions || voiceOverEnabled }

  private var gridLayout: CameraLayoutPlan {
    let cameras = Set(state.gridPreviewCameras)
    return CameraLayoutPlan.build(
      requestedProfile: state.layoutRequest,
      detectedCameras: cameras,
      enabledCameras: cameras,
      naturalSizes: state.currentPreviewNaturalSizes
    )
  }

  /// Where an opened camera starts: at the size and place of its tile. Full size,
  /// so no movement, for the grid and with Reduce Motion.
  private var zoomOrigin: (scale: CGFloat, anchor: UnitPoint) {
    guard !reduceMotion, let camera = state.inspectedCamera,
          let cell = CameraInspection.normalizedCell(for: camera, in: gridLayout),
          cell.width > 0, cell.width < 1, cell.height < 1 else { return (1, .center) }
    return (cell.width, UnitPoint(x: cell.minX / (1 - cell.width), y: cell.minY / (1 - cell.height)))
  }

  private func isExcluded(_ camera: Camera, in plan: CameraControlPlan) -> Bool {
    plan.control(for: camera)?.status == .excludedFromExport
  }

  /// The camera's name on a dark backing. On a small tile only the name, with a
  /// crossed-out camera when it is left out of the export.
  private func cameraChip(
    _ camera: Camera,
    plan: CameraControlPlan,
    systemImage: String,
    isSmall: Bool = false,
    state previewState: CameraPreviewState = .live
  ) -> some View {
    let text = CameraInspection.headerText(camera: camera, state: previewState)
    let excluded = isExcluded(camera, in: plan)
    return Group {
      if isSmall {
        HStack(spacing: 3) {
          Text(text)
          if excluded { Image(systemName: "video.slash.fill") }
        }
      } else {
        Label(excluded ? text + " · Not exported" : text, systemImage: systemImage)
      }
    }
    .font((isSmall ? Font.caption2 : Font.caption).weight(.semibold))
    .lineLimit(1)
    .minimumScaleFactor(0.7)
    .foregroundStyle(.white)
    .padding(.horizontal, isSmall ? 6 : TescamTheme.Metrics.chipPaddingHorizontal)
    .padding(.vertical, isSmall ? 3 : TescamTheme.Metrics.chipPaddingVertical)
    .background(TescamTheme.Colors.captionBacking, in: .rect(cornerRadius: TescamTheme.Metrics.compactCorner))
  }

  private func previewHeight(for width: CGFloat) -> CGFloat {
    min(maxAvailableHeight, max(320, width * previewHeightFactor))
  }
}

/// Saves the picture of the opened camera at its full recorded size.
private struct SavePictureButton: View {
  @ObservedObject var state: AppState
  /// Ticks with playback, so the button follows a camera that ends.
  @ObservedObject var playbackUI: PlaybackUIState

  var body: some View {
    if !state.isDemo {
      Button {
        state.saveCameraPicture()
      } label: {
        Label("Save picture…", systemImage: "square.and.arrow.down")
      }
      .overFootage()
      #if os(iOS)
      .controlSize(.large)
      #endif
      .disabled(!state.canSaveCameraPicture)
      .help("Save this picture at full size, with the camera and the recorded time in its name")
      .accessibilityIdentifier("save-picture")
    }
  }
}

/// The recording time of the picture, in one line beside it (never over the
/// footage). Labelled so it is not mistaken for the playback position or the length
/// of the selection. Digits keep their width while the clock runs.
private struct RecordingClockLabel: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState

  var body: some View {
    let parts = RecordingClock.parts(overlayText: playbackUI.overlayText, privacyMode: state.privacyMode)
    HStack(spacing: TescamTheme.Spacing.xs) {
      Text("Recorded")
        .foregroundStyle(.secondary)
      Text(parts.date)
        .fontWeight(.semibold)
      Text(parts.time)
        .fontWeight(.semibold)
        .monospacedDigit()
    }
    .font(.callout)
    .lineLimit(1)
    .minimumScaleFactor(0.8)
    .accessibilityIdentifier("recording-clock")
  }
}

/// Coverage problems in the selection, one short line, in the warning colour.
private struct CoverageWarningLabel: View {
  let report: CoverageReport

  var body: some View {
    if let line = report.warningLine {
      Label(line, systemImage: "exclamationmark.triangle.fill")
        .symbolRenderingMode(.multicolor)
        .font(.callout)
        .foregroundStyle(TescamTheme.Colors.warning)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("coverage-warning")
    }
  }
}

extension AppState {
  /// Clock jumps inside the selection, between the selected passages.
  var selectedClockJumps: [ClockJump] {
    selectionSummary.clockJumps
  }

  var coverageReport: CoverageReport {
    CoverageReport.make(
      gapCount: selectedClockJumps.count,
      skippedSeconds: selectedClockJumps.reduce(0) { $0 + $1.skippedSeconds },
      clockRewinds: selectionSummary.clockRewinds,
      incompleteSpanCount: selectionSummary.partialSetCount,
      unreadableClipCount: selectionSummary.unreadableClipCount,
      endedEarlyCount: selectionSummary.endedEarlyCount,
      repeatedTimeCount: selectionSummary.repeatedTimeCount,
      excludedCameraCount: selectionSummary.hiddenCameraCount,
      duplicateFileCount: duplicateSummary.duplicateFileCount,
      duplicateTimestampCount: duplicateSummary.duplicateTimestampCount,
      overlapSeconds: duplicateSummary.overlapSeconds,
      notes: scanNotes
    )
  }
}

private struct TimelineExportCard: View {
  @ObservedObject var state: AppState
  @ObservedObject var playback: MultiCamPlaybackController
  @ObservedObject var playbackUI: PlaybackUIState
  @State private var trimStartInput = ""
  @State private var trimEndInput = ""
  @FocusState private var focusedTrimField: TrimField?
  @State private var lastFocusedTrimField: TrimField?
  @AccessibilityFocusState private var exportActionFocused: ExportLayout?
  @State private var visibleExportLayout: ExportLayout = .wide
  @State private var showsDetailsPopover = false
  @State private var showsPlanPopover = false

  var body: some View {
    // The player layout offers this dock the height left after the picture's
    // minimum. Transport, rate, trim, selected duration and Export are in both
    // variants; only the camera, range and vehicle details move behind a button.
    ViewThatFits(in: .vertical) {
      dock(detailsInline: true)
      dock(detailsInline: false)
    }
    .padding(.vertical, TescamTheme.Spacing.xs)
    .task(id: state.exportPlanKey) { await state.refreshExportPlanAfterSettling() }
    .onAppear(perform: syncTrimInputs)
    .onChange(of: state.exporter.isStatusPresented) { oldValue, newValue in
      if oldValue && !newValue {
        focusedTrimField = nil
        // Wait until the status sheet has finished closing and handed the key
        // window back before asking the visible export button to take focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
          guard !state.exporter.isStatusPresented, !state.exporter.isExporting else { return }
          exportActionFocused = visibleExportLayout
        }
      }
    }
    .onChange(of: state.trimStartSeconds) {
      guard focusedTrimField != .start else { return }
      trimStartInput = formatPreciseHMS(state.trimStartSeconds)
    }
    .onChange(of: state.trimEndSeconds) {
      guard focusedTrimField != .end else { return }
      trimEndInput = formatPreciseHMS(state.trimEndSeconds)
    }
    .onChange(of: focusedTrimField) {
      let newValue = focusedTrimField
      if lastFocusedTrimField == .start, newValue != .start {
        commitTrimStartInput()
      }
      if lastFocusedTrimField == .end, newValue != .end {
        commitTrimEndInput()
      }
      lastFocusedTrimField = newValue
    }
  }

  private func dock(detailsInline: Bool) -> some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
      timelineDock
      macControlStack(detailsInline: detailsInline)
    }
  }

  private var timelineDock: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
      TimelineSelectionTrack(
        currentSeconds: playbackSecondsBinding,
        selectedStartSeconds: $state.trimStartSeconds,
        selectedEndSeconds: $state.trimEndSeconds,
        jumps: state.clockCoverage.jumps,
        totalDuration: max(state.totalDuration, 1),
        onSeekStart: { state.beginSeek() },
        onSeekChange: { state.liveSeek(to: $0) },
        onSeekEnd: { state.endSeek() },
        onDragStart: { state.beginTrimDrag() },
        onDragChange: { start, end in state.updateTrimRange(startSeconds: start, endSeconds: end) },
        onDragEnd: { start, end in state.endTrimDrag(startSeconds: start, endSeconds: end) },
        onAdjustRange: { start, end in state.updateTrimRange(startSeconds: start, endSeconds: end) }
      )
      .frame(height: 36)

      TimelineRuler(totalDuration: state.totalDuration, tickFractions: recordedTickFractions)
        .padding(.top, 2)
        .padding(.bottom, TescamTheme.Spacing.xs)
    }
  }

  private var transportButtonCluster: some View {
    HStack(spacing: TescamTheme.Spacing.tightGap) {
      Button {
        state.stepPlayback(by: -5)
      } label: {
        Label("Back 5 seconds", systemImage: "gobackward.5")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(.bordered)
      .buttonBorderShape(.circle)
      .disabled(state.clipSets.isEmpty)
      .accessibilityLabel("Back 5 seconds")
      .accessibilityIdentifier("step-back-5")

      Button {
        state.togglePlay()
      } label: {
        Label(
          playback.isPlaying ? "Pause" : "Play",
          systemImage: playback.isPlaying ? "pause.fill" : "play.fill"
        )
        .labelStyle(.iconOnly)
      }
      .buttonStyle(.borderedProminent)
      .buttonBorderShape(.circle)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
      .accessibilityValue(playback.isPlaying ? "playing" : "paused")
      .accessibilityIdentifier("toggle-playback")

      Button {
        state.stepPlayback(by: 5)
      } label: {
        Label("Forward 5 seconds", systemImage: "goforward.5")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(.bordered)
      .buttonBorderShape(.circle)
      .disabled(state.clipSets.isEmpty)
      .accessibilityLabel("Forward 5 seconds")
      .accessibilityIdentifier("step-forward-5")
    }
  }

  private var inOutCluster: some View {
    HStack(spacing: TescamTheme.Spacing.tightGap) {
      Button("In") { state.setTrimStartAtPlayhead() }
        .buttonStyle(.bordered)
        .disabled(state.clipSets.isEmpty)
        .accessibilityLabel("Set export start to playhead")
        .accessibilityIdentifier("set-trim-start-at-playhead")

      Button("Out") { state.setTrimEndAtPlayhead() }
        .buttonStyle(.bordered)
        .disabled(state.clipSets.isEmpty)
        .accessibilityLabel("Set export end to playhead")
        .accessibilityIdentifier("set-trim-end-at-playhead")
    }
  }

  private var selectionLine: some View {
    HStack(alignment: .firstTextBaseline, spacing: TescamTheme.Spacing.m) {
      RecordingClockLabel(state: state, playbackUI: playbackUI)
      Text("Selected \(formatHMS(state.selectedTrimDuration)) · \(state.selectionSummary.selectedSpanCount) \(state.selectionSummary.selectedSpanCount == 1 ? "span" : "spans")")
        .font(.callout.monospacedDigit().weight(.semibold))
        .lineLimit(1)
        .accessibilityIdentifier("selection-summary")
      Spacer(minLength: 0)
      CoverageWarningLabel(report: state.coverageReport)
        .frame(maxWidth: 420, alignment: .trailing)
    }
  }

  /// Clock bounds, footage length and jumps of the selection, then the whole
  /// timeline's recorded duration against its clock span, then any refused edit.
  private var clockLines: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(state.selectionClockLine)
        .accessibilityIdentifier("selection-clock")
      Text(state.clockCoverageLine)
        .accessibilityIdentifier("timeline-clock-coverage")
      if let message = state.trimEditMessage {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .symbolRenderingMode(.multicolor)
          .foregroundStyle(TescamTheme.Colors.warning)
          .accessibilityIdentifier("trim-edit-message")
      }
    }
    .font(.caption.monospacedDigit())
    .foregroundStyle(.secondary)
    .lineLimit(2)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var cameraRangeAndVehicleDetails: some View {
    HStack(alignment: .top, spacing: TescamTheme.Spacing.s) {
      MacCameraToggleGrid(state: state, showsExportSummary: false)
        .frame(width: state.camerasDetected.count > 4 ? 242 : 156, alignment: .topLeading)

      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        MacRangeGrid(state: state)
        OriginalClipsControl(state: state)
          .controlSize(.small)
      }
      .frame(width: 152, alignment: .topLeading)

      ClipInformationPanel(
        state: state,
        playbackUI: playbackUI
      )
      .frame(maxWidth: .infinity, alignment: .topLeading)
    }
  }

  private func macControlStack(detailsInline: Bool) -> some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
      ViewThatFits(in: .horizontal) {
        controlTopRow(timeWidth: 118, exportWidth: 176, layout: .wide)
        controlTopRow(timeWidth: 104, exportWidth: 132, layout: .medium)
        controlTopRow(timeWidth: 88, exportWidth: 112, layout: .compact)
        // The smallest window with the event browser open.
        controlTopRow(timeWidth: 80, exportWidth: 96, layout: .narrow)
      }
      .frame(height: TescamTheme.Metrics.compactControlHeight)

      HStack(spacing: TescamTheme.Spacing.s) {
        // Telemetry burn-in remains optional. The base export stays a regular
        // encoded grid unless the user explicitly asks for original tracks.
        Toggle("Engrave telemetry", isOn: $state.exportOverlayOptions.telemetryHUD)
          .toggleStyle(.switch)
          .fixedSize()
          .accessibilityIdentifier("engrave-telemetry-toggle")
          .accessibilityHint("Burns the telemetry HUD into the exported video.")

        if state.effectiveExportOverlayOptions.telemetryHUD, let plan = state.currentExportPlan {
          TelemetryPlacementDiagram(canvas: plan.canvas, mode: state.exportOverlayOptions.telemetryHUDMode, height: 26)
            .accessibilityIdentifier("telemetry-placement")
        }
        if state.effectiveExportOverlayOptions.telemetryHUD {
          Menu("\(state.exportOverlayOptions.telemetryHUDMode.displayName), \(state.exportOverlayOptions.speedUnit.displayName)") {
            TelemetryPanelPickers(options: $state.exportOverlayOptions)
              .pickerStyle(.inline)
          }
          .fixedSize()
          .help("What the engraved telemetry panel shows")
          .accessibilityLabel("Telemetry panel")
          .accessibilityValue("\(state.exportOverlayOptions.telemetryHUDMode.displayName), \(state.exportOverlayOptions.speedUnit.displayName)")
          .accessibilityIdentifier("telemetry-panel-menu")
        }

        Toggle("Evidence files", isOn: $state.evidenceFilesEnabled)
          .toggleStyle(.switch)
          .fixedSize()
          .accessibilityIdentifier("evidence-files-toggle")
          .accessibilityHint("Also saves a manifest with SHA-256 hashes next to the video.")

        Spacer(minLength: 0)

        planButton
      }

      if state.evidenceFilesEnabled {
        HStack(spacing: TescamTheme.Spacing.s) {
          Toggle("Include route and driving data", isOn: $state.evidenceTelemetryEnabled)
            .toggleStyle(.switch)
            .fixedSize()
            .accessibilityIdentifier("evidence-telemetry-toggle")
            .accessibilityHint("Adds a telemetry CSV and a GPX track: where the car was, its speed, pedals and steering.")
            .help("Adds a telemetry CSV and a GPX track: where the car was, its speed, pedals and steering.")
          Text(state.evidenceTimeZoneNote)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .help(state.evidenceTimeZoneNote)
        }
      }

      selectionLine
      clockLines

      if detailsInline {
        cameraRangeAndVehicleDetails
      } else {
        HStack {
          Button {
            showsDetailsPopover = true
          } label: {
            Label("Cameras, range and vehicle", systemImage: "slider.horizontal.3")
          }
          .buttonStyle(.bordered)
          .popover(isPresented: $showsDetailsPopover, arrowEdge: .top) {
            cameraRangeAndVehicleDetails
              .padding(TescamTheme.Spacing.m)
              .frame(width: 640)
          }
          .accessibilityIdentifier("dock-details")
          Spacer(minLength: 0)
        }
      }
    }
  }

  private func controlTopRow(timeWidth: CGFloat, exportWidth: CGFloat, layout: ExportLayout) -> some View {
    HStack(spacing: TescamTheme.Spacing.s) {
      trimInputField("In", text: $trimStartInput, field: .start, width: timeWidth)

      transportButtonCluster

      trimInputField("Out", text: $trimEndInput, field: .end, width: timeWidth)

      inOutCluster

      Spacer(minLength: 0)

      if layout == .narrow {
        Picker("Codec", selection: exportPresetBinding) {
          Text("H.265").tag(ExportPreset.maxQualityHEVC)
          Text("H.264").tag(ExportPreset.maxQualityH264)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
      } else {
        codecPickerField
      }

      Button {
        state.exportRange()
      } label: {
        Label(exportButtonTitle, systemImage: "square.and.arrow.up")
      }
        .buttonStyle(.borderedProminent)
        .buttonSizing(.flexible)
        .frame(width: exportWidth)
        .disabled(!state.canExport || state.exportPlanBlocker != nil)
        .help(state.exportPlanBlocker ?? state.exportAvailability.unavailableReason ?? "")
        .accessibilityLabel(exportButtonTitle)
        .accessibilityIdentifier("export-video")
        .accessibilityFocused($exportActionFocused, equals: layout)
        // No custom key handling and no forced keyboard focus: Space belongs to
        // Play/Pause, and a focused Export button must never start an export just
        // because a sheet closed. The button still works by click and by menu.
    }
    .controlSize(.large)
    .onAppear { visibleExportLayout = layout }
  }

  private func trimInputField(_ title: String, text: Binding<String>, field: TrimField, width: CGFloat = 118) -> some View {
    HStack(spacing: TescamTheme.Spacing.tightGap) {
      Text(title)
        .foregroundStyle(.secondary)
      TextField(title, text: text)
        .textFieldStyle(.roundedBorder)
        .monospacedDigit()
        .multilineTextAlignment(.leading)
        .focused($focusedTrimField, equals: field)
        .accessibilityLabel(field == .start ? "Export start" : "Export end")
        .accessibilityHint("Enter hours, minutes and seconds.")
        .accessibilityIdentifier(field == .start ? "trim-start-input" : "trim-end-input")
        .onSubmit {
          switch field {
          case .start:
            commitTrimStartInput()
          case .end:
            commitTrimEndInput()
          }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.72)
    }
    .frame(width: width, alignment: .leading)
  }

  /// The planned movie in one line beside Export; a warning mark when something
  /// needs a look. The full plan opens in a popover. A clean plan changes nothing:
  /// Export is still one click.
  private var planButton: some View {
    Button {
      showsPlanPopover = true
    } label: {
      if let plan = state.currentExportPlan {
        Label {
          Text(plan.headline)
        } icon: {
          if plan.isBlocked {
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
          } else if !plan.isClean {
            Image(systemName: "exclamationmark.triangle.fill")
              .symbolRenderingMode(.multicolor)
          } else {
            Image(systemName: "info.circle")
          }
        }
      } else {
        Text(state.exportModeCaption)
          .monospaced()
      }
    }
    .buttonStyle(.borderless)
    .font(.caption)
    .lineLimit(1)
    .minimumScaleFactor(0.7)
    .help("Show what this export will contain")
    .popover(isPresented: $showsPlanPopover, arrowEdge: .top) {
      ScrollView {
        ExportPlanDetails(state: state)
          .padding(TescamTheme.Spacing.m)
      }
      .frame(width: 460)
      .frame(maxHeight: 420)
    }
    .accessibilityIdentifier("export-plan-button")
  }

  private var codecPickerField: some View {
    HStack(spacing: TescamTheme.Spacing.tightGap) {
      Text("Codec")
        .foregroundStyle(.secondary)

      Picker("", selection: exportPresetBinding) {
        Text("H.265").tag(ExportPreset.maxQualityHEVC)
        Text("H.264").tag(ExportPreset.maxQualityH264)
      }
      .labelsHidden()
      .pickerStyle(.segmented)
      .frame(width: 132)
    }
  }

  private var exportPresetBinding: Binding<ExportPreset> {
    Binding(
      get: { state.exportPreset == .maxQualityH264 ? .maxQualityH264 : .maxQualityHEVC },
      set: { state.setExportPreset($0) }
    )
  }

  private func syncTrimInputs() {
    trimStartInput = formatPreciseHMS(state.trimStartSeconds)
    trimEndInput = formatPreciseHMS(state.trimEndSeconds)
  }

  // Leaving a field untouched must not re-parse its display text: that would
  // quietly replace an exact range with its rounded form.
  private func commitTrimStartInput() {
    if trimStartInput != formatPreciseHMS(state.trimStartSeconds) {
      _ = state.applyTrimStartInput(trimStartInput)
    }
    trimStartInput = formatPreciseHMS(state.trimStartSeconds)
  }

  private func commitTrimEndInput() {
    if trimEndInput != formatPreciseHMS(state.trimEndSeconds) {
      _ = state.applyTrimEndInput(trimEndInput)
    }
    trimEndInput = formatPreciseHMS(state.trimEndSeconds)
  }

  private var playbackSecondsBinding: Binding<Double> {
    Binding(
      get: { playbackUI.currentSeconds },
      set: { playbackUI.currentSeconds = $0 }
    )
  }

  private var recordedTickFractions: [Double] {
    [0.2, 0.4, 0.6, 0.8]
  }

  private var exportButtonTitle: String {
    "Export"
  }

  private enum TrimField: Hashable {
    case start
    case end
  }

  private enum ExportLayout: Hashable {
    case wide
    case medium
    case compact
    case narrow
  }
}

private struct ClipInformationPanel: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState

  var body: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        // Coverage first, in words: what is missing, then what is merely noted.
        ForEach(state.coverageReport.items) { item in
          Label(item.text, systemImage: icon(for: item.severity))
            .font(.caption)
            .foregroundStyle(color(for: item.severity))
            .fixedSize(horizontal: false, vertical: true)
        }
        // Each join on the timeline: how much clock time it skips, between which times.
        Text(state.clockCoverageLine)
          .font(.caption)
          .foregroundStyle(.secondary)
        ForEach(Array(state.clockCoverage.jumps.enumerated()), id: \.offset) { _, jump in
          Text(state.jumpLabel(jump) + " (at \(formatHMS(jump.timelineSeconds)))")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Text(exportHUDText)
          .font(.caption)
          .foregroundStyle(.secondary)

        // Vehicle readings stay out of the way until asked for.
        DisclosureGroup("Vehicle", isExpanded: $state.showsVehicleReadings) {
          // One status for all tiles: each shows the same reading.
          if !state.privacyMode, let caveat = state.telemetryReading.caveat {
            Text(caveat)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
              .accessibilityIdentifier("vehicle-readings-status")
          }
          LazyVGrid(columns: infoColumns, alignment: .leading, spacing: TescamTheme.Spacing.xs) {
            ClipInfoTile(title: "Speed", value: speedText)
            ClipInfoTile(title: "GPS", value: gpsText)
            ClipInfoTile(title: "Heading", value: headingText)
            ClipInfoTile(title: "Gear", value: gearText)
            ClipInfoTile(title: "Signal", value: signalText)
          }
          .padding(.top, TescamTheme.Spacing.xs)
        }
        .font(.caption)
      }
      .frame(maxWidth: .infinity, alignment: .topLeading)
    } label: {
      Label("Coverage and vehicle", systemImage: "info.circle")
    }
  }

  private func icon(for severity: CoverageReport.Severity) -> String {
    switch severity {
    case .complete: return "checkmark.circle"
    case .warning: return "exclamationmark.triangle.fill"
    case .note: return "info.circle"
    }
  }

  private func color(for severity: CoverageReport.Severity) -> Color {
    switch severity {
    case .complete, .note: return .secondary
    case .warning: return TescamTheme.Colors.warning
    }
  }

  private var infoColumns: [GridItem] {
    [GridItem(.adaptive(minimum: 110), spacing: TescamTheme.Spacing.tightGap)]
  }

  private var telemetryModel: TelemetryDisplayModel? {
    state.privacyMode ? nil : state.telemetryModel
  }

  private var speedText: String {
    if state.privacyMode {
      return "Hidden"
    }
    return state.telemetryReading.speedLabel(unit: state.exportOverlayOptions.speedUnit)
  }

  private var gpsText: String {
    if state.privacyMode {
      return "Hidden"
    }
    return state.telemetryReading.locationLabel
  }

  private var headingText: String {
    telemetryModel?.headingText ?? "--"
  }

  private var gearText: String {
    guard let model = telemetryModel else { return "--" }
    return model.brakeApplied ? "\(model.gear) / Brake" : model.gear
  }

  private var signalText: String {
    telemetryModel?.signalText ?? "--"
  }

  private var exportHUDText: String {
    state.effectiveExportOverlayOptions.telemetryHUD ? "Telemetry is engraved in the export" : "Telemetry shows in the preview only"
  }

}

private struct ClipInfoTile: View {
  let title: String
  let value: String

  var body: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      Text(value)
        .font(.caption.monospaced())
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
  }
}

/// Export switches laid out exactly like the picture cells, from the one
/// `CameraControlPlan`. Disabling a camera only removes it from the export (its
/// preview stays); the notes beneath say which cells will be black and why.
private struct MacCameraToggleGrid: View {
  @ObservedObject var state: AppState
  /// The compact dock leaves out the "export shows N of M" line.
  var showsExportSummary = true

  var body: some View {
    let plan = state.cameraControlPlan
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
      Grid(horizontalSpacing: TescamTheme.Spacing.tightGap, verticalSpacing: TescamTheme.Spacing.tightGap) {
        ForEach(0..<plan.rows, id: \.self) { row in
          GridRow {
            ForEach(0..<plan.columns, id: \.self) { column in
              if let control = plan.controls.first(where: { $0.row == row && $0.column == column }) {
                cameraSwitch(control)
              } else {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
              }
            }
          }
        }
      }
      // The picture is never mirrored, so neither is the grid of switches.
      .environment(\.layoutDirection, .leftToRight)

      ForEach(plan.notes.filter { showsExportSummary || $0.kind != .exported }) { note in
        Text(note.text)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityIdentifier("camera-note-\(note.id)")
      }
    }
  }

  private func cameraSwitch(_ control: CameraControlPlan.Control) -> some View {
    Toggle(isOn: Binding(
      get: { control.isOn },
      set: { state.toggleExportCamera(control.camera, isEnabled: $0) }
    )) {
      VStack(spacing: 0) {
        #if os(macOS)
        Text(control.camera.shortName)
          .lineLimit(1)
          .minimumScaleFactor(0.72)
        #else
        // The same name as on the picture; the narrowest column breaks it in two.
        Text(control.camera.displayName)
          .multilineTextAlignment(.center)
          .lineLimit(2)
          .minimumScaleFactor(0.72)
        #endif
        if let detail = control.detail {
          Text(detail)
            .font(.caption2)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity)
    }
    .toggleStyle(.button)
    .buttonStyle(.bordered)
    .buttonSizing(.flexible)
    .disabled(!control.canToggle)
    .help(control.detail.map { "\(control.camera.displayName): \($0)" } ?? control.camera.displayName)
    .accessibilityLabel(control.camera.displayName)
    .accessibilityValue(control.isOn ? "Included" : "Excluded")
    .accessibilityHint("Toggles whether this camera appears in the export.")
    .accessibilityIdentifier("camera-\(control.camera.rawValue)")
  }
}

private struct MacRangeGrid: View {
  @ObservedObject var state: AppState

  var body: some View {
    LazyVGrid(columns: columns, spacing: TescamTheme.Spacing.tightGap) {
      Button {
        state.setFullRange()
      } label: {
        Label("All", systemImage: "arrow.left.and.right")
      }
        .buttonStyle(.bordered)
        .buttonSizing(.flexible)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Whole Timeline")
        .accessibilityIdentifier("range-whole-timeline")

      Button {
        state.setCurrentMinuteRange()
      } label: {
        Label("1m", systemImage: "clock")
      }
        .buttonStyle(.bordered)
        .buttonSizing(.flexible)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current Minute")
        .accessibilityIdentifier("range-current-minute")

      Button {
        state.setRecentRange(minutes: 5)
      } label: {
        Label("5m", systemImage: "clock.arrow.circlepath")
      }
        .buttonStyle(.bordered)
        .buttonSizing(.flexible)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last 5m")
        .accessibilityIdentifier("range-last-5m")

      Button {
        state.setRecentRange(minutes: 15)
      } label: {
        Label("15m", systemImage: "clock.badge")
      }
        .buttonStyle(.bordered)
        .buttonSizing(.flexible)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last 15m")
        .accessibilityIdentifier("range-last-15m")
    }
  }

  private var columns: [GridItem] {
    [
      GridItem(.flexible(), spacing: TescamTheme.Spacing.tightGap),
      GridItem(.flexible(), spacing: TescamTheme.Spacing.tightGap)
    ]
  }
}

extension View {
  /// The export progress and result as a system sheet over the workspace. It
  /// stays up for the whole export and closes only through its own buttons.
  fileprivate func exportStatusSheet(state: AppState) -> some View {
    sheet(isPresented: Binding(
      get: { state.exporter.currentJob != nil && (state.exporter.isExporting || state.exporter.isStatusPresented) },
      set: { _ in }
    )) {
      ExportStatusSheet(state: state, exporter: state.exporter)
    }
  }

  /// Said once at launch when the app ended before an export did.
  fileprivate func unfinishedExportAlert(state: AppState) -> some View {
    alert("Last export not finished", isPresented: Binding(
      get: { state.unfinishedExportNotice != nil },
      set: { if !$0 { state.unfinishedExportNotice = nil } }
    )) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(state.unfinishedExportNotice ?? "")
    }
  }

  /// A button that stays readable over any frame: white on its own dark backing.
  fileprivate func overFootage() -> some View {
    foregroundStyle(.white)
      .buttonStyle(.glassProminent)
      .tint(TescamTheme.Colors.captionBacking)
  }

  /// On iPhone and iPad an opened camera grows out of its own tile.
  @ViewBuilder
  fileprivate func growing(from origin: (scale: CGFloat, anchor: UnitPoint), whenChanged camera: Camera?) -> some View {
    #if os(iOS)
    keyframeAnimator(initialValue: CGFloat(1), trigger: camera) { content, scale in
      content.scaleEffect(scale, anchor: origin.anchor)
    } keyframes: { _ in
      KeyframeTrack {
        MoveKeyframe(origin.scale)
        CubicKeyframe(CGFloat(1), duration: 0.25)
      }
    }
    #else
    self
    #endif
  }
}

#if os(iOS)
/// The plan under the iPhone/iPad Export button in one line: what blocks Export,
/// the first warning in words, or the movie. It opens the whole plan. The last
/// line stays, dimmed, while the next plan is worked out, so Export never moves.
private struct ExportPlanCaption: View {
  @ObservedObject var state: AppState
  @State private var showsPlan = false

  var body: some View {
    let plan = state.exportPlan?.summary
    let isSettled = state.exportPlan?.key == state.exportPlanKey
    Button {
      showsPlan = true
    } label: {
      HStack(spacing: TescamTheme.Spacing.xs) {
        line(for: plan, isSettled: isSettled)
          .multilineTextAlignment(.leading)
        Image(systemName: "chevron.right")
          .imageScale(.small)
          .foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .opacity(isSettled ? 1 : 0.5)
      .frame(maxWidth: .infinity, minHeight: TescamTheme.Metrics.touchTarget)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Shows what this export will contain.")
    .accessibilityIdentifier(plan?.isBlocked == true ? "export-plan-blocker" : "export-plan-headline")
    .sheet(isPresented: $showsPlan) {
      ExportPlanSheet(state: state)
    }
  }

  @ViewBuilder
  private func line(for plan: ExportPlanSummary?, isSettled: Bool) -> some View {
    if let plan {
      if let blocker = plan.blockingNotices.first {
        Label([blocker.message, blocker.remedy].compactMap { $0 }.joined(separator: " "), systemImage: "xmark.octagon.fill")
          .foregroundStyle(.red)
      } else if let warning = plan.warningLine {
        Label {
          Text(warning)
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        }
        .lineLimit(2)
      } else {
        Text(plan.headline)
          .lineLimit(2)
      }
    } else {
      Text(isSettled ? "There is no footage in the selected range." : "Working out the export…")
    }
  }
}

/// One finished video of this launch: a tap opens it again to save or share it,
/// a swipe deletes it.
private struct ExportResultRow: View {
  @ObservedObject var state: AppState
  let job: ExportJobSnapshot
  @State private var asksToDelete = false

  var body: some View {
    let isSaved = state.confirmedExportCopies[job.id] != nil
    Button {
      state.reopenExportResult(job)
    } label: {
      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text(job.resultTitle)
            .monospacedDigit()
          Text(job.resultDetail(isSavedToFiles: isSaved))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } icon: {
        Image(systemName: isSaved ? "checkmark.circle" : "tray.and.arrow.up")
      }
    }
    .accessibilityHint("Opens the video to save or share it.")
    .accessibilityIdentifier("reopen-export-result")
    .swipeActions {
      // The row leaves only once the question has been answered.
      Button("Delete") { asksToDelete = true }
        .tint(.red)
    }
    .alert("Delete this video?", isPresented: $asksToDelete) {
      Button("Delete", role: .destructive) { state.deleteExportResult(job) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(isSaved
        ? "The copy you saved to Files stays."
        : "It has not been saved to Files. To get it back you would have to export it again.")
    }
  }
}

private struct ExportPlanSheet: View {
  @ObservedObject var state: AppState
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        ExportPlanDetails(state: state)
      }
      .navigationTitle("Export plan")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium, .large])
  }
}
#endif

/// The resolved export plan: warnings first, each with the correction the
/// controls offer, then what goes in, what comes out and what will be black.
private struct ExportPlanDetails: View {
  @ObservedObject var state: AppState

  var body: some View {
    if let plan = state.currentExportPlan {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
        ForEach(plan.notices) { notice in
          VStack(alignment: .leading, spacing: 2) {
            Label(notice.message, systemImage: notice.severity == .blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
              .symbolRenderingMode(notice.severity == .blocking ? .monochrome : .multicolor)
              .foregroundStyle(notice.severity == .blocking ? Color.red : TescamTheme.Colors.warning)
            if let remedy = notice.remedy {
              Text(remedy)
                .foregroundStyle(.secondary)
                .padding(.leading, TescamTheme.Spacing.l)
            }
          }
          .font(.callout)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("export-plan-notice-\(notice.kind.rawValue)")
        }
        ForEach(plan.rows) { row in
          VStack(alignment: .leading, spacing: 1) {
            Text(row.title)
              .font(.caption)
              .foregroundStyle(.secondary)
            Text(row.value)
              .font(.callout)
              .textSelection(.enabled)
          }
          .fixedSize(horizontal: false, vertical: true)
        }
        if !plan.blankSpans.isEmpty {
          VStack(alignment: .leading, spacing: 1) {
            Text("Black in the movie")
              .font(.caption)
              .foregroundStyle(.secondary)
            ForEach(plan.blankSpans, id: \.self) { line in
              Text(line).font(.callout.monospacedDigit())
            }
          }
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("export-plan-blank-spans")
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityIdentifier("export-plan")
    } else if let result = state.exportPlan, result.key == state.exportPlanKey {
      Text("There is no footage in the selected range.")
        .foregroundStyle(.secondary)
    } else if state.clipSets.isEmpty || state.isDemo {
      Text("Load footage to see what an export will contain.")
        .foregroundStyle(.secondary)
    } else {
      HStack(spacing: TescamTheme.Spacing.s) {
        ProgressView().controlSize(.small)
        Text("Working out the export…").foregroundStyle(.secondary)
      }
    }
  }
}

/// What the engraved panel shows: all rows or the short form, and the speed unit.
private struct TelemetryPanelPickers: View {
  @Binding var options: ExportOverlayOptions

  var body: some View {
    Picker("Telemetry panel", selection: $options.telemetryHUDMode) {
      ForEach(ExportTelemetryHUDMode.allCases) { Text($0.displayName).tag($0) }
    }
    .accessibilityIdentifier("telemetry-panel-mode-picker")
    Picker("Speed unit", selection: $options.speedUnit) {
      ForEach(TelemetrySpeedUnit.allCases) { Text($0.displayName).tag($0) }
    }
    .accessibilityIdentifier("telemetry-speed-unit-picker")
  }
}

/// Where the engraved telemetry panel will sit on the movie: the #31 indicative
/// bounds drawn on a miniature of the canvas.
private struct TelemetryPlacementDiagram: View {
  let canvas: CGSize
  let mode: ExportTelemetryHUDMode
  let height: CGFloat

  var body: some View {
    let aspect = canvas.height > 0 ? canvas.width / canvas.height : 16.0 / 9.0
    let width = height * aspect
    ZStack(alignment: .topLeading) {
      RoundedRectangle(cornerRadius: 3, style: .continuous)
        .fill(.quaternary)
      if let placement = ExportPlanSummary.telemetryPlacement(canvas: canvas, mode: mode) {
        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
          .fill(Color.accentColor.opacity(0.75))
          .frame(width: placement.width * width, height: placement.height * height)
          .offset(x: placement.minX * width, y: placement.minY * height)
      }
    }
    .frame(width: width, height: height)
    .help("Indicative place of the engraved telemetry panel, top left of the movie")
  }
}

#if os(iOS)
/// Finds the view controller a view lives in, so a transfer opens over the
/// screen it was asked from (and in that screen's scene).
final class ExportPresenterBox {
  weak var view: UIView?

  var viewController: UIViewController? {
    var responder: UIResponder? = view
    while let next = responder?.next {
      if let controller = next as? UIViewController { return controller }
      responder = next
    }
    return nil
  }
}

private struct PresenterAnchor: UIViewRepresentable {
  let box: ExportPresenterBox

  func makeUIView(context: Context) -> UIView {
    let view = UIView()
    view.isUserInteractionEnabled = false
    box.view = view
    return view
  }

  func updateUIView(_ uiView: UIView, context: Context) {
    box.view = uiView
  }
}
#endif

private struct ExportStatusSheet: View {
  @ObservedObject var state: AppState
  /// Observed here and not through `state`, so progress redraws this sheet alone.
  @ObservedObject var exporter: NativeExportController
  #if os(iOS)
  /// The sheet's own view, so Files and the share sheet open over it in its scene.
  @State private var presenter = ExportPresenterBox()
  @State private var asksToStop = false
  @State private var asksToDelete = false
  #endif

  var body: some View {
    if let job = exporter.currentJob {
      content(for: job)
        .interactiveDismissDisabled()
        // A container keeps the inner identifiers (the title) visible to UI tests.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export-overlay")
    }
  }

  /// No bar at all for a blocked, failed or cancelled job (an empty or full bar
  /// would read as completed footage); an unfilled one while a stop settles.
  @ViewBuilder
  private func progress(for job: ExportJobSnapshot) -> some View {
    switch job.presentation.bar {
    case .none:
      EmptyView()
    case .indeterminate:
      ProgressView { Text("Stopping…") }
    case .determinate(let value):
      ProgressView(value: value) {
        Text(job.phaseLabel)
      } currentValueLabel: {
        Text(job.progressPercentText)
          .monospacedDigit()
      }
    }
  }

  #if os(iOS)
  private func content(for job: ExportJobSnapshot) -> some View {
    // The result lives in temporary storage until the user sends it somewhere, so
    // the wording follows what Files or the share sheet last reported.
    let view = job.presentation(placement: .current, transfer: state.exportTransfers[job.id],
                                confirmedCopy: state.confirmedExportCopies[job.id], listsFiles: false)
    let files = job.savedOutputURLs
    return NavigationStack {
      Form {
        Section {
          progress(for: job)
        }
        if !job.isTerminal {
          Section {
            Button("Stop Export", role: .destructive) { asksToStop = true }
              .disabled(!job.presentation.cancelEnabled)
              .accessibilityIdentifier("stop-export")
          }
        }
        Section {
          Text(view.detail)
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
        if job.isTerminal, !files.isEmpty {
          Section {
            Button {
              PlatformFileAccess.saveToFiles(files, from: presenter.viewController) {
                state.recordExportTransfer($0, for: job.id)
              }
            } label: {
              Label("Save to Files", systemImage: "folder.badge.plus")
            }
            .accessibilityIdentifier("save-to-files")
            Button {
              PlatformFileAccess.shareFiles(files, from: presenter.viewController, sourceView: presenter.view) {
                state.recordExportTransfer($0, for: job.id)
              }
            } label: {
              Label("Share…", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("share-export")
            Button("Delete Video", systemImage: "trash", role: .destructive) { asksToDelete = true }
              .accessibilityIdentifier("delete-export")
          } footer: {
            Text("Save to Files copies \(files.count == 1 ? "the video" : "the video and its files") to a folder you choose. Share sends \(files.count == 1 ? "it" : "them") to another app. Either can be repeated.")
          }
          Section("Files") {
            ForEach(files, id: \.self) { url in
              VStack(alignment: .leading, spacing: 2) {
                // The whole name, wrapped and selectable, however long it is.
                Text(url.lastPathComponent)
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
                Text(job.role(of: url))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
          }
        }
      }
      .navigationTitle(view.title)
      .navigationBarTitleDisplayMode(.inline)
      .background(PresenterAnchor(box: presenter))
      .toolbar {
        if job.isTerminal {
          ToolbarItem(placement: .confirmationAction) {
            Button(job.statusDismissLabel) {
              state.dismissExportStatus()
            }
            .accessibilityIdentifier("dismiss-export-status")
          }
        }
      }
      .alert("Stop this export?", isPresented: $asksToStop) {
        Button("Stop and Keep Partial Movie", role: .destructive) { state.cancelExport() }
        Button("Keep Exporting", role: .cancel) {}
      } message: {
        Text("The footage rendered so far is kept as a partial movie. If nothing has been rendered yet, nothing is saved.")
      }
      .alert("Delete this video?", isPresented: $asksToDelete) {
        Button("Delete Video", role: .destructive) { state.deleteExportResult(job) }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("It is removed from temporary storage. Copies you have saved or shared stay where they are.")
      }
      // Nothing is left to stop once the export has ended on its own.
      .onChange(of: job.isTerminal) { asksToStop = false }
    }
    // Long names and evidence warnings can need the whole screen.
    .presentationDetents([.medium, .large])
    // The root alert cannot present over this sheet, so errors raised while it is up show here.
    .alert("Unable to continue", isPresented: $state.showError) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(state.errorMessage)
    }
  }
  #else
  private func content(for job: ExportJobSnapshot) -> some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.l) {
      Text(job.statusTitle)
        .font(.title2.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
        // macOS exposes static text as a value; the label keeps the title queryable.
        .accessibilityLabel(job.statusTitle)
        .accessibilityIdentifier("export-overlay-title")

      progress(for: job)

      ScrollView {
        Text(job.statusDetail)
          .font(.callout)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: 240)

      // A sheet's actions sit at its bottom trailing edge on the Mac.
      HStack(spacing: TescamTheme.Spacing.s) {
        Spacer(minLength: 0)
        if job.isTerminal {
          Button(job.statusDismissLabel) {
            state.dismissExportStatus()
          }
          .accessibilityIdentifier("dismiss-export-status")

          if !job.savedOutputURLs.isEmpty {
            Button("Reveal File") {
              state.exporter.revealOutput(for: job)
            }
            .buttonStyle(.borderedProminent)
          }
        } else {
          Button(job.presentation.cancelEnabled ? "Cancel Export" : "Stopping…", role: .cancel) {
            state.cancelExport()
          }
          .disabled(!job.presentation.cancelEnabled)
        }
      }
      .controlSize(.large)
    }
    .padding(TescamTheme.Spacing.xxl)
    .frame(width: TescamTheme.Layout.duplicateSheetWidth)
  }
  #endif
}

private struct TimelineSelectionTrack: View {
  /// Inset of the track inside the view; the ruler uses the same value so marks line up.
  static let trackInset: Double = 20
  private static let coordinateSpaceName = "timeline-track"

  @Binding var currentSeconds: Double
  @Binding var selectedStartSeconds: Double
  @Binding var selectedEndSeconds: Double
  let jumps: [ClockJump]
  let totalDuration: Double
  let onSeekStart: () -> Void
  let onSeekChange: (Double) -> Void
  let onSeekEnd: () -> Void
  let onDragStart: () -> Void
  let onDragChange: (Double, Double) -> Void
  let onDragEnd: (Double, Double) -> Void
  let onAdjustRange: (Double, Double) -> Void

  @State private var dragAnchor: DragAnchor?
  @State private var isSeeking = false
  /// True while the finger or pointer is down. The system resets them also when it
  /// cancels a drag (a scroll takes over, the app loses the foreground), for which
  /// `onEnded` is not called.
  @GestureState private var seekIsHeld = false
  @GestureState private var trimIsHeld = false
  @FocusState private var focusedControl: AccessibleControl?

  var body: some View {
    GeometryReader { proxy in
      let geometry = TrimTrackGeometry(
        totalWidth: Double(proxy.size.width), inset: Self.trackInset, duration: max(totalDuration, 1)
      )
      let laneHeight: CGFloat = 36
      let trackWidth = CGFloat(geometry.trackWidth)
      let startX = CGFloat(geometry.x(forSeconds: selectedStartSeconds))
      let endX = CGFloat(geometry.x(forSeconds: selectedEndSeconds))
      let playheadX = CGFloat(geometry.x(forSeconds: currentSeconds))
      let reach = TrimTrackGeometry.handleReach(startX: Double(startX), endX: Double(endX))
      let isFullRange = selectedStartSeconds <= 0.01 && selectedEndSeconds >= totalDuration - 0.01

      ZStack(alignment: .topLeading) {
        RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
          .fill(TescamTheme.Colors.surface)
          .frame(width: trackWidth, height: laneHeight)
          .offset(x: CGFloat(Self.trackInset))
          .contentShape(Rectangle())
          .gesture(backgroundSeekGesture(geometry))

        ForEach(Array(jumps.enumerated()), id: \.offset) { _, jump in
          TimelineJumpMarker()
            .frame(width: 7, height: laneHeight)
            .offset(x: CGFloat(geometry.x(forSeconds: jump.timelineSeconds)) - 3.5)
            .allowsHitTesting(false)
        }

        RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
          .fill(TescamTheme.Colors.accentSoft)
          .frame(width: max(endX - startX, 1), height: laneHeight)
          .overlay(
            RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
              .stroke(TescamTheme.Colors.accent, lineWidth: 1.2)
          )
          .offset(x: startX)
          .contentShape(Rectangle())
          .gesture(selectionTapGesture(geometry))
          .simultaneousGesture(selectionDrag(geometry))
          .allowsHitTesting(!isFullRange)

        playhead
          .offset(x: playheadX - 8)
          .contentShape(Rectangle())
          .gesture(playheadSeekGesture(geometry))

        // Handles sit above the playhead so a playhead parked on an edge
        // never blocks that handle. Grab areas are centred on the visible bar
        // and share the space between nearby handles.
        handle(kind: .start, reach: reach.start)
          .offset(x: startX - CGFloat(reach.start.left))
          .contentShape(Rectangle())
          .gesture(handleDrag(kind: .start, geometry))

        handle(kind: .end, reach: reach.end)
          .offset(x: endX - CGFloat(reach.end.left))
          .contentShape(Rectangle())
          .gesture(handleDrag(kind: .end, geometry))

        if let dragAnchor {
          dragReadout(for: dragAnchor)
            .position(
              x: CGFloat(max(Self.trackInset + 90, min(geometry.totalWidth - Self.trackInset - 90, Double((startX + endX) / 2)))),
              y: -12
            )
            .allowsHitTesting(false)
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
      .coordinateSpace(name: Self.coordinateSpaceName)
    }
    .onChange(of: seekIsHeld) {
      guard !seekIsHeld, isSeeking else { return }
      onSeekEnd()
      isSeeking = false
    }
    .onChange(of: trimIsHeld) {
      guard !trimIsHeld, dragAnchor != nil else { return }
      onDragEnd(selectedStartSeconds, selectedEndSeconds)
      dragAnchor = nil
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("merged-timeline-track")
    .accessibilityLabel("Timeline")
    .accessibilityValue(formatHMS(currentSeconds))
  }

  /// Exact times while a handle or the selection is being dragged.
  private func dragReadout(for anchor: DragAnchor) -> some View {
    Text("\(formatPreciseHMS(selectedStartSeconds)) – \(formatPreciseHMS(selectedEndSeconds)) · \(ClockText.duration(selectedEndSeconds - selectedStartSeconds))")
      .font(.caption.monospacedDigit())
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(.regularMaterial, in: .rect(cornerRadius: 4))
      .fixedSize()
  }

  private func handle(kind: HandleKind, reach: (left: Double, right: Double)) -> some View {
    ZStack(alignment: .leading) {
      Color.clear.frame(width: CGFloat(reach.left + reach.right), height: 36)
      // The bar's centre is the handle's time; the grab area may be lopsided.
      RoundedRectangle(cornerRadius: 4, style: .continuous)
        .fill(TescamTheme.Colors.accent.opacity(0.95))
        .frame(width: 4, height: 26)
        .overlay(
          RoundedRectangle(cornerRadius: 4, style: .continuous)
            .stroke(TescamTheme.Colors.accent.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.16), radius: 2, x: 0, y: 1)
        // Offset last: an overlay added after `offset` stays at the unmoved
        // layout frame and draws a second, hollow handle beside the bar.
        .offset(x: CGFloat(reach.left) - 2)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(kind == .start ? "Export start" : "Export end")
    .accessibilityValue(formatHMS(kind == .start ? selectedStartSeconds : selectedEndSeconds))
    .accessibilityHint(rangeAdjustmentHint)
    .accessibilityIdentifier(kind == .start ? "timeline-start" : "timeline-end")
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: adjustHandle(kind, by: 1)
      case .decrement: adjustHandle(kind, by: -1)
      @unknown default: break
      }
    }
    #if os(macOS)
    .focusable()
    .focused($focusedControl, equals: kind == .start ? .start : .end)
    .onKeyPress(.leftArrow) { adjustHandle(kind, by: -1); return .handled }
    .onKeyPress(.rightArrow) { adjustHandle(kind, by: 1); return .handled }
    #endif
    #if os(macOS)
    .help(kind == .start ? "Drag export start" : "Drag export end")
    #endif
  }

  private var playhead: some View {
    ZStack(alignment: .center) {
      Color.clear.frame(width: 16, height: 36)
      VStack(spacing: 0) {
        Capsule(style: .continuous)
          .fill(TescamTheme.Colors.accent)
          .frame(width: 10, height: 4)
        RoundedRectangle(cornerRadius: 1, style: .continuous)
          .fill(TescamTheme.Colors.accent)
          .frame(width: 2, height: 30)
      }
      .shadow(color: .black.opacity(0.16), radius: 1, x: 0, y: 1)
      #if os(macOS)
      .help("Drag playhead")
      #endif
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Playhead")
    .accessibilityValue(formatHMS(currentSeconds))
    .accessibilityHint(playheadAdjustmentHint)
    .accessibilityIdentifier("timeline-playhead")
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: adjustPlayhead(by: 1)
      case .decrement: adjustPlayhead(by: -1)
      @unknown default: break
      }
    }
    #if os(macOS)
    .focusable()
    .focused($focusedControl, equals: .playhead)
    .onKeyPress(.leftArrow) { adjustPlayhead(by: -1); return .handled }
    .onKeyPress(.rightArrow) { adjustPlayhead(by: 1); return .handled }
    #endif
  }

  private func adjustPlayhead(by seconds: Double) {
    let next = max(0, min(totalDuration, currentSeconds + seconds))
    onSeekStart()
    currentSeconds = next
    onSeekChange(next)
    onSeekEnd()
  }

  private func adjustHandle(_ kind: HandleKind, by seconds: Double) {
    let minimumRange = 1.0 / 30.0
    switch kind {
    case .start:
      guard selectedEndSeconds >= minimumRange else { return }
      // Keep addition of the minimum frame below the unchanged end even at
      // floating-point rounding boundaries.
      let latestStart = max(0, (selectedEndSeconds - minimumRange).nextDown)
      onAdjustRange(max(0, min(latestStart, selectedStartSeconds + seconds)), selectedEndSeconds)
    case .end:
      let earliestEnd = selectedStartSeconds + minimumRange
      guard earliestEnd <= totalDuration else { return }
      onAdjustRange(selectedStartSeconds, max(earliestEnd, min(totalDuration, selectedEndSeconds + seconds)))
    case .selection:
      break
    }
  }

  private var rangeAdjustmentHint: String {
    #if os(macOS)
    "Use the arrow keys or VoiceOver to adjust by one second. Export start cannot pass the end."
    #else
    "Swipe up or down to adjust by one second. Export start cannot pass the end."
    #endif
  }

  private var playheadAdjustmentHint: String {
    #if os(macOS)
    "Use the arrow keys or VoiceOver to adjust by one second."
    #else
    "Swipe up or down to adjust by one second."
    #endif
  }

  private func updateSeek(from x: CGFloat, _ geometry: TrimTrackGeometry) {
    let seconds = geometry.seconds(forX: Double(x))
    currentSeconds = seconds
    onSeekChange(seconds)
  }

  private func backgroundSeekGesture(_ geometry: TrimTrackGeometry) -> some Gesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
      .updating($seekIsHeld) { _, isHeld, _ in isHeld = true }
      .onChanged { value in
        guard dragAnchor == nil else { return }
        if !isSeeking {
          isSeeking = true
          onSeekStart()
        }
        updateSeek(from: value.location.x, geometry)
      }
      .onEnded { value in
        guard isSeeking else { return }
        updateSeek(from: value.location.x, geometry)
        onSeekEnd()
        isSeeking = false
      }
  }

  private func playheadSeekGesture(_ geometry: TrimTrackGeometry) -> some Gesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
      .updating($seekIsHeld) { _, isHeld, _ in isHeld = true }
      .onChanged { value in
        if !isSeeking {
          isSeeking = true
          onSeekStart()
        }
        updateSeek(from: value.location.x, geometry)
      }
      .onEnded { value in
        updateSeek(from: value.location.x, geometry)
        onSeekEnd()
        isSeeking = false
      }
  }

  private func selectionTapGesture(_ geometry: TrimTrackGeometry) -> some Gesture {
    SpatialTapGesture(coordinateSpace: .named(Self.coordinateSpaceName))
      .onEnded { value in
        guard dragAnchor == nil else { return }
        onSeekStart()
        updateSeek(from: value.location.x, geometry)
        onSeekEnd()
      }
  }

  private func handleDrag(kind: HandleKind, _ geometry: TrimTrackGeometry) -> some Gesture {
    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpaceName))
      .updating($trimIsHeld) { _, isHeld, _ in isHeld = true }
      .onChanged { value in
        guard !isSeeking else { return }
        if dragAnchor == nil {
          // Remember where on the handle it was picked up, so it does not
          // jump to the pointer.
          let pickedUp = geometry.seconds(forX: Double(value.startLocation.x))
          let grab = pickedUp - (kind == .start ? selectedStartSeconds : selectedEndSeconds)
          dragAnchor = DragAnchor(
            kind: kind, startSeconds: selectedStartSeconds, endSeconds: selectedEndSeconds, grabOffsetSeconds: grab
          )
          onDragStart()
        }
        guard let anchor = dragAnchor else { return }
        let range = draggedRange(anchor, pointerX: value.location.x, geometry)
        onDragChange(range.start, range.end)
      }
      .onEnded { value in
        if let anchor = dragAnchor {
          let range = draggedRange(anchor, pointerX: value.location.x, geometry)
          onDragEnd(range.start, range.end)
        }
        dragAnchor = nil
      }
  }

  private func draggedRange(_ anchor: DragAnchor, pointerX: CGFloat, _ geometry: TrimTrackGeometry) -> (start: Double, end: Double) {
    TrimRules.draggedRange(
      anchor.kind == .start ? .start : .end,
      anchorStart: anchor.startSeconds,
      anchorEnd: anchor.endSeconds,
      pointerSeconds: geometry.seconds(forX: Double(pointerX)),
      grabOffsetSeconds: anchor.grabOffsetSeconds,
      totalDuration: totalDuration
    )
  }

  private func selectionDrag(_ geometry: TrimTrackGeometry) -> some Gesture {
    DragGesture(minimumDistance: 8, coordinateSpace: .named(Self.coordinateSpaceName))
      .updating($trimIsHeld) { _, isHeld, _ in isHeld = true }
      .onChanged { value in
        guard !isSeeking else { return }
        if dragAnchor == nil {
          dragAnchor = DragAnchor(
            kind: .selection, startSeconds: selectedStartSeconds, endSeconds: selectedEndSeconds, grabOffsetSeconds: 0
          )
          onDragStart()
        }
        guard let anchor = dragAnchor else { return }
        let range = TrimRules.movedRange(
          anchorStart: anchor.startSeconds,
          anchorEnd: anchor.endSeconds,
          delta: geometry.seconds(forTranslation: Double(value.translation.width)),
          totalDuration: totalDuration
        )
        onDragChange(range.start, range.end)
      }
      .onEnded { value in
        if let anchor = dragAnchor {
          let range = TrimRules.movedRange(
            anchorStart: anchor.startSeconds,
            anchorEnd: anchor.endSeconds,
            delta: geometry.seconds(forTranslation: Double(value.translation.width)),
            totalDuration: totalDuration
          )
          onDragEnd(range.start, range.end)
        }
        dragAnchor = nil
      }
  }

  private enum HandleKind {
    case start
    case end
    case selection
  }

  private enum AccessibleControl: Hashable {
    case playhead, start, end
  }

  private struct DragAnchor {
    let kind: HandleKind
    let startSeconds: Double
    let endSeconds: Double
    let grabOffsetSeconds: Double
  }
}

/// A join on the compressed timeline where the clock skips unrecorded time: a
/// notched line, not blank track, because the skipped time takes no space.
private struct TimelineJumpMarker: View {
  var body: some View {
    Canvas { context, size in
      let x = size.width / 2
      var line = Path()
      line.move(to: CGPoint(x: x, y: 0))
      line.addLine(to: CGPoint(x: x, y: size.height))
      context.stroke(line, with: .color(TescamTheme.Colors.gapAccent.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
      var notch = Path()
      notch.move(to: CGPoint(x: x - 3.5, y: 0))
      notch.addLine(to: CGPoint(x: x + 3.5, y: 0))
      notch.addLine(to: CGPoint(x: x, y: 5))
      notch.closeSubpath()
      context.fill(notch, with: .color(TescamTheme.Colors.gapAccent))
    }
  }
}

/// Tick labels laid out with the same geometry as the selection track, so each
/// tick sits under the matching mark. The end labels hang inward from their ticks.
private struct TimelineRuler: View {
  let totalDuration: Double
  let tickFractions: [Double]

  private let labelWidth: CGFloat = 72

  var body: some View {
    GeometryReader { proxy in
      let geometry = TrimTrackGeometry(
        totalWidth: Double(proxy.size.width), inset: TimelineSelectionTrack.trackInset, duration: max(totalDuration, 1)
      )
      ZStack(alignment: .topLeading) {
        mark(geometry, seconds: 0, alignment: .leading)
        ForEach(tickFractions, id: \.self) { fraction in
          mark(geometry, seconds: totalDuration * fraction, alignment: .center)
        }
        mark(geometry, seconds: totalDuration, alignment: .trailing)
      }
    }
    .frame(height: 18)
  }

  private func mark(_ geometry: TrimTrackGeometry, seconds: Double, alignment: Alignment) -> some View {
    let x = CGFloat(geometry.x(forSeconds: seconds))
    let left: CGFloat = alignment == .leading ? x : (alignment == .trailing ? x - labelWidth : x - labelWidth / 2)
    return ZStack(alignment: .topLeading) {
      Rectangle()
        .fill(.secondary.opacity(0.6))
        .frame(width: 1, height: 4)
        .offset(x: x - 0.5)
      Text(formatHMS(seconds))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(width: labelWidth, alignment: alignment)
        .offset(x: left, y: 4)
    }
  }
}
