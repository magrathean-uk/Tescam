import Foundation
import TescamTelemetry

/// One rule for which clip a set's telemetry comes from. Preview, the native
/// HUD and the evidence files all call this, so with front and back missing
/// they still agree on the camera. Order is front, back, then the remaining
/// cameras in `Camera.mixedOrder`; a camera whose clip failed to probe is only
/// used when nothing readable is left. No dictionary iteration order is
/// involved.
nonisolated enum TelemetrySource {
  struct Choice: Equatable {
    let camera: Camera
    let url: URL
  }

  static func choose(for set: ClipSet) -> Choice? {
    var fallback: Choice?
    for camera in Camera.mixedOrder {
      guard let url = set.files[camera] else { continue }
      if set.unreadableCameras.contains(camera) {
        if fallback == nil { fallback = Choice(camera: camera, url: url) }
        continue
      }
      return Choice(camera: camera, url: url)
    }
    return fallback
  }
}

/// What a telemetry value on screen means. Only `current` may look exact.
nonisolated enum TelemetryStatus: Equatable {
  /// The source is still being read.
  case pending
  /// There is nothing to show: no source clip or no samples in it.
  case unavailable
  /// There is a source clip, but this app cannot read telemetry from it: an
  /// H.265 video in a form it does not know, or a damaged file. Whether it holds
  /// any is not known.
  case unreadable
  /// A sample timed by the file, close to the requested instant.
  case current
  /// The sample's time is a nominal guess (the file had no sample timing).
  case estimated
  /// The nearest sample is further from the requested instant than
  /// `TelemetryReading.staleThresholdSeconds`.
  case stale
}

/// The telemetry sample for one instant of one clip, with where it came from
/// and how far it can be trusted. `requestedSeconds` and `sampleSeconds` are
/// seconds from the clip's start on the source clock; adding them to the clip's
/// date gives the instant that evidence rows carry.
nonisolated struct TelemetryReading: Equatable {
  /// Nearest samples further away than this are reported as stale. Tesla SEI is
  /// written for every video frame (about 36 per second), so a second without
  /// a sample is a real hole in the data.
  static let staleThresholdSeconds = 1.0

  let status: TelemetryStatus
  let source: TelemetrySource.Choice?
  let requestedSeconds: Double
  let sampleSeconds: Double?
  let model: TelemetryDisplayModel?

  var offsetSeconds: Double? {
    sampleSeconds.map { $0 - requestedSeconds }
  }

  /// Whether the values may be shown at all (stale and estimated ones still
  /// are, but flagged).
  var hasValues: Bool { model != nil }

  static func pending(source: TelemetrySource.Choice?, requestedSeconds: Double) -> TelemetryReading {
    TelemetryReading(status: .pending, source: source, requestedSeconds: requestedSeconds, sampleSeconds: nil, model: nil)
  }

  static func unavailable(source: TelemetrySource.Choice?, requestedSeconds: Double) -> TelemetryReading {
    TelemetryReading(status: .unavailable, source: source, requestedSeconds: requestedSeconds, sampleSeconds: nil, model: nil)
  }

  static func unreadable(source: TelemetrySource.Choice?, requestedSeconds: Double) -> TelemetryReading {
    TelemetryReading(status: .unreadable, source: source, requestedSeconds: requestedSeconds, sampleSeconds: nil, model: nil)
  }

  /// `timeline` is nil while loading or when the file could not be parsed;
  /// `isLoading` tells the two apart.
  static func resolve(
    timeline: TelemetryTimeline?,
    source: TelemetrySource.Choice?,
    localSeconds: Double,
    isLoading: Bool = false,
    staleThreshold: Double = staleThresholdSeconds
  ) -> TelemetryReading {
    let requested = localSeconds.isFinite ? max(0, localSeconds) : 0
    guard let timeline else {
      if isLoading { return pending(source: source, requestedSeconds: requested) }
      return source == nil
        ? unavailable(source: source, requestedSeconds: requested)
        : unreadable(source: source, requestedSeconds: requested)
    }
    guard let frame = timeline.closest(to: requested * 1000.0) else {
      return timeline.isComplete
        ? unavailable(source: source, requestedSeconds: requested)
        : unreadable(source: source, requestedSeconds: requested)
    }
    let sampleSeconds = frame.timestampMs / 1000.0
    let status: TelemetryStatus
    if abs(sampleSeconds - requested) > staleThreshold {
      status = .stale
    } else if frame.isTimeEstimated {
      status = .estimated
    } else {
      status = .current
    }
    return TelemetryReading(
      status: status,
      source: source,
      requestedSeconds: requested,
      sampleSeconds: sampleSeconds,
      model: TelemetryDisplayModel(sei: frame.sei)
    )
  }

  /// Short label for the state, nil when the value can be taken at face value.
  var caveat: String? {
    switch status {
    case .current: return nil
    case .pending: return "Telemetry loading"
    case .unavailable: return "No vehicle telemetry"
    case .unreadable: return "Telemetry could not be read"
    case .estimated: return "Timing estimated"
    case .stale:
      let age = abs(offsetSeconds ?? 0)
      return String(format: "Stale: nearest sample %.1f s away", age)
    }
  }

  /// Speed for a one-line readout. A genuine 0 stays "0.0 km/h"; missing or
  /// invalid data never reads as a number.
  func speedLabel(unit: TelemetrySpeedUnit) -> String {
    switch status {
    case .pending: return "Loading"
    case .unavailable, .unreadable: return "No data"
    case .current: return model?.speedText(unit: unit) ?? "No data"
    case .estimated: return (model?.speedText(unit: unit)).map { "\($0) (est.)" } ?? "No data"
    case .stale: return (model?.speedText(unit: unit)).map { "\($0) (stale)" } ?? "No data"
    }
  }

  /// Position for a one-line readout: a clip still being read is not one without GPS.
  var locationLabel: String {
    switch status {
    case .pending: return "Loading"
    case .unavailable, .unreadable: return "No data"
    case .current, .estimated, .stale: return model?.locationText ?? "No GPS"
    }
  }
}

