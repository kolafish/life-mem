import SwiftUI
import UIKit

enum DesignSystem {
    enum Colors {
        static let canvas = adaptive(light: 0xF5F3EE, dark: 0x101214)
        static let surface = adaptive(light: 0xFFFFFF, dark: 0x1B1E21)
        static let surfaceElevated = adaptive(light: 0xFFFFFF, dark: 0x23272B)

        static let ink = adaptive(light: 0x1C1B19, dark: 0xF2F0EA)
        static let inkSecondary = adaptive(light: 0x6E6A61, dark: 0x9A968D)
        static let inkTertiary = adaptive(light: 0xA9A59C, dark: 0x6E6B64)
        static let hairline = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.10)
                : UIColor.black.withAlphaComponent(0.07)
        })

        static let brand = adaptive(light: 0x1F7A6B, dark: 0x3FB59E)
        static let brandFill = adaptive(light: 0x1F7A6B, dark: 0x21806F)
        static let brandSoft = adaptive(light: 0xE3F0EC, dark: 0x183630)
        static let stay = adaptive(light: 0x2D6A8E, dark: 0x5EA4CA)
        static let record = adaptive(light: 0xF2554A, dark: 0xFF6B5F)
        static let recordSoft = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? uiColor(hex: 0xFF6B5F, alpha: 0.20)
                : uiColor(hex: 0xF2554A, alpha: 0.11)
        })

        // Travel mode colors (brightened in dark mode for map contrast).
        static let walk = adaptive(light: 0x2FA36B, dark: 0x46BD84)
        static let cycle = adaptive(light: 0xF29B30, dark: 0xFFAE47)
        static let drive = adaptive(light: 0x3D7BF2, dark: 0x5991FF)
        static let unknown = adaptive(light: 0x8A8F98, dark: 0x9DA2AB)

        // Place category colors.
        static let home = adaptive(light: 0xE07A5F, dark: 0xEC8E74)
        static let work = adaptive(light: 0x3D5A80, dark: 0x6382AB)
        static let dining = adaptive(light: 0xF2A541, dark: 0xFFB759)
        static let shopping = adaptive(light: 0xC46BAE, dark: 0xD982C3)
        static let exercise = adaptive(light: 0x2FA36B, dark: 0x46BD84)
        static let leisure = adaptive(light: 0x8E7DBE, dark: 0xA696D4)
        static let other = adaptive(light: 0x8A8F98, dark: 0x9DA2AB)

        private static func adaptive(light: UInt32, dark: UInt32) -> Color {
            Color(uiColor: UIColor { traits in
                uiColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
            })
        }

        private static func uiColor(hex: UInt32, alpha: CGFloat = 1) -> UIColor {
            let red = CGFloat((hex >> 16) & 0xFF) / 255
            let green = CGFloat((hex >> 8) & 0xFF) / 255
            let blue = CGFloat(hex & 0xFF) / 255
            return UIColor(red: red, green: green, blue: blue, alpha: alpha)
        }
    }

    enum Typography {
        static func serif(_ style: Font.TextStyle, weight: Font.Weight = .semibold) -> Font {
            Font.system(style, design: .serif, weight: weight)
        }

        static func numeric(_ style: Font.TextStyle, weight: Font.Weight = .bold) -> Font {
            Font.system(style, design: .rounded, weight: weight).monospacedDigit()
        }

        static func label(_ style: Font.TextStyle = .subheadline, weight: Font.Weight = .semibold) -> Font {
            Font.system(style, design: .default, weight: weight)
        }
    }

    enum Spacing {
        static let pageMargin: CGFloat = 16
        static let cardPadding: CGFloat = 16
        static let sectionGap: CGFloat = 20
        static let itemGap: CGFloat = 10
        static let minTapTarget: CGFloat = 44
    }

    enum Radius {
        static let card: CGFloat = 22
        static let sheet: CGFloat = 30
        static let control: CGFloat = 14
        static let photo: CGFloat = 12
        static let chip: CGFloat = 15

        static func concentric(outer: CGFloat, padding: CGFloat) -> CGFloat {
            max(4, outer - padding)
        }
    }

    enum Motion {
        static let spring = Animation.spring(response: 0.35, dampingFraction: 0.85)
        static let press = Animation.easeOut(duration: 0.15)
        static let pressScale: CGFloat = 0.96
    }
}

struct TactilePressButtonStyle: ButtonStyle {
    var isStatic = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shouldScale = isEnabled && configuration.isPressed && !reduceMotion && !isStatic
        configuration.label
            .scaleEffect(shouldScale ? DesignSystem.Motion.pressScale : 1)
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed && (reduceMotion || isStatic) ? 0.72 : 1))
            .animation(reduceMotion || isStatic ? nil : DesignSystem.Motion.press, value: configuration.isPressed)
    }
}

private struct SurfaceCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    let radius: CGFloat
    let padding: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(DesignSystem.Colors.surface, in: shape)
            .overlay {
                if colorScheme == .dark {
                    shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.04), radius: 1, y: 1)
            .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.06), radius: 6, y: 3)
    }
}

