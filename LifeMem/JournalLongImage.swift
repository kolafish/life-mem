import UIKit

enum JournalImageError: Error { case tooTall }

enum JournalLongImage {
    // Bound both the pixel count and the long edge before allocating the final bitmap.
    static func scale(width: CGFloat, height: CGFloat) -> CGFloat? {
        [CGFloat(3), 2].first { height * $0 <= 16_000 && width * height * $0 * $0 <= 12_000_000 }
    }

    static func write(strips: [(url: URL, height: CGFloat)], width: CGFloat, background: UIColor, to url: URL) throws {
        let height = strips.reduce(CGFloat(18)) { $0 + $1.height }
        guard !strips.isEmpty, let scale = scale(width: width, height: height) else { throw JournalImageError.tooTall }
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        format.preferredRange = .standard
        var complete = true
        let bytes = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.92) { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            var top: CGFloat = 0
            for strip in strips {
                autoreleasepool {
                    guard !Task.isCancelled, let image = UIImage(contentsOfFile: strip.url.path) else { complete = false; return }
                    image.draw(in: CGRect(x: 0, y: top, width: size.width, height: strip.height))
                    top += strip.height
                }
                if !complete { break }
            }
        }
        try Task.checkCancellation()
        guard complete else { throw CocoaError(.fileReadCorruptFile) }
        try bytes.write(to: url, options: .completeFileProtection)
    }
}