/// The clock telemetry timestamps are shown in: the zone the footage was
/// indexed in (the evidence time zone), not whatever the device is set to now.
nonisolated enum TelemetryClock {
  static func formatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = format
    return formatter
  }

  /// The instant a reading refers to: the clip's start plus the sample's own
  /// time (the requested time when there is no sample).
  static func sourceInstant(of set: ClipSet, reading: TelemetryReading) -> Date {
    set.date.addingTimeInterval(reading.sampleSeconds ?? reading.requestedSeconds)
  }
}

nonisolated extension TelemetryPanelRow {
  /// The rows engraved for one instant. Every row names what it shows, so the
  /// panel needs no icon column on either platform. Estimated and stale values
  /// are flagged on the clock row so they never read as exact.
  static func rows(
    reading: TelemetryReading,
    timestampText: String,
    mode: ExportTelemetryHUDMode,
    speedUnit: TelemetrySpeedUnit
  ) -> [TelemetryPanelRow] {
    var clock = timestampText
    if reading.hasValues, let caveat = reading.caveat { clock += "  (\(caveat))" }
    let head = TelemetryPanelRow(text: clock, emphasized: true)
    func row(_ text: String) -> TelemetryPanelRow { TelemetryPanelRow(text: text, emphasized: false) }
    guard let telemetry = reading.model else {
      return [
        head,
        row(reading.caveat ?? "No vehicle telemetry"),
        row("Speed, pedal, GPS and assist data unavailable for this clip")
      ]
    }
    switch mode {
    case .minimal:
      return [
        head,
        row("Speed \(telemetry.speedText(unit: speedUnit))   Gear \(telemetry.gear)"),
        row("Assist \(telemetry.autopilot)   Brake \(telemetry.brakeApplied ? "On" : "Off")")
      ]
    case .detailed:
      return [
        head,
        row("Speed \(telemetry.speedText(unit: speedUnit))    Pedal \(telemetry.acceleratorText)"),
        row("Brake \(telemetry.brakeApplied ? "On" : "Off")    Gear \(telemetry.gear)    Assist \(telemetry.autopilot)"),
        row("Steer \(telemetry.steeringText)    Heading \(telemetry.headingText)"),
        row("GPS \(telemetry.locationText)"),
        row("Signal \(telemetry.signalText)    G \(telemetry.gForceText)")
      ]
    }
  }
}
