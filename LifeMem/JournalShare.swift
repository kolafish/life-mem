import AVKit
import Photos
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

// A preview owns its files until the system share sheet has finished with them.
private final class ShareFiles {
    private static let root: URL = {
        let root = URL.temporaryDirectory.appending(path: "LifeMemJournalExports", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: root)
        return root
    }()
    let directory: URL

    init() throws {
        directory = Self.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private struct JournalActivity: UIViewControllerRepresentable {
    let urls: [URL]
    let files: ShareFiles

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let providers = urls.map { url in
            let provider = NSItemProvider()
            let type: UTType = url.pathExtension == "mp4" ? .mpeg4Movie : .jpeg
            provider.suggestedName = url.deletingPathExtension().lastPathComponent
            provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { [files] complete in
                withExtendedLifetime(files) { complete(url, false, nil) }
                return nil
            }
            return provider
        }
        return UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: providers))
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct JournalShare: View {
    let day: RouteReviewDay
    let picked: RouteReviewDay
    let title: String
    let dates: [RouteMemoryKey: [Date]]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.modelContext) private var context
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @AppStorage("matchDayPhotos") private var matchPhotos = false
    @State private var files: ShareFiles?
    @State private var pages: [JournalCard] = []
    @State private var movie: URL?
    @State private var player: AVPlayer?
    @State private var previewAudioUnavailable = false
    @AppStorage("journalShareMultipleImages") private var multipleImages = false
    @State private var wantsMovie = false
    @State private var hasVoice = false
    @State private var hasPhotoGroup = false
    @State private var tooTall = false
    @State private var ready: ShareRequest?
    private var request: ShareRequest { ShareRequest(movie: wantsMovie, multiple: multipleImages, retry: retry) }
    @State private var retry = 0
    @State private var failed = false
    @State private var delivery: Delivery?

