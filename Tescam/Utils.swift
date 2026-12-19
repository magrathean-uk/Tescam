import Foundation

#if canImport(SwiftUI)
import SwiftUI
#endif

enum TescamBuildFlags {
#if DEBUG
  static let showsDebugTools = true
#else
  static let showsDebugTools = false
#endif
}

enum TescamFormatters {
  private static func makeFormatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone.current
    formatter.dateFormat = format
    return formatter
  }

  static let fullDateTime = makeFormatter("yyyy-MM-dd HH:mm:ss")
  static let shortDate = makeFormatter("MMM d, yyyy")
  static let timelineSameDay = makeFormatter("HH:mm")
  static let timelineTwoDay = makeFormatter("d/MM/yy-HH:mm")
  static let timelineMultiDay = makeFormatter("d/MM/yy")
  static let selectedRange = makeFormatter("d/MM/yy-HH:mm:ss")
  static let eventTimestamp = makeFormatter("yyyy-MM-dd'T'HH:mm:ss")
}

func formatDateTime(_ date: Date) -> String {
  TescamFormatters.fullDateTime.string(from: date)
}

func formatShortDate(_ date: Date) -> String {
  TescamFormatters.shortDate.string(from: date)
}

func formatHMS(_ seconds: Double) -> String {
  let total = max(0, Int(seconds.rounded()))
  let h = total / 3600
  let m = (total % 3600) / 60
  let s = total % 60
  return String(format: "%02d:%02d:%02d", h, m, s)
}

/// Hours:minutes:seconds, with optional decimals on the seconds ("0:12.5").
func parseHMS(_ text: String) -> Double? {
  let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return nil }

  let rawParts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
  guard (1...3).contains(rawParts.count) else { return nil }

  var values: [Double] = []
  for (index, part) in rawParts.enumerated() {
    let isLast = index == rawParts.count - 1
    if let whole = Int(part), whole >= 0 {
      values.append(Double(whole))
    } else if isLast, part.contains("."), !part.hasPrefix("-"), !part.hasPrefix("+"),
              let fractional = Double(part), fractional.isFinite, fractional >= 0 {
      values.append(fractional)
    } else {
      return nil
    }
  }

  var total = 0.0
  for value in values { total = total * 60 + value }
  return total
}

func floorToMinute(_ date: Date) -> Date {
  let calendar = Calendar.current
  let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
  return calendar.date(from: comps) ?? date
}

func ceilToMinute(_ date: Date) -> Date {
  let floored = floorToMinute(date)
  if floored == date {
    return date
  }
  return floored.addingTimeInterval(60)
}

nonisolated extension Array {
  subscript(safe index: Int) -> Element? {
    guard index >= 0 && index < count else { return nil }
    return self[index]
  }
}

#if canImport(SwiftUI)
enum TescamTheme {
  // magra-v1 app leg, copied from Magrathean snapshot 0ae599400cc1d45a7e89afe1f6d9f0ed65a63402.
  enum Colors {
    static let background = MagraColor.ground
    static let backgroundGlow = Color.clear
    static let backgroundWarmGlow = Color.clear
    static let surface = MagraColor.card
    static let surfaceElevated = MagraColor.well
    static let chromeBar = MagraColor.bar
    static let stroke = MagraColor.hairline
    static let accent = Color("AccentColor")
    static let accentSoft = accent.opacity(MagraOpacity.tint)
    static let onAccent = MagraColor.onAccent
    static let textPrimary = MagraColor.text
    static let textSecondary = MagraColor.text2
    // Tertiary is used for functional text in existing surfaces.
    static let textTertiary = MagraColor.text2
    static let gapFill = MagraColor.danger.opacity(MagraOpacity.tint)
    static let gapAccent = MagraColor.danger
    /// Incomplete coverage, excluded cameras: needs attention but nothing failed.
    /// Distinct from `gapAccent`/danger, which is for failures.
    static let warning = Color.orange
    /// Footage backing: always black, so captions over it read the same on any frame.
    static let footage = Color.black
    static let captionBacking = Color.black.opacity(0.62)
    static let overlayScrim = Color.black.opacity(0.78)
    static let overlaySurface = MagraColor.well
    static let overlaySurfaceStrong = MagraColor.card
    static let controlKnob = MagraColor.card
    static let controlKnobStroke = MagraColor.hairline
    static let progressBarStart = MagraColor.seriesProgress
    static let progressBarMid = MagraColor.seriesAttendance
    static let progressBlue = MagraColor.seriesProgress
  }

