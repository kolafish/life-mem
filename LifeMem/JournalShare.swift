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

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let providers = urls.map { url in
            let provider = NSItemProvider()
            let type: UTType = url.pathExtension == "mp4" ? .mpeg4Movie : .jpeg
            provider.suggestedName = url.deletingPathExtension().lastPathComponent
            provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { complete in
                complete(url, false, nil)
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
    let name: (RouteReviewEntry) -> String

    @Environment(\.dismiss) private var dismiss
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
    @State private var wantsMovie = false
    @State private var retry = 0
    @State private var failed = false
    @State private var delivery: Delivery?

    private struct Delivery: Identifiable {
        let id = UUID()
        let urls: [URL]
    }
    @State private var pageIndex = 0
    @State private var status = "正在排版…"

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if !pages.isEmpty, pages.contains(where: { $0.voice != nil }) {
                    Picker("分享格式", selection: $wantsMovie) {
                        Text("图文卡片").tag(false)
                        Text("有声视频").tag(true)
                    }.pickerStyle(.segmented)
                }
                if failed {
                    ContentUnavailableView {
                        Label("暂时无法生成分享内容", systemImage: "exclamationmark.circle")
                    } description: { Text("请确认可用空间充足，再试一次。") }
                    actions: { Button("重试") { retry += 1 } }
                } else if wantsMovie, let player {
                    VideoPlayer(player: player).accessibilityLabel("有声日记预览")
                } else if !wantsMovie && !pages.isEmpty {
                    TabView(selection: $pageIndex) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { i, page in
                            if abs(i - pageIndex) <= 1, let image = UIImage(contentsOfFile: page.image.path) {
                                Image(uiImage: image).resizable().scaledToFit()
                                    .photoFrame(radius: 10)
                                    .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                                    .padding(8)
                                    .tag(i)
                                    .accessibilityLabel("日记第 \(i + 1) 张")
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
                if wantsMovie && previewAudioUnavailable {
                    Text("当前无法试听原声，导出的视频仍包含声音。").font(.footnote)
                }
                Text(wantsMovie ? "视频包含所选行程、照片、转写和对应原声。" : "卡片包含所选行程的时间、地点、照片和文字。")
                    .font(.footnote).foregroundStyle(.secondary)
                if !wantsMovie, pages.count > 1 {
                    Button("只分享当前这张") { delivery = Delivery(urls: [pages[pageIndex].image]) }
                        .frame(minHeight: 44)
                }
                Button {
                    player?.pause()
                    delivery = Delivery(urls: wantsMovie ? [movie].compactMap { $0 } : pages.map(\.image))
                } label: {
                    Label(wantsMovie ? "分享视频" : "分享图文卡片", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(failed || (wantsMovie ? movie == nil : pages.isEmpty))
                .accessibilityIdentifier("journal-system-share")
            }.padding()
            .navigationTitle("分享预览").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .task(id: ShareRequest(movie: wantsMovie, retry: retry)) {
            failed = false
            player?.pause()
            player = nil
            previewAudioUnavailable = false
            do {
                if pages.isEmpty {
                    status = "正在排版…"
                    let output = try ShareFiles()
                    let cards = try await prepare(in: output.directory)
                    try Task.checkCancellation()
                    files = output
                    pages = cards
                }
                if wantsMovie, let files {
                    status = "正在合成原声…"
                    if movie == nil {
                        let url = try await JournalMovie.render(pages, in: files.directory)
                        try Task.checkCancellation()
                        movie = url
                    }
                    if let movie {
                        // A just-finished recording can leave the shared session in record-only mode.
                        do { try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback) }
                        catch { previewAudioUnavailable = true }
                        player = AVPlayer(url: movie)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    #if DEBUG
                    let problem = error as NSError
                    NSLog("Journal export error %@ (%d)", problem.domain, problem.code)
                    #endif
                    failed = true
                }
            }
        }
        .onDisappear { player?.pause() }
        .sheet(item: $delivery) { JournalActivity(urls: $0.urls) }
    }

    private struct ShareRequest: Equatable { let movie: Bool; let retry: Int }

    @MainActor private func prepare(in directory: URL) async throws -> [JournalCard] {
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
        let cards = JournalCards(directory: directory, day: day.date)
        try Task.checkCancellation()
        try await cards.introduction(title, summary: picked.journalSummary { resolver.label(near: $0, names: names) }, day: picked)
        let placement = JournalMediaPlacement(day: day, picked: picked, calendar: calendar)
        for entry in picked.entries {
            try Task.checkCancellation()
            let entryName = name(entry)
            let notes = entry.memoryKeys.filter { placement.includes($0, entry: entry) }.compactMap { memories.notes[$0.value]?.text }
            try await cards.entry(entryName, time: clockRange(entry.startedAt, entry.endedAt), note: notes.filter { !$0.isEmpty }.joined(separator: "\n"))
            for key in entry.memoryKeys {
                let value = key.value
                let photos = GalleryPhoto.forJournal(attachments: memories.photos[value] ?? [], key: key, library: source,
                                                     date: day.date, dates: dates[key] ?? [day.date], calendar: calendar,
                                                     placement: placement, entry: entry)
                for photo in photos {
                    try Task.checkCancellation()
                    let image: UIImage?
                    if let asset = photo.asset { image = await localImage(asset) }
                    else { image = photo.saved?.image.flatMap { UIImage(data: $0) } }
                    try await cards.photo(image, transcript: photo.saved?.voiceTranscript, audio: photo.saved?.voiceAudio, entryName: entryName)
                }
            }
            await Task.yield()
        }
        try await cards.finishPage()
        return await cards.pages
    }

    private func localImage(_ asset: PHAsset) async -> UIImage? {
        await Task.detached {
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