    private struct Delivery: Identifiable {
        let id = UUID()
        let urls: [URL]
        let files: ShareFiles
    }
    @State private var routeDescription = ""
    @State private var pageIndex = 0
    @State private var status = "正在排版…"

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("分享格式", selection: $wantsMovie) {
                    Text("图片").tag(false)
                    Text("视频").tag(true)
                }.pickerStyle(.segmented)
                if !wantsMovie {
                    Picker("图片排版", selection: $multipleImages) {
                        Text("单张长图").tag(false)
                        Text("多张图片").tag(true)
                    }.pickerStyle(.segmented)
                }
                if failed {
                    ContentUnavailableView {
                        Label("暂时无法生成分享内容", systemImage: "exclamationmark.circle")
                    } description: { Text(tooTall ? "这份日记超过长图尺寸上限。可以切换多张图片，或返回日记减少收录的行程。" : "请确认可用空间充足，再试一次。") }
                    actions: {
                        if tooTall { Button("改为多张图片") { multipleImages = true } }
                        else { Button("重试") { retry += 1 } }
                    }
                } else if wantsMovie, let player {
                    VideoPlayer(player: player)
                        .aspectRatio(JournalMovie.size, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 12))
                        .frame(maxHeight: .infinity)
                        .accessibilityLabel("行程视频预览")
                        .accessibilityValue(routeDescription)
                } else if !wantsMovie && !multipleImages && ready == request, let page = pages.first,
                          let image = UIImage(contentsOfFile: page.image.path) {
                    ScrollView {
                        Image(uiImage: image).resizable().scaledToFit()
                            .accessibilityLabel("日记长图").accessibilityValue(routeDescription)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !wantsMovie && ready == request && !pages.isEmpty {
                    TabView(selection: $pageIndex) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { i, page in
                            if abs(i - pageIndex) <= 1, let image = UIImage(contentsOfFile: page.image.path) {
                                Image(uiImage: image).resizable().scaledToFit()
                                    .photoFrame(radius: 10)
                                    .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                                    .padding(8)
                                    .tag(i)
                                    .accessibilityLabel("日记第 \(i + 1) 张")
                                    .accessibilityValue(i == 0 ? routeDescription : "")
                            } else { Color.clear.tag(i) }
                        }
                    }.tabViewStyle(.page(indexDisplayMode: .never))
                    HStack {
                        Button { pageIndex -= 1 } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                            .disabled(pageIndex == 0).accessibilityLabel("上一张")
                        Text("\(pageIndex + 1) / \(pages.count)").font(.subheadline.monospacedDigit())
                        Button { pageIndex += 1 } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                            .disabled(pageIndex == pages.count - 1).accessibilityLabel("下一张")
                    }
                } else {
                    Spacer(); ProgressView(status); Spacer()
                }
                if ready == request && hasPhotoGroup {
                    Text("预览包含已收录段落中所有可读取的照片，展开或收起不影响分享范围。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if wantsMovie && previewAudioUnavailable {
                    Text("当前无法试听原声，导出的视频仍包含声音。").font(.footnote)
                } else if ready == request && hasVoice {
                    Text(wantsMovie ? "视频含原声" : "切换到视频可听原声")
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("journal-voice-hint")
                } else if ready == request && wantsMovie {
                    Text("静音视频").font(.caption).foregroundStyle(.secondary)
                }
                if ready == request && !wantsMovie && multipleImages && pages.count > 1 {
                    if typeSize.isAccessibilitySize {
                        VStack(spacing: 4) { shareCurrent; shareAll }
                    } else {
                        HStack(spacing: 12) { shareCurrent; shareAll }
                    }
                } else { shareAll }
            }
            .padding().background(Color(uiColor: JournalPalette.readingPaper))
            .navigationTitle("分享预览").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .tint(Color(uiColor: JournalPalette.readingAccent))
        .task(id: request) {
            let requested = request
            failed = false
            tooTall = false
            ready = nil
            pageIndex = 0
            player?.pause()
            player = nil
            movie = nil
            pages = []
            files = nil
            previewAudioUnavailable = false
            do {
                status = "正在排版…"
                let output = try ShareFiles()
                let result = try await prepare(in: output.directory, requested: requested)
                try Task.checkCancellation()
                files = output
                switch result {
                case .images(let cards): pages = cards
                case .movie(let url):
                    movie = url
                    // A just-finished recording can leave the shared session in record-only mode.
                    if hasVoice {
                        do { try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback) }
                        catch { previewAudioUnavailable = true }
                    }
                    player = AVPlayer(url: url)
                }
                ready = requested
            } catch {
                if !Task.isCancelled {
                    #if DEBUG
                    let problem = error as NSError
                    NSLog("Journal export error %@ (%d)", problem.domain, problem.code)
                    #endif
                    tooTall = error is JournalImageError
                    failed = true
                }
            }
        }
        .onDisappear { player?.pause() }
        .sheet(item: $delivery) { JournalActivity(urls: $0.urls, files: $0.files) }
    }

    private var shareCurrent: some View {
        Button("只分享当前这张") { if let files { delivery = Delivery(urls: [pages[pageIndex].image], files: files) } }
            .font(.subheadline).frame(minHeight: 44)
    }

    private var shareAll: some View {
        Button {
            player?.pause()
            guard let files else { return }
            delivery = Delivery(urls: wantsMovie ? [movie].compactMap { $0 } : pages.map(\.image), files: files)
        } label: {
            Label(wantsMovie ? "分享视频" : (multipleImages ? "分享全部图片" : "分享长图"), systemImage: "square.and.arrow.up")
                .foregroundStyle(Color(uiColor: JournalPalette.readingPaper))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(ready != request || failed || (wantsMovie ? movie == nil : pages.isEmpty))
        .accessibilityIdentifier("journal-system-share")
    }

    private struct ShareRequest: Equatable { let movie: Bool; let multiple: Bool; let retry: Int }

    private enum Output {
        case images([JournalCard])
        case movie(URL)
    }

    @MainActor private func prepare(in directory: URL, requested: ShareRequest) async throws -> Output {
        let continuous = !requested.movie && !requested.multiple
        let reader = ModelContext(context.container)
        let keys = DayMemories.keys(for: picked)
        let photos = try reader.fetch(DayMemories.photos(for: keys))
        let memories = DayMemories(notes: try reader.fetch(DayMemories.notes(for: keys)), photos: photos)
        let assigned = Set(photos.compactMap(\.assetID))
        let library = DayPhotoLibrary()
        defer { library.observe(false) }
        // Match against the entire day first so an excluded overlapping trip cannot change photo ownership.
        await library.refresh(day, detail: nil, enabled: matchPhotos, assignedIDs: assigned)
        let decisions = try reader.fetch(DayMemories.decisions(for: Array(library.available.keys)))
        let source = DayLibraryContext(assets: library.assets, excluded: Set(decisions.compactMap(\.assetID)))
        try Task.checkCancellation()
        let layout = JournalLayout(source: day, picked: picked, title: title, dates: dates, memories: memories,
                                   library: source, names: names, resolver: resolver, calendar: calendar)
        hasPhotoGroup = layout.sections.contains { $0.photos.count > 1 }
        let photosInOrder = layout.sections.flatMap(\.photos)
        hasVoice = photosInOrder.contains { $0.photo.saved?.voiceAudio != nil } ||
            layout.sections.contains { $0.recordings.contains { $0.readAudio() != nil } }
        let route = JournalRoute(day: picked) { resolver.label(near: $0, names: names) }
        let map = try await JournalRouteMap.prepare(route, size: requested.movie ? CGSize(width: 344, height: 284) : JournalRouteMap.size)
        try Task.checkCancellation()
        let legs = picked.entries.filter { $0.kind == .trip && !$0.moves.isEmpty }.count
        routeDescription = (["\(legs) 段行程"] + (map?.names ?? []) + ["\(layout.voiceCount) 段原声"]).joined(separator: "，")
        if requested.movie {
            let sources = directory.appending(path: "scenes", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: sources) }
            let story = JournalStory(directory: sources, date: day.date, map: map)
            try await story.opening(title: layout.coverTitle, summary: layout.summary)
            for passage in layout.passages {
                let section: JournalSection
                switch passage {
                case let .gap(note):
                    try await story.gapNote(note)
                    continue
                case let .section(_, value): section = value
                }
                let recordings = section.recordings.map { (recording: $0, audio: $0.readAudio()) }
                let opensWithVoice = section.entry.stay != nil && section.notes.isEmpty &&
                    section.detail.isEmpty && JournalCaptions.titles(for: section.title).count == 1 && recordings.first?.audio != nil
                if !opensWithVoice { try await story.passage(section) }
                for (recording, audio) in recordings {
                    try await story.memory(section: section, picture: nil, transcript: recording.transcript,
                                           audio: audio, time: nil, routeSection: section.id, voiceLabel: section.recordingLabel,
                                           missingMedia: "原声当前不可用")
                }
                for item in section.photos {
                    try Task.checkCancellation()
                    let picture = await image(item.photo)
                    try await story.memory(section: section, picture: picture, transcript: item.transcript,
                                           audio: item.photo.saved?.voiceAudio, time: item.photo.taken, routeSection: item.sectionID)
                }
            }
            try Task.checkCancellation()
            status = "正在合成视频…"
            return .movie(try await JournalMovie.render(await story.scenes, in: directory))
        }
        let cards = JournalCards(directory: directory, day: day.date, continuous: continuous)
        var feature: JournalPhoto?
        var lead: UIImage?
        var excerpt: String?
        var featureLabel: String?
        if continuous {
            if let (owner, item, picture) = try await coverPhoto(in: layout.sections) {
                feature = item
                lead = picture
                var parts = [owner.title]
                if let taken = item.photo.taken { parts.append(taken.formatted(.dateTime.hour().minute())) }
                if let seconds = item.photo.saved?.voiceDuration { parts.append("原声 \(max(1, Int(seconds.rounded()))) 秒") }
                featureLabel = parts.joined(separator: " · ")
                if let text = item.transcript {
                    excerpt = String(text.prefix(52)) + (text.count > 52 ? "…" : "")
                }
            }
        }
        try await cards.introduction(layout.coverTitle, summary: layout.summary, span: layout.span(),
                                     metrics: layout.routeMetrics + layout.mediaMetrics, map: map, lead: lead, excerpt: excerpt, featureLabel: featureLabel)
        for passage in layout.passages {
            let section: JournalSection
            switch passage {
            case let .gap(note):
                try await cards.gapNote(note)
                continue
            case let .section(_, value): section = value
            }
            try Task.checkCancellation()
            try await cards.entry(section)
            for recording in section.recordings { try await cards.recording(label: section.recordingLabel, duration: recording.duration, transcript: recording.transcript, entryName: section.title) }
            for row in section.photoRows(cover: feature) {
                try Task.checkCancellation()
                if row.first.matches(feature) {
                    let fullText = row.first.transcript
                    try await cards.coverReference(fullText == excerpt ? nil : fullText, at: row.first.photo.taken)
                    continue
                }
                let first = await image(row.first.photo)
                if let item = row.second {
                    let second = await image(item.photo)
                    try await cards.photoPair(first, second: second, entryName: section.title)
                } else {
                    let saved = row.first.photo.saved
                    try await cards.photo(first, transcript: row.first.transcript, duration: saved?.voiceDuration,
                                          entryName: section.title)
                }
            }
            await Task.yield()
        }
        return .images(try await cards.finish())
    }

    // The opening photograph must leave something worth reading in its original chapter.
    private func coverPhoto(in sections: [JournalSection]) async throws -> (JournalSection, JournalPhoto, UIImage)? {
        for preferVoice in [true, false] {
            for section in sections {
                let hasNote = section.notes.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                guard hasNote || section.photos.count > 1 else { continue }
                for item in section.photos where item.voiced == preferVoice {
                    try Task.checkCancellation()
                    guard let picture = await image(item.photo) else { continue }
                    if hasNote { return (section, item, picture) }
                    for other in section.photos where !item.matches(other) {
                        try Task.checkCancellation()
                        if other.photo.saved?.voiceAudio != nil || other.transcript != nil { return (section, item, picture) }
                        if await image(other.photo) != nil { return (section, item, picture) }
                    }
                }
            }
        }
        return nil
    }

    private func image(_ photo: GalleryPhoto) async -> UIImage? {
        if let saved = await photo.previewSource(maxPixels: 1200).load() { return saved }
        guard let asset = photo.asset else { return nil }
        return await Task.detached {
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .highQualityFormat
            var image: UIImage?
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1200, height: 1200),
                                                   contentMode: .aspectFit, options: options) { value, _ in image = value }
            return image
        }.value
    }
}