private struct FloatingShadowModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.05), radius: 2, y: 1)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.12), radius: 10, y: 5)
    }
}

extension View {
    func surfaceCard(
        radius: CGFloat = DesignSystem.Radius.card,
        padding: CGFloat = DesignSystem.Spacing.cardPadding
    ) -> some View {
        modifier(SurfaceCardModifier(radius: radius, padding: padding))
    }

    func floatingShadow() -> some View {
        modifier(FloatingShadowModifier())
    }
}

struct MetricView: View {
    enum Layout {
        case regular, compact
    }

    let value: String
    var unit: String? = nil
    let label: String
    var layout: Layout = .regular
    var alignment: HorizontalAlignment = .center

    var body: some View {
        VStack(alignment: alignment, spacing: layout == .compact ? 2 : 4) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(DesignSystem.Typography.numeric(layout == .compact ? .title3 : .title2))
                    .foregroundStyle(DesignSystem.Colors.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let unit, !unit.isEmpty {
                    Text(unit)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        .lineLimit(1)
                }
            }
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }
}

struct PillButton: View {
    enum Style {
        case prominent
        case subtle
        case tinted
        case selectable(isSelected: Bool)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    let title: String
    var symbol: String? = nil
    var symbolColor: Color? = nil
    var style: Style = .subtle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(resolvedSymbolColor)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(DesignSystem.Typography.label(.subheadline, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(backgroundColor, in: Capsule())
            .overlay {
                if showsSurfaceOutline {
                    Capsule()
                        .strokeBorder(
                            (colorScheme == .dark ? Color.white : .black).opacity(colorScheme == .dark ? 0.10 : 0.06),
                            lineWidth: 1 / displayScale
                        )
                        .allowsHitTesting(false)
                }
            }
            .frame(minWidth: DesignSystem.Spacing.minTapTarget, minHeight: DesignSystem.Spacing.minTapTarget)
            .contentShape(Capsule())
        }
        .buttonStyle(TactilePressButtonStyle())
        .accessibilityAddTraits(isSelectedState ? .isSelected : [])
    }

    private var isSelectedState: Bool {
        if case .selectable(true) = style { return true }
        return false
    }

    private var showsSurfaceOutline: Bool {
        switch style {
        case .subtle, .selectable(false): true
        case .prominent, .tinted, .selectable(true): false
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .prominent: .white
        case .subtle: DesignSystem.Colors.ink
        case .tinted: DesignSystem.Colors.brand
        case let .selectable(isSelected): isSelected ? DesignSystem.Colors.surface : DesignSystem.Colors.ink
        }
    }

    private var resolvedSymbolColor: Color {
        if let symbolColor {
            if case .selectable(true) = style { return foregroundColor }
            return symbolColor
        }
        return foregroundColor
    }

    private var backgroundColor: Color {
        switch style {
        case .prominent: DesignSystem.Colors.brandFill
        case .subtle: DesignSystem.Colors.surface
        case .tinted: DesignSystem.Colors.brandSoft
        case let .selectable(isSelected): isSelected ? DesignSystem.Colors.ink : DesignSystem.Colors.surface
        }
    }
}

struct FloatingButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    let title: String
    let symbol: String
    var showsTitle = false
    var tint: Color = DesignSystem.Colors.ink
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if showsTitle {
                    Label(title, systemImage: symbol)
                        .font(DesignSystem.Typography.label(.subheadline, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                } else {
                    Image(systemName: symbol)
                        .font(.body.weight(.semibold))
                }
            }
            .foregroundStyle(tint)
            .frame(minWidth: DesignSystem.Spacing.minTapTarget, minHeight: DesignSystem.Spacing.minTapTarget)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        (colorScheme == .dark ? Color.white : .black).opacity(colorScheme == .dark ? 0.14 : 0.06),
                        lineWidth: 1 / displayScale
                    )
                    .allowsHitTesting(false)
            }
            .contentShape(Capsule())
            .floatingShadow()
        }
        .buttonStyle(TactilePressButtonStyle())
        .accessibilityLabel(title)
    }
}

struct MapCard<Hero: View, HeroOverlay: View, Footer: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    var radius: CGFloat = DesignSystem.Radius.card
    var heroHeight: CGFloat = 172
    var showsBottomScrim = true
    @ViewBuilder let hero: () -> Hero
    @ViewBuilder let heroOverlay: () -> HeroOverlay
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                hero()
                    .frame(maxWidth: .infinity)
                    .frame(height: heroHeight)
                    .clipped()
                if showsBottomScrim {
                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.68)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: min(heroHeight * 0.58, 96))
                    .allowsHitTesting(false)
                }
                heroOverlay()
                    .frame(maxWidth: .infinity, maxHeight: heroHeight)
            }
            .frame(height: heroHeight)
            footer()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DesignSystem.Spacing.cardPadding)
        }
        .background(DesignSystem.Colors.surface, in: shape)
        .clipShape(shape)
        .overlay {
            if colorScheme == .dark {
                shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.04), radius: 1, y: 1)
        .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.07), radius: 8, y: 4)
    }
}

