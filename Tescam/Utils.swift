import Combine
import Foundation

#if canImport(SwiftUI)
import SwiftUI
#endif

#if os(iOS)
import UIKit
#endif

enum TescamFormatters {
  private static func makeFormatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone.current
    formatter.dateFormat = format
    return formatter
  }

  static let fullDateTime = makeFormatter("yyyy-MM-dd HH:mm:ss")
}

func formatDateTime(_ date: Date) -> String {
  TescamFormatters.fullDateTime.string(from: date)
}

/// A position in whole seconds. Like the recording clock it drops the fraction; the
/// millisecond only keeps a sum such as 3.9999999 from reading a second early.
nonisolated func formatHMS(_ seconds: Double) -> String {
  let total = max(0, Int((seconds + 0.001).rounded(.down)))
  let h = total / 3600
  let m = (total % 3600) / 60
  let s = total % 60
  return String(format: "%02d:%02d:%02d", h, m, s)
}

/// Hours:minutes:seconds, with optional decimals on the seconds ("0:12.5").
nonisolated func parseHMS(_ text: String) -> Double? {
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

// MARK: - Staying awake and on in the background

/// iPhone and iPad lock after their idle time, which suspends the app and the work
/// in it. Everyone who needs the screen on takes a hold of their own, so that one
/// does not switch off the protection of another. Does nothing on the Mac.
final class ScreenAwake {
  static let shared = ScreenAwake()

  final class Hold {
    private weak var owner: ScreenAwake?
    fileprivate init(_ owner: ScreenAwake) { self.owner = owner }

    /// Releasing again does nothing.
    func release() {
      owner?.releaseOne()
      owner = nil
    }
  }

  private let isDisabled: () -> Bool
  private let setDisabled: (Bool) -> Void
  private var holders = 0
  private var disabledBefore = false

  init(isDisabled: @escaping () -> Bool, setDisabled: @escaping (Bool) -> Void) {
    self.isDisabled = isDisabled
    self.setDisabled = setDisabled
  }

  convenience init() {
    #if os(iOS)
    self.init(
      isDisabled: { UIApplication.shared.isIdleTimerDisabled },
      setDisabled: { UIApplication.shared.isIdleTimerDisabled = $0 }
    )
    #else
    self.init(isDisabled: { false }, setDisabled: { _ in })
    #endif
  }

  func hold() -> Hold {
    if holders == 0 {
      disabledBefore = isDisabled()
      setDisabled(true)
    }
    holders += 1
    return Hold(self)
  }

  private func releaseOne() {
    holders -= 1
    if holders == 0 { setDisabled(disabledBefore) }
  }
}

/// The time that iPhone and iPad give work that goes on after the app has left the
/// screen, watched so that the work can stop by itself before the time is up.
final class BackgroundTimeWatch {
  /// With less than this left, in seconds, the work has to stop now.
  static let leastRemaining: TimeInterval = 8

  private let begin: (_ expired: @escaping @MainActor @Sendable () -> Void) -> Bool
  private let end: () -> Void
  private let remaining: () -> TimeInterval
  private let interval: Duration
  private var isHolding = false
  private var check: Task<Void, Never>?

  /// `begin` asks for the time and says whether any was given; `expired` is what
  /// the system calls when it takes the time back.
  init(
    begin: @escaping (_ expired: @escaping @MainActor @Sendable () -> Void) -> Bool,
    end: @escaping () -> Void,
    remaining: @escaping () -> TimeInterval,
    interval: Duration = .seconds(1)
  ) {
    self.begin = begin
    self.end = end
    self.remaining = remaining
    self.interval = interval
  }

  /// On the Mac work goes on whether or not the app is on screen.
  convenience init() {
    #if os(iOS)
    var task = UIBackgroundTaskIdentifier.invalid
    self.init(
      begin: { expired in
        task = UIApplication.shared.beginBackgroundTask(withName: "Finish copy") { expired() }
        return task != .invalid
      },
      end: {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
      },
      remaining: { UIApplication.shared.backgroundTimeRemaining }
    )
    #else
    self.init(begin: { _ in true }, end: {}, remaining: { .infinity })
    #endif
  }

  /// The app has left the screen. `stop` tells the work to stop. `settle` waits a
  /// short while for it to have done so, and only when the system has called.
  func leftScreen(stop: @escaping @MainActor () -> Void, settle: @escaping @MainActor () -> Void) {
    guard !isHolding else { return }
    let isGiven = begin { [weak self] in
      stop()
      // The system ends an app that returns from this call and still holds the
      // time, and may suspend it right after the time is given back. So the work
      // gets its moment here, before that.
      settle()
      self?.finish()
    }
    guard isGiven else { return stop() }
    isHolding = true
    check = Task { [weak self] in
      while !Task.isCancelled, let self {
        if self.remaining() < Self.leastRemaining { return stop() }
        try? await Task.sleep(for: self.interval)
      }
    }
  }

  /// The app is back on screen, or the work has ended.
  func finish() {
    check?.cancel()
    check = nil
    guard isHolding else { return }
    isHolding = false
    end()
  }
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
      var utc = Calendar(identifier: .gregorian)
      utc.timeZone = .gmt
      guard components.isValidDate(in: utc) else { return nil }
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

  /// The moments at which the clock showed this time on `day`, or on the day that was
  /// typed with it, in order. Two when the clocks went back over it, and none when they
  /// went forward over it.
  func dates(on day: Date, calendar: Calendar) -> [Date] {
    var components = self.day ?? calendar.dateComponents([.year, .month, .day], from: day)
    components.hour = hour
    components.minute = minute
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = .gmt
    guard let reading = utc.date(from: components) else { return [] }
    // The offsets in force before and after any clock change near this reading.
    let offsets = Set([-86_400.0, 86_400].map { calendar.timeZone.secondsFromGMT(for: reading.addingTimeInterval($0)) })
    return offsets
      .map { (offset: $0, date: reading.addingTimeInterval(-Double($0))) }
      .filter { calendar.timeZone.secondsFromGMT(for: $0.date) == $0.offset }
      .map { $0.date.addingTimeInterval(seconds) }
      .sorted()
  }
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

  /// Forgets what was typed and takes the cursor away: it was meant for a recording
  /// that is no longer open, even when the new one has the same bounds.
  func reset() {
    activeField = nil
    texts = [:]
    seconds = [:]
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
    let days: [[Date]]
    if clock.day != nil || calendar.isDate(start, inSameDayAs: end) {
      days = [clock.dates(on: start, calendar: calendar)]
    } else {
      // Only days represented by the loaded clips can match. Years can be missing.
      let covered = dayStarts(calendar: calendar, includeEnds: true).map { calendar.startOfDay(for: $0.date) }
      days = Set(covered).sorted().map { clock.dates(on: $0, calendar: calendar) }
    }
    let recorded = days.map { dates in
      dates.compactMap { date -> (date: Date, seconds: Double)? in
        if case .recorded(let seconds)? = recordedMoment(at: date) { return (date, seconds) }
        return nil
      }
    }.filter { !$0.isEmpty }
    if let first = recorded.first {
      if recorded.count > 1 {
        let example = ClockText.timeOfDay(first[0].date, timeZone: indexTimeZone, withDate: true)
        trimEditMessage = "This time was recorded on several days. Add the date, for example \(example)."
        return nil
      }
      // The date does not tell two passes apart, but the place on the timeline does. One
      // place is left where the first pass was recorded until this time and the second from it.
      let positions = first.map { formatPreciseHMS($0.seconds) }
      if Set(positions).count == 1 { return first[0].seconds }
      trimEditMessage = "This time was recorded twice when the clocks went back. Enter "
        + positions.joined(separator: " or ") + "."
      return nil
    }
    // A plain time outside the recording is more likely a position past the end.
    let dates = days.count == 1 ? days[0] : []
    let inside = dates.first { $0 >= start && $0 <= end }
    let wasSkipped = days.count == 1 && dates.isEmpty
      && (clock.day != nil || indexTimeZone.secondsFromGMT(for: start) != indexTimeZone.secondsFromGMT(for: end))
    if let position, inside == nil, !wasSkipped { return position }
    trimEditMessage = wasSkipped
      ? "The clock never showed this time: it was skipped when the clocks went forward. Choose an earlier or later time."
      : (inside ?? dates.first).flatMap(unrecordedMessage) ?? TrimRejection.notANumber.message
    return nil
  }

  /// Says that nothing was recorded at `date` and where the footage goes on, or nil
  /// when it was recorded.
  func unrecordedMessage(at date: Date) -> String? {
    let moment = recordedMoment(at: date)
    func text(_ time: Date, beside other: Date) -> String {
      let withDate = ClockText.spansDays(clockCoverage.start ?? time, clockCoverage.end ?? time, timeZone: indexTimeZone)
        || ClockText.spansDays(date, other, timeZone: indexTimeZone)
      func whole(_ time: Date) -> String { ClockText.timeOfDay(time, timeZone: indexTimeZone, withDate: withDate) }
      // Less than a second apart, whole seconds could read the same: add the hundredths.
      guard abs(date.timeIntervalSince(other)) < 1 else { return whole(time) }
      let hundredths = (time.timeIntervalSinceReferenceDate * 100).rounded()
      let second = (hundredths / 100).rounded(.down)
      let fraction = formatPreciseHMS(hundredths / 100 - second).dropFirst("00:00:00".count)
      return whole(Date(timeIntervalSinceReferenceDate: second)) + fraction
    }
    switch moment {
    case .beforeRecording(_, let start)?:
      return "Nothing was recorded at \(text(date, beside: start)). The next recording starts at \(text(start, beside: start))."
    case .afterLastRecording(let end)?:
      return "Nothing was recorded at \(text(date, beside: end)). The last recording ends at \(text(end, beside: end))."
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

  /// The length that the controls of a timeline work with. An empty timeline has none,
  /// so it stands in as one second; footage keeps its own, however short.
  static func controlLength(of totalDuration: Double) -> Double {
    totalDuration > 0 ? totalDuration : 1
  }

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

  /// The labels that fit under the part of the timeline shown: the day at its left edge
  /// and each day that begins further right. Of two without room for both, the first
  /// gives way when it only names the left edge, or when the other day has room for its
  /// label: footage must not read as the day of a short stretch before it.
  static func labels(
    for days: [TimelineDayChange], geometry: TrimTrackGeometry, labelWidth: Double
  ) -> [(label: String, x: Double)] {
    var shown: [(label: String, x: Double)] = []
    if let first = days.last(where: { $0.seconds <= geometry.windowStart }) {
      shown.append((first.label, geometry.inset))
    }
    for (index, day) in days.enumerated() where day.seconds > geometry.windowStart && geometry.shows(seconds: day.seconds) {
      let start = geometry.x(forSeconds: day.seconds)
      let x = min(start, max(0, geometry.totalWidth - labelWidth))
      if let last = shown.last, x - last.x < labelWidth {
        let end = geometry.x(forSeconds: days[safe: index + 1]?.seconds ?? geometry.windowEnd)
        guard shown.count == 1 || end - start >= labelWidth else { continue }
        shown.removeLast()
      }
      // The same day again, because the label between the two gave way.
      if shown.last?.label != day.label { shown.append((day.label, x)) }
    }
    return shown
  }
}

extension AppState {
  /// The first day of the timeline and every change of day after it, in the order of
  /// the footage; empty when it was all recorded on one day.
  func timelineDays() -> [TimelineDayChange] {
    guard clockSpansDays else { return [] }
    return dayStarts(calendar: indexCalendar).map { TimelineDayChange(seconds: $0.seconds, label: dayLabel($0.date)) }
  }

  /// "14:32:05", with the day before it when the recording has several. The day is
  /// that of `date` itself: an end at midnight belongs to the day that begins there.
  func handleClock(_ date: Date) -> String {
    let time = ClockText.timeOfDay(date, timeZone: indexTimeZone)
    return clockSpansDays ? "\(dayLabel(date)) \(time)" : time
  }

  private var clockSpansDays: Bool {
    guard let start = clockCoverage.start, let end = clockCoverage.end else { return false }
    return ClockText.spansDays(start, end, timeZone: indexTimeZone)
  }

  private func dayLabel(_ date: Date) -> String {
    let calendar = indexCalendar
    let years = [clockCoverage.start, clockCoverage.end].compactMap { $0 }.map { calendar.component(.year, from: $0) }
    return ClockText.dayLabel(date, timeZone: indexTimeZone, withYear: Set(years).count > 1)
  }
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
    static let surface = MagraColor.card
    static let surfaceElevated = MagraColor.well
    /// The timeline outside the selection: stands out from the row or window it is on.
    static let track = MagraColor.track
    /// Event marks on the timeline.
    static let eventMark = MagraColor.info
    static let stroke = MagraColor.hairline
    static let accent = Color("AccentColor")
    static let accentSoft = accent.opacity(MagraOpacity.tint)
    static let gapAccent = MagraColor.danger
    /// Incomplete coverage, excluded cameras: needs attention but nothing failed.
    /// Distinct from `gapAccent`/danger, which is for failures.
    static let warning = Color.orange
    /// Footage backing: always black, so captions over it read the same on any frame.
    static let footage = Color.black
    static let captionBacking = Color.black.opacity(0.62)
  }

  enum Metrics {
    static let compactControlHeight: CGFloat = 32

    static let cardCorner: CGFloat = MagraRadius.card
    static let compactCorner: CGFloat = MagraRadius.card

    /// Minimum comfortable touch target on iOS (Apple HIG, 44pt).
    static let touchTarget: CGFloat = MagraLayout.minimumTapTarget

    /// Padding inside a small inline chip (chips, info banners).
    static let chipPaddingHorizontal: CGFloat = MagraSpace.m
    static let chipPaddingVertical: CGFloat = MagraSpace.s

    /// Outer screen-edge padding for top-level content.
    static let contentPadding: CGFloat = 24
  }

  /// 4pt grid.
  enum Spacing {
    static let xs: CGFloat = MagraSpace.xs
    static let s: CGFloat = MagraSpace.s
    static let m: CGFloat = MagraSpace.m
    static let l: CGFloat = MagraSpace.l
    static let xl: CGFloat = MagraSpace.xl
    static let xxl: CGFloat = 24

    /// Tight gap for closely-coupled inline elements (icon+label inside a chip).
    static let tightGap: CGFloat = MagraSpace.s

    /// Outer screen-edge padding (matches `Metrics.contentPadding`).
    static let screen: CGFloat = 24
    /// Outer screen-edge padding on compact width (iPhone), Teslatlas parity.
    static let screenCompact: CGFloat = 16
  }

  enum Layout {
    static let duplicateSheetWidth: CGFloat = 460
    /// Readable centered content column for full-screen flows (iPad / large phones).
    static let contentMaxWidth: CGFloat = 560
  }
}

struct TescamSceneBackground: View {
  var body: some View {
    TescamTheme.Colors.background
      .ignoresSafeArea()
  }
}
#endif
