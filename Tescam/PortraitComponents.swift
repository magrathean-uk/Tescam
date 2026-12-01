#if os(iOS)
import SwiftUI

// MARK: - Motion tokens (Teslatlas-derived, Reduce-Motion aware)

enum TescamMotion {
  /// Snappy selection changes (pill picker, toggles).
  static let pill: Animation = MagraMotion.acknowledge(reduceMotion: false)
  /// Content reveal / section entrance.
  static let reveal: Animation = MagraMotion.swap(reduceMotion: false)
  /// Numeric text transitions.
  static let numeric: Animation = MagraMotion.value(reduceMotion: false)
  /// Button press feedback.
  static let press: Animation = MagraMotion.acknowledge(reduceMotion: false)
}

// MARK: - Staggered reveal (section entrance)

private struct StaggeredRevealModifier<Trigger: Hashable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isVisible = false

  let index: Int
  let trigger: Trigger
  let baseDelay: Double
  let offsetY: CGFloat
  let disabled: Bool

  func body(content: Content) -> some View {
    content
      .opacity(isVisible ? 1 : 0)
      .onAppear { revealIn() }
      .onChange(of: trigger) { _, _ in
        isVisible = false
        revealIn()
      }
  }

  private func revealIn() {
    guard !reduceMotion, !disabled else {
      isVisible = true
      return
    }
    let delay = max(0, baseDelay * Double(index))
    withAnimation(TescamMotion.reveal.delay(delay)) {
      isVisible = true
    }
  }
}

extension View {
  /// Fades + lifts a view in, staggered by `index`. No-op under Reduce Motion.
  func tescamReveal<Trigger: Hashable>(
    index: Int,
    trigger: Trigger,
    baseDelay: Double = 0.045,
    offsetY: CGFloat = 10,
    disabled: Bool = false
  ) -> some View {
    modifier(StaggeredRevealModifier(index: index, trigger: trigger, baseDelay: baseDelay, offsetY: offsetY, disabled: disabled))
  }
}

// MARK: - Full-width primary CTA (Teslatlas PrimaryButtonStyle parity)

struct TescamCTAButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var tint: Color? = nil

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(TescamTheme.Typography.cardTitle)
      .frame(maxWidth: .infinity)
      .frame(minHeight: TescamTheme.Metrics.primaryButtonHeight)
      .foregroundStyle(isEnabled ? (tint == nil ? TescamTheme.Colors.onAccent : TescamTheme.Colors.textPrimary) : TescamTheme.Colors.textSecondary)
      .background(
        RoundedRectangle(cornerRadius: TescamTheme.Metrics.controlCorner, style: .continuous)
          .fill(isEnabled ? (tint ?? TescamTheme.Colors.accent) : MagraColor.disabledFill)
      )
      .contentShape(RoundedRectangle(cornerRadius: TescamTheme.Metrics.controlCorner, style: .continuous))
      .animation(reduceMotion ? nil : TescamMotion.press, value: configuration.isPressed)
  }
}

// MARK: - In-scroll page header (no floating nav title)

struct TescamPageHeader: View {
  let title: String
  var subtitle: String? = nil
  var subtitleSystemImage: String? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.xs) {
      Text(title)
        .font(TescamTheme.Typography.pageTitle)
        .foregroundStyle(TescamTheme.Colors.textPrimary)
        .accessibilityAddTraits(.isHeader)

      if let subtitle, !subtitle.isEmpty {
        HStack(spacing: TescamTheme.Spacing.s) {
          if let subtitleSystemImage {
            Image(systemName: subtitleSystemImage)
              .font(TescamTheme.Typography.label)
          }
          Text(subtitle)
            .font(TescamTheme.Typography.bodySmall)
        }
        .foregroundStyle(TescamTheme.Colors.textSecondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

// MARK: - Sliding-pill segmented picker

struct TescamPillOption<Value: Hashable> {
  let value: Value
  let label: String

  init(_ value: Value, _ label: String) {
    self.value = value
    self.label = label
  }
}

struct TescamPillPicker<Value: Hashable>: View {
  let options: [TescamPillOption<Value>]
  @Binding var selection: Value
  var accessibilityLabel: String = "Options"

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Namespace private var namespace

  var body: some View {
    HStack(spacing: TescamTheme.Spacing.xs) {
      ForEach(options.indices, id: \.self) { index in
        let option = options[index]
        let isActive = option.value == selection
        Button {
          withAnimation(reduceMotion ? nil : TescamMotion.pill) {
            selection = option.value
          }
        } label: {
          Text(option.label)
            .font(TescamTheme.Typography.label)
            .foregroundStyle(isActive ? TescamTheme.Colors.onAccent : TescamTheme.Colors.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(minHeight: TescamTheme.Metrics.touchTarget)
            .background {
              if isActive {
                RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous)
                  .fill(TescamTheme.Colors.accent)
                  .matchedGeometryEffect(id: "pill", in: namespace)
              }
            }
            .contentShape(RoundedRectangle(cornerRadius: TescamTheme.Metrics.compactCorner, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.label)
        .accessibilityAddTraits(isActive ? [.isSelected, .isButton] : .isButton)
      }
    }
    .padding(TescamTheme.Spacing.xs)
    .background(
      RoundedRectangle(cornerRadius: TescamTheme.Metrics.controlCorner, style: .continuous)
        .fill(TescamTheme.Colors.surface)
    )
    .overlay(
      RoundedRectangle(cornerRadius: TescamTheme.Metrics.controlCorner, style: .continuous)
        .stroke(TescamTheme.Colors.stroke, lineWidth: 0.5)
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel(accessibilityLabel)
  }
}

// MARK: - Titled section surface

struct TescamSectionCard<Content: View>: View {
  let title: String
  var systemImage: String? = nil
  var padding: CGFloat = TescamTheme.Metrics.cardPaddingCompact
  @ViewBuilder var content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: TescamTheme.Spacing.m) {
      HStack(spacing: TescamTheme.Spacing.tightGap) {
        if let systemImage {
          Image(systemName: systemImage)
            .font(TescamTheme.Typography.label)
            .foregroundStyle(TescamTheme.Colors.textSecondary)
        }
        Text(title)
          .font(TescamTheme.Typography.label)
          .foregroundStyle(TescamTheme.Colors.textSecondary)
          .tracking(0.6)
        Spacer(minLength: 0)
      }
      content()
    }
    .padding(padding)
    .frame(maxWidth: .infinity, alignment: .leading)
    .glassSurface(role: .panel, radius: TescamTheme.Metrics.cardCorner)
  }
}
#endif
