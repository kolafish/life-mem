import SwiftUI

enum RouteStyle {
    static let accent = DesignSystem.Colors.brand
    static let accentFill = DesignSystem.Colors.brandFill
    static let stay = DesignSystem.Colors.stay
    static let record = DesignSystem.Colors.record
    static let pageMargin: CGFloat = DesignSystem.Spacing.pageMargin
    static let cardRadius: CGFloat = DesignSystem.Radius.card
    static let page = DesignSystem.Colors.canvas
    static let surface = DesignSystem.Colors.surface
}

extension TravelMode {
    var mapColor: Color {
        switch self {
        case .walking: DesignSystem.Colors.walk
        case .cycling: DesignSystem.Colors.cycle
        case .automotive: DesignSystem.Colors.drive
        case .stationary: DesignSystem.Colors.stay
        case .unknown: DesignSystem.Colors.unknown
        }
    }
}

extension View {
    func routeCard(radius: CGFloat = RouteStyle.cardRadius) -> some View {
        surfaceCard(radius: radius)
    }
}

struct RouteRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

private struct PhotoFrame: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.clipShape(shape)
            .overlay {
                shape.strokeBorder((scheme == .dark ? Color.white : .black).opacity(0.10), lineWidth: 1 / scale)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func photoFrame(radius: CGFloat) -> some View {
        modifier(PhotoFrame(radius: radius))
    }
}

struct CaptureStatus: View {
    let text: String

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Circle().fill(DesignSystem.Colors.record).frame(width: 9, height: 9)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(DesignSystem.Colors.recordSoft, in: .capsule)
    }
}

struct MapOverlayButton: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let title: String
    let symbol: String
    var iconOnly = false
    let action: () -> Void

    var body: some View {
        let compact = iconOnly || textSize.isAccessibilitySize
        FloatingButton(title: title, symbol: symbol, showsTitle: !compact, action: action)
            .padding(8)
    }
}

typealias RecordControlButtonStyle = TactilePressButtonStyle
