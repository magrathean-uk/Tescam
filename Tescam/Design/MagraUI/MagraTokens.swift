// magra-v1 app leg: tokens.
// Brand and domain colours come from magra-v1 tokens.json (same names, same light/dark values).
// Surfaces and primary text are the platform's system colours, as Tesatlas does.
// The accent is per product: apply `.magraAccent(...)` at the root (portal green #038008 / #5BD88A,
// Tesatlas blue #1C5DBB / #62A3FF, or a validated custom pair). It sets the tint for links and icons and
// gives the buttons the hex pair they compute their opaque fills and labels from.

import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public extension Color {
    /// A colour that resolves per light/dark appearance, from 0xRRGGBB values.
    init(magraLight light: UInt32, dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) {
        func components(_ hex: UInt32) -> (CGFloat, CGFloat, CGFloat) {
            (CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255)
        }
        let (lr, lg, lb) = components(light)
        let (dr, dg, db) = components(dark)
        // `@Sendable`, because the system may ask for the colour on a rendering thread.
        #if canImport(UIKit)
        self.init(uiColor: UIColor { @Sendable traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: dr, green: dg, blue: db, alpha: darkAlpha)
                : UIColor(red: lr, green: lg, blue: lb, alpha: lightAlpha)
        })
        #elseif canImport(AppKit)
        self.init(nsColor: NSColor(name: nil) { @Sendable appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: dr, green: dg, blue: db, alpha: darkAlpha)
                : NSColor(srgbRed: lr, green: lg, blue: lb, alpha: lightAlpha)
        })
        #endif
    }
}

/// Colour roles. Text colours note their contrast on the card surface (white / #1C1C1E).
public enum MagraColor {
    // MARK: Surfaces (system, follow Tesatlas)
    #if canImport(UIKit)
    /// Page ground: systemGroupedBackground (#F2F2F7 / #000000).
    public static let ground = Color(uiColor: .systemGroupedBackground)
    /// Cards: secondarySystemGroupedBackground (#FFFFFF / #1C1C1E).
    public static let card = Color(uiColor: .secondarySystemGroupedBackground)
    /// Wells and skeleton bars inside a card: tertiarySystemGroupedBackground (#F2F2F7 / #2C2C2E).
    public static let well = Color(uiColor: .tertiarySystemGroupedBackground)
    /// Pinned bars and pickers: systemBackground.
    public static let bar = Color(uiColor: .systemBackground)
    #elseif canImport(AppKit)
    public static let ground = Color(nsColor: .windowBackgroundColor)
    public static let card = Color(nsColor: .controlBackgroundColor)
    public static let well = Color(nsColor: .underPageBackgroundColor)
    public static let bar = Color(nsColor: .windowBackgroundColor)
    #endif
    /// Disabled button fill: app-disabled-fill, opaque (systemGray5's default values, without its
    /// Increase Contrast variant, which would take text-2 under 4.5:1). text-2 on it: 4.6:1 light, 7.6:1 dark.
    public static let disabledFill = Color(magraLight: 0xE5E5EA, dark: 0x2C2C2E)

    // MARK: Text
    /// Primary text: the system label colour.
    public static let text = Color.primary
    /// Secondary text. magra text-2 rather than the system secondaryLabel, which is 3.4:1 on white;
    /// this is 5.8:1 on white, 5.2:1 on #F2F2F7 and 9.2:1 on #1C1C1E, so it meets 4.5:1 in both themes.
    public static let text2 = Color(magraLight: 0x59677A, dark: 0xB5C0CE)
    /// Marks only (chevrons, separators' dots): magra text-3.
    public static let text3 = Color(magraLight: 0x667182, dark: 0x8996A7)

    // MARK: Brand
    /// Ink on an accent fill: white in light, black in dark (the dark accents are light).
    public static let onAccent = Color(magraLight: 0xFFFFFF, dark: 0x000000)
    /// The portal's green, for the AccentColor asset of a magra product.
    public static let magraGreen = Color(magraLight: 0x038008, dark: 0x5BD88A)

    // MARK: Status (always with a word)
    public static let success = Color(magraLight: 0x038008, dark: 0x5BD88A)
    public static let info = Color(magraLight: 0x1F6F86, dark: 0x7CC7DC)
    public static let warning = Color(magraLight: 0x8C5200, dark: 0xFFB847)
    public static let danger = Color(magraLight: 0xB81C17, dark: 0xFF736B)

