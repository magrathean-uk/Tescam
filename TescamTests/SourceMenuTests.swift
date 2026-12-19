import Foundation
import Testing
@testable import Tescam

struct SourceMenuStateTests {
  private func menu(demo: Bool = false, source: Bool = true, exporting: Bool = false, indexing: Bool = false) -> SourceMenuState {
    SourceMenuState(isDemo: demo, hasSource: source, isExporting: exporting, isIndexing: indexing)
  }

  @Test func aLoadedFolderCanBeReplacedAndReloaded() {
    let state = menu()
    #expect(state.canChooseSource)
    #expect(state.canReload)
    #expect(!state.canReturnFromDemo)
    #expect(state.chooseUnavailableReason == nil)
    #expect(state.reloadUnavailableReason == nil)
  }

  @Test func demoOffersAnotherFolderAndTheWayBackButNoReload() {
    let state = menu(demo: true, source: false)
    #expect(state.canChooseSource)
    #expect(state.canReturnFromDemo)
    #expect(!state.canReload)
    #expect(state.reloadUnavailableReason?.contains("Demo") == true)
  }

  @Test func sourceChangesAreUnavailableDuringAnExportAndSaySo() {
    for demo in [false, true] {
      let state = menu(demo: demo, source: !demo, exporting: true)
      #expect(!state.canChooseSource)
      #expect(!state.canReload)
      #expect(!state.canReturnFromDemo)
      #expect(state.chooseUnavailableReason?.contains("export") == true)
      #expect(state.reloadUnavailableReason?.contains("export") == true)
    }
  }

  @Test func reloadWaitsForARunningScanButAnotherFolderStaysChoosable() {
    let state = menu(indexing: true)
    #expect(state.canChooseSource)
    #expect(!state.canReload)
    #expect(state.reloadUnavailableReason?.contains("scan") == true)
  }

  @Test func reloadExplainsWhenNothingIsLoaded() {
    let state = menu(source: false)
    #expect(!state.canReload)
    #expect(state.reloadUnavailableReason != nil)
  }

  @Test func theMenuTitleNamesDemoTheFolderOrTheCount() {
    #expect(SourceMenuState.title(isDemo: true, folderName: "x", sourceCount: 0) == "Demo")
    #expect(SourceMenuState.title(isDemo: false, folderName: "Drive", sourceCount: 1) == "Drive")
    #expect(SourceMenuState.title(isDemo: false, folderName: "Drive", sourceCount: 3) == "Drive + 2 more")
    #expect(SourceMenuState.title(isDemo: false, folderName: nil, sourceCount: 0) == "Source")
  }
}

struct EventBrowserStateTests {
  @Test func emptyResultsExplainWhetherTheSourceHasNoEventsOrTheFilterHidesThem() {
    #expect(EventListEmptyState.resolve(total: 3, visible: 2, query: "x", reason: "all") == .hasRows)
    #expect(EventListEmptyState.resolve(total: 0, visible: 0, query: "", reason: "all") == .noEvents)
    #expect(!EventListEmptyState.noEvents.canReset)
    let searched = EventListEmptyState.resolve(total: 3, visible: 0, query: " main ", reason: "all")
    #expect(searched.canReset)
    #expect(searched.message.contains("main"))
    let filtered = EventListEmptyState.resolve(total: 3, visible: 0, query: "", reason: "Sentry")
    #expect(filtered.canReset)
    #expect(filtered.message.contains("Sentry"))
    let both = EventListEmptyState.resolve(total: 3, visible: 0, query: "q", reason: "Sentry")
    #expect(both.message.contains("Sentry") && both.message.contains("q"))
  }

  @Test func theBrowserIsASidebarOnlyInAWideSideColumn() {
    #expect(EventBrowserPlacement.resolve(isSideColumn: true, windowWidth: 1366) == .sidebar)
    #expect(EventBrowserPlacement.resolve(isSideColumn: true, windowWidth: 900) == .sheet)
    #expect(EventBrowserPlacement.resolve(isSideColumn: false, windowWidth: 1366) == .sheet)
    #expect(EventBrowserPlacement.resolve(isSideColumn: false, windowWidth: 390) == .sheet)
  }
}

@MainActor
struct DemoSourceTests {
  @Test func leavingDemoReturnsToTheEmptyStartScreen() {
    let state = AppState()
    state.loadDemoTimeline()
    defer { state.playback.stop() }
    #expect(state.isDemo)
    #expect(!state.clipSets.isEmpty)
    #expect(state.sourceMenuState.canReturnFromDemo)
    state.eventSearchText = "x"
    state.leaveDemo()
    #expect(!state.isDemo)
    #expect(state.clipSets.isEmpty)
    #expect(state.eventSummaries.isEmpty)
    #expect(state.totalDuration == 0)
    #expect(state.currentEvent == nil)
    #expect(state.eventSearchText.isEmpty)
    #expect(!state.sourceMenuState.canReturnFromDemo)
  }

  @Test func leavingDemoDoesNothingOutsideDemo() {
    let state = AppState()
    state.leaveDemo()
    #expect(!state.isDemo)
    #expect(state.clipSets.isEmpty)
  }
}