extension MapCard where HeroOverlay == EmptyView {
    init(
        radius: CGFloat = DesignSystem.Radius.card,
        heroHeight: CGFloat = 172,
        showsBottomScrim: Bool = true,
        @ViewBuilder hero: @escaping () -> Hero,
        @ViewBuilder footer: @escaping () -> Footer
    ) {
        self.radius = radius
        self.heroHeight = heroHeight
        self.showsBottomScrim = showsBottomScrim
        self.hero = hero
        self.heroOverlay = { EmptyView() }
        self.footer = footer
    }
}

enum TimelineSpine {
    static let railColumnWidth: CGFloat = 34
    static let nodeSize: CGFloat = 32
    fileprivate static let timeTrailingPadding: CGFloat = 4
    fileprivate static let nodeTopOffset: CGFloat = 6

    fileprivate static func resolvedTimeWidth(_ scaled: CGFloat) -> CGFloat {
        min(scaled, 72)
    }

    struct StopRow<Content: View>: View {
        @ScaledMetric(relativeTo: .caption) private var timeColumnWidth: CGFloat = 46
        let time: String
        let symbol: String
        let color: Color
        var isCandidate = false
        var isActive = false
        var connectsTop = true
        var connectsBottom = true
        @ViewBuilder let content: () -> Content

        var body: some View {
            let timeWidth = TimelineSpine.resolvedTimeWidth(timeColumnWidth)
            let railLeading = timeWidth + TimelineSpine.timeTrailingPadding

            HStack(alignment: .top, spacing: 0) {
                Text(time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .frame(width: timeWidth, alignment: .trailing)
                    .padding(.trailing, TimelineSpine.timeTrailingPadding)
                    .padding(.top, 8)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                node
                    .padding(.top, TimelineSpine.nodeTopOffset)
                    .frame(width: railColumnWidth)
                    .accessibilityHidden(true)

                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 8)
                    .padding(.bottom, 10)
            }
            .background(alignment: .leading) {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(connectsTop ? DesignSystem.Colors.hairline : .clear)
                        .frame(width: 2, height: TimelineSpine.nodeTopOffset + nodeSize / 2)
                    Rectangle()
                        .fill(connectsBottom ? DesignSystem.Colors.hairline : .clear)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                }
                .frame(width: railColumnWidth)
                .padding(.leading, railLeading)
                .accessibilityHidden(true)
            }
        }

        @ViewBuilder
        private var node: some View {
            if isCandidate {
                Circle()
                    .fill(DesignSystem.Colors.surface)
                    .frame(width: nodeSize - 2, height: nodeSize - 2)
                    .overlay {
                        Circle()
                            .strokeBorder(DesignSystem.Colors.brand, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    }
                    .frame(width: nodeSize, height: nodeSize)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: nodeSize, height: nodeSize)
                    .overlay {
                        Circle()
                            .strokeBorder(DesignSystem.Colors.canvas, lineWidth: 2.5)
                    }
                    .overlay {
                        Image(systemName: symbol)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .background {
                        if isActive {
                            Circle()
                                .fill(color.opacity(0.20))
                                .frame(width: nodeSize + 10, height: nodeSize + 10)
                        }
                    }
            }
        }
    }

    struct MoveConnector<Content: View>: View {
        @ScaledMetric(relativeTo: .caption) private var timeColumnWidth: CGFloat = 46
        let mode: TravelMode
        @ViewBuilder let content: () -> Content

        var body: some View {
            let timeWidth = TimelineSpine.resolvedTimeWidth(timeColumnWidth)
            let railLeading = timeWidth + TimelineSpine.timeTrailingPadding

            HStack(alignment: .center, spacing: 0) {
                Color.clear
                    .frame(width: timeWidth, height: 1)
                    .padding(.trailing, TimelineSpine.timeTrailingPadding)

                Color.clear
                    .frame(width: railColumnWidth, height: 1)
                    .accessibilityHidden(true)

                content()
                    .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                    .padding(.leading, 8)
                    .padding(.vertical, 6)
            }
            .background(alignment: .leading) {
                rail
                    .frame(width: railColumnWidth)
                    .padding(.leading, railLeading)
                    .accessibilityHidden(true)
            }
        }

        private var rail: some View {
            GeometryReader { proxy in
                let centerX = proxy.size.width / 2
                Path { path in
                    path.move(to: CGPoint(x: centerX, y: 0))
                    path.addLine(to: CGPoint(x: centerX, y: proxy.size.height))
                }
                .stroke(
                    mode.mapColor,
                    style: StrokeStyle(
                        lineWidth: 3.5,
                        lineCap: .round,
                        dash: mode == .walking ? [1, 7] : []
                    )
                )
            }
        }
    }
}
