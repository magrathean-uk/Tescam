#if os(iOS)
import SwiftUI
@main
struct TescamIPadApp: App {
  @StateObject private var state = AppState()
  @Environment(\.scenePhase) private var scenePhase

  init() {
    TescamTelemetry.start()
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(state)
        .sheet(isPresented: $state.isSupportPresented) {
          SupportSheet(exporter: state.exporter)
        }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        TescamTelemetry.sceneBecameActive()
        state.recheckExportPlan()
      }
      if phase != .inactive { state.sceneMoved(toBackground: phase == .background) }
      if phase == .background { state.exporter.stopForBackground() }
      // Before the pause below: the end of a seek can start playback again.
      if phase != .active { state.leaveForeground() }
      // Stop the playback tick + Metal redraw when leaving the foreground so a
      // backgrounded app isn't burning CPU/battery on a hidden video.
      if phase != .active, state.playback.isPlaying {
        state.togglePlay()
      }
    }
    .commands {
      CommandMenu("Playback") {
        Button("Play/Pause") {
          state.togglePlay()
        }
        .keyboardShortcut(.space, modifiers: [])
        .disabled(!isEnabled(.togglePlay))

        Button("Back 5s") {
          state.stepPlayback(by: -5)
        }
        // Command chords, as on the Mac: bare arrows belong to the focused
        // list or text field, so they are not global shortcuts.
        .keyboardShortcut(.leftArrow, modifiers: [.command])
        .disabled(!isEnabled(.stepBack))

        Button("Forward 5s") {
          state.stepPlayback(by: 5)
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command])
        .disabled(!isEnabled(.stepForward))

        Button("Next Event") {
          state.jumpToNextEvent(direction: 1)
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
        .disabled(!isEnabled(.nextEvent))

        Button("Previous Event") {
          state.jumpToNextEvent(direction: -1)
        }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
        .disabled(!isEnabled(.previousEvent))

        Button("Playback Speed") {
          state.cyclePlaybackRate()
        }
        .keyboardShortcut("]", modifiers: [])
        .disabled(!isEnabled(.togglePlay))
      }
      CommandGroup(replacing: .help) {
        AppHelpLinks(state: state)
          .disabled(commandContext.isSheetPresented)
      }
    }
  }

  private func isEnabled(_ command: MacCommand) -> Bool {
    MacCommandAvailability.isEnabled(command, in: commandContext)
  }

  private var commandContext: MacCommandContext {
    MacCommandContext(
      hasClips: !state.clipSets.isEmpty,
      isDemo: state.isDemo,
      hasSource: !state.sourceURLs.isEmpty,
      isExporting: state.exporter.isExporting,
      isIndexing: state.isIndexing,
      canGoToPreviousEvent: state.canJumpToEvent(direction: -1),
      canGoToNextEvent: state.canJumpToEvent(direction: 1),
      isSheetPresented: state.exporter.isExporting || state.exporter.isStatusPresented
        || state.isEventBrowserPresented || state.isSupportPresented || state.isFileImporterPresented
    )
  }
}

/// What a support request needs: the version, where to write, and the last export
/// log, which is shown in full before it can be shared.
private struct SupportSheet: View {
  let exporter: NativeExportController
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        Section {
          LabeledContent("Version", value: AppHelp.versionText())
            .textSelection(.enabled)
            .accessibilityIdentifier("app-version")
          NavigationLink("Export Log") { ExportLogView(exporter: exporter) }
            .accessibilityIdentifier("export-log")
        }

        Section {
          Link("Email Support", destination: AppHelp.supportURL)
          Link("Website", destination: AppHelp.websiteURL)
          Link("Privacy Notice", destination: AppHelp.privacyURL)
        } footer: {
          // To copy, where no mail app is set up.
          Text(AppHelp.supportAddress)
            .textSelection(.enabled)
        }

        Section("Missing Clips") {
          Text(EncryptedClipsText.support)
            .font(.callout)
            .accessibilityIdentifier("missing-clips-help")
        }

        Section {
          NavigationLink("Acknowledgements") {
            AcknowledgementsView()
              .navigationTitle("Acknowledgements")
              .navigationBarTitleDisplayMode(.inline)
          }
        }
      }
      .navigationTitle("About and Support")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }
}

private struct ExportLogView: View {
  let exporter: NativeExportController
  @State private var text = ""

  var body: some View {
    Group {
      if text.isEmpty {
        ContentUnavailableView(
          "No export log yet", systemImage: "doc.text", description: Text("The log of your last export appears here.")
        )
      } else {
        List {
          Section {
            // One row per line: a long log is laid out only as far as it is read.
            ForEach(Array(text.split(separator: "\n").enumerated()), id: \.offset) { _, line in
              Text(verbatim: String(line))
                .font(.footnote.monospaced())
                .listRowSeparator(.hidden)
            }
          } header: {
            Text("This log contains file names and recording times. Read it before you share it.")
              .textCase(nil)
          }
        }
        .listStyle(.plain)
      }
    }
    .navigationTitle("Export Log")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        ShareLink(item: text)
          .disabled(text.isEmpty)
          .accessibilityIdentifier("share-export-log")
      }
    }
    .onAppear { text = exporter.savedLogText }
  }
}
#endif
