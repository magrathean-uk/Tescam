import AVFoundation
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
      state.exportPreset = .maxQualityH264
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
  @State private var showsFinishedVideos = false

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
        if showsOnboarding {
          OnboardingScreen(state: state) { showsFinishedVideos = true }
        } else if !showsWorkspace {
          IndexingScreen(state: state, scan: state.scanStatus)
        } else {
          IOSWorkspace(
            state: state,
            playback: state.playback,
            playbackUI: state.playbackUI,
            timeEntry: state.timeEntry,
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
    .navigationDestination(isPresented: $showsFinishedVideos) { FinishedVideosScreen(state: state) }
    // The page belongs to the first screen: it never covers a scan, which can be
    // cancelled, or the footage, whose controls list the same videos.
    .onChange(of: showsOnboarding) { if !showsOnboarding { showsFinishedVideos = false } }
    .navigationTitle(navigationTitle)
    .navigationSubtitle(navigationSubtitle)
    .navigationBarTitleDisplayMode(.inline)
  }

  private var showsWorkspace: Bool {
    !state.clipSets.isEmpty
  }

  private var showsOnboarding: Bool {
    !showsWorkspace && !state.isIndexing
  }

  /// What is open. The source menu beside it shows only a symbol in the bar.
  private var navigationTitle: String {
    guard showsWorkspace else { return "Tescam" }
    return SourceMenuState.title(
      isDemo: state.isDemo, folderName: state.rootURL?.lastPathComponent, sourceCount: state.sourceURLs.count
    )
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
///
/// Playback time is not observed here: only the small views that show it are, so a
/// tick does not build the form again. Play and pause arrive through `state`.
private struct IOSWorkspace: View {
  @ObservedObject var state: AppState
  let playback: MultiCamPlaybackController
  let playbackUI: PlaybackUIState
  @ObservedObject var timeEntry: TrimTimeEntry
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
  @State private var timelineWindow = TimelineWindow()
  @FocusState private var focusedTrimField: TrimTimeEntry.Field?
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
    .onChange(of: state.exporter.isStatusPresented) { oldValue, newValue in
      if oldValue && !newValue { exportActionFocused = true }
    }
    .timeEntryFocus($focusedTrimField, state: state, entry: timeEntry)
    .onChange(of: state.clockCoverage) { timelineWindow = TimelineWindow() }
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
        .frame(width: controlColumnWidth)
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
        fixedHeight: fixedHeight,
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
      FullScreenPosition(state: state, playbackUI: playbackUI, isScrubbing: $isScrubbing)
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
      // A finger that moves away from the track slows its handle down; it must not scroll.
      .scrollDisabled(state.isDraggingTrim)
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
    if state.restorationReport != nil || state.encryptedClipNotice != nil || state.isIndexing {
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
        transportButton("gobackward.5", label: "Back 5 seconds", id: "step-back-5") {
          state.moveTimeEntry(to: nil)
          state.stepPlayback(by: -5)
        }
        transportButton(
          playback.isPlaying ? "pause.fill" : "play.fill",
          label: playback.isPlaying ? "Pause" : "Play",
          id: "toggle-playback",
          prominent: true
        ) {
          state.moveTimeEntry(to: nil)
          state.togglePlay()
        }
        transportButton("goforward.5", label: "Forward 5 seconds", id: "step-forward-5") {
          state.moveTimeEntry(to: nil)
          state.stepPlayback(by: 5)
        }
      }
      Spacer(minLength: 0)
      rateMenu
        .frame(width: 64)
    }
    .padding(.vertical, TescamTheme.Spacing.s)
  }

  private var scrubberSection: some View {
    Section {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
        TimelineTimes(playbackUI: playbackUI, totalDuration: state.totalDuration)
        TimelinePanel(state: state, playbackUI: playbackUI, window: $timelineWindow)
      }
    } header: {
      Text("Timeline")
    } footer: {
      Text("Whole recording: \(state.clockCoverageLine)")
        .font(.caption.monospacedDigit())
        .accessibilityIdentifier("timeline-clock-coverage")
    }
  }

  private var rangeSection: some View {
    Section {
      RangePresets(state: state)
      SelectEventButton(state: state)
      trimRow("In", field: .start)
      trimRow("Out", field: .end)
    } header: {
      Text("Export range")
    } footer: {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        Text(state.selectionClockLine)
          .monospacedDigit()
          .accessibilityIdentifier("selection-clock")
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

  private func trimRow(_ title: String, field: TrimTimeEntry.Field) -> some View {
    let layout = dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: TescamTheme.Spacing.s))
      : AnyLayout(HStackLayout(spacing: TescamTheme.Spacing.s))
    return layout {
      LabeledContent(title) {
        TrimTimeField(title: title, field: field, state: state, entry: timeEntry, focus: $focusedTrimField)
          .keyboardType(.numbersAndPunctuation)
          .multilineTextAlignment(.trailing)
      }
      Button("At playhead") {
        state.moveTimeEntry(to: nil)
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
      Picker("Codec", selection: $state.exportPreset) {
        Text("H.265").tag(ExportPreset.maxQualityHEVC)
        Text("H.264").tag(ExportPreset.maxQualityH264)
      }
      .accessibilityLabel("Export codec")
      .accessibilityIdentifier("export-codec-picker")

      Toggle("Engrave telemetry", isOn: $state.exportOverlayOptions.telemetryHUD)
        .accessibilityIdentifier("engrave-telemetry-toggle")
        .accessibilityHint("Burns the telemetry HUD into the exported video.")

      if state.exportOverlayOptions.telemetryHUD, let plan = state.currentExportPlan {
        LabeledContent("Placement") {
          TelemetryPlacementDiagram(canvas: plan.canvas, mode: state.exportOverlayOptions.telemetryHUDMode, height: 40)
        }
        .accessibilityIdentifier("telemetry-placement")
      }
      if state.exportOverlayOptions.telemetryHUD {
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
        ForEach(state.openableExports) { FinishedVideoRow(state: state, job: $0) }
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

  /// Every speed is one choice away: slow motion must not pass through fast playback.
  private var rateMenu: some View {
    Menu {
      Picker("Playback speed", selection: Binding(
        get: { state.playbackRate },
        set: { state.setPlaybackRate($0) }
      )) {
        ForEach(AppState.allowedPlaybackRates, id: \.self) { rate in
          Text(rateText(rate)).tag(rate)
        }
      }
    } label: {
      Text(rateText(state.playbackRate))
        .monospacedDigit()
    }
    .menuStyle(.button)
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
    .disabled(state.clipSets.isEmpty)
    .accessibilityLabel("Playback speed")
    .accessibilityValue(rateText(state.playbackRate))
    .accessibilityIdentifier("playback-speed")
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
  private var controlColumnWidth: CGFloat? {
    if case .sideColumn(let width) = decision.arrangement { return width }
    return nil
  }

  /// The stacked picture: the camera plan's canvas fitted into what the window
  /// leaves after transport, a first stretch of form and the Export bar.
  private var stackedCanvas: CGSize {
    IOSWorkspaceSizing.stackedCanvas(aspect: canvasAspect, usable: size, pagePadding: pagePadding)
  }

  private func rateText(_ rate: Double) -> String {
    let value = (rate == rate.rounded()) ? String(Int(rate)) : String(format: "%g", rate)
    return value + "×"
  }

  private var exportButtonTitle: String {
    state.exporter.isExporting ? "Exporting…" : "Export video"
  }
}

/// The position in full screen: a slider between the time reached and the length.
private struct FullScreenPosition: View {
  let state: AppState
  @ObservedObject var playbackUI: PlaybackUIState
  @Binding var isScrubbing: Bool

  var body: some View {
    HStack(spacing: TescamTheme.Spacing.s) {
      Text(formatHMS(playbackUI.currentSeconds))
      Slider(value: position, in: 0...max(state.totalDuration, 1)) { editing in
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
  }

  /// Follows a finger on the slider; a single step (VoiceOver) is a whole seek.
  private var position: Binding<Double> {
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
}

/// The time reached and the length above the track.
private struct TimelineTimes: View {
  @ObservedObject var playbackUI: PlaybackUIState
  let totalDuration: Double
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    if dynamicTypeSize.isAccessibilitySize {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
        time("Playhead", seconds: playbackUI.currentSeconds)
        time("Duration", seconds: totalDuration)
      }
    } else {
      HStack {
        Text(formatHMS(playbackUI.currentSeconds))
          .font(.title3.monospacedDigit().weight(.semibold))
          .lineLimit(1)
          .minimumScaleFactor(0.8)
        Spacer()
        Text(formatHMS(totalDuration))
          .font(.body.monospacedDigit())
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .minimumScaleFactor(0.8)
      }
    }
  }

  private func time(_ title: String, seconds: Double) -> some View {
    LabeledContent(title) {
      Text(formatHMS(seconds))
        .font(.body.monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
  }
}

#endif

private struct DemoVideoWallPlaceholder: View {
  let cameras: [Camera]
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
                  DemoVideoWallTile()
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

  private func normalizedAspectRatio(for camera: Camera) -> CGFloat {
    let size = naturalSizes[camera] ?? defaultSize
    let raw = size.height > 0 ? size.width / size.height : 16.0 / 9.0
    return raw > 1.45 ? 16.0 / 9.0 : 4.0 / 3.0
  }

  private var defaultSize: CGSize {
    if usesHW4Layout {
      return CGSize(width: 1920, height: 1080)
    }
    return CGSize(width: 1280, height: 960)
  }

  private var usesHW4Layout: Bool {
    !Set(displayCameras).isDisjoint(with: Set([.left, .right, .left_pillar, .right_pillar]))
  }
}

private struct DemoVideoWallTile: View {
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
  let playback: MultiCamPlaybackController
  let playbackUI: PlaybackUIState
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
        playbackUI: playbackUI
      )

      TimelineExportCard(
        state: state,
        playback: playback,
        playbackUI: playbackUI,
        timeEntry: state.timeEntry
      )
    }
    .padding(TescamTheme.Spacing.m)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
#endif

private struct OnboardingScreen: View {
  @ObservedObject var state: AppState
  #if os(iOS)
  let showFinishedVideos: () -> Void
  #endif

  var body: some View {
    VStack(spacing: 0) {
      if let report = state.restorationReport {
        RestorationBanner(state: state, report: report)
      }
      ContentUnavailableView {
        Label("Open dashcam recordings", systemImage: "externaldrive")
      } description: {
        #if os(iOS)
        Text("Plug the drive from your car into this device, then choose it in Files. You can also choose a copy of its folder. Tescam reads the RecentClips, SavedClips and SentryClips folders and keeps true clock time. Encrypted clips (EncryptedClips folder) must first be decrypted at dashcam.tesla.com.")
        #else
        Text("Choose the folder from your dashcam drive, or drop it on this window. Tescam reads dashcam folders (RecentClips, SavedClips and SentryClips), a whole drive, or a copy on this device, and keeps true clock time. Encrypted clips (EncryptedClips folder) must first be decrypted at dashcam.tesla.com.")
        #endif
      } actions: {
        Button("Open Dashcam Recordings…") { state.chooseFolder() }
          .buttonStyle(.borderedProminent)
          .disabled(state.exporter.isExporting)
          .accessibilityIdentifier("choose-folder")

        #if os(iOS)
        // Side by side where they fit, so a phone held sideways needs no more height.
        ViewThatFits(in: .horizontal) {
          HStack(spacing: TescamTheme.Spacing.m) { secondaryActions }
          VStack(spacing: TescamTheme.Spacing.m) { secondaryActions }
        }
        #else
        demoButton
        #endif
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

  private var demoButton: some View {
    Button("Try the Demo") { state.loadDemoTimeline() }
      .buttonStyle(.bordered)
      .disabled(state.exporter.isExporting)
      .help("Sample footage to look around with. Demo is not a recording and cannot be exported.")
      .accessibilityIdentifier("load-demo")
  }

  #if os(iOS)
  /// Videos of an earlier launch can be waiting although no footage is open.
  @ViewBuilder
  private var secondaryActions: some View {
    demoButton
    let count = state.openableExports.count
    if count > 0 {
      Button("Finished Videos (\(count))", action: showFinishedVideos)
        .buttonStyle(.bordered)
        .accessibilityIdentifier("finished-videos")
    }
  }
  #endif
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

/// In the middle of the picture when the graphics hardware gives no preview, so that the
/// black cells are not taken for missing footage. It covers only what it needs.
private struct PreviewUnavailableNotice: View {
  let height: CGFloat
  let tryAgain: () -> Void

  var body: some View {
    VStack(spacing: TescamTheme.Spacing.s) {
      Text("Preview unavailable")
        .font(.headline)
      if height >= 220 {
        Text("This device could not set up the video preview. The recordings are not affected.")
          .font(.callout)
          .multilineTextAlignment(.center)
      }
      Button("Try Again", action: tryAgain)
        .buttonStyle(.bordered)
    }
    .padding(TescamTheme.Spacing.m)
    .frame(maxWidth: 320)
    .background(TescamTheme.Colors.footage)
    .environment(\.colorScheme, .dark)
  }
}

private struct PreviewPanelCard: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState
  /// The stacked player supplies its height. All other layouts fill the proposed space.
  var fixedHeight: CGFloat? = nil
  /// The camera names step back from moving footage; the caller says when.
  var showsCaptions = true
  /// Takes the tap on the picture instead of opening or closing a camera.
  var onPictureTap: (() -> Void)?
  @State private var previewIsUnavailable = false
  /// A new number makes a new preview view, which sets itself up again.
  @State private var previewAttempt = 0
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { proxy in
      let height = fixedHeight ?? proxy.size.height

      ZStack(alignment: .topLeading) {
        RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous)
          .fill(TescamTheme.Colors.footage)
          .overlay(
            Group {
              if state.isDemo {
                if state.inspectedCamera != nil {
                  DemoVideoWallTile()
                } else {
                  DemoVideoWallPlaceholder(
                    cameras: state.gridPreviewCameras,
                    naturalSizes: state.currentPreviewNaturalSizes
                  )
                }
              } else {
                MetalPlayerView(
                  playback: state.playback,
                  cameraOrder: state.gridPreviewCameras,
                  previewLayoutMode: state.inspectedCamera == nil ? .grid : .focus,
                  focusedCamera: state.inspectedCamera,
                  naturalSizes: state.currentPreviewNaturalSizes,
                  suspendForExport: state.exporter.isExporting,
                  onSetUp: { [attempt = previewAttempt] isAvailable in
                    guard attempt == previewAttempt else { return }
                    previewIsUnavailable = !isAvailable
                    if !isAvailable { state.debugLog.record("the preview could not be set up", category: "preview") }
                  }
                )
                .id(previewAttempt)
              }
            }
            .growing(from: zoomOrigin, whenChanged: state.inspectedCamera)
            .clipShape(RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous))
          )

        cameraTileOverlay(size: CGSize(width: proxy.size.width, height: height))

        if previewIsUnavailable, !state.isDemo {
          PreviewUnavailableNotice(height: height) { previewAttempt += 1 }
            // Around the notice the picture's own taps and buttons work as always. On
            // it a tap does what one on the picture does in full screen.
            .contentShape(Rectangle())
            .onTapGesture { onPictureTap?() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }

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
    .frame(maxWidth: .infinity, maxHeight: fixedHeight == nil ? .infinity : nil)
    .frame(height: fixedHeight)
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
                  state.moveTimeEntry(to: nil)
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
          state.moveTimeEntry(to: nil)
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
      requestedProfile: .auto,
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
/// of the selection. Digits keep their width while the clock runs. It opens a picker
/// that goes to another recorded time.
private struct RecordingClockLabel: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState
  @State private var showsPicker = false

  var body: some View {
    let parts = RecordingClock.parts(overlayText: playbackUI.overlayText)
    Button {
      state.moveTimeEntry(to: nil)
      showsPicker = true
    } label: {
      HStack(spacing: TescamTheme.Spacing.xs) {
        Text("Recorded")
          .foregroundStyle(.secondary)
        Text(parts.date)
          .fontWeight(.semibold)
        Text(parts.time)
          .fontWeight(.semibold)
          .monospacedDigit()
        Image(systemName: "calendar")
          .imageScale(.small)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .font(.callout)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
      // The line is lower than a finger needs.
      .contentShape(Rectangle().inset(by: -10))
    }
    .buttonStyle(.plain)
    .disabled(state.clipSets.isEmpty)
    .help("Go to a recorded date and time")
    .accessibilityHint("Goes to a recorded date and time.")
    .accessibilityIdentifier("recording-clock")
    .popover(isPresented: $showsPicker) {
      RecordedTimePicker(state: state, isPresented: $showsPicker)
    }
  }
}

/// Moves the playhead to a recorded date and time, within what was recorded.
private struct RecordedTimePicker: View {
  let state: AppState
  @Binding var isPresented: Bool
  @State private var date: Date
  @State private var message: String?

  init(state: AppState, isPresented: Binding<Bool>) {
    self.state = state
    _isPresented = isPresented
    _date = State(initialValue: state.date(forGlobalSeconds: state.currentSeconds))
  }

  var body: some View {
    let first = state.clockCoverage.start ?? date
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.m) {
      DatePicker(
        "Go to",
        selection: $date,
        in: first...max(first, state.clockCoverage.end ?? first),
        displayedComponents: [.date, .hourAndMinute]
      )
      .environment(\.timeZone, state.indexTimeZone)
      .accessibilityIdentifier("recorded-time-picker")

      if let message {
        Text(message)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("recorded-time-message")
      }

      HStack {
        Spacer(minLength: 0)
        Button("Cancel", role: .cancel) { isPresented = false }
          .keyboardShortcut(.cancelAction)
        Button("Go") {
          message = state.goToRecordedTime(date)
          if message == nil { isPresented = false }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .accessibilityIdentifier("go-to-recorded-time")
      }
    }
    .padding(TescamTheme.Spacing.l)
    .frame(minWidth: 300)
    .onChange(of: date) { message = nil }
    #if os(iOS)
    .presentationDetents([.medium])
    #endif
  }
}

/// The In or Out field. Its text belongs to `TrimTimeEntry`, so whatever starts an
/// export applies it first.
private struct TrimTimeField: View {
  let title: String
  let field: TrimTimeEntry.Field
  let state: AppState
  @ObservedObject var entry: TrimTimeEntry
  var focus: FocusState<TrimTimeEntry.Field?>.Binding

  var body: some View {
    TextField(title, text: Binding(get: { entry.text(in: field) }, set: { entry.type($0, in: field) }))
      .monospacedDigit()
      .focused(focus, equals: field)
      .onSubmit { state.submitTypedTime(in: field) }
      .onKeyPress(.escape) {
        state.cancelTimeEntry()
        return .handled
      }
      .lineLimit(1)
      .minimumScaleFactor(0.72)
      .accessibilityLabel(field == .start ? "Export start" : "Export end")
      .accessibilityHint("Enter hours, minutes and seconds from the start, or a recorded date and time.")
      .accessibilityIdentifier(field == .start ? "trim-start-input" : "trim-end-input")
  }
}

/// Quick choices for the export range, each named for what it selects.
private struct RangePresets: View {
  @ObservedObject var state: AppState

  var body: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.tightGap) {
      button("Whole timeline", label: "The whole timeline", id: "range-whole-timeline") { state.setFullRange() }
      Text("Around the playhead")
        .font(.caption)
        .foregroundStyle(.secondary)
      HStack(spacing: TescamTheme.Spacing.tightGap) {
        button("1 min", label: "The minute at the playhead", id: "range-current-minute") { state.setCurrentMinuteRange() }
        button("5 min", label: "5 minutes around the playhead", id: "range-last-5m") { state.setRangeAroundPlayhead(minutes: 5) }
        button("15 min", label: "15 minutes around the playhead", id: "range-last-15m") { state.setRangeAroundPlayhead(minutes: 15) }
      }
    }
    .disabled(state.clipSets.isEmpty)
  }

  private func button(_ title: String, label: String, id: String, action: @escaping () -> Void) -> some View {
    Button {
      state.moveTimeEntry(to: nil)
      action()
    } label: {
      Text(title)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
    .buttonStyle(.bordered)
    .buttonSizing(.flexible)
    .help("Select \(label.prefix(1).lowercased() + label.dropFirst())")
    .accessibilityLabel(label)
    .accessibilityIdentifier(id)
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
  /// Not observed, like the time below: play and pause arrive through `state`.
  let playback: MultiCamPlaybackController
  let playbackUI: PlaybackUIState
  @ObservedObject var timeEntry: TrimTimeEntry
  @State private var timelineWindow = TimelineWindow()
  @FocusState private var focusedTrimField: TrimTimeEntry.Field?
  @AccessibilityFocusState private var exportActionFocused: ExportLayout?
  @State private var visibleExportLayout: ExportLayout = .wide
  @State private var showsDetailsPopover = false
  @State private var showsPlanPopover = false

  var body: some View {
    // The player layout offers this dock the height left after the picture's
    // minimum. Transport, rate, trim, selected duration and Export are in both
    // variants; only the camera, range and vehicle details move behind a button.
    // Notices or a small screen can leave less than that needs: then it scrolls.
    ViewThatFits(in: .vertical) {
      dock(detailsInline: true)
      dock(detailsInline: false)
      ScrollView(.vertical) {
        dock(detailsInline: false)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(.vertical, TescamTheme.Spacing.xs)
    .task(id: state.exportPlanKey) { await state.refreshExportPlanAfterSettling() }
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
    .timeEntryFocus($focusedTrimField, state: state, entry: timeEntry)
    .onChange(of: state.clockCoverage) { timelineWindow = TimelineWindow() }
  }

  private func dock(detailsInline: Bool) -> some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
      TimelinePanel(state: state, playbackUI: playbackUI, window: $timelineWindow)
      macControlStack(detailsInline: detailsInline)
    }
  }

  private var transportButtonCluster: some View {
    HStack(spacing: TescamTheme.Spacing.tightGap) {
      Button {
        state.moveTimeEntry(to: nil)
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
        state.moveTimeEntry(to: nil)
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
        state.moveTimeEntry(to: nil)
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

  /// Beside its own field: moves that end of the range to the playhead.
  private func markButton(_ field: TrimTimeEntry.Field) -> some View {
    let title = field == .start ? "Set start to playhead" : "Set end to playhead"
    return Button {
      state.moveTimeEntry(to: nil)
      if field == .start { state.setTrimStartAtPlayhead() } else { state.setTrimEndAtPlayhead() }
    } label: {
      Label(title, systemImage: field == .start ? "arrow.left.to.line" : "arrow.right.to.line")
        .labelStyle(.iconOnly)
    }
    .buttonStyle(.bordered)
    .disabled(state.clipSets.isEmpty)
    .help(title)
    .accessibilityLabel(field == .start ? "Set export start to playhead" : "Set export end to playhead")
    .accessibilityIdentifier(field == .start ? "set-trim-start-at-playhead" : "set-trim-end-at-playhead")
  }

  private var selectionLine: some View {
    HStack(alignment: .firstTextBaseline, spacing: TescamTheme.Spacing.m) {
      RecordingClockLabel(state: state, playbackUI: playbackUI)
      Spacer(minLength: 0)
      CoverageWarningLabel(report: state.coverageReport)
        .frame(maxWidth: 420, alignment: .trailing)
    }
  }

  /// Clock bounds, footage length and jumps of the selection, then any refused edit.
  /// What the whole recording holds is in the details.
  private var clockLines: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(state.selectionClockLine)
        .foregroundStyle(.primary)
        .accessibilityIdentifier("selection-clock")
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

  /// The panel scrolls inside its own height, so neither a long list nor the vehicle
  /// readings push the camera and range controls away or change which dock fits.
  private func cameraRangeAndVehicleDetails(panelHeight: CGFloat) -> some View {
    HStack(alignment: .top, spacing: TescamTheme.Spacing.s) {
      MacCameraToggleGrid(state: state, showsExportSummary: false)
        .frame(width: state.camerasDetected.count > 4 ? 242 : 156, alignment: .topLeading)

      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        RangePresets(state: state)
        OriginalClipsControl(state: state)
          .controlSize(.small)
      }
      .frame(width: 190, alignment: .topLeading)

      ClipInformationPanel(state: state, playbackUI: playbackUI, height: panelHeight)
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
        // Telemetry burn-in remains optional.
        Toggle("Engrave telemetry", isOn: $state.exportOverlayOptions.telemetryHUD)
          .toggleStyle(.switch)
          .fixedSize()
          .accessibilityIdentifier("engrave-telemetry-toggle")
          .accessibilityHint("Burns the telemetry HUD into the exported video.")

        if state.exportOverlayOptions.telemetryHUD, let plan = state.currentExportPlan {
          TelemetryPlacementDiagram(canvas: plan.canvas, mode: state.exportOverlayOptions.telemetryHUDMode, height: 26)
            .accessibilityIdentifier("telemetry-placement")
        }
        if state.exportOverlayOptions.telemetryHUD {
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
            .fixedSize(horizontal: false, vertical: true)
            .help(state.evidenceTimeZoneNote)
        }
      }

      selectionLine
      clockLines

      if detailsInline {
        cameraRangeAndVehicleDetails(panelHeight: 96)
      } else {
        HStack {
          Button {
            showsDetailsPopover = true
          } label: {
            Label("Cameras, range and vehicle", systemImage: "slider.horizontal.3")
          }
          .buttonStyle(.bordered)
          .popover(isPresented: $showsDetailsPopover, arrowEdge: .top) {
            cameraRangeAndVehicleDetails(panelHeight: 220)
              .padding(TescamTheme.Spacing.m)
              .frame(width: 680)
          }
          .accessibilityIdentifier("dock-details")
          Spacer(minLength: 0)
        }
      }
    }
  }

  private func controlTopRow(timeWidth: CGFloat, exportWidth: CGFloat, layout: ExportLayout) -> some View {
    HStack(spacing: TescamTheme.Spacing.s) {
      trimInputField("In", field: .start, width: timeWidth)
      markButton(.start)

      transportButtonCluster

      trimInputField("Out", field: .end, width: timeWidth)
      markButton(.end)

      Spacer(minLength: 0)

      if layout == .narrow {
        Picker("Codec", selection: $state.exportPreset) {
          Text("H.265").tag(ExportPreset.maxQualityHEVC)
          Text("H.264").tag(ExportPreset.maxQualityH264)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityIdentifier("codec-menu")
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

  private func trimInputField(_ title: String, field: TrimTimeEntry.Field, width: CGFloat) -> some View {
    HStack(spacing: TescamTheme.Spacing.tightGap) {
      Text(title)
        .foregroundStyle(.secondary)
      TrimTimeField(title: title, field: field, state: state, entry: timeEntry, focus: $focusedTrimField)
        .textFieldStyle(.roundedBorder)
        .multilineTextAlignment(.leading)
        .help("A time from the start, for example 0:12, or the recorded date and time, for example 2026-12-23 14:32:00")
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

      Picker("", selection: $state.exportPreset) {
        Text("H.265").tag(ExportPreset.maxQualityHEVC)
        Text("H.264").tag(ExportPreset.maxQualityH264)
      }
      .labelsHidden()
      .pickerStyle(.segmented)
      .frame(width: 132)
    }
  }

  private var exportButtonTitle: String {
    "Export"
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
  let playbackUI: PlaybackUIState
  /// The panel keeps this height and scrolls inside it.
  let height: CGFloat
  @State private var showsAllJumps = false
  @State private var panelID = UUID()

  var body: some View {
    GroupBox {
      ScrollView {
        content
      }
      .frame(height: height)
    } label: {
      Label("Coverage and vehicle", systemImage: "info.circle")
    }
    // Closing the popover leaves the Vehicle section open but unseen: no clip is read for it then.
    .onAppear { state.setVehiclePanel(panelID, isOnScreen: true) }
    .onDisappear { state.setVehiclePanel(panelID, isOnScreen: false) }
  }

  private var content: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
      // Coverage first, in words: what is missing, then what is merely noted.
      ForEach(state.coverageReport.items) { item in
        Label(item.text, systemImage: icon(for: item.severity))
          .font(.caption)
          .foregroundStyle(color(for: item.severity))
          .fixedSize(horizontal: false, vertical: true)
      }
      // The first joins in the selection: how much clock time each skips, between which times.
      ForEach(Array(state.selectedClockJumps.prefix(3).enumerated()), id: \.offset) { _, jump in
        jumpRow(jump)
      }
      Text("Whole recording: \(state.clockCoverageLine)")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("timeline-clock-coverage")
      if !state.clockCoverage.jumps.isEmpty {
        Button("Show all jumps") { showsAllJumps = true }
          .buttonStyle(.borderless)
          .font(.caption)
          .popover(isPresented: $showsAllJumps) { allJumps }
          .accessibilityIdentifier("show-all-jumps")
      }
      Text(exportHUDText)
        .font(.caption)
        .foregroundStyle(.secondary)

      // Vehicle readings stay out of the way until asked for.
      DisclosureGroup("Vehicle", isExpanded: $state.showsVehicleReadings) {
        VehicleReadings(state: state, playbackUI: playbackUI)
      }
      .font(.caption)
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }

  private var allJumps: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        ForEach(Array(state.clockCoverage.jumps.enumerated()), id: \.offset) { _, jump in
          jumpRow(jump)
        }
      }
      .padding(TescamTheme.Spacing.m)
    }
    .frame(width: 420, height: 320)
  }

  private func jumpRow(_ jump: ClockJump) -> some View {
    Text(state.jumpLabel(jump) + " (at \(formatHMS(jump.timelineSeconds)))")
      .font(.caption.monospacedDigit())
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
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

  private var exportHUDText: String {
    state.exportOverlayOptions.telemetryHUD ? "Telemetry is engraved in the export" : "Telemetry shows in the preview only"
  }
}

/// The readings at the playhead, on their own because they change while it moves.
private struct VehicleReadings: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // One status for all tiles: each shows the same reading.
      if let caveat = state.telemetryReading.caveat {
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
  }

  private var infoColumns: [GridItem] {
    [GridItem(.adaptive(minimum: 110), spacing: TescamTheme.Spacing.tightGap)]
  }

  private var speedText: String {
    state.telemetryReading.speedLabel(unit: state.exportOverlayOptions.speedUnit)
  }

  private var gpsText: String {
    state.telemetryReading.locationLabel
  }

  private var headingText: String {
    state.telemetryModel?.headingText ?? "--"
  }

  private var gearText: String {
    guard let model = state.telemetryModel else { return "--" }
    return model.brakeApplied ? "\(model.gear) / Brake" : model.gear
  }

  private var signalText: String {
    state.telemetryModel?.signalText ?? "--"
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

extension View {
  /// Keeps the cursor and the typed times in step: a field that loses the cursor is
  /// applied, and an accepted time or another control takes the cursor away.
  fileprivate func timeEntryFocus(
    _ focus: FocusState<TrimTimeEntry.Field?>.Binding, state: AppState, entry: TrimTimeEntry
  ) -> some View {
    onChange(of: focus.wrappedValue) { _, field in state.moveTimeEntry(to: field) }
      .onChange(of: entry.activeField) { _, field in
        if focus.wrappedValue != field { focus.wrappedValue = field }
      }
  }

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

/// The finished videos on a page of their own, for when no footage is open.
private struct FinishedVideosScreen: View {
  @ObservedObject var state: AppState

  var body: some View {
    let videos = state.openableExports
    List {
      if !videos.isEmpty {
        Section {
          ForEach(videos) { FinishedVideoRow(state: state, job: $0) }
        } footer: {
          Text("Open a video to save it to Files, share it or delete it. Unsaved videos are only in temporary storage on this device.")
        }
      }
    }
    .overlay {
      if videos.isEmpty { ContentUnavailableView("No Finished Videos", systemImage: "film") }
    }
    .navigationTitle("Finished Videos")
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// One finished video, of this launch or an earlier one: a tap opens it again to
/// save or share it, a swipe deletes it.
private struct FinishedVideoRow: View {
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
      if isSaved {
        Text("The copy you saved to Files stays.")
      } else if case .copyNotConfirmed? = state.exportTransfers[job.id] {
        Text("Tescam could not confirm that the copy in Files is whole. Open it before you delete this one.")
      } else {
        Text("It has not been saved to Files. To get it back you would have to export it again.")
      }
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
            Text("Black in the video")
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
    .help("Indicative place of the engraved telemetry panel, top left of the video")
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

/// The finished or partial video: a picture from it, its name, length and size, and
/// the recorded time it shows.
private struct ExportResultRow: View {
  let job: ExportJobSnapshot
  @State private var picture: CGImage?
  @State private var fileSize: Int?

  var body: some View {
    HStack(alignment: .top, spacing: TescamTheme.Spacing.m) {
      Rectangle()
        .fill(TescamTheme.Colors.footage)
        .overlay {
          if let picture {
            Image(decorative: picture, scale: 1)
              .resizable()
              .scaledToFit()
          }
        }
        .frame(width: 96, height: 72)
        .clipShape(.rect(cornerRadius: 4))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(job.outputURL.lastPathComponent)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("export-result-name")
        Text(facts)
          .font(.callout.monospacedDigit())
          .foregroundStyle(.secondary)
        if let recordedRange {
          Text(recordedRange)
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: job.outputURL) { await load() }
  }

  private var seconds: Double { job.savedDuration ?? job.totalDuration }

  private var facts: String {
    let size = fileSize.map { Int64($0).formatted(.byteCount(style: .file)) }
    return [seconds > 0 ? ClockText.length(seconds) : nil, size].compactMap { $0 }.joined(separator: " · ")
  }

  /// Only for a whole video: a partial one ends before the selection does.
  private var recordedRange: String? {
    let request = job.request
    // Of a video from an earlier launch only the time of the export is known.
    guard job.savedDuration == nil, request.trimEndDate > request.trimStartDate else { return nil }
    let zone = request.evidenceTimeZone
    let start = ClockText.timeOfDay(request.trimStartDate, timeZone: zone, withDate: true)
    let end = ClockText.timeOfDay(
      request.trimEndDate, timeZone: zone,
      withDate: ClockText.spansDays(request.trimStartDate, request.trimEndDate, timeZone: zone)
    )
    return "\(start) → \(end)"
  }

  private func load() async {
    let url = job.outputURL
    fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 288, height: 288)
    let time = CMTime(seconds: min(1, seconds / 2), preferredTimescale: 600)
    picture = try? await generator.image(at: time).image
  }
}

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

  /// Only while the job runs; an unfilled bar while a stop settles. An ended job
  /// shows its file instead, if there is one.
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
        if job.isTerminal, files.contains(job.outputURL) {
          Section {
            ExportResultRow(job: job)
          }
        }
        if !job.isTerminal {
          Section {
            progress(for: job)
          }
          Section {
            Button("Stop Export", role: .destructive) { asksToStop = true }
              .disabled(!job.presentation.cancelEnabled)
              .accessibilityIdentifier("stop-export")
          }
        }
        if job.canRetry {
          Section {
            Button("Try Again", systemImage: "arrow.clockwise") { exporter.retry(job) }
              .accessibilityIdentifier("retry-export")
          }
        }
        if job.isTerminal, !files.isEmpty {
          Section {
            Button {
              PlatformFileAccess.saveToFiles(
                files, from: presenter.viewController, checking: { state.exportCopyIsBeingChecked(for: job.id) }
              ) {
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
        }
        if !view.detail.isEmpty {
          Section {
            Text(view.detail)
              .font(.callout)
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        if job.isTerminal, files.contains(where: { $0 != job.outputURL }) {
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
        Button(job.movieIsComplete ? "Stop Evidence Files" : "Stop and Keep Partial Video", role: .destructive) {
          state.cancelExport()
        }
        Button("Keep Exporting", role: .cancel) {}
      } message: {
        Text(job.movieIsComplete
          ? ExportEvidenceNotes.stopKeepsWholeMovie(writesTelemetry: job.request.evidenceTelemetry)
          : "The footage rendered so far is kept as a partial video. If nothing has been rendered yet, nothing is saved.")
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

      if job.isTerminal {
        if job.savedOutputURLs.contains(job.outputURL) { ExportResultRow(job: job) }
      } else {
        progress(for: job)
      }

      // The result row names the video; its evidence files are listed here.
      let listsFiles = job.savedOutputURLs != [job.outputURL]
      let detail = job.presentation(placement: .current, transfer: nil, listsFiles: listsFiles).detail
      if !detail.isEmpty {
        ScrollView {
          Text(detail)
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 240)
      }

      // A sheet's actions sit at its bottom trailing edge on the Mac.
      HStack(spacing: TescamTheme.Spacing.s) {
        Spacer(minLength: 0)
        if job.isTerminal {
          let hasFiles = !job.savedOutputURLs.isEmpty
          Button(job.statusDismissLabel) {
            state.dismissExportStatus()
          }
          .keyboardShortcut(hasFiles ? .cancelAction : .defaultAction)
          .accessibilityIdentifier("dismiss-export-status")

          if job.canRetry {
            Button("Try Again") { exporter.retry(job) }
              .accessibilityIdentifier("retry-export")
          }
          if hasFiles {
            Button("Reveal File") {
              state.exporter.revealOutput(for: job)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
          }
        } else {
          // No Escape here: a stray key must not stop a long export. Command-Period does.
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

/// The timeline as every arrangement shows it: the track with clock times under it,
/// and for longer recordings a zoom with a bar that says which part is on the track.
private struct TimelinePanel: View {
  @ObservedObject var state: AppState
  let playbackUI: PlaybackUIState
  @Binding var window: TimelineWindow
  @State private var days: [TimelineDayChange] = []

  #if os(iOS)
  private static let zoomHeight = TescamTheme.Metrics.touchTarget
  private static let zoomWidth: CGFloat = 130
  #else
  private static let zoomHeight: CGFloat = 20
  private static let zoomWidth: CGFloat = 160
  #endif

  var body: some View {
    let total = max(state.totalDuration, 1)
    let maximumZoom = TimelineWindow.maximumZoom(total: total)
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
      TimelineTrack(state: state, playbackUI: playbackUI, window: $window, days: days)
        .frame(height: TimelineSelectionTrack.height)
      TimelineRuler(state: state, window: window, totalDuration: total, days: days)
      if maximumZoom > 2 {
        HStack(spacing: TescamTheme.Spacing.s) {
          if window.isZoomed {
            TimelineScroller(window: $window, total: total)
          } else {
            Spacer(minLength: 0)
          }
          zoomSlider(maximum: maximumZoom, total: total)
        }
        .frame(height: Self.zoomHeight)
      }
    }
    .onAppear { days = state.timelineDays() }
    .onChange(of: state.clockCoverage) { days = state.timelineDays() }
  }

  /// Every step doubles the zoom, so a long drive is as easy to enlarge as a short one.
  private func zoomSlider(maximum: Double, total: Double) -> some View {
    HStack(spacing: TescamTheme.Spacing.xs) {
      Image(systemName: "minus.magnifyingglass")
        .accessibilityHidden(true)
      Slider(
        value: Binding(
          get: { log2(window.zoom) },
          set: { step in window.setZoom(exp2(step), around: playbackUI.currentSeconds, total: total) }
        ),
        in: 0...log2(maximum)
      )
      .controlSize(.small)
      .help("Enlarge the timeline around the playhead")
      .accessibilityLabel("Timeline zoom")
      .accessibilityValue("\(String(format: "%.0f", window.zoom)) times")
      .accessibilityIdentifier("timeline-zoom")
      Image(systemName: "plus.magnifyingglass")
        .accessibilityHidden(true)
    }
    .foregroundStyle(.secondary)
    .frame(width: Self.zoomWidth)
  }
}

/// Which part of an enlarged timeline is on the track: a bar to drag and a button for
/// half a page either way.
private struct TimelineScroller: View {
  @Binding var window: TimelineWindow
  let total: Double
  /// Where the drag in progress began, and what the track showed then.
  @State private var drag: (origin: CGPoint, start: Double)?

  var body: some View {
    HStack(spacing: TescamTheme.Spacing.xs) {
      pageButton("Show earlier", systemImage: "chevron.left", pages: -0.5)
      GeometryReader { proxy in
        let width = Double(proxy.size.width)
        let thumb = min(width, max(28, width / window.zoom))
        let secondsPerPoint = (total - window.length(total: total)) / max(width - thumb, 1)
        let thumbX = window.start / max(secondsPerPoint, 1e-9)
        ZStack(alignment: .leading) {
          Capsule()
            .fill(TescamTheme.Colors.track)
            .frame(height: 6)
          Capsule()
            .fill(.secondary)
            .frame(width: CGFloat(thumb), height: 6)
            .offset(x: CGFloat(thumbX))
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { value in
              if drag?.origin != value.startLocation {
                let x = Double(value.startLocation.x)
                // A press beside the bar brings it under the pointer first.
                if x < thumbX || x > thumbX + thumb { window.move(to: (x - thumb / 2) * secondsPerPoint, total: total) }
                drag = (value.startLocation, window.start)
              }
              guard let drag else { return }
              window.move(to: drag.start + Double(value.translation.width) * secondsPerPoint, total: total)
            }
            .onEnded { _ in drag = nil }
        )
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Part of the timeline shown")
      .accessibilityValue("\(formatHMS(window.start)) to \(formatHMS(window.start + window.length(total: total)))")
      .accessibilityAdjustableAction { direction in
        switch direction {
        case .increment: turn(pages: 0.5)
        case .decrement: turn(pages: -0.5)
        @unknown default: break
        }
      }
      .accessibilityIdentifier("timeline-scroller")
      pageButton("Show later", systemImage: "chevron.right", pages: 0.5)
    }
  }

  private func pageButton(_ title: String, systemImage: String, pages: Double) -> some View {
    Button {
      turn(pages: pages)
    } label: {
      Label(title, systemImage: systemImage)
        .labelStyle(.iconOnly)
        .frame(width: 30)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .disabled(pages < 0 ? window.start <= 0 : window.start >= total - window.length(total: total) - 1e-6)
    .help(title)
  }

  private func turn(pages: Double) {
    window.move(to: window.start + window.length(total: total) * pages, total: total)
  }
}

/// Connects the track to the recording. It alone is evaluated again with each playback
/// tick, not the controls around it.
private struct TimelineTrack: View {
  @ObservedObject var state: AppState
  @ObservedObject var playbackUI: PlaybackUIState
  @Binding var window: TimelineWindow
  let days: [TimelineDayChange]

  var body: some View {
    let total = max(state.totalDuration, 1)
    TimelineSelectionTrack(
      currentSeconds: playbackUI.currentSeconds,
      selectedStartSeconds: state.trimStartSeconds,
      selectedEndSeconds: state.trimEndSeconds,
      jumps: state.clockCoverage.jumps,
      events: state.eventTriggers.triggerSeconds,
      days: days,
      window: window,
      totalDuration: total,
      startClock: { clock(state.trimStartDate, at: state.trimStartSeconds) },
      endClock: { clock(state.trimEndDate, at: state.trimEndSeconds.nextDown) },
      onSeekStart: {
        state.moveTimeEntry(to: nil)
        state.beginSeek()
      },
      onSeekChange: { seconds in
        playbackUI.currentSeconds = seconds
        state.liveSeek(to: seconds)
      },
      onSeekEnd: { state.endSeek() },
      onDragStart: {
        state.moveTimeEntry(to: nil)
        state.beginTrimDrag()
        return (state.trimStartSeconds, state.trimEndSeconds)
      },
      onDragChange: { start, end in state.updateTrimRange(startSeconds: start, endSeconds: end) },
      onDragEnd: { start, end in state.endTrimDrag(startSeconds: start, endSeconds: end) },
      onAdjustRange: { start, end in state.updateTrimRange(startSeconds: start, endSeconds: end) }
    )
    .onChange(of: playbackUI.currentSeconds) { old, new in
      var next = window
      next.follow(from: old, to: new, total: total)
      if next != window { window = next }
    }
  }

  /// "14:32:05", with the day before it when the recording has several.
  private func clock(_ date: Date, at seconds: Double) -> String {
    let time = ClockText.timeOfDay(date, timeZone: state.indexTimeZone)
    guard let day = days.last(where: { $0.seconds <= seconds }) else { return time }
    return "\(day.label) \(time)"
  }
}

/// The track itself. The playhead is moved in a lane of its own above it, the ends of
/// the selection on the track, so neither can take a drag meant for the other.
private struct TimelineSelectionTrack: View {
  /// Inset of the track inside the view; the ruler uses the same value so marks line up.
  static let trackInset: Double = 20
  #if os(iOS)
  private static let laneHeight = TescamTheme.Metrics.touchTarget
  private static let trackHeight = TescamTheme.Metrics.touchTarget
  private static let gripWidth = TescamTheme.Metrics.touchTarget
  private static let gripMark: CGFloat = 20
  /// How far a handle can be grabbed outside the selection; inside it is 12 points.
  private static let outerReach: Double = 32
  #else
  private static let laneHeight: CGFloat = 18
  private static let trackHeight: CGFloat = 36
  private static let gripWidth: CGFloat = 20
  private static let gripMark: CGFloat = 12
  private static let outerReach: Double = 16
  #endif
  static let height = laneHeight + trackHeight
  private static let coordinateSpaceName = "timeline-track"

  let currentSeconds: Double
  let selectedStartSeconds: Double
  let selectedEndSeconds: Double
  let jumps: [ClockJump]
  let events: [Double]
  let days: [TimelineDayChange]
  let window: TimelineWindow
  let totalDuration: Double
  /// Recorded clock times of the two ends of the selection.
  let startClock: () -> String
  let endClock: () -> String
  let onSeekStart: () -> Void
  let onSeekChange: (Double) -> Void
  let onSeekEnd: () -> Void
  /// Returns the range the drag begins with: a time that was being typed is in it.
  let onDragStart: () -> (start: Double, end: Double)
  let onDragChange: (Double, Double) -> Void
  let onDragEnd: (Double, Double) -> Void
  let onAdjustRange: (Double, Double) -> Void

  @State private var drag: ActiveDrag?
  /// SwiftUI resets this when a gesture is cancelled too, where `onEnded` never comes.
  @GestureState private var isTouching = false
  @FocusState private var focusedControl: AccessibleControl?

  var body: some View {
    GeometryReader { proxy in
      let geometry = TrimTrackGeometry(
        totalWidth: Double(proxy.size.width), inset: Self.trackInset, duration: totalDuration,
        windowStart: window.start, windowLength: window.length(total: totalDuration)
      )
      let trackWidth = CGFloat(geometry.trackWidth)
      let startX = CGFloat(geometry.x(forSeconds: selectedStartSeconds))
      let endX = CGFloat(geometry.x(forSeconds: selectedEndSeconds))
      let playheadX = CGFloat(geometry.x(forSeconds: currentSeconds))
      let reach = TrimTrackGeometry.handleReach(
        startX: Double(startX), endX: Double(endX), outerReach: Self.outerReach
      )
      let isFullRange = selectedStartSeconds <= 0.01 && selectedEndSeconds >= totalDuration - 0.01

      ZStack(alignment: .topLeading) {
        // The lane above the track always moves the playhead.
        Color.clear
          .frame(width: proxy.size.width, height: Self.laneHeight)
          .contentShape(Rectangle())
          .gesture(dragGesture(.scrub, geometry))
          .accessibilityHidden(true)

        RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
          .fill(TescamTheme.Colors.track)
          .frame(width: trackWidth, height: Self.trackHeight)
          .contentShape(Rectangle())
          .gesture(dragGesture(.scrub, geometry))
          .offset(x: CGFloat(Self.trackInset), y: Self.laneHeight)

        if endX > startX {
          RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
            .fill(TescamTheme.Colors.accentSoft)
            .frame(width: max(endX - startX, 1), height: Self.trackHeight)
            .overlay(
              RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
                .stroke(TescamTheme.Colors.accent, lineWidth: 1.2)
            )
            .contentShape(Rectangle())
            .gesture(selectionTapGesture(geometry))
            .simultaneousGesture(dragGesture(.selection, geometry, minimumDistance: 8))
            .offset(x: startX, y: Self.laneHeight)
            .allowsHitTesting(!isFullRange)
        }

        TimelineMarks(geometry: geometry, jumps: jumps, events: events, days: days)
          .frame(width: proxy.size.width, height: Self.trackHeight)
          .offset(y: Self.laneHeight)
          .allowsHitTesting(false)
          .accessibilityHidden(true)

        if geometry.shows(seconds: selectedStartSeconds) {
          handle(kind: .start, reach: reach.start)
            .gesture(dragGesture(.start, geometry))
            .offset(x: startX - CGFloat(reach.start.left), y: Self.laneHeight)
        }

        if geometry.shows(seconds: selectedEndSeconds) {
          handle(kind: .end, reach: reach.end)
            .gesture(dragGesture(.end, geometry))
            .offset(x: endX - CGFloat(reach.end.left), y: Self.laneHeight)
        }

        if geometry.shows(seconds: currentSeconds) {
          RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(TescamTheme.Colors.accent)
            .frame(width: 2, height: Self.height - Self.laneHeight / 2)
            .offset(x: playheadX - 1, y: Self.laneHeight / 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

          playheadGrip
            .gesture(dragGesture(.playhead, geometry))
            .offset(x: playheadX - Self.gripWidth / 2)
        }

        if let drag, drag.kind.movesRange {
          let halfWidth = min(130, geometry.totalWidth / 2)
          dragReadout(for: drag)
            .position(
              x: CGFloat(max(halfWidth, min(geometry.totalWidth - halfWidth, Double(startX + endX) / 2))),
              y: Self.laneHeight / 2
            )
            .allowsHitTesting(false)
        }
      }
      .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
      .coordinateSpace(name: Self.coordinateSpaceName)
    }
    .onChange(of: isTouching) {
      if !isTouching { finishDrag() }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("merged-timeline-track")
    .accessibilityLabel("Timeline")
    .accessibilityValue(formatHMS(currentSeconds))
  }

  /// The recorded time and the exact position while a handle or the selection is
  /// dragged, and how much slower than the pointer it moves.
  private func dragReadout(for drag: ActiveDrag) -> some View {
    let length = ClockText.length(selectedEndSeconds - selectedStartSeconds)
    let text: String
    switch drag.kind {
    case .start: text = "\(startClock()) · \(formatPreciseHMS(selectedStartSeconds)) · \(length)"
    case .end: text = "\(endClock()) · \(formatPreciseHMS(selectedEndSeconds)) · \(length)"
    case .selection, .playhead, .scrub: text = "\(startClock()) – \(endClock()) · \(length)"
    }
    return HStack(spacing: 6) {
      Text(text)
      if drag.fine.speed < 1 {
        Text(drag.fine.speed == 0.5 ? "½ speed" : drag.fine.speed == 0.25 ? "¼ speed" : "Fine")
          .foregroundStyle(.secondary)
      }
    }
    .font(.caption.monospacedDigit())
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(.regularMaterial, in: .rect(cornerRadius: 4))
    .fixedSize()
  }

  private func handle(kind: AccessibleControl, reach: (left: Double, right: Double)) -> some View {
    ZStack(alignment: .leading) {
      Color.clear.frame(width: CGFloat(reach.left + reach.right), height: Self.trackHeight)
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
    .contentShape(Rectangle())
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
    .focused($focusedControl, equals: kind)
    .onKeyPress(.leftArrow) { adjustHandle(kind, by: -1); return .handled }
    .onKeyPress(.rightArrow) { adjustHandle(kind, by: 1); return .handled }
    .help(kind == .start ? "Drag export start" : "Drag export end")
    #endif
  }

  /// The part of the playhead that is grabbed, clear of the handles below it.
  private var playheadGrip: some View {
    ZStack {
      Color.clear
      Circle()
        .fill(TescamTheme.Colors.accent)
        .frame(width: Self.gripMark, height: Self.gripMark)
        .shadow(color: .black.opacity(0.16), radius: 1, x: 0, y: 1)
    }
    .frame(width: Self.gripWidth, height: Self.laneHeight)
    .contentShape(Rectangle())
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
    .help("Drag playhead")
    #endif
  }

  private func adjustPlayhead(by seconds: Double) {
    onSeekStart()
    onSeekChange(max(0, min(totalDuration, currentSeconds + seconds)))
    onSeekEnd()
  }

  private func adjustHandle(_ kind: AccessibleControl, by seconds: Double) {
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
    case .playhead:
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

  private func selectionTapGesture(_ geometry: TrimTrackGeometry) -> some Gesture {
    SpatialTapGesture(coordinateSpace: .named(Self.coordinateSpaceName))
      .onEnded { value in
        guard drag == nil else { return }
        onSeekStart()
        onSeekChange(geometry.seconds(forX: Double(value.location.x)))
        onSeekEnd()
      }
  }

  private func dragGesture(
    _ kind: DragKind, _ geometry: TrimTrackGeometry, minimumDistance: CGFloat = 0
  ) -> some Gesture {
    DragGesture(minimumDistance: minimumDistance, coordinateSpace: .named(Self.coordinateSpaceName))
      .updating($isTouching) { _, isTouching, _ in isTouching = true }
      .onChanged { value in
        if drag == nil { startDrag(kind, at: value.startLocation, geometry) }
        guard drag?.kind == kind else { return }
        followDrag(to: value.location, geometry)
      }
      .onEnded { _ in
        if drag?.kind == kind { finishDrag() }
      }
  }

  private func startDrag(_ kind: DragKind, at location: CGPoint, _ geometry: TrimTrackGeometry) {
    let pointer = pointerSeconds(at: location, geometry)
    var range = (start: selectedStartSeconds, end: selectedEndSeconds)
    if kind.movesRange { range = onDragStart() } else { onSeekStart() }
    // Remember where on a grip it was picked up, so it does not jump to the pointer.
    let grabOffset: Double
    switch kind {
    case .start: grabOffset = pointer - range.start
    case .end: grabOffset = pointer - range.end
    case .playhead: grabOffset = pointer - currentSeconds
    case .selection: grabOffset = pointer
    case .scrub: grabOffset = 0
    }
    drag = ActiveDrag(
      kind: kind, startSeconds: range.start, endSeconds: range.end,
      grabOffsetSeconds: grabOffset, fine: FineDrag(pointer: pointer)
    )
  }

  private func followDrag(to location: CGPoint, _ geometry: TrimTrackGeometry) {
    guard var active = drag else { return }
    let away = max(-Double(location.y), Double(location.y - Self.height), 0)
    let moved = active.fine.move(pointer: pointerSeconds(at: location, geometry), distance: away) - active.grabOffsetSeconds
    drag = active
    // What is dragged stays on the part of the timeline that the track shows.
    let target = max(geometry.windowStart, min(moved, geometry.windowEnd, totalDuration))
    switch active.kind {
    case .playhead, .scrub:
      onSeekChange(target)
    case .start, .end:
      let range = TrimRules.draggedRange(
        active.kind == .start ? .start : .end,
        anchorStart: active.startSeconds,
        anchorEnd: active.endSeconds,
        pointerSeconds: target,
        totalDuration: totalDuration
      )
      onDragChange(range.start, range.end)
    case .selection:
      let range = TrimRules.movedRange(
        anchorStart: active.startSeconds, anchorEnd: active.endSeconds, delta: moved, totalDuration: totalDuration
      )
      onDragChange(range.start, range.end)
    }
  }

  private func finishDrag() {
    guard let active = drag else { return }
    drag = nil
    if active.kind.movesRange { onDragEnd(selectedStartSeconds, selectedEndSeconds) } else { onSeekEnd() }
  }

  /// The time under the pointer, also where it has left the track.
  private func pointerSeconds(at location: CGPoint, _ geometry: TrimTrackGeometry) -> Double {
    geometry.windowStart + geometry.seconds(forTranslation: Double(location.x) - Self.trackInset)
  }

  private enum DragKind {
    /// The playhead by its grip.
    case playhead
    /// The playhead from anywhere else on the lane or the track.
    case scrub
    case start
    case end
    case selection

    var movesRange: Bool {
      switch self {
      case .start, .end, .selection: return true
      case .playhead, .scrub: return false
      }
    }
  }

  private enum AccessibleControl: Hashable {
    case playhead, start, end
  }

  private struct ActiveDrag {
    let kind: DragKind
    let startSeconds: Double
    let endSeconds: Double
    let grabOffsetSeconds: Double
    var fine: FineDrag
  }
}

/// What lies on the track: events, a line where another day begins, and the joins
/// where the clock skips unrecorded time. A join is a notched line, not blank track,
/// because the skipped time takes no space.
private struct TimelineMarks: View {
  let geometry: TrimTrackGeometry
  let jumps: [ClockJump]
  let events: [Double]
  let days: [TimelineDayChange]

  var body: some View {
    Canvas { context, size in
      func line(at x: CGFloat) -> Path {
        var line = Path()
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: size.height))
        return line
      }
      for day in days where day.seconds > 0 && geometry.shows(seconds: day.seconds) {
        context.stroke(line(at: position(day.seconds)), with: .color(.secondary), lineWidth: 1)
      }
      for jump in jumps where geometry.shows(seconds: jump.timelineSeconds) {
        let x = position(jump.timelineSeconds)
        context.stroke(
          line(at: x), with: .color(TescamTheme.Colors.gapAccent.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2])
        )
        var notch = Path()
        notch.move(to: CGPoint(x: x - 3.5, y: 0))
        notch.addLine(to: CGPoint(x: x + 3.5, y: 0))
        notch.addLine(to: CGPoint(x: x, y: 5))
        notch.closeSubpath()
        context.fill(notch, with: .color(TescamTheme.Colors.gapAccent))
      }
      for seconds in events where geometry.shows(seconds: seconds) {
        let dot = Path(ellipseIn: CGRect(x: position(seconds) - 4, y: size.height - 11, width: 8, height: 8))
        context.fill(dot, with: .color(TescamTheme.Colors.eventMark))
        context.stroke(dot, with: .color(TescamTheme.Colors.surface), lineWidth: 1)
      }
    }
  }

  private func position(_ seconds: Double) -> CGFloat {
    CGFloat(geometry.x(forSeconds: seconds))
  }
}

/// Recorded clock times laid out with the same geometry as the selection track, so
/// each tick sits under the matching mark, and the date under the start of each day
/// when there are several. The end labels hang inward from their ticks.
private struct TimelineRuler: View {
  @ObservedObject var state: AppState
  let window: TimelineWindow
  let totalDuration: Double
  let days: [TimelineDayChange]

  private let labelWidth: CGFloat = 72

  var body: some View {
    GeometryReader { proxy in
      let geometry = TrimTrackGeometry(
        totalWidth: Double(proxy.size.width), inset: TimelineSelectionTrack.trackInset, duration: totalDuration,
        windowStart: window.start, windowLength: window.length(total: totalDuration)
      )
      let intervals = max(2, min(6, Int(geometry.trackWidth / 110)))
      ZStack(alignment: .topLeading) {
        ForEach(0...intervals, id: \.self) { index in
          mark(
            geometry,
            seconds: geometry.windowStart + window.length(total: totalDuration) * Double(index) / Double(intervals),
            alignment: index == 0 ? .leading : (index == intervals ? .trailing : .center)
          )
        }
        ForEach(Array(shownDays(geometry).enumerated()), id: \.offset) { _, day in
          Text(day.label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .fixedSize()
            .offset(x: day.x, y: 18)
        }
      }
    }
    .frame(height: days.isEmpty ? 18 : 34)
    .accessibilityHidden(true)
  }

  private func mark(_ geometry: TrimTrackGeometry, seconds: Double, alignment: Alignment) -> some View {
    let x = CGFloat(geometry.x(forSeconds: seconds))
    let left: CGFloat = alignment == .leading ? x : (alignment == .trailing ? x - labelWidth : x - labelWidth / 2)
    return ZStack(alignment: .topLeading) {
      Rectangle()
        .fill(.secondary.opacity(0.6))
        .frame(width: 1, height: 4)
        .offset(x: x - 0.5)
      Text(ClockText.timeOfDay(state.date(forGlobalSeconds: seconds), timeZone: state.indexTimeZone))
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(width: labelWidth, alignment: alignment)
        .offset(x: left, y: 4)
    }
  }

  /// The day at the left edge and each day that begins further right. A label without
  /// room gives way to the one that marks a change of day.
  private func shownDays(_ geometry: TrimTrackGeometry) -> [(label: String, x: CGFloat)] {
    var shown: [(label: String, x: CGFloat)] = []
    if let first = days.last(where: { $0.seconds <= geometry.windowStart }) {
      shown.append((first.label, CGFloat(geometry.inset)))
    }
    for day in days where day.seconds > geometry.windowStart && geometry.shows(seconds: day.seconds) {
      let x = min(CGFloat(geometry.x(forSeconds: day.seconds)), CGFloat(geometry.totalWidth) - labelWidth)
      if let last = shown.last, x - last.x < labelWidth {
        guard shown.count == 1 else { continue }
        shown.removeLast()
      }
      shown.append((day.label, x))
    }
    return shown
  }
}
