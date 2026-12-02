import SwiftUI

enum JournalTypography {
    static func heading(size: CGFloat, weight: UIFont.Weight = .semibold) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.serif) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }
}

struct JournalHeading: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: UIFont.Weight

    init(_ style: Font.TextStyle, size: CGFloat, weight: UIFont.Weight = .semibold) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(Font(JournalTypography.heading(size: size, weight: weight)))
    }
}