  enum Metrics {
    #if os(iOS)
    static let controlHeight: CGFloat = 32
    static let compactControlHeight: CGFloat = 32
    #else
    static let controlHeight: CGFloat = 32
    static let compactControlHeight: CGFloat = 32
    #endif
    /// Standard chrome strip height (toolbars, status bars).
    static let toolbarHeight: CGFloat = 52

    #if os(iOS)
    static let cardCorner: CGFloat = MagraRadius.card
    static let controlCorner: CGFloat = MagraRadius.card
    static let compactCorner: CGFloat = MagraRadius.card
    #else
    static let cardCorner: CGFloat = MagraRadius.card
    static let controlCorner: CGFloat = MagraRadius.card
    static let compactCorner: CGFloat = MagraRadius.card
    #endif

    /// Full-width primary CTA height (Teslatlas parity, 48pt).
    static let primaryButtonHeight: CGFloat = MagraLayout.buttonHeight
    /// Minimum comfortable touch target on iOS (Apple HIG, 44pt).
    static let touchTarget: CGFloat = MagraLayout.minimumTapTarget

    /// Padding inside a primary content card (e.g. TimelineExportCard, PreviewPanelCard).
    static let cardPadding: CGFloat = MagraSpace.cardPadding
    /// Padding inside a secondary / compact card.
    static let cardPaddingCompact: CGFloat = MagraSpace.cardPadding
    /// Padding inside a small inline chip (chips, info banners).
    static let chipPaddingHorizontal: CGFloat = MagraSpace.m
    static let chipPaddingVertical: CGFloat = MagraSpace.s

    /// Outer screen-edge padding for top-level content.
    static let contentPadding: CGFloat = 24
  }

  /// 4pt grid. Use semantic helpers (`cardGap`, `rowGap`, `inlineGap`) by preference.
  enum Spacing {
    static let xs: CGFloat = MagraSpace.xs
    static let s: CGFloat = MagraSpace.s
    static let m: CGFloat = MagraSpace.m
    static let l: CGFloat = MagraSpace.l
    static let xl: CGFloat = MagraSpace.xl
    static let xxl: CGFloat = 24

    /// Gap between sibling cards in a vertical stack (or between major sections of a screen).
    static let cardGap: CGFloat = 16
    /// Gap between rows of content inside a card.
    static let rowGap: CGFloat = 12
    /// Gap between inline elements in an HStack (icon + text, button group, etc.).
    static let inlineGap: CGFloat = 8
    /// Tight gap for closely-coupled inline elements (icon+label inside a chip).
    static let tightGap: CGFloat = MagraSpace.s

    /// Outer screen-edge padding (matches `Metrics.contentPadding`).
    static let screen: CGFloat = 24
    /// Outer screen-edge padding on compact width (iPhone), Teslatlas parity.
    static let screenCompact: CGFloat = 16
    /// Vertical separation between major page sections.
    static let section: CGFloat = 32
  }

  enum Layout {
    static let toolbarHeight: CGFloat = Metrics.toolbarHeight
    static let narrowPanelWidth: CGFloat = 470
    static let overlayCardWidth: CGFloat = 580
    static let overlayContentWidth: CGFloat = 520
    static let duplicateSheetWidth: CGFloat = 460
    /// Readable centered content column for full-screen flows (iPad / large phones).
    static let contentMaxWidth: CGFloat = 560
  }

  enum Typography {
    static let heroTitle = MagraType.sheetTitle
    static let pageTitle = MagraType.pageTitle
    static let cardTitle = MagraType.cardTitle
    static let metricValueRounded = MagraType.metricValue
    static let heroMetricRounded = MagraType.heroMetric
    static let panelTitle = MagraType.section
    static let panelSubtitle = MagraType.subtitle
    static let sectionTitle = MagraType.bodyEmphasized
    static let body = MagraType.body
    static let bodySmall = MagraType.footnote
    static let label = MagraType.caption
    static let monoDetail = MagraType.code
    static let monoSmall = MagraType.code
    static let numericBody = Font.system(.body, design: .monospaced, weight: .semibold)
    static let numericLarge = Font.system(.title3, design: .monospaced, weight: .semibold)
    static let metricValue = Font.system(.footnote, design: .monospaced, weight: .semibold)
  }
}

struct TescamSceneBackground: View {
  var body: some View {
    TescamTheme.Colors.background
      .ignoresSafeArea()
  }
}

extension View {
  @ViewBuilder
  func preferredTescamColorScheme() -> some View {
    self
  }
}
#endif
