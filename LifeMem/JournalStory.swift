import CoreImage
import UIKit

/// Render story frames at their delivery aspect ratio; audio is aligned by JournalMovie.
actor JournalStory {
    private static let imageContext = CIContext(options: [.cacheIntermediates: false])
    private static let size = CGSize(width: 360, height: 640)
    private let directory: URL
    private let date: String
    private let map: JournalRouteMap?
    private(set) var scenes: [JournalMovie.Scene] = []

    init(directory: URL, date: Date, map: JournalRouteMap?) {
        self.directory = directory
        self.date = date.formatted(.dateTime.year().month().day().weekday(.wide).locale(Locale(identifier: "zh_CN")))
        self.map = map
    }

    func opening(title: String, summary: String) throws {
        let captions = JournalCaptions.opening(summary: summary, legend: map?.legendEntries ?? [])
        let picture = map?.image()
        let heading = try leadingTitlePages(JournalCaptions.titles(for: title), time: date, picture: picture)
        try add(title: heading, time: date, picture: picture, captions: captions, seconds: max(2.8, Double(captions.count) * 3))
    }

    func gapNote(_ note: JournalLayout.GapNote) throws {
        try add(title: "手动补记", time: note.time, picture: nil, captions: JournalCaptions.pages(for: note.words),
                seconds: max(2.5, Double(note.words.count) / 7))
    }

    func passage(_ section: JournalSection) throws {
        let chapter = section.weight() == .chapter
        let time = chapter ? section.time : section.passageTime()
        let headings = JournalCaptions.titles(for: chapter ? section.title : section.passageTitle())
        let title = try leadingTitlePages(headings, time: time, picture: headings.count > 1 ? map?.image(highlighting: section.id) : nil)
        var content = section.notes
        if let map, map.hasPath(for: section.id) {
            for step in 1...5 {
                try add(title: title, time: time, picture: map.image(highlighting: section.id, progress: CGFloat(step) / 5),
                        captions: [section.detail], seconds: step == 5 ? 0.80 : 0.28)
            }
            if content.isEmpty { return }
        } else if !section.detail.isEmpty {
            content.insert(section.detail, at: 0)
        }
        let words = content.joined(separator: "\n")
        let captions = JournalCaptions.pages(for: words)
        try add(title: title, time: time, picture: map?.image(highlighting: section.id), captions: captions,
                seconds: words.isEmpty ? 1.5 : max(2.5, Double(words.count) / 7))
    }

    func memory(section: JournalSection, picture: UIImage?, transcript: String?, audio: Data?, time: Date?, routeSection: String, voiceLabel: String = "照片原声", missingMedia: String = "照片当前不可用") throws {
        let band = time.map { $0.formatted(.dateTime.hour().minute()) } ?? section.time
        let voice = try audio.map { data in
            let url = directory.appending(path: UUID().uuidString + ".m4a")
            try data.write(to: url, options: .completeFileProtection)
            return url
        }
        let fallback = picture == nil && voice == nil ? missingMedia : ""
        let caption = JournalCaptions.pages(for: transcript ?? fallback, spoken: true)
        try add(title: JournalCaptions.titles(for: section.title).first ?? section.title, time: band, picture: picture ?? map?.image(highlighting: routeSection),
                captions: caption, seconds: max(2.6, Double(caption.count) * 2.6), voice: voice, voiceLabel: voiceLabel,
                isMemory: true, backdrop: picture.flatMap(Self.softBackdrop), insetMap: picture == nil ? nil : map?.image(highlighting: routeSection))
    }

    private func leadingTitlePages(_ headings: [String], time: String, picture: UIImage?) throws -> String {
        for heading in headings.dropLast() {
            try add(title: heading, time: time, picture: picture, captions: [""], seconds: max(2, Double(heading.count) / 8))
        }
        return headings.last ?? ""
    }

    private func add(title: String, time: String, picture: UIImage?, captions: [String], seconds: Double,
                     voice: URL? = nil, voiceLabel: String = "原声", isMemory: Bool = false, backdrop: UIImage? = nil, insetMap: UIImage? = nil) throws {
        var frames: [JournalMovie.Frame] = []
        for caption in captions {
            try Task.checkCancellation()
            let url = directory.appending(path: UUID().uuidString + ".jpg")
            try autoreleasepool {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 2
                format.opaque = true
                format.preferredRange = .standard
                let data = UIGraphicsImageRenderer(size: Self.size, format: format).jpegData(withCompressionQuality: 0.94) { context in
                    let box = CGRect(origin: .zero, size: Self.size)
                    JournalPalette.paper.setFill()
                    context.fill(box)
                    if let backdrop {
                        backdrop.draw(in: box)
                        UIColor.black.withAlphaComponent(0.66).setFill()
                        context.fill(box)
                    }
                    let ink = backdrop == nil ? JournalPalette.ink : UIColor.white
                    let accent = backdrop == nil ? JournalPalette.accent : UIColor(red: 0.83, green: 0.90, blue: 0.84, alpha: 1)
                    let inset: CGFloat = 22
                    Self.text(time, in: CGRect(x: inset, y: 32, width: 316, height: 20),
                              font: .monospacedDigitSystemFont(ofSize: 13, weight: .medium), color: accent)
                    Self.text(title, in: CGRect(x: inset, y: 59, width: 316, height: 87), font: JournalCaptions.headingFont, color: ink)
                    if let picture {
                        let area = CGRect(x: isMemory ? 12 : 8, y: 154, width: isMemory ? 336 : 344, height: insetMap == nil ? 287 : 256)
                        let scale = min(area.width / picture.size.width, area.height / picture.size.height)
                        let width = picture.size.width * scale, height = picture.size.height * scale
                        let rect = CGRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
                        context.cgContext.saveGState()
                        UIBezierPath(roundedRect: rect, cornerRadius: 8).addClip()
                        picture.draw(in: rect)
                        context.cgContext.restoreGState()
                    }
                    if let insetMap {
                        let height: CGFloat = 64
                        let width = height * insetMap.size.width / insetMap.size.height
                        let rect = CGRect(x: 338 - width, y: 416, width: width, height: height)
                        context.cgContext.saveGState()
                        UIBezierPath(roundedRect: rect, cornerRadius: 6).addClip()
                        insetMap.draw(in: rect)
                        context.cgContext.restoreGState()
                    }
                    if voice != nil {
                        UIImage(systemName: "waveform")?.withTintColor(accent, renderingMode: .alwaysOriginal)
                            .draw(in: CGRect(x: inset, y: 455, width: 23, height: 19))
                        Self.text(voiceLabel, in: CGRect(x: 52, y: 456, width: 170, height: 20),
                                  font: .systemFont(ofSize: 12, weight: .medium), color: accent)
                    }
                    Self.text(caption, in: CGRect(x: inset, y: 486, width: 316, height: 130),
                              font: JournalCaptions.font, color: ink)
                }
                try data.write(to: url, options: .completeFileProtection)
            }
            frames.append(JournalMovie.Frame(image: url, weight: max(1, caption.count)))
        }
        scenes.append(JournalMovie.Scene(frames: frames, seconds: seconds, voice: voice))
    }

    private static func softBackdrop(_ picture: UIImage) -> UIImage? {
        guard let cg = picture.cgImage else { return nil }
        let scale = 96 / CGFloat(max(cg.width, cg.height))
        let small = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blur = small.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 7])
        return imageContext.createCGImage(blur, from: small.extent.integral).map { UIImage(cgImage: $0) }
    }

    private static func text(_ value: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        (value as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                 attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style], context: nil)
    }
}
