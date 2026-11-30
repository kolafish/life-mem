import SwiftUI

enum RouteStyle {
    static let pageMargin: CGFloat = 16
    static let cardRadius: CGFloat = 16
    static let page = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
}

extension View {
    func routeCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(RouteStyle.surface, in: .rect(cornerRadius: RouteStyle.cardRadius))
    }
}

struct RouteRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}
