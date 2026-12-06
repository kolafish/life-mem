import SwiftUI

enum RouteStyle {
    static let accent = Color.indigo
    static let stay = Color.teal
    static let pageMargin: CGFloat = 16
    static let cardRadius: CGFloat = 16
    static let page = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
}

extension TravelMode {
    var mapColor: Color {
        switch self {
        case .walking: .green
        case .cycling: .orange
        case .automotive: .blue
        case .stationary: RouteStyle.stay
        case .unknown: .gray
        }
    }
}

extension View {
    func routeCard(radius: CGFloat = RouteStyle.cardRadius) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(RouteStyle.surface, in: .rect(cornerRadius: radius))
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
        let shape = RoundedRectangle(cornerRadius: radius)
        content.clipShape(shape)
            .overlay {
                shape.strokeBorder((scheme == .dark ? Color.white : .black).opacity(0.12), lineWidth: 1 / scale)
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
            Circle().fill(.red).frame(width: 9, height: 9)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.red.opacity(0.09), in: .capsule)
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
        Button(action: action) {
            Group {
                if compact { Label(title, systemImage: symbol).labelStyle(.iconOnly) }
                else { Label(title, systemImage: symbol).lineLimit(1) }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, compact ? 0 : 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(.regularMaterial, in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .padding(8)
    }
}

struct RecordControlButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
