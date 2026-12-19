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
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { TescamTelemetry.sceneBecameActive() }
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

        Button("Back 5s") {
          state.stepPlayback(by: -5)
        }
        // Command chords, as on the Mac: bare arrows belong to the focused
        // list or text field, so they are not global shortcuts.
        .keyboardShortcut(.leftArrow, modifiers: [.command])

        Button("Forward 5s") {
          state.stepPlayback(by: 5)
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command])

        Button("Next Event") {
          state.jumpToNextEvent(direction: 1)
        }
        .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
        .disabled(!state.canJumpToEvent(direction: 1))

        Button("Previous Event") {
          state.jumpToNextEvent(direction: -1)
        }
        .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
        .disabled(!state.canJumpToEvent(direction: -1))

        Button("Playback Speed") {
          state.cyclePlaybackRate()
        }
        .keyboardShortcut("]", modifiers: [])
      }
    }
  }
}
#endif
