import SwiftUI

/// Scan progress as a title, a count and, once the total is known, a determinate bar.
struct ScanProgressContent: View {
  let progress: ScanProgress?

  var body: some View {
    let progress = progress ?? .starting
    VStack(spacing: TescamTheme.Spacing.s) {
      if let fraction = progress.fraction {
        ProgressView(value: fraction)
          .progressViewStyle(.linear)
      } else {
        ProgressView()
          .progressViewStyle(.linear)
      }
      Text(progress.detail)
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("indexing-count")
    }
    .frame(maxWidth: 320)
  }
}

/// A replacement scan over a timeline that keeps working until the scan succeeds.
struct ScanProgressBanner: View {
  let state: AppState
  @ObservedObject var scan: ScanStatus

  var body: some View {
    let progress = scan.progress ?? .starting
    layout {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        Text(progress.title)
          .font(.subheadline.weight(.semibold))
        ScanProgressContent(progress: progress)
      }
      #if os(macOS)
      Spacer(minLength: 0)
      #endif
      Text("The current timeline stays until the new one is ready.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        #if os(macOS)
        .frame(maxWidth: 220, alignment: .trailing)
        #endif
      Button("Cancel", role: .cancel) { state.cancelScan() }
        .buttonStyle(.bordered)
        .accessibilityLabel("Cancel Scan")
        .accessibilityIdentifier("cancel-scan")
    }
    .padding(TescamTheme.Spacing.m)
    .background(.regularMaterial, in: .rect(cornerRadius: TescamTheme.Metrics.compactCorner))
    .padding(TescamTheme.Spacing.s)
    .accessibilityIdentifier("scan-progress-banner")
  }

  /// Side by side over the Mac window; stacked in the controls on iPhone and iPad,
  /// which are never wide enough for both.
  private var layout: AnyLayout {
    #if os(macOS)
    AnyLayout(HStackLayout(spacing: TescamTheme.Spacing.m))
    #else
    AnyLayout(VStackLayout(alignment: .leading, spacing: TescamTheme.Spacing.xs))
    #endif
  }
}

/// Says what did not open, of the previous folders or of a new choice, and offers the way back.
struct RestorationBanner: View {
  @ObservedObject var state: AppState
  let report: RestorationReport

  var body: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
      Label(report.title, systemImage: "exclamationmark.triangle")
        .font(.subheadline.weight(.semibold))
      Text(report.message)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Choose Folder…") { state.chooseFolder() }
          .disabled(state.exporter.isExporting)
        if report.canTryAgain {
          Button("Try Again") { state.retryRestoration() }
            .disabled(state.exporter.isExporting || state.isIndexing)
        }
        Button("Dismiss") { state.dismissRestorationReport() }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
    }
    .padding(TescamTheme.Spacing.m)
    .frame(maxWidth: 520, alignment: .leading)
    .background(.regularMaterial, in: .rect(cornerRadius: TescamTheme.Metrics.compactCorner))
    .padding(TescamTheme.Spacing.s)
    .accessibilityIdentifier("restoration-banner")
  }
}

/// Says that the timeline lacks recordings the car encrypted, and what can be done.
struct EncryptedClipsBanner: View {
  @ObservedObject var state: AppState
  let count: Int

  var body: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.s) {
      Label(EncryptedClipsText.noticeTitle(count: count), systemImage: "lock")
        .font(.subheadline.weight(.semibold))
      Text(EncryptedClipsText.waysOut(count: count))
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Button("Dismiss") { state.dismissEncryptedClipNotice() }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
    .padding(TescamTheme.Spacing.m)
    .frame(maxWidth: 520, alignment: .leading)
    .background(.regularMaterial, in: .rect(cornerRadius: TescamTheme.Metrics.compactCorner))
    .padding(TescamTheme.Spacing.s)
    .accessibilityIdentifier("encrypted-clips-banner")
  }
}

/// Shown over the window only while something is being dragged onto it.
struct DropTargetOverlay: View {
  var body: some View {
    RoundedRectangle(cornerRadius: TescamTheme.Metrics.cardCorner, style: .continuous)
      .strokeBorder(.tint, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
      .background(.tint.opacity(0.08), in: .rect(cornerRadius: TescamTheme.Metrics.cardCorner))
      .overlay {
        Label("Drop to open these recordings", systemImage: "square.and.arrow.down")
          .font(.title3.weight(.semibold))
          .padding(TescamTheme.Spacing.l)
          .background(.regularMaterial, in: .capsule)
      }
      .padding(TescamTheme.Spacing.s)
      .allowsHitTesting(false)
      .accessibilityIdentifier("drop-target-overlay")
  }
}

/// Keeps Demo identifiable at any height: it never hides with the camera labels.
struct DemoBadge: View {
  var body: some View {
    Label("Demo", systemImage: "play.rectangle")
      .font(.caption.weight(.semibold))
      .padding(.horizontal, TescamTheme.Spacing.m)
      .padding(.vertical, TescamTheme.Spacing.xs)
      .background(.regularMaterial, in: .capsule)
      .padding(TescamTheme.Spacing.s)
      .help("Demo: sample footage, not a recording")
      .accessibilityIdentifier("demo-badge")
  }
}

/// Copies the unchanged clips of the selected range; the progress and the outcome
/// stand where the button is.
struct OriginalClipsControl: View {
  @ObservedObject var state: AppState

  var body: some View {
    if !state.isDemo {
      VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
        if case .running(let done, let total)? = state.originalsCopy {
          ProgressView(value: Double(done), total: Double(max(total, 1))) {
            Text("Copying \(done) of \(total) files")
              .font(.caption.monospacedDigit())
          }
          Button("Cancel", role: .cancel) { state.cancelCopyingOriginals() }
            .accessibilityLabel("Cancel Copying")
            .accessibilityIdentifier("cancel-copy-originals")
        } else {
          Button("Copy Original Clips…") { state.copyOriginalClips() }
            .disabled(state.isCopyingOriginals)
            .help("Copies the unchanged files of the selected range, from every camera, to a place you choose.")
            .accessibilityHint("Copies the unchanged files of the selected range, from every camera, to a place you choose.")
            .accessibilityIdentifier("copy-originals")
          if case .finished(let message, let isComplete)? = state.originalsCopy {
            Label(message, systemImage: isComplete ? "checkmark.circle" : "exclamationmark.triangle.fill")
              .font(.caption)
              .foregroundStyle(isComplete ? Color.secondary : TescamTheme.Colors.warning)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("copy-originals-result")
          }
        }
      }
    }
  }
}

/// Notices for a loaded workspace: the report of what did not open, encrypted clips
/// and a replacement scan in progress. Empty (zero height) when there is none. Over
/// the window on the Mac, first in the controls on iPhone and iPad.
struct LoadedSourceNotices: View {
  @ObservedObject var state: AppState

  var body: some View {
    VStack(spacing: 0) {
      if !state.clipSets.isEmpty, let report = state.restorationReport {
        RestorationBanner(state: state, report: report)
      }
      if !state.clipSets.isEmpty, let count = state.encryptedClipNotice {
        EncryptedClipsBanner(state: state, count: count)
      }
      if state.isIndexing, !state.clipSets.isEmpty {
        ScanProgressBanner(state: state, scan: state.scanStatus)
      }
    }
  }
}