    // MARK: Lines and fills
    /// Card border and row separators, as Tesatlas: primary at 8%, 0.5pt.
    public static let hairline = Color.primary.opacity(0.08)
    /// Chart grid lines and axis ticks: recedes behind the marks (magra grid, 1.4:1 on the card).
    public static let grid = Color(magraLight: 0x3C3C43, dark: 0xEBEBF5, lightAlpha: 0.18, darkAlpha: 0.18)
    /// Empty meter track: text-2 at 18%.
    public static let track = Color(magraLight: 0x59677A, dark: 0xB5C0CE, lightAlpha: 0.18, darkAlpha: 0.18)

    // MARK: Series (bind to a role, never a hue)
    public static let seriesProgress = Color(magraLight: 0x2B7F97, dark: 0x7CC7DC)
    public static let seriesAttendance = Color(magraLight: 0x0086CC, dark: 0x5DB9F0)
    public static let seriesWithdrawn = Color(magraLight: 0x4F4F53, dark: 0x77777D)
    public static let seriesPeople = Color(magraLight: 0x5B6B8C, dark: 0xA4B3D1)

    // MARK: Courses, in catalogue order; never green, teal or grey; always with the name
    public static let courses: [Color] = [
        Color(magraLight: 0x284CAC, dark: 0x618DF3),
        Color(magraLight: 0xBA4F1F, dark: 0xB74506),
        Color(magraLight: 0xB38F18, dark: 0xA88822),
        Color(magraLight: 0x8C5CBD, dark: 0x8256AF),
        Color(magraLight: 0xD86692, dark: 0xD55C8C),
        Color(magraLight: 0x841D6B, dark: 0xE6A2E7),
    ]
    public static let courseOther = Color(magraLight: 0x7D8898, dark: 0xA4AFBF)
    /// The colour of the course at a zero-based catalogue position.
    public static func course(_ index: Int) -> Color { index >= 0 && index < courses.count ? courses[index] : courseOther }
}

/// Accent pairs a product can use (A2: the light value takes white ink, the dark value black ink).
/// Set the product's accent in its config; `.custom` validates its pair with `MagraContrast`.
public enum MagraAccent: Sendable, Equatable {
    /// magra portal green: 5.1:1 on white, 9.7:1 on #151922.
    case portalGreen
    /// Tesatlas blue: 6.3:1 on white; the dark value takes black ink.
    case tesatlasBlue
    /// Any other pair, as 0xRRGGBB light and dark values.
    case custom(light: UInt32, dark: UInt32)

    public var light: UInt32 {
        switch self { case .portalGreen: 0x038008; case .tesatlasBlue: 0x1C5DBB; case .custom(let light, _): light }
    }
    public var dark: UInt32 {
        switch self { case .portalGreen: 0x5BD88A; case .tesatlasBlue: 0x62A3FF; case .custom(_, let dark): dark }
    }
    public var color: Color { Color(magraLight: light, dark: dark) }

    /// Problems with this pair, empty when it is usable: the accent needs 4.5:1 on the card in each
    /// appearance (links and labels) and 4.5:1 against its on-accent ink (white light, black dark).
    public var contrastProblems: [String] {
        var problems: [String] = []
        let lightOnCard = MagraContrast.ratio(light, MagraContrast.cardLight)
        let darkOnCard = MagraContrast.ratio(dark, MagraContrast.cardDark)
        let lightInk = MagraContrast.ratio(light, MagraContrast.white)
        let darkInk = MagraContrast.ratio(dark, MagraContrast.black)
        if lightOnCard < 4.5 { problems.append("light accent is \(lightOnCard.formatted(.number.precision(.fractionLength(1)))):1 on the card, needs 4.5:1") }
        if darkOnCard < 4.5 { problems.append("dark accent is \(darkOnCard.formatted(.number.precision(.fractionLength(1)))):1 on the card, needs 4.5:1") }
        if lightInk < 4.5 { problems.append("white ink on the light accent is \(lightInk.formatted(.number.precision(.fractionLength(1)))):1, needs 4.5:1") }
        if darkInk < 4.5 { problems.append("black ink on the dark accent is \(darkInk.formatted(.number.precision(.fractionLength(1)))):1, needs 4.5:1") }
        for (name, colours) in actionStates {
            for (appearance, fill, label) in [("light", colours.fill.light, colours.label.light), ("dark", colours.fill.dark, colours.label.dark)] {
                let ratio = MagraContrast.ratio(fill, label)
                if ratio < 4.5 { problems.append("\(name) label in \(appearance) is \(ratio.formatted(.number.precision(.fractionLength(2)))):1, needs 4.5:1") }
            }
        }
        return problems
    }

