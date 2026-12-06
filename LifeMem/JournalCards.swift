import CoreLocation
import CoreText
import UIKit

struct JournalCard: Identifiable {
    let image: URL
    var id: URL { image }
}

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
    private static let textAllowance: CGFloat = 3
    private static let paragraphGap: CGFloat = 6
    private let continuous: Bool
    private var bottom: CGFloat { continuous ? 900 : 457 }
    private var strips: [(url: URL, height: CGFloat)] = []
    private var stripHeight: CGFloat = 0
    private var sectionTitle: String?
    private var y: CGFloat = 52
    private var drawings: [(CGContext) -> Void] = []
    private var coverSpan: String?
    private(set) var pages: [JournalCard] = []

    init(directory: URL, day: Date, continuous: Bool = false) {
        self.continuous = continuous
        self.directory = directory
        date = day.formatted(.dateTime.year().month().day().weekday(.wide).locale(Locale(identifier: "zh_CN")))
    }

    func introduction(_ title: String, summary: String, span: String?, metrics: [JournalMetric], map: JournalRouteMap?, lead: UIImage?, excerpt: String?, featureLabel: String?) throws {
        coverSpan = span
        let titleFont = JournalTypography.heading(size: 30), summaryFont = UIFont.systemFont(ofSize: 13)
        let openingHeight = Self.measure(title, font: titleFont, width: textWidth) +
            Self.measure(summary, font: summaryFont, width: textWidth)
        let mapFirst = map != nil && openingHeight > 145
        if !mapFirst {
            try write(title, font: titleFont)
            if !summary.isEmpty { try write(summary, font: summaryFont, color: JournalPalette.muted) }
        }
        if let lead { try coverPhoto(lead, label: featureLabel, excerpt: excerpt) }
        let routeImage = map?.image()
        let mapHeight: CGFloat = map == nil ? 0 : (textWidth - 10) * JournalRouteMap.size.height / JournalRouteMap.size.width
        guard !metrics.isEmpty || map != nil else { return }
        let height = mapHeight + (metrics.isEmpty ? 10 : 55)
        try ensure(height)
        let card = CGRect(x: 24, y: y, width: textWidth, height: height)
        drawings.append { _ in
            Self.paperCard(card, radius: 13)
            let map = CGRect(x: card.minX + 5, y: card.minY + 5, width: card.width - 10, height: mapHeight)
            if let routeImage {
                let context = UIGraphicsGetCurrentContext()
                context?.saveGState()
                UIBezierPath(roundedRect: map, cornerRadius: 9).addClip()
                routeImage.draw(in: map)
                context?.restoreGState()
            }
            let column = card.width / CGFloat(max(1, metrics.count))
            for (i, metric) in metrics.enumerated() {
                let x = card.minX + CGFloat(i) * column
                let value = CGRect(x: x, y: map.maxY + 6, width: column, height: 18)
                Self.label(metric.value, in: value, size: 14, color: JournalPalette.ink, centered: true)
                Self.label(metric.label, in: value.offsetBy(dx: 0, dy: 19), size: 10, color: JournalPalette.muted, centered: true)
            }
        }
        y += height + 6
        if let map, !map.legend.isEmpty { try write(map.legend, font: .systemFont(ofSize: 11), color: JournalPalette.muted) }
        y += 8
        if mapFirst {
            try write(title, font: titleFont)
            if !summary.isEmpty { try write(summary, font: summaryFont, color: JournalPalette.muted) }
        }
    }

    private func coverPhoto(_ image: UIImage, label: String?, excerpt: String?) throws {
        let inset: CGFloat = 10
        let width = textWidth - 2 * inset
        let imageHeight = min(180, width * image.size.height / image.size.width)
        let imageWidth = imageHeight * image.size.width / image.size.height
        let quote = excerpt.map { "“" + $0 + "”" }
        let lines: [(text: String, font: UIFont)] = [
            label.map { ($0, UIFont.systemFont(ofSize: 11, weight: .medium)) },
            quote.map { ($0, JournalTypography.heading(size: 16, weight: .regular)) }
        ].compactMap { $0 }
        let sideWidth = width - imageWidth - 12
        if imageWidth < width * 0.55, !lines.isEmpty {
            let captions = lines.map { line in
                NSAttributedString(string: line.text, attributes: [.font: line.font, .foregroundColor: JournalPalette.accent])
            }
            let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
            let heights = captions.map { ceil($0.boundingRect(with: CGSize(width: sideWidth, height: .greatestFiniteMagnitude),
                                                               options: options, context: nil).height) }
            let captionHeight = heights.reduce(0, +) + CGFloat(heights.count - 1) * 8
            if captionHeight <= imageHeight {
                let height = 2 * inset + imageHeight
                try ensure(height)
                let card = CGRect(x: 24, y: y, width: textWidth, height: height)
                let photo = CGRect(x: card.minX + inset, y: y + inset, width: imageWidth, height: imageHeight)
                drawings.append { ctx in
                    Self.paperCard(card, radius: 13)
                    Self.drawPhoto(image, in: photo, fit: true, context: ctx)
                    var top = card.midY - captionHeight / 2
                    for (caption, height) in zip(captions, heights) {
                        caption.draw(with: CGRect(x: photo.maxX + 12, y: top, width: sideWidth, height: height),
                                     options: options, context: nil)
                        top += height + 8
                    }
                }
                y += height + 8
                return
            }
        }
        let textHeight = lines.reduce(CGFloat.zero) { $0 + ceil(Self.measure($1.text, font: $1.font, width: width)) + 9 }
        let height = 2 * inset + imageHeight + textHeight
        // Very long place names can span several strips. Let the normal text writer paginate them.
        try ensure(min(height, bottom))
        let card = CGRect(x: 24, y: y, width: textWidth, height: min(height, bottom - y))
        let photo = CGRect(x: card.midX - imageWidth / 2, y: y + inset, width: imageWidth, height: imageHeight)
        drawings.append { ctx in
            Self.paperCard(card, radius: 13)
            Self.drawPhoto(image, in: photo, fit: true, context: ctx)
        }
        y = photo.maxY + 6
        for line in lines { try write(line.text, font: line.font, color: JournalPalette.accent, inset: inset) }
        y += inset
    }

    func gapNote(_ note: JournalLayout.GapNote) throws {
        let title = "手动补记 · " + note.time
        let heading = UIFont.systemFont(ofSize: 12)
        let body = UIFont.systemFont(ofSize: 15)
        sectionTitle = nil
        try ensure(heading.lineHeight + body.lineHeight + 2 * (Self.paragraphGap + Self.textAllowance))
        try write(title, font: heading, color: JournalPalette.accent)
        sectionTitle = title
        try write(note.words, font: body)
    }

    func entry(_ section: JournalSection) throws {
        if !continuous && section.weight() == .chapter && !drawings.isEmpty { try finishPage() }
        sectionTitle = section.title
        let title = section.title, time = section.time
        switch section.weight() {
        case .chapter:
            try ensure(83)
            y += 4
            try write(time, font: .monospacedDigitSystemFont(ofSize: 11, weight: .medium), color: JournalPalette.accent)
            try write(title, font: JournalTypography.heading(size: 22))
            for note in section.notes { try write(note, font: .systemFont(ofSize: 15)) }
        case .stop:
            try stop(title, time: time)
        case .passage:
            try write(section.passageText, font: .systemFont(ofSize: 11), color: JournalPalette.muted)
        }
    }

    private func stop(_ title: String, time: String) throws {
        let inset: CGFloat = 10
        let width = textWidth - 2 * inset
        let heading = JournalTypography.heading(size: 15)
        let clock = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let afterCard: CGFloat = 8
        let nameSize = (title as NSString).size(withAttributes: [.font: heading])
        let timeSize = (time as NSString).size(withAttributes: [.font: clock])
        if !title.contains(where: \.isNewline), nameSize.width + timeSize.width + 12 <= width {
            let height = ceil(max(nameSize.height, timeSize.height)) + 2 * inset
            try ensure(height)
            let rect = CGRect(x: 24, y: y, width: textWidth, height: height)
            drawings.append { _ in
                Self.paperCard(rect, radius: 9)
                (title as NSString).draw(at: CGPoint(x: rect.minX + inset, y: rect.midY - nameSize.height / 2),
                                         withAttributes: [.font: heading, .foregroundColor: JournalPalette.ink])
                (time as NSString).draw(at: CGPoint(x: rect.maxX - inset - timeSize.width, y: rect.midY - timeSize.height / 2),
                                        withAttributes: [.font: clock, .foregroundColor: JournalPalette.muted])
            }
            y += height + afterCard
        } else {
            let titleHeight = ceil(Self.measure(title, font: heading, width: width)) + Self.textAllowance
            let timeHeight = ceil(Self.measure(time, font: clock, width: width)) + Self.textAllowance
            let height = 2 * inset + titleHeight + Self.paragraphGap + timeHeight
            try ensure(min(height, bottom - 52))
            let rect = CGRect(x: 24, y: y, width: textWidth, height: min(height, bottom - y))
            drawings.append { _ in Self.paperCard(rect, radius: 9) }
            y += inset
            try write(title, font: heading, inset: inset)
            try write(time, font: clock, color: JournalPalette.muted, inset: inset)
            // The text writer already advanced by one paragraph gap after the clock.
            y += inset - Self.paragraphGap + afterCard
        }
    }

    func coverReference(_ transcript: String?, at time: Date?) throws {
        let label = [time?.formatted(.dateTime.hour().minute()), "见封面照片"].compactMap { $0 }.joined(separator: " · ")
        try write(label, font: .systemFont(ofSize: 11), color: JournalPalette.muted)
        if let transcript { try write("“" + transcript + "”", font: JournalTypography.heading(size: 15, weight: .regular), inset: 8) }
    }

    private func photoSpace(_ height: CGFloat, entryName: String) throws {
        if y + height > bottom {
            try finishPage()
            if !continuous { continuation(entryName) }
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

    func photo(_ image: UIImage?, transcript: String?, duration: Double?, entryName: String) throws {
        let inset: CGFloat = 6
        let availableWidth = textWidth - 2 * inset
        let ratio = image.map { $0.size.width / max(1, $0.size.height) }
        let imageHeight = ratio.map { min(210, availableWidth / $0) } ?? 48
        let imageWidth = ratio.map { imageHeight * $0 } ?? availableWidth
        let bandHeight: CGFloat = duration == nil ? 0 : 28
        let quote = transcript.flatMap { $0.isEmpty ? nil : "“" + $0 + "”" }
        let font = JournalTypography.heading(size: 15, weight: .regular)
        let base = inset + imageHeight + bandHeight + inset
        let quoteHeight = quote.map { ceil(Self.measure($0, font: font, width: textWidth - 24)) + 9 } ?? 0
        try photoSpace(base + quoteHeight, entryName: entryName)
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
        y += base
        if let quote { try write(quote, font: font, inset: 12) }
        y += 8
    }

    func recording(label: String, duration: Double, transcript: String?, entryName: String) throws {
        let heading = UIFont.systemFont(ofSize: 12, weight: .semibold)
        let body = JournalTypography.heading(size: 15, weight: .regular)
        let allowance = Self.paragraphGap + Self.textAllowance
        let firstLine = transcript == nil ? 0 : body.lineHeight + allowance
        try photoSpace(heading.lineHeight + allowance + firstLine, entryName: entryName)
        try write("\(label) · \(max(1, Int(duration.rounded()))) 秒", font: heading, color: JournalPalette.accent)
        if let transcript { try write(transcript, font: body) }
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

    private func ensure(_ height: CGFloat) throws {
        if y + height > bottom && !drawings.isEmpty {
            try finishPage()
            if !continuous, let sectionTitle { continuation(sectionTitle) }
        }
    }

    private func continuation(_ title: String) {
        let rect = CGRect(x: 24, y: y, width: textWidth, height: 20)
        drawings.append { _ in Self.label(title, in: rect, size: 12, color: JournalPalette.accent) }
        y += 23
    }

    private func write(_ string: String, font: UIFont, color: UIColor? = nil, inset: CGFloat = 0) throws {
        let width = textWidth - 2 * inset
        let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color ?? JournalPalette.ink])
        let setter = CTFramesetterCreateWithAttributedString(text)
        var offset = 0
        var retriedOnNewPage = false
        while offset < text.length {
            try Task.checkCancellation()
            try ensure(font.lineHeight + Self.paragraphGap)
            let remaining = CFRange(location: offset, length: text.length - offset)
            let available = bottom - y
            let needed = CTFramesetterSuggestFrameSizeWithConstraints(setter, remaining, nil,
                CGSize(width: width, height: .greatestFiniteMagnitude), nil)
            let height = min(available, ceil(needed.height) + Self.textAllowance)
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
            let frame = CTFramesetterCreateFrame(setter, remaining, path, nil)
            let count = CTFrameGetVisibleStringRange(frame).length
            if count == 0 {
                guard !drawings.isEmpty, !retriedOnNewPage else { throw CocoaError(.formatting) }
                retriedOnNewPage = true
                try finishPage()
                if !continuous, let sectionTitle { continuation(sectionTitle) }
                continue
            }
            retriedOnNewPage = false
            let top = y
            drawings.append { ctx in
                ctx.saveGState()
                ctx.translateBy(x: 24 + inset, y: top + height)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textMatrix = .identity
                CTFrameDraw(frame, ctx)
                ctx.restoreGState()
            }
            y += height + Self.paragraphGap
            offset += count
            if offset < text.length {
                try finishPage()
                if !continuous, let sectionTitle { continuation(sectionTitle) }
            }
        }
    }

    func finishPage() throws {
        try Task.checkCancellation()
        guard !drawings.isEmpty else { return }
        let index = continuous ? strips.count + 1 : pages.count + 1
        let size = continuous ? CGSize(width: Self.size.width, height: ceil(y)) : Self.size
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.preferredRange = .standard
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { page in
            JournalPalette.paper.setFill()
            page.fill(CGRect(origin: .zero, size: size))
            if !continuous || index == 1 {
                let style: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: JournalPalette.accent]
                (date as NSString).draw(at: CGPoint(x: 24, y: 20), withAttributes: style)
                if index == 1, let coverSpan {
                    let span = coverSpan as NSString
                    span.draw(at: CGPoint(x: 336 - span.size(withAttributes: style).width, y: 20), withAttributes: style)
                }
                JournalPalette.rule.setFill()
                page.fill(CGRect(x: 24, y: 41, width: textWidth, height: 0.6))
            }
            if !continuous {
                Self.label(String(format: "%02d", index), in: CGRect(x: 150, y: 463, width: 60, height: 14),
                           size: 10, color: JournalPalette.muted, centered: true)
            }
            for draw in drawings { draw(page.cgContext) }
        }
        if continuous {
            stripHeight += size.height
            guard JournalLongImage.scale(width: Self.size.width, height: stripHeight + 18) != nil else { throw JournalImageError.tooTall }
            let url = directory.appending(path: "strip-\(index).png")
            guard let data = rendered.pngData() else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: url, options: .completeFileProtection)
            strips.append((url, size.height))
        } else {
            let url = directory.appending(path: String(format: "日记-%03d.jpg", index))
            guard let data = rendered.jpegData(compressionQuality: 0.91) else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: url, options: .completeFileProtection)
            pages.append(JournalCard(image: url))
        }
        drawings.removeAll()
        y = continuous ? 0 : 52
    }
    func finish() throws -> [JournalCard] {
        try finishPage()
        guard continuous else { return pages }
        let url = directory.appending(path: "行程日记.jpg")
        try JournalLongImage.write(strips: strips, width: Self.size.width, background: JournalPalette.paper, to: url)
        for strip in strips { try? FileManager.default.removeItem(at: strip.url) }
        return [JournalCard(image: url)]
    }
}
