import SwiftUI

/// The event list shared by every arrangement: Mac sidebar, wide iPad sidebar and
/// the narrow-screen sheet. Sorting, the type filter and the rows come from the
/// one event model in `AppState`; a deliberate selection seeks to the event.
struct EventBrowserList: View {
  @ObservedObject var state: AppState
  /// Runs after a deliberate selection (the narrow sheet closes itself here).
  var onActivate: () -> Void = {}
  /// Adds the source summary above the events (the Mac sidebar has the room).
  var showsSource = false

  var body: some View {
    let events = state.filteredEventSummaries
    let emptyState = EventListEmptyState.resolve(
      total: state.eventSummaries.count,
      visible: events.count,
      query: state.eventSearchText,
      reason: state.eventReasonFilter
    )

    let times = EventTimeLabels.labels(for: events, timeZone: state.indexTimeZone)
    let triggers = state.eventTriggers

    ScrollViewReader { proxy in
      List(selection: selection(in: events)) {
        if showsSource {
          sourceSection
        }

        if emptyState != .noEvents {
          filterSection(visibleCount: events.count)
        }

        Section {
          switch emptyState {
          case .hasRows:
            ForEach(events) { event in
              EventBrowserRow(
                event: event,
                eventsRevision: state.eventsRevision,
                timeText: times[event.id] ?? "",
                timeZone: state.indexTimeZone,
                isOutsideClips: triggers.isOutsideClips(event)
              )
              .tag(event.id)
              .id(event.id)
            }
          case .noEvents:
            ContentUnavailableView("No events", systemImage: "calendar", description: Text(emptyState.message))
              .selectionDisabled()
          case .noMatches:
            Label {
              Text(emptyState.message)
                .foregroundStyle(.secondary)
            } icon: {
              Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
            }
            .selectionDisabled()
            if emptyState.canReset {
              Button("Clear search and filters") {
                state.eventSearchText = ""
                state.eventReasonFilter = "all"
              }
              .selectionDisabled()
            }
          }
        }
      }
      #if os(macOS)
      .listStyle(.sidebar)
      #endif
      // Return or a double click on the selected row seeks again, so an event the
      // playhead has already passed can be returned to.
      .contextMenu(forSelectionType: String.self) { ids in
        if let id = ids.first, let event = events.first(where: { $0.id == id }) {
          Button("Select event for export", systemImage: "scissors") {
            state.jumpToEvent(event)
            state.selectEventRange(event)
            onActivate()
          }
        }
      } primaryAction: { ids in
        guard let id = ids.first, let event = events.first(where: { $0.id == id }) else { return }
        state.jumpToEvent(event)
        onActivate()
      }
      // The selection stays visible when the browser is hidden and reopened.
      .onAppear { scrollToSelection(proxy) }
    }
    .accessibilityIdentifier("event-browser")
  }

  private func filterSection(visibleCount: Int) -> some View {
    Section {
      Picker("Sort", selection: $state.eventSortMode) {
        ForEach(TescamEventSortMode.allCases) { mode in
          Text(mode.displayName).tag(mode)
        }
      }

      Picker("Type", selection: Binding(
        get: { state.eventReasonFilter == "all" ? "All" : state.eventReasonFilter },
        set: { state.eventReasonFilter = $0 == "All" ? "all" : $0 }
      )) {
        ForEach(state.eventReasonOptions, id: \.self) { reason in
          Text(reason).tag(reason)
        }
      }

      #if os(macOS)
      SelectEventButton(state: state)
      #endif
    } header: {
      Text("Events")
    } footer: {
      Text(EventListText.count(visibleCount, query: state.eventSearchText, reason: state.eventReasonFilter))
    }
    .selectionDisabled()
  }

  private var sourceSection: some View {
    Section("Source") {
      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text(state.isDemo ? "Demo" : (state.rootURL?.lastPathComponent ?? "Tescam"))
            .lineLimit(1)
          Text(SourceText.counts(spans: state.clipSets.count, clips: state.totalMergedFileCount))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      } icon: {
        Image(systemName: state.isDemo ? "play.rectangle" : "externaldrive")
      }
      .help(state.isDemo ? "Demo: sample footage, not a recording" : state.sourceSummary)

      Label {
        VStack(alignment: .leading, spacing: 2) {
          Text(state.scanDateRangeSummary)
            .lineLimit(1)
          Text(state.scanDurationSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      } icon: {
        Image(systemName: "calendar")
      }
    }
    .selectionDisabled()
  }

  private func selection(in events: [TescamEventSummary]) -> Binding<String?> {
    Binding(
      get: { state.currentEvent?.id },
      set: { id in
        guard let id, id != state.currentEvent?.id, let event = events.first(where: { $0.id == id }) else { return }
        state.jumpToEvent(event)
        onActivate()
      }
    )
  }

  private func scrollToSelection(_ proxy: ScrollViewProxy) {
    guard let id = state.currentEvent?.id else { return }
    DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
  }
}

/// The picture of an event row, together with what it was read for. A reload can put
/// another picture at the same path, so the path alone does not say whether the
/// picture or its failure still counts.
nonisolated struct EventRowPicture {
  nonisolated struct Source: Equatable {
    let file: URL?
    let eventsRevision: Int
  }

  private var loaded: (source: Source, image: CGImage?)?

  /// `image` is nil when the file could not be read.
  mutating func finish(_ image: CGImage?, for source: Source) {
    loaded = (source, image)
  }

  /// Nil until the picture of this very source has been read.
  func image(for source: Source) -> CGImage? {
    loaded?.source == source ? loaded?.image : nil
  }

  /// A row keeps the place of a picture that is still being read, but not of one
  /// that is missing or unreadable.
  func hasPlace(for source: Source) -> Bool {
    guard source.file != nil else { return false }
    return loaded?.source != source || loaded?.image != nil
  }
}

struct EventBrowserRow: View {
  let event: TescamEventSummary
  /// Changes when a scan is taken over; the picture is then read again.
  let eventsRevision: Int
  /// Minutes, with the date or seconds added where minutes alone would collide.
  let timeText: String
  let timeZone: TimeZone
  /// The event's own footage does not show its recorded time.
  let isOutsideClips: Bool

