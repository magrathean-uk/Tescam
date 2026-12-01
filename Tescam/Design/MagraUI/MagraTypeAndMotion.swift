// magra-v1 app leg: type and motion.
// Type is Dynamic Type (sizes below are the Large default) with the Tesatlas weights:
// medium for reading text, semibold for titles and values, bold for page and section headers,
// regular for insight prose. Units keep their conventional case (kcal, bpm, kWh), never small capitals.
// Numbers that are the point of a view use the rounded design with tabular digits.
// Motion is the shared ladder: 200 acknowledge, 300 swap, 350 value, 600 showcase, 120 reduced fade.

import SwiftUI

public enum MagraType {
    /// Page header, 34 bold. Web: type-title.
    public static let pageTitle = Font.system(.largeTitle, weight: .bold)
    /// Sheet and settings title, 28 bold.
    public static let sheetTitle = Font.system(.title, weight: .bold)
    /// Section header above a group of cards, 22 bold. Web: type-section.
    public static let section = Font.system(.title2, weight: .bold)
    /// Card title and primary button label, 17 semibold.
    public static let cardTitle = Font.system(.headline, weight: .semibold)
    /// Insight prose under a finding, 17 regular (B6). Rows and values keep their weights.
    public static let insight = Font.system(.body, weight: .regular)
    /// The finding on an insight page, 28 bold.
    public static let finding = Font.system(.title, weight: .bold)
    /// Body, 17 medium. Web: type-body.
    public static let body = Font.system(.body, weight: .medium)
    /// Row titles, values, status words, compact buttons, 17 semibold. Web: type-body-strong.
    public static let bodyEmphasized = Font.system(.body, weight: .semibold)
    /// Subtitles and units, 15 medium.
    public static let subtitle = Font.system(.subheadline, weight: .medium)
    /// Tile titles and figure labels, 15 medium. Web: figure-label.
    public static let label = Font.system(.subheadline, weight: .medium)
    /// Meta lines (date · distance · time), 12 medium. Web: type-caption.
    public static let caption = Font.system(.caption, weight: .medium)
    /// Trust labels and footers, 13 medium.
    public static let footnote = Font.system(.footnote, weight: .medium)
    /// Hero number, 28 bold rounded.
    public static let heroMetric = Font.system(.title, design: .rounded, weight: .bold)
    /// Figure value, 22 semibold rounded. Web: type-metric.
    public static let metricValue = Font.system(.title2, design: .rounded, weight: .semibold)
    /// Secondary value, 20 semibold rounded.
    public static let metricSecondaryValue = Font.system(.title3, design: .rounded, weight: .semibold)
    /// Identifiers and connection strings, 12 monospaced.
    public static let code = Font.system(.caption, design: .monospaced)
}

public extension View {
    /// magra small capitals (web type-kicker): caption, uppercase, +0.04em, secondary text.
    /// For column labels, group headers and the context line above a title only.
    func magraKicker() -> some View {
        self.font(.system(.caption, weight: .medium))
            .textCase(.uppercase)
            .tracking(0.5)
            .foregroundStyle(MagraColor.text2)
    }
}

public enum MagraMotion {
    public static let acknowledgeDuration = MagraDuration.acknowledge
    public static let swapDuration = MagraDuration.swap
    public static let valueDuration = MagraDuration.value
    public static let showcaseDuration = MagraDuration.showcase
    public static let reducedFadeDuration = MagraDuration.reducedFade
    /// The only deliberate delay: how long a confirmation stays before the view moves on.
    public static let confirmationDwell = MagraDuration.confirmation

    /// Touch registered, selection moved, pressed state.
    public static func acknowledge(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: reducedFadeDuration) : .easeOut(duration: acknowledgeDuration)
    }
    /// A slot replaced its content (skeleton to content, tab content, sheet content).
    public static func swap(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: reducedFadeDuration) : .easeOut(duration: swapDuration)
    }
    /// A reading changed (figure values, meters). Snappy spring, no visible overshoot.
    public static func value(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: reducedFadeDuration) : .snappy(duration: valueDuration)
    }
    /// A chart drawing in the first time it is seen. magra ease-snappy, cubic-bezier(.22, 1, .36, 1).
    public static func showcase(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: reducedFadeDuration) : .timingCurve(0.22, 1, 0.36, 1, duration: showcaseDuration)
    }
}