    /// Try Again after a failed read: the danger pair, as a secondary button tint.
    public static let danger = MagraAccent.custom(light: 0xB81C17, dark: 0xFF736B)

    /// The filled button: the accent with on-accent ink. Pressed, the fill moves `MagraOpacity.pressShift`
    /// away from its ink (toward black in light, white in dark), so pressing raises contrast instead of fading.
    public func primary(pressed: Bool) -> MagraActionColours {
        let shift = pressed ? MagraOpacity.pressShift : 0
        return MagraActionColours(
            fill: MagraHexPair(light: MagraContrast.mix(MagraContrast.black, over: light, amount: shift),
                               dark: MagraContrast.mix(MagraContrast.white, over: dark, amount: shift)),
            label: MagraHexPair(light: MagraContrast.white, dark: MagraContrast.black))
    }

    /// The secondary button: the accent wash (10% at rest, 18% pressed) composited on the card into an opaque
    /// fill, with the accent label, deepened (toward black in light, white in dark) only as far as 4.5:1 needs.
    public func secondary(pressed: Bool) -> MagraActionColours {
        let wash = pressed ? MagraOpacity.medium : MagraOpacity.tint
        let fillLight = MagraContrast.mix(light, over: MagraContrast.cardLight, amount: wash)
        let fillDark = MagraContrast.mix(dark, over: MagraContrast.cardDark, amount: wash)
        return MagraActionColours(
            fill: MagraHexPair(light: fillLight, dark: fillDark),
            label: MagraHexPair(light: MagraContrast.ink(light, on: fillLight, toward: MagraContrast.black),
                                dark: MagraContrast.ink(dark, on: fillDark, toward: MagraContrast.white)))
    }

    /// A text action (a section's "All"): the accent on the ground; pressed, it deepens by `pressShift`
    /// (raising contrast) instead of fading. The fill is the ground it sits on.
    public func link(pressed: Bool) -> MagraActionColours {
        let shift = pressed ? MagraOpacity.pressShift : 0
        return MagraActionColours(
            fill: MagraHexPair(light: MagraContrast.groundLight, dark: MagraContrast.groundDark),
            label: MagraHexPair(light: MagraContrast.mix(MagraContrast.black, over: light, amount: shift),
                                dark: MagraContrast.mix(MagraContrast.white, over: dark, amount: shift)))
    }

    /// Every action state of this accent, named, for validation and the measured table in 08-app-leg.
    public var actionStates: [(name: String, colours: MagraActionColours)] {
        [("primary", primary(pressed: false)), ("primary pressed", primary(pressed: true)),
         ("secondary", secondary(pressed: false)), ("secondary pressed", secondary(pressed: true)),
         ("link", link(pressed: false)), ("link pressed", link(pressed: true))]
    }
}

/// A 0xRRGGBB value per appearance.
public struct MagraHexPair: Sendable, Hashable {
    public let light: UInt32
    public let dark: UInt32
    public init(light: UInt32, dark: UInt32) {
        self.light = light
        self.dark = dark
    }
    public var color: Color { Color(magraLight: light, dark: dark) }
}

/// The opaque fill and label of one action state.
public struct MagraActionColours: Sendable, Hashable {
    public let fill: MagraHexPair
    public let label: MagraHexPair
}

public extension EnvironmentValues {
    /// The product accent the buttons compute their colours from; set it with `.magraAccent(_:)`.
    var magraAccent: MagraAccent {
        get { self[MagraAccentKey.self] }
        set { self[MagraAccentKey.self] = newValue }
    }
}

private struct MagraAccentKey: EnvironmentKey {
    static let defaultValue: MagraAccent = .portalGreen
}

public extension View {
    /// Sets the product accent: the tint (links, icons, the current navigation item) and the pair the buttons
    /// compute their opaque fills and labels from. Apply once at the root.
    func magraAccent(_ accent: MagraAccent) -> some View {
        self.tint(accent.color).environment(\.magraAccent, accent)
    }
}

