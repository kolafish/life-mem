import CoreLocation
import CoreText
import UIKit

enum JournalPalette {
    static let paper = UIColor(red: 0.985, green: 0.98, blue: 0.966, alpha: 1)
    static let ink = UIColor(red: 0.13, green: 0.16, blue: 0.15, alpha: 1)
    static let accent = UIColor(red: 0.18, green: 0.34, blue: 0.30, alpha: 1)

    static let readingPaper = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.09, green: 0.10, blue: 0.09, alpha: 1) : paper
    }
    static let readingAccent = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.65, green: 0.81, blue: 0.72, alpha: 1) : accent
    }
}

// Render and release one page at a time. Only flattened pixels leave the app.
actor JournalCards {
    static let size = CGSize(width: 360, height: 480)
    private let directory: URL
    private let date: String
    private let textWidth: CGFloat = 312
    private let bottom: CGFloat = 457
    private var y: CGFloat = 52
    private var drawings: [(CGContext) -> Void] = []
    private var voice: URL?
    private(set) var pages: [JournalCard] = []

    init(directory: URL, day: Date) {
        self.directory = directory
        date = day.formatted(.dateTime.year().month().day().weekday(.wide).locale(Locale(identifier: "zh_CN")))
    }

    func introduction(_ title: String, summary: String, day: RouteReviewDay) throws {
        try write(title.isEmpty ? "当日日记" : title, font: Self.heading(size: 29))
        try write(summary, font: .systemFont(ofSize: 16))
        let paths = day.entries.flatMap { entry -> [[CLLocationCoordinate2D]] in
            if let stay = entry.stay { return [[stay.coordinate]] }
            return entry.segments.map(\.coordinates)
        }.filter { !$0.isEmpty }
        if !paths.isEmpty {
            try ensure(108)
            let box = CGRect(x: 24, y: y, width: textWidth, height: 94)
            drawings.append { _ in Self.drawRoute(paths, in: box) }
            y += 108
        }
    }

    func entry(_ title: String, time: String, note: String) throws {
        try ensure(86)
        let top = y
        drawings.append { ctx in
            ctx.setStrokeColor(UIColor(white: 0.78, alpha: 1).cgColor)
            ctx.setLineWidth(0.5)
            ctx.move(to: CGPoint(x: 24, y: top)); ctx.addLine(to: CGPoint(x: 336, y: top)); ctx.strokePath()
        }
        y += 9
        try write(time, font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium), color: JournalPalette.accent)
        try write(title, font: Self.heading(size: 21))
        if !note.isEmpty { try write(note, font: .systemFont(ofSize: 17)) }
    }

    func photo(_ image: UIImage?, transcript: String?, audio: Data?, entryName: String) throws {
        let height = image.map { min(247, textWidth * $0.size.height / max(1, $0.size.width)) } ?? 42
        let pageBefore = pages.count
        if voice != nil && audio != nil { try finishPage() }
        try ensure(height + 44)
        if pages.count != pageBefore { try write(entryName, font: .systemFont(ofSize: 14, weight: .semibold), color: JournalPalette.accent) }
        try ensure(height + 20)
        if let image {
            let ratio = min(textWidth / image.size.width, height / image.size.height)
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            let rect = CGRect(x: (Self.size.width - size.width) / 2, y: y, width: size.width, height: size.height)
            drawings.append { ctx in
                ctx.saveGState()
                UIBezierPath(roundedRect: rect, cornerRadius: 5).addClip()
                image.draw(in: rect)
                ctx.restoreGState()
            }
            y += size.height + 9
        } else { try write("照片当前不可用", font: .systemFont(ofSize: 14), color: JournalPalette.accent) }
        if let audio {
            let url = directory.appending(path: UUID().uuidString + ".m4a")
            try audio.write(to: url, options: .completeFileProtection)
            voice = url
        }
        if let transcript, !transcript.isEmpty {
            try write("留言 · " + transcript, font: .systemFont(ofSize: 16), color: JournalPalette.accent)
        }
    }

    private static func heading(size: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: .semibold)
        guard let serif = base.fontDescriptor.withDesign(.serif) else { return base }
        return UIFont(descriptor: serif, size: size)
    }

    private func ensure(_ height: CGFloat) throws {
        if y + height > bottom && !drawings.isEmpty { try finishPage() }
    }

    private func write(_ string: String, font: UIFont, color: UIColor? = nil) throws {
        let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color ?? JournalPalette.ink])
        let setter = CTFramesetterCreateWithAttributedString(text)
        var offset = 0
        while offset < text.length {
            try Task.checkCancellation()
            try ensure(font.lineHeight + 6)
            let remaining = CFRange(location: offset, length: text.length - offset)
            let available = bottom - y
            let needed = CTFramesetterSuggestFrameSizeWithConstraints(setter, remaining, nil,
                CGSize(width: textWidth, height: .greatestFiniteMagnitude), nil)
            let height = min(available, ceil(needed.height) + 3)
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: textWidth, height: height), transform: nil)
            let frame = CTFramesetterCreateFrame(setter, remaining, path, nil)
            let count = CTFrameGetVisibleStringRange(frame).length
            guard count > 0 else { throw CocoaError(.formatting) }
            let top = y
            drawings.append { ctx in
                ctx.saveGState()
                ctx.translateBy(x: 24, y: top + height)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textMatrix = .identity
                CTFrameDraw(frame, ctx)
                ctx.restoreGState()
            }
            y += height + 6
            offset += count
            if offset < text.length { try finishPage() }
        }
    }

    func finishPage() throws {
        try Task.checkCancellation()
        guard !drawings.isEmpty else { return }
        let index = pages.count + 1
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: Self.size, format: format).jpegData(withCompressionQuality: 0.91) { page in
            JournalPalette.paper.setFill()
            page.fill(CGRect(origin: .zero, size: Self.size))
            let style: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: JournalPalette.accent]
            (date as NSString).draw(at: CGPoint(x: 24, y: 20), withAttributes: style)
            let pageNumber = "\(index)" as NSString
            pageNumber.draw(at: CGPoint(x: 336 - pageNumber.size(withAttributes: style).width, y: 20), withAttributes: style)
            for draw in drawings { draw(page.cgContext) }
        }
        let url = directory.appending(path: String(format: "日记-%03d.jpg", index))
        try data.write(to: url, options: .completeFileProtection)
        pages.append(JournalCard(image: url, voice: voice))
        voice = nil
        drawings.removeAll()
        y = 52
    }

    private static func drawRoute(_ paths: [[CLLocationCoordinate2D]], in box: CGRect) {
        guard let origin = paths.first?.first else { return }
        let longitudeScale = max(0.01, cos(origin.latitude * .pi / 180))
        let lines = paths.map { path in path.map { c in
            CGPoint(x: ((c.longitude - origin.longitude + 540).truncatingRemainder(dividingBy: 360) - 180) * longitudeScale,
                    y: origin.latitude - c.latitude)
        } }
        let bounds = lines.joined().reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        let scale = min((box.width - 36) / max(bounds.width, 0.0001), (box.height - 38) / max(bounds.height, 0.0001))
        UIColor(red: 0.91, green: 0.94, blue: 0.91, alpha: 1).setFill()
        UIBezierPath(roundedRect: box, cornerRadius: 6).fill()
        let color = UIColor(red: 0.18, green: 0.37, blue: 0.32, alpha: 1)
        color.setStroke()
        color.setFill()
        for line in lines {
            let path = UIBezierPath()
            for (i, point) in line.enumerated() {
                let p = CGPoint(x: box.midX + (point.x - bounds.midX) * scale, y: box.midY + 6 + (point.y - bounds.midY) * scale)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                if i == 0 || i == line.count - 1 { UIBezierPath(ovalIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)).fill() }
            }
            path.lineWidth = 2; path.lineJoinStyle = .round; path.lineCapStyle = .round
            path.stroke()
        }
        ("路线示意" as NSString).draw(at: CGPoint(x: box.minX + 8, y: box.minY + 5),
                                  withAttributes: [.font: UIFont.systemFont(ofSize: 10), .foregroundColor: color])
    }
}
