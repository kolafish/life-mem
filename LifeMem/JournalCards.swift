import CoreLocation
import CoreText
import UIKit

enum JournalPalette {
    static let paper = UIColor(red: 0.985, green: 0.98, blue: 0.966, alpha: 1)
    static let ink = UIColor(red: 0.13, green: 0.16, blue: 0.15, alpha: 1)
    static let accent = UIColor(red: 0.18, green: 0.34, blue: 0.30, alpha: 1)

    static let muted = UIColor(red: 0.32, green: 0.36, blue: 0.33, alpha: 1)
    static let tint = UIColor(red: 0.93, green: 0.95, blue: 0.92, alpha: 1)
    static let rule = UIColor(red: 0.83, green: 0.84, blue: 0.79, alpha: 1)
    static let readingSheet = UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.14, green: 0.15, blue: 0.14, alpha: 1) : .white
    }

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
    private var coverSpan: String?
    private var voice: URL?
    private(set) var pages: [JournalCard] = []

    init(directory: URL, day: Date) {
        self.directory = directory
        date = day.formatted(.dateTime.year().month().day().weekday(.wide).locale(Locale(identifier: "zh_CN")))
    }

    func introduction(_ title: String, summary: String, span: String?, metrics: [JournalMetric], day: RouteReviewDay) throws {
        coverSpan = span
        try write(title, font: Self.heading(size: 30))
        if !summary.isEmpty { try write(summary, font: .systemFont(ofSize: 13), color: JournalPalette.muted) }
        let paths = day.entries.flatMap { entry -> [[CLLocationCoordinate2D]] in
            if let stay = entry.stay { return [[stay.coordinate]] }
            return entry.segments.map(\.coordinates)
        }.filter { !$0.isEmpty }
        let mapHeight: CGFloat = paths.isEmpty ? 0 : 92
        guard !metrics.isEmpty || !paths.isEmpty else { return }
        let height = mapHeight + (metrics.isEmpty ? 10 : 55)
        try ensure(height)
        let card = CGRect(x: 24, y: y, width: textWidth, height: height)
        drawings.append { _ in
            Self.paperCard(card, radius: 13)
            let map = CGRect(x: card.minX + 5, y: card.minY + 5, width: card.width - 10, height: mapHeight)
            if !paths.isEmpty { Self.drawRoute(paths, in: map) }
            let column = card.width / CGFloat(max(1, metrics.count))
            for (i, metric) in metrics.enumerated() {
                let x = card.minX + CGFloat(i) * column
                let value = CGRect(x: x, y: map.maxY + 6, width: column, height: 18)
                Self.label(metric.value, in: value, size: 14, color: JournalPalette.ink, centered: true)
                Self.label(metric.label, in: value.offsetBy(dx: 0, dy: 19), size: 10, color: JournalPalette.muted, centered: true)
            }
        }
        y += height + 14
    }

    func entry(_ section: JournalSection) throws {
        let title = section.title, time = section.time
        switch section.weight() {
        case .chapter:
            try ensure(83)
            y += 4
            try write(time, font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium), color: JournalPalette.accent)
            try write(title, font: Self.heading(size: 22))
            for note in section.notes { try write(note, font: .systemFont(ofSize: 15)) }
        case .stop:
            let text = [time, title].joined(separator: " · ")
            let font = Self.heading(size: 15)
            let height = ceil(Self.measure(text, font: font, width: textWidth - 20)) + 20
            if height < bottom - 52 {
                try ensure(height)
                let rect = CGRect(x: 24, y: y, width: textWidth, height: height)
                drawings.append { _ in Self.paperCard(rect, radius: 9) }
                y += 6
            }
            try write(text, font: font, inset: 10)
            y += 8
        case .passage:
            try write(section.passageText, font: .systemFont(ofSize: 11), color: JournalPalette.muted)
        }
    }

    private func photoSpace(_ height: CGFloat, entryName: String, newVoice: Bool = false) throws {
        if newVoice && voice != nil || y + height > bottom {
            try finishPage()
            let rect = CGRect(x: 24, y: y, width: textWidth, height: 20)
            drawings.append { _ in Self.label(entryName, in: rect, size: 12, color: JournalPalette.accent) }
            y += 23
        }
    }

    func photoPair(_ first: UIImage?, second: UIImage?, entryName: String) throws {
        let width = (textWidth - 8) / 2
        let height = width / 1.45
        try photoSpace(height, entryName: entryName)
        let rect = CGRect(x: 24, y: y, width: width, height: height)
        drawings.append { ctx in
            Self.drawPhoto(first, in: rect, context: ctx)
            Self.drawPhoto(second, in: rect.offsetBy(dx: width + 8, dy: 0), context: ctx)
        }
        y += height + 8
    }

    func photo(_ image: UIImage?, transcript: String?, duration: Double?, audio: Data?, entryName: String) throws {
        let inset: CGFloat = 6
        let availableWidth = textWidth - 2 * inset
        let ratio = image.map { $0.size.width / max(1, $0.size.height) }
        let imageHeight = ratio.map { min(210, availableWidth / $0) } ?? 48
        let imageWidth = ratio.map { imageHeight * $0 } ?? availableWidth
        let bandHeight: CGFloat = duration == nil ? 0 : 28
        let quote = transcript.flatMap { $0.isEmpty ? nil : "“" + $0 + "”" }
        let font = Self.heading(size: 15, weight: .regular)
        let base = inset + imageHeight + bandHeight + inset
        let quoteHeight = quote.map { ceil(Self.measure($0, font: font, width: textWidth - 24)) + 9 } ?? 0
        try photoSpace(base + quoteHeight, entryName: entryName, newVoice: audio != nil)
        let top = y
        let rect = CGRect(x: 24, y: top, width: textWidth, height: min(base + quoteHeight, bottom - top))
        drawings.append { ctx in
            Self.paperCard(rect, radius: 12)
            let picture = CGRect(x: rect.midX - imageWidth / 2, y: top + inset, width: imageWidth, height: imageHeight)
            Self.drawPhoto(image, in: picture, fit: true, context: ctx)
            if let duration {
                let band = CGRect(x: rect.minX + inset, y: picture.maxY + 4, width: availableWidth, height: 22)
                JournalPalette.tint.setFill()
                UIBezierPath(roundedRect: band, cornerRadius: 11).fill()
                let configuration = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                UIImage(systemName: "waveform", withConfiguration: configuration)?
                    .withTintColor(JournalPalette.accent, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: band.minX + 9, y: band.minY + 4, width: 14, height: 14))
                Self.label("照片原声 · \(max(1, Int(duration.rounded()))) 秒",
                           in: band.insetBy(dx: 29, dy: 3), size: 11, color: JournalPalette.accent)
            }
        }
        if let audio {
            let url = directory.appending(path: UUID().uuidString + ".m4a")
            try audio.write(to: url, options: .completeFileProtection)
            voice = url
        }
        y += base
        if let quote { try write(quote, font: font, inset: 12) }
        y += 8
    }

    private static func paperCard(_ rect: CGRect, radius: CGFloat) {
        let outline = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        UIColor.white.setFill()
        outline.fill()
        JournalPalette.rule.setStroke()
        outline.lineWidth = 0.6
        outline.stroke()
    }

    private static func label(_ string: String, in rect: CGRect, size: CGFloat, color: UIColor, centered: Bool = false) {
        let style = NSMutableParagraphStyle()
        style.alignment = centered ? .center : .left
        style.lineBreakMode = .byTruncatingTail
        (string as NSString).draw(in: rect, withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: .medium),
                                                             .foregroundColor: color, .paragraphStyle: style])
    }

    private static func drawPhoto(_ image: UIImage?, in rect: CGRect, fit: Bool = false, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        UIBezierPath(roundedRect: rect, cornerRadius: 6).addClip()
        JournalPalette.tint.setFill()
        UIRectFill(rect)
        guard let image else {
            label("照片当前不可用", in: CGRect(x: rect.minX, y: rect.midY - 9, width: rect.width, height: 18),
                  size: 12, color: JournalPalette.muted, centered: true)
            return
        }
        let horizontal = rect.width / image.size.width, vertical = rect.height / image.size.height
        let scale = fit ? min(horizontal, vertical) : max(horizontal, vertical)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
    }

    private static func measure(_ string: String, font: UIFont, width: CGFloat) -> CGFloat {
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
        return CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil).height
    }

    private static func heading(size: CGFloat, weight: UIFont.Weight = .semibold) -> UIFont {
        if let font = UIFont(name: weight == .regular ? "Songti SC Regular" : "Songti SC Bold", size: size) { return font }
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        guard let serif = base.fontDescriptor.withDesign(.serif) else { return base }
        return UIFont(descriptor: serif, size: size)
    }

    private func ensure(_ height: CGFloat) throws {
        if y + height > bottom && !drawings.isEmpty { try finishPage() }
    }

    private func write(_ string: String, font: UIFont, color: UIColor? = nil, inset: CGFloat = 0) throws {
        let width = textWidth - 2 * inset
        let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color ?? JournalPalette.ink])
        let setter = CTFramesetterCreateWithAttributedString(text)
        var offset = 0
        while offset < text.length {
            try Task.checkCancellation()
            try ensure(font.lineHeight + 6)
            let remaining = CFRange(location: offset, length: text.length - offset)
            let available = bottom - y
            let needed = CTFramesetterSuggestFrameSizeWithConstraints(setter, remaining, nil,
                CGSize(width: width, height: .greatestFiniteMagnitude), nil)
            let height = min(available, ceil(needed.height) + 3)
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
            let frame = CTFramesetterCreateFrame(setter, remaining, path, nil)
            let count = CTFrameGetVisibleStringRange(frame).length
            if count == 0 {
                guard !drawings.isEmpty else { throw CocoaError(.formatting) }
                try finishPage()
                continue
            }
            let top = y
            drawings.append { ctx in
                ctx.saveGState()
                ctx.translateBy(x: 24 + inset, y: top + height)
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
            if index == 1, let coverSpan {
                let span = coverSpan as NSString
                span.draw(at: CGPoint(x: 336 - span.size(withAttributes: style).width, y: 20), withAttributes: style)
            }
            JournalPalette.rule.setFill()
            page.fill(CGRect(x: 24, y: 41, width: textWidth, height: 0.6))
            Self.label(String(format: "%02d", index), in: CGRect(x: 150, y: 463, width: 60, height: 14),
                       size: 10, color: JournalPalette.muted, centered: true)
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
