#if os(macOS)
import SwiftUI

struct MacLoadedWorkspace: View {
  @ObservedObject var state: AppState
  let playback: MultiCamPlaybackController
  let playbackUI: PlaybackUIState
  /// The window became too narrow while the event browser was open.
  @State private var reopensEventBrowser = false

  private var columnVisibility: Binding<NavigationSplitViewVisibility> {
    Binding(
      get: { state.isEventBrowserVisible ? .all : .detailOnly },
      set: { state.isEventBrowserVisible = $0 != .detailOnly }
    )
  }

  var body: some View {
    NavigationSplitView(columnVisibility: columnVisibility) {
      MacEventSidebar(state: state)
        .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
    } detail: {
      GeometryReader { proxy in
        MacTimelineWorkspace(
          state: state,
          playback: playback,
          playbackUI: playbackUI,
          loadedContentMaxWidth: max(980, proxy.size.width - TescamTheme.Metrics.contentPadding * 2)
        )
      }
      .toolbar {
        ToolbarItem {
          SourceMenuButton(state: state)
        }
      }
    }
    // In a narrow window the footage and its controls need the browser's column.
    // It can still be opened there, and comes back by itself when there is room.
    .onGeometryChange(for: Bool.self) { proxy in
      proxy.size.width < MacWindowGeometry.eventBrowserMinimumWidth
    } action: { isNarrow in
      if isNarrow {
        reopensEventBrowser = state.isEventBrowserVisible
        state.isEventBrowserVisible = false
      } else if reopensEventBrowser {
        reopensEventBrowser = false
        state.isEventBrowserVisible = true
      }
    }
  }
}

/// Stacks the player over its dock, sizing the picture from the camera plan's
/// shape and the dock's measured height (see `MacPlayerSizing`). The first subview
/// is the player, the second the dock. The dock is offered the height left after
/// the picture's minimum, so a dock that offers a compact variant (`ViewThatFits`)
/// folds its secondary details only when the window is short, and scrolls only when
/// the picture has given way too.
struct MacPlayerDockLayout: Layout {
  var aspect: CGFloat
  var maxContentWidth: CGFloat
  var spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1100, height: 700))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard subviews.count == 2 else { return }
    let contentWidth = min(bounds.width, maxContentWidth)
    let dockHeight = MacPlayerSizing.dockHeight(
      bounds: bounds.size,
      contentWidth: contentWidth,
      aspect: aspect,
      spacing: spacing
    ) { offered in
      subviews[1].sizeThatFits(ProposedViewSize(width: contentWidth, height: offered)).height
    }
    let arrangement = MacPlayerSizing.arrange(
      bounds: bounds.size,
      maxContentWidth: maxContentWidth,
      aspect: aspect,
      spacing: spacing,
      dockHeight: dockHeight
    )
    subviews[0].place(
      at: CGPoint(x: bounds.minX + arrangement.playerOrigin.x, y: bounds.minY + arrangement.playerOrigin.y),
      anchor: .topLeading,
      proposal: ProposedViewSize(arrangement.player)
    )
    subviews[1].place(
      at: CGPoint(x: bounds.minX + arrangement.dockOrigin.x, y: bounds.minY + arrangement.dockOrigin.y),
      anchor: .topLeading,
      proposal: ProposedViewSize(width: arrangement.dockSize.width, height: arrangement.dockSize.height)
    )
  }
}

struct MacEventSidebar: View {
  @ObservedObject var state: AppState
  @FocusState private var isSearchFocused: Bool

  var body: some View {
    EventBrowserList(state: state, showsSource: true)
      .searchable(text: $state.eventSearchText, prompt: "Search Events")
      .searchFocused($isSearchFocused)
      .onChange(of: state.isEventSearchRequested, initial: true) { _, isRequested in
        guard isRequested else { return }
        state.isEventSearchRequested = false
        isSearchFocused = true
      }
  }
}
#endif