/// WCAG 2 contrast for 0xRRGGBB values; used to validate product accents.
public enum MagraContrast {
    public static let white: UInt32 = 0xFFFFFF
    public static let black: UInt32 = 0x000000
    /// app-card light and dark.
    public static let cardLight: UInt32 = 0xFFFFFF
    public static let cardDark: UInt32 = 0x1C1C1E
    /// app-ground light and dark.
    public static let groundLight: UInt32 = 0xF2F2F7
    public static let groundDark: UInt32 = 0x000000
    /// app-well light and dark (a pressed row or chip).
    public static let wellLight: UInt32 = 0xF2F2F7
    public static let wellDark: UInt32 = 0x2C2C2E

    /// `top` at `amount` (0 to 1) over the opaque `bottom`: the opaque colour the screen shows (sRGB).
    public static func mix(_ top: UInt32, over bottom: UInt32, amount: Double) -> UInt32 {
        let a = min(max(amount, 0), 1)
        var out: UInt32 = 0
        for shift: UInt32 in [16, 8, 0] {
            let t = Double((top >> shift) & 0xFF), b = Double((bottom >> shift) & 0xFF)
            out |= UInt32((t * a + b * (1 - a)).rounded()) << shift
        }
        return out
    }

    /// `ink` moved toward `toward` in 4% steps until it reaches `minimum` against `fill`; unchanged when it
    /// already does.
    public static func ink(_ ink: UInt32, on fill: UInt32, toward: UInt32, minimum: Double = 4.5) -> UInt32 {
        var step = 0.0
        var result = ink
        while ratio(result, fill) < minimum && step < 1 {
            step += 0.04
            result = mix(toward, over: ink, amount: step)
        }
        return result
    }