  @State private var picture = EventRowPicture()

  private static let pictureSize = CGSize(width: 56, height: 42)

  private var pictureSource: EventRowPicture.Source {
    EventRowPicture.Source(file: event.thumbnailURL, eventsRevision: eventsRevision)
  }

  var body: some View {
    HStack(spacing: TescamTheme.Spacing.s) {
      if picture.hasPlace(for: pictureSource) {
        pictureFrame
      }
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        Text(event.locationTitle)
          .lineLimit(1)
        Text("\(EventListText.time(timeText, of: event)) · \(event.reasonTitle)")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        if let note = EventListText.note(for: event, isOutsideClips: isOutsideClips) {
          Text(note)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .task(id: pictureSource) { await loadPicture(for: pictureSource) }
    // Pointer help carries the full text the row clips.
    .help("\(event.locationTitle), \(EventListText.fullTime(of: event, timeZone: timeZone)), \(event.reasonTitle)")
    .accessibilityIdentifier("event-row")
  }

  private var pictureFrame: some View {
    Rectangle()
      .fill(.quaternary)
      .overlay {
        if let image = picture.image(for: pictureSource) {
          Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFill()
        }
      }
      .frame(width: Self.pictureSize.width, height: Self.pictureSize.height)
      .clipShape(RoundedRectangle(cornerRadius: 4))
      .accessibilityHidden(true)
  }

  /// Reads and decodes the picture away from the main thread. One that cannot be
  /// read leaves the row as it is without a picture.
  private func loadPicture(for source: EventRowPicture.Source) async {
    guard let file = source.file else { return }
    let maxPixels = Int(Self.pictureSize.width) * 3
    let loaded = await Task.detached(priority: .utility) {
      TelemetryProcessor.eventPicture(at: file, maxPixels: maxPixels)
    }.value
    guard !Task.isCancelled else { return }
    picture.finish(loaded, for: source)
  }
}

/// Puts the footage around the current event in the export range. Hidden for a
/// source without events.
struct SelectEventButton: View {
  @ObservedObject var state: AppState

  var body: some View {
    if !state.eventSummaries.isEmpty {
      Button("Select event for export", systemImage: "scissors") {
        state.selectEventRange(state.currentEvent)
      }
      .disabled(state.currentEvent == nil)
      .help("Sets the export range from 30 seconds before the current event to 30 seconds after it")
      .accessibilityHint("Sets the export range from 30 seconds before the current event to 30 seconds after it")
      .accessibilityIdentifier("range-event")
    }
  }
}

#if os(iOS)
/// The event browser for iPhone, stacked iPad and a hidden sidebar: a dismissible
/// sheet with the search field. Closing it leaves playback and trim untouched.
struct EventBrowserSheet: View {
  @ObservedObject var state: AppState
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      EventBrowserList(state: state, onActivate: { dismiss() })
        .searchable(text: $state.eventSearchText, prompt: "Search Events")
        .navigationTitle("Events")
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

/// The event browser as a removable column beside the player where the window is wide.
struct EventBrowserSidebar: View {
  @ObservedObject var state: AppState

  var body: some View {
    NavigationStack {
      EventBrowserList(state: state)
        .searchable(text: $state.eventSearchText, prompt: "Search Events")
        .navigationTitle("Events")
        .navigationBarTitleDisplayMode(.inline)
    }
  }
}

#endif

/// The compact source menu: another folder, reload, and the way back from Demo.
struct SourceMenuButton: View {
  @ObservedObject var state: AppState

  var body: some View {
    let menu = state.sourceMenuState
    Menu {
      Button("Choose Another Folder…", systemImage: "folder") { state.chooseFolder() }
        .disabled(!menu.canChooseSource)
      Button("Reload", systemImage: "arrow.clockwise") { state.reloadSources() }
        .disabled(!menu.canReload)
      if state.isDemo {
        Button("Return from Demo", systemImage: "arrow.uturn.backward") { state.leaveDemo() }
          .disabled(!menu.canReturnFromDemo)
      }
      if let reason = menu.chooseUnavailableReason ?? menu.reloadUnavailableReason {
        Divider()
        Text(reason)
      }
      Divider()
      AppHelpLinks(state: state)
    } label: {
      Label(title, systemImage: state.isDemo ? "play.rectangle" : "externaldrive")
        .lineLimit(1)
    }
    .menuIndicator(.visible)
    // The title is clipped to the toolbar; the full path is on the pointer help.
    .help(state.isDemo ? "Demo: sample footage, not a recording" : state.sourceSummary)
    .accessibilityIdentifier("source-menu")
  }

  private var title: String {
    SourceMenuState.title(isDemo: state.isDemo, folderName: state.rootURL?.lastPathComponent, sourceCount: state.sourceURLs.count)
  }
}
