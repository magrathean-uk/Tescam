import Combine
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
  static let eventTimestamp = makeFormatter("yyyy-MM-dd'T'HH:mm:ss")
}

func formatDateTime(_ date: Date) -> String {
  TescamFormatters.fullDateTime.string(from: date)
}

func formatShortDate(_ date: Date) -> String {
  TescamFormatters.shortDate.string(from: date)
}

/// A position in whole seconds. Like the recording clock it drops the fraction; the
/// millisecond only keeps a sum such as 3.9999999 from reading a second early.
func formatHMS(_ seconds: Double) -> String {
  let total = max(0, Int((seconds + 0.001).rounded(.down)))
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

// MARK: - Typed times

/// A recorded time as the app shows it: "14:32:05" or "2026-12-23 14:32", with
/// optional decimals on the seconds.
nonisolated struct TypedClockTime: Equatable {
  private(set) var day: DateComponents?
  private var hour = 0
  private var minute = 0
  private var seconds = 0.0

  init?(_ text: String) {
    let words = text.split { $0.isWhitespace || $0 == "T" }
    guard (1...2).contains(words.count), let last = words.last else { return nil }
    if words.count == 2 {
      let parts = words[0].split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
      guard parts.count == 3, let year = parts[0], let month = parts[1], let date = parts[2], year > 1900 else { return nil }
      let components = DateComponents(year: year, month: month, day: date)
      guard components.isValidDate(in: Calendar(identifier: .gregorian)) else { return nil }
      day = components
    }
    let parts = last.split(separator: ":", omittingEmptySubsequences: false)
    // Without a date, two numbers are minutes and seconds from the start.
    guard parts.count == 3 || (parts.count == 2 && day != nil),
          let hour = Int(parts[0]), let minute = Int(parts[1]),
          (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
    self.hour = hour
    self.minute = minute
    if parts.count == 3 {
      guard let first = parts[2].first, first.isNumber, let seconds = Double(parts[2]), (0..<60).contains(seconds) else { return nil }
      self.seconds = seconds
    }
  }

  /// This time on `day`, or on the day that was typed with it.
  func date(on day: Date, calendar: Calendar) -> Date? {
    var components = self.day ?? calendar.dateComponents([.year, .month, .day], from: day)
    components.hour = hour
    components.minute = minute
    return calendar.date(from: components)?.addingTimeInterval(seconds)
  }
}

/// Where a clock time is on the timeline, which leaves out unrecorded time.
nonisolated enum RecordedMoment: Equatable {
  case recorded(seconds: Double)
  /// Nothing was recorded then; the next recording starts at `seconds`, at `start`.
  case beforeRecording(seconds: Double, start: Date)
  case afterLastRecording(end: Date)
}

/// The text of the In and Out fields. Both view trees show it and `AppState` applies
/// it, so an export never misses a time that is still being typed.
final class TrimTimeEntry: ObservableObject {
  nonisolated enum Field: Hashable, CaseIterable {
    case start
    case end
  }

  /// The field with the cursor.
  @Published private(set) var activeField: Field?
  @Published private var texts: [Field: String] = [:]
  private var seconds: [Field: Double] = [:]

  func text(in field: Field) -> String {
    texts[field] ?? ""
  }

  func type(_ text: String, in field: Field) {
    if texts[field] != text { texts[field] = text }
  }

  /// What was typed and not applied. An untouched field has none: reading its text
  /// back would quietly replace an exact range with its rounded form.
  func typedText(in field: Field) -> String? {
    guard let text = texts[field], let shown = seconds[field], text != formatPreciseHMS(shown) else { return nil }
    return text
  }

  /// Follows the range. A bound that another control has moved replaces what was typed.
  func show(start: Double, end: Double) {
    for (field, value) in [(Field.start, start), (Field.end, end)] where seconds[field] != value {
      seconds[field] = value
      restore(field)
    }
  }

  func restore(_ field: Field) {
    type(seconds[field].map(formatPreciseHMS) ?? "", in: field)
  }

  func activate(_ field: Field?) {
    if activeField != field { activeField = field }
  }
}

extension AppState {
  /// Puts what was typed in `field` in the range. False when it was refused: the
  /// range and the text stay, and `trimEditMessage` says why.
  @discardableResult
  func applyTypedTime(in field: TrimTimeEntry.Field) -> Bool {
    guard let text = timeEntry.typedText(in: field) else { return true }
    guard field == .start ? applyTrimStartInput(text) : applyTrimEndInput(text) else { return false }
    timeEntry.restore(field)
    return true
  }

  func applyTypedTimes() -> Bool {
    TrimTimeEntry.Field.allCases.allSatisfy { applyTypedTime(in: $0) }
  }

  /// Return: the cursor leaves the field, so that the keys work the player again. A
  /// refused time keeps it, to be corrected.
  func submitTypedTime(in field: TrimTimeEntry.Field) {
    if applyTypedTime(in: field) { timeEntry.activate(nil) }
  }

  /// The cursor moved to `field`. The field it left is applied, or shows the range again.
  func moveTimeEntry(to field: TrimTimeEntry.Field?) {
    if let left = timeEntry.activeField, left != field, !applyTypedTime(in: left) { timeEntry.restore(left) }
    timeEntry.activate(field)
  }

  /// Escape: the field shows the range again and loses the cursor.
  func cancelTimeEntry() {
    guard let field = timeEntry.activeField else { return }
    timeEntry.restore(field)
    timeEntry.activate(nil)
    trimEditMessage = nil
  }

  var indexCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = indexTimeZone
    return calendar
  }

  func recordedMoment(at date: Date) -> RecordedMoment? {
    guard let start = clockCoverage.start, let end = clockCoverage.end else { return nil }
    if date < start { return .beforeRecording(seconds: 0, start: start) }
    if date > end { return .afterLastRecording(end: end) }
    if let jump = clockCoverage.jumps.first(where: { $0.lastCoveredDate < date && date < $0.nextStartDate }) {
      return .beforeRecording(seconds: jump.timelineSeconds, start: jump.nextStartDate)
    }
    return .recorded(seconds: globalSeconds(for: date))
  }

  /// The position that a typed time means: counted from the start, or, with a date or
  /// past the end of the timeline, the recorded clock time. Nil when it means none;
  /// `trimEditMessage` then says why.
  func timelineSeconds(typed text: String) -> Double? {
    let position = parseHMS(text)
    if let position, position <= totalDuration + TrimRules.displayRounding { return position }
    guard let clock = TypedClockTime(text), let start = clockCoverage.start, let end = clockCoverage.end else {
      if position == nil { trimEditMessage = TrimRejection.notANumber.message }
      return position
    }
    let calendar = indexCalendar
    var dates: [Date] = []
    var day = calendar.startOfDay(for: start)
    while day <= end {
      if let date = clock.date(on: day, calendar: calendar) { dates.append(date) }
      guard clock.day == nil, let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
      day = next
    }
    let recorded = dates.compactMap { date -> (date: Date, seconds: Double)? in
      if case .recorded(let seconds)? = recordedMoment(at: date) { return (date, seconds) }
      return nil
    }
    if recorded.count == 1 { return recorded[0].seconds }
    if let first = recorded.first {
      let example = ClockText.timeOfDay(first.date, timeZone: indexTimeZone, withDate: true)
      trimEditMessage = "This time was recorded on several days. Add the date, for example \(example)."
      return nil
    }
    // A plain time outside the recording is more likely a position past the end.
    if let position, dates.count != 1 || dates[0] < start || dates[0] > end { return position }
    trimEditMessage = dates.first.flatMap(unrecordedMessage) ?? TrimRejection.notANumber.message
    return nil
  }

  /// Says that nothing was recorded at `date` and where the footage goes on, or nil
  /// when it was recorded.
  func unrecordedMessage(at date: Date) -> String? {
    let moment = recordedMoment(at: date)
    func text(_ other: Date) -> String {
      let withDate = ClockText.spansDays(clockCoverage.start ?? other, clockCoverage.end ?? other, timeZone: indexTimeZone)
        || ClockText.spansDays(date, other, timeZone: indexTimeZone)
      return ClockText.timeOfDay(other, timeZone: indexTimeZone, withDate: withDate)
    }
    switch moment {
    case .beforeRecording(_, let start)?:
      return "Nothing was recorded at \(text(date)). The next recording starts at \(text(start))."
    case .afterLastRecording(let end)?:
      return "Nothing was recorded at \(text(date)). The last recording ends at \(text(end))."
    case .recorded?, nil:
      return nil
    }
  }

  /// Moves the playhead to a recorded clock time chosen to the minute. Without footage
  /// in that minute it goes to the next recording (or the end) and says so.
  func goToRecordedTime(_ date: Date) -> String? {
    let target: Double
    var message: String?
    switch recordedMoment(at: date) {
    case .recorded(let seconds)?:
      target = seconds
    case .beforeRecording(let seconds, let start)?:
      target = seconds
      if start.timeIntervalSince(date) >= 60 { message = unrecordedMessage(at: date) }
    case .afterLastRecording?:
      target = totalDuration
      message = unrecordedMessage(at: date)
    case nil:
      return nil
    }
    stepPlayback(by: target - currentSeconds)
    return message
  }
}

// MARK: - Timeline track

/// The part of the timeline that the track shows.
nonisolated struct TimelineWindow: Equatable {
  private(set) var start = 0.0
  /// 1 shows the whole timeline.
  private(set) var zoom = 1.0

  /// The shortest stretch the track can show: fine enough to place a mark on a frame.
  static let shortestLength = 10.0

  static func maximumZoom(total: Double) -> Double { max(1, total / shortestLength) }

  var isZoomed: Bool { zoom > 1 }

  func length(total: Double) -> Double { total / zoom }

  /// Zooms around `anchor`, which keeps its place on the track while it is shown;
  /// otherwise around the middle.
  mutating func setZoom(_ newZoom: Double, around anchor: Double, total: Double) {
    let old = length(total: total)
    guard old > 0 else { return }
    let isAnchorShown = anchor >= start && anchor <= start + old
    let fixed = isAnchorShown ? anchor : start + old / 2
    let fraction = (fixed - start) / old
    zoom = max(1, min(newZoom, Self.maximumZoom(total: total)))
    move(to: fixed - fraction * length(total: total), total: total)
  }

  mutating func move(to newStart: Double, total: Double) {
    start = max(0, min(newStart, total - length(total: total)))
  }

  /// Turns to the page with the playhead when it leaves the part shown or jumps.
  /// During playback a part that was scrolled away from the playhead stays.
  mutating func follow(from old: Double, to new: Double, total: Double) {
    let length = length(total: total)
    func shows(_ seconds: Double) -> Bool { seconds >= start && seconds <= start + length }
    guard isZoomed, !shows(new), shows(old) || abs(new - old) > 1 else { return }
    move(to: new - length * 0.1, total: total)
  }
}

/// Slows a drag down while the pointer is away from the track, so that a finger can
/// place a mark exactly.
nonisolated struct FineDrag: Equatable {
  private var lastPointer: Double
  private var heldBack = 0.0
  private(set) var speed = 1.0

  init(pointer: Double) {
    lastPointer = pointer
  }

  static func speed(atDistance distance: Double) -> Double {
    switch distance {
    case ..<40: return 1
    case ..<90: return 0.5
    case ..<140: return 0.25
    default: return 0.1
    }
  }

  /// `pointer` is the time under the pointer, `distance` how far it is from the track
  /// in points. Returns the time the mark follows.
  mutating func move(pointer: Double, distance: Double) -> Double {
    speed = Self.speed(atDistance: distance)
    heldBack += (pointer - lastPointer) * (1 - speed)
    lastPointer = pointer
    return pointer - heldBack
  }
}

/// Where the footage of another day begins on the timeline.
nonisolated struct TimelineDayChange: Equatable {
  let seconds: Double
  let label: String
}

extension AppState {
  /// The first day of the timeline and every change of day after it; empty when it
  /// was all recorded on one day.
  func timelineDays() -> [TimelineDayChange] {
    guard let start = clockCoverage.start, let end = clockCoverage.end,
          ClockText.spansDays(start, end, timeZone: indexTimeZone) else { return [] }
    let calendar = indexCalendar
    let sameYear = calendar.component(.year, from: start) == calendar.component(.year, from: end)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = indexTimeZone
    formatter.dateFormat = sameYear ? "d MMM" : "d MMM yyyy"
    let firstDay = calendar.startOfDay(for: start)
    let laterDays = Set(clipSets.flatMap { [calendar.startOfDay(for: $0.date), calendar.startOfDay(for: $0.endDate)] })
      .filter { $0 > firstDay }
      .sorted()
    return [TimelineDayChange(seconds: 0, label: formatter.string(from: start))] + laterDays.compactMap { midnight in
      let seconds = globalSeconds(for: midnight)
      guard seconds > 0, seconds < totalDuration else { return nil }
      return TimelineDayChange(seconds: seconds, label: formatter.string(from: date(forGlobalSeconds: seconds)))
    }
  }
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
    /// The timeline outside the selection: stands out from the row or window it is on.
    static let track = MagraColor.track
    /// Event marks on the timeline.
    static let eventMark = MagraColor.info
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
#endif