    public static func luminance(_ hex: UInt32) -> Double {
        func channel(_ value: UInt32) -> Double {
            let c = Double(value & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(hex >> 16) + 0.7152 * channel(hex >> 8) + 0.0722 * channel(hex)
    }

    public static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

/// Topic hues (B1). Decorative only: a topic's label, its icon and its hero visual and chart marks.
/// Never an action (that is the product accent) and never a status (status is a word in its tone).
/// Topics are not courses: course colours stay on course screens. Ratios measured on app-card
/// (#FFFFFF / #1C1C1E), app-ground (#F2F2F7 / #000000) and the 7% insight wash at its strongest.
public enum MagraTopic: String, CaseIterable, Sendable, Identifiable {
    case pink, orange, amber, purple, indigo, cyan

    public var id: String { rawValue }

    /// Marks (icons, chart lines and bars, hero visuals, the chip icon): 3:1 or better on the card,
    /// the ground and the wash in both appearances.
    public var mark: Color { Color(magraLight: markHex.light, dark: markHex.dark) }
    /// Text in the topic colour (the topic label, the selected chip fill): 4.5:1 or better on the card
    /// in both appearances; chosen per appearance, dark on light, light on dark.
    public var ink: Color { Color(magraLight: inkHex.light, dark: inkHex.dark) }
    /// Text on an `ink` fill (the selected chip): white in light, black in dark.
    public var onInk: Color { MagraColor.onAccent }

    /// The selected chip's fill: the ink, opaque. Pressed, it moves `MagraOpacity.pressShift` away from its
    /// on-topic ink (toward black in light, white in dark), so pressing raises contrast instead of fading.
    public func chipFill(pressed: Bool) -> MagraHexPair {
        let shift = pressed ? MagraOpacity.pressShift : 0
        return MagraHexPair(light: MagraContrast.mix(MagraContrast.black, over: inkHex.light, amount: shift),
                            dark: MagraContrast.mix(MagraContrast.white, over: inkHex.dark, amount: shift))
    }

    /// topic-<hue>, light / dark.
    public var markHex: (light: UInt32, dark: UInt32) {
        switch self {
        case .pink: (0xDB4C7F, 0xFF6FA0)    // 3.9 card, 3.5 ground, 3.2 wash / 6.5, 8.0, 7.5
        case .orange: (0xDE5800, 0xFF9A4D)  // 3.8, 3.4, 3.1 / 8.1, 10.0, 9.3
        case .amber: (0xAC7B00, 0xF5C030)   // 3.8, 3.4, 3.1 / 10.1, 12.5, 11.5
        case .purple: (0xA563D6, 0xC58AF0)  // 3.9, 3.5, 3.3 / 6.7, 8.3, 7.7
        case .indigo: (0x716CDC, 0x8E8BFF)  // 4.3, 3.9, 3.6 / 5.9, 7.3, 6.8
        case .cyan: (0x0B8DB8, 0x4FD0F0)    // 3.8, 3.4, 3.2 / 9.4, 11.6, 10.7
        }
    }

    /// topic-<hue>-ink, light / dark.
    public var inkHex: (light: UInt32, dark: UInt32) {
        switch self {
        case .pink: (0xB4235A, 0xFF8AB3)    // 6.3 / 7.7 on the card
        case .orange: (0xA84300, 0xFFA766)  // 6.1 / 8.9
        case .amber: (0x806000, 0xF7C948)   // 5.8 / 10.9
        case .purple: (0x8340B8, 0xCF9CF5)  // 6.2 / 7.9
        case .indigo: (0x4B47C2, 0x9F9CFF)  // 7.0 / 7.0
        case .cyan: (0x0A6F90, 0x5ED6F2)    // 5.7 / 10.0
        }
    }
}

/// 4pt grid (Tesatlas TTSpace; magra s1 to s5).
public enum MagraSpace {
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let screenPadding: CGFloat = 16
    public static let sectionSpacing: CGFloat = 16
    public static let cardPadding: CGFloat = 16
    public static let tileGrid: CGFloat = 12
    public static let sheetBottomPadding: CGFloat = 24
    /// Space between a label and the line under it (row sub-lines, tile notes).
    public static let stack: CGFloat = 2
    /// Space around the insight hero.
    public static let heroSpacing: CGFloat = 24
}

public enum MagraRadius {
    /// The one app radius, drawn continuous: cards, buttons, pickers, skeleton bars.
    public static let card: CGFloat = 10
    /// Chart bars only.
    public static let chartBar: CGFloat = 5
    /// The system-coloured icon tile of a Settings row (the platform's Settings idiom only).
    public static let settingsTile: CGFloat = 7
}

public enum MagraLayout {
    public static let minimumTapTarget: CGFloat = 44
    public static let buttonHeight: CGFloat = 48
    public static let rowMinHeight: CGFloat = 44
    public static let tileMinHeight: CGFloat = 78
    public static let meterHeight: CGFloat = 6
    /// Readable column for onboarding, sheets and overlays on iPad and Mac.
    public static let contentMaxWidth: CGFloat = 560
    public static let hairlineWidth: CGFloat = 0.5
    /// Skeleton bar height inside a loading card.
    public static let skeletonBarHeight: CGFloat = 14
    /// Trend chart plot height (compact width; scales with Dynamic Type).
    public static let chartHeight: CGFloat = 180
    /// The latest-value dot on a chart, and the hollow marker's stroke.
    public static let chartDot: CGFloat = 9
    public static let chartLineWidth: CGFloat = 2.5
    public static let chartMarkerStroke: CGFloat = 2
    /// The hero figure's size at the default text size (scales with .largeTitle).
    public static let heroFigureSize: CGFloat = 64
    /// The widest a column in the hero figure's strip grows (wide screens).
    public static let heroColumnWidth: CGFloat = 16
    /// The insight hero's visual slot height.
    public static let heroVisualHeight: CGFloat = 148
    /// The icon tile of a Settings row.
    public static let settingsTile: CGFloat = 29
    /// A summary chip's minimum width in the horizontal strip.
    public static let chipMinWidth: CGFloat = 112
    /// The selected chip's outline (Increase Contrast) and the unselected chip's hairline.
    public static let chipSelectedBorder: CGFloat = 1.5
}

public enum MagraOpacity {
    public static let tint: Double = 0.10
    public static let medium: Double = 0.18
    /// A pressed filled control moves this far away from its ink (toward black in light, white in dark);
    /// nothing with text on it fades, because fading takes text under 4.5:1.
    public static let pressShift: Double = 0.16
    public static let reducedMotionFill: Double = 0.48
    /// The topic wash at the top of a single-topic insight page (B2: 6 to 8%).
    public static let topicWash: Double = 0.07
    /// Earlier periods in the hero figure's decorative strip.
    public static let heroHistory: Double = 0.35
    /// Where the wash has faded out, as a share of the page height.
    public static let topicWashFade: Double = 0.55
}

/// The motion ladder in seconds (magra dur-ack, dur-swap, dur-value, dur-show, dur-reduce).
public enum MagraDuration {
    public static let acknowledge: Double = 0.20
    public static let swap: Double = 0.30
    public static let value: Double = 0.35
    public static let showcase: Double = 0.60
    public static let reducedFade: Double = 0.12
    /// busy-min: a busy state (a fetch, a busy button) shows at least this long.
    public static let busyMinimum: Duration = .milliseconds(350)
    /// dur-confirm: the only deliberate delay.
    public static let confirmation: Duration = .milliseconds(300)
}
