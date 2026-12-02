import UIKit

/// Render story frames at their delivery aspect ratio; audio is aligned by JournalMovie.
actor JournalStory {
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
        let text = [summary, map?.legend ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let captions = JournalCaptions.pages(for: text)
        try add(title: title, time: date, picture: map?.image(), captions: captions, seconds: max(2.8, Double(captions.count) * 3))
    }

    func passage(_ section: JournalSection) throws {
        let chapter = section.weight() == .chapter
        let title = chapter ? section.title : section.passageTitle()
        let time = chapter ? section.time : section.passageTime()
        let words = ([section.detail] + section.notes).filter { !$0.isEmpty }.joined(separator: "\n")
        let captions = JournalCaptions.pages(for: words)
        if let map, map.hasPath(for: section.id) {
            for step in 1...5 {
                try add(title: title, time: time, picture: map.image(highlighting: section.id, progress: CGFloat(step) / 5),
                        captions: [section.detail], seconds: step == 5 ? 0.80 : 0.28)
            }
            if section.notes.isEmpty { return }
        }
        try add(title: title, time: time, picture: map?.image(highlighting: section.id), captions: captions,
                seconds: words.isEmpty ? 1.5 : max(2.5, Double(words.count) / 7))
    }

    func memory(section: JournalSection, picture: UIImage?, transcript: String?, audio: Data?, time: Date?, routeSection: String) throws {
        let band = time.map { $0.formatted(.dateTime.hour().minute()) } ?? section.time
        let voice = try audio.map { data in
            let url = directory.appending(path: UUID().uuidString + ".m4a")
            try data.write(to: url, options: .completeFileProtection)
            return url
        }
        let fallback = picture == nil && voice == nil ? "照片当前不可用" : ""
        let caption = JournalCaptions.pages(for: transcript ?? fallback, spoken: true)
        try add(title: section.title, time: band, picture: picture ?? map?.image(highlighting: routeSection),
                captions: caption, seconds: max(2.6, Double(caption.count) * 2.6), voice: voice,
                isMemory: true, insetMap: picture == nil ? nil : map?.image(highlighting: routeSection))
    }

    private func add(title: String, time: String, picture: UIImage?, captions: [String], seconds: Double,
                     voice: URL? = nil, isMemory: Bool = false, insetMap: UIImage? = nil) throws {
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
                    JournalPalette.paper.setFill()
                    context.fill(CGRect(origin: .zero, size: Self.size))
                    let inset: CGFloat = 22
                    Self.text(time, in: CGRect(x: inset, y: 32, width: 316, height: 20),
                              font: .monospacedDigitSystemFont(ofSize: 13, weight: .medium), color: JournalPalette.accent)
                    let heading = UIFont(name: "STSongti-SC-Bold", size: 29) ?? UIFont.systemFont(ofSize: 29, weight: .semibold)
                    Self.text(title, in: CGRect(x: inset, y: 59, width: 316, height: 87), font: heading, color: JournalPalette.ink)
                    if let picture {
                        let area = CGRect(x: isMemory ? 12 : 8, y: 140, width: isMemory ? 336 : 344, height: insetMap == nil ? 301 : 270)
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
                        UIImage(systemName: "waveform")?.withTintColor(JournalPalette.accent, renderingMode: .alwaysOriginal)
                            .draw(in: CGRect(x: inset, y: 455, width: 23, height: 19))
                        Self.text("照片原声", in: CGRect(x: 52, y: 456, width: 170, height: 20),
                                  font: .systemFont(ofSize: 12, weight: .medium), color: JournalPalette.accent)
                    }
                    Self.text(caption, in: CGRect(x: inset, y: 486, width: 316, height: 130),
                              font: JournalCaptions.font, color: JournalPalette.ink)
                }
                try data.write(to: url, options: .completeFileProtection)
            }
            frames.append(JournalMovie.Frame(image: url, weight: max(1, caption.count)))
        }
        scenes.append(JournalMovie.Scene(frames: frames, seconds: seconds, voice: voice))
    }

    private static func text(_ value: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        (value as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                 attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style], context: nil)
    }
}
