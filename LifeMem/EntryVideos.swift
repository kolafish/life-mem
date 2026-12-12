import AVKit
import MediaIntelligence
import Photos
import SwiftUI

struct EntryVideos: View {
    let day: RouteReviewDay
    let entry: RouteReviewEntry
    @AppStorage("matchDayPhotos") private var photos = false
    @AppStorage("matchDayVideos") private var enabled = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.calendar) private var calendar
    @Environment(\.dayLibrary) private var library
    @State private var changes = PhotoLibraryChanges()
    @State private var videos: [PHAsset] = []
    @State private var playing: PHAsset?

    var body: some View {
        let active = photos && enabled && phase == .active
        let source = library.fullPhotoDay ?? day
        let request = DayLibraryRevision(date: day.date, entries: source.entries.map(DayLibraryRevision.Entry.init),
                                         enabled: enabled, adjacentEdges: source.photoContext.adjacentEdges,
                                         detail: [DayLibraryRevision.Entry(entry)], assignedIDs: [], active: active,
                                         revision: changes.revision)
        VStack(alignment: .leading) {
            if active && !videos.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(videos, id: \.localIdentifier) { video in
                            Button {
                                MemoPlayback.stopActive()
                                playing = video
                            } label: {
                                LibraryImage(asset: video, fullSize: false)
                                    .frame(width: 104, height: 76)
                                    .clipShape(.rect(cornerRadius: 8))
                                    .overlay { Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.white, .black.opacity(0.55)) }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("播放视频，" + routeDuration(video.duration))
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard active, hasAccess, let interval = calendar.dateInterval(of: .day, for: day.date) else {
                changes.observe(false)
                videos = []
                playing = nil
                return
            }
            changes.observe(true)
            let items = await Self.candidates(interval)
            guard !Task.isCancelled else { return }
            let keys = Set(entry.memoryKeys)
            videos = hasAccess ? items.filter { item in
                guard let time = item.creationDate, time >= entry.startedAt, time <= entry.endedAt,
                      case let .record(key) = source.placement(forPhotoAt: time, coordinate: item.location?.coordinate, in: library.fullPhotoDay == nil ? nil : day)
                else { return false }
                return keys.contains(key)
            } : []
            if let current = playing, !revision(current).canContinue(active: active, matches: videos.map(revision)) {
                playing = nil
            }
        }
        .onDisappear { changes.observe(false) }
        .sheet(isPresented: Binding(get: { playing != nil }, set: { if !$0 { playing = nil } })) {
            if let playing { LocalVideoPlayer(asset: playing) }
        }
    }

    private var hasAccess: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    private func revision(_ item: PHAsset) -> ReviewVideoRevision {
        ReviewVideoRevision(id: item.localIdentifier, modified: item.modificationDate)
    }

    private static func candidates(_ interval: DateInterval) async -> [PHAsset] {
        await Task.detached(priority: .utility) {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", interval.start as NSDate, interval.end as NSDate)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            var results: [PHAsset] = []
            PHAsset.fetchAssets(with: .video, options: options).enumerateObjects { item, _, _ in
                if !item.isHidden && !item.mediaSubtypes.contains(.videoScreenRecording) { results.append(item) }
            }
            return results
        }.value
    }
}

private struct LocalVideoPlayer: View {
    let asset: PHAsset
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var analyzing = false
    @State private var jumps: [Jump] = []
    @State private var finished = false
    @State private var cover: UIImage?
    @State private var unavailable = false
    @State private var request: PHImageRequestID?
    @State private var generation = UUID()

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VStack {
                        VideoPlayer(player: player)
                        if !analyzing {
                            Button("寻找代表画面和精彩片段") { analyzing = true }
                        } else if !finished {
                            ProgressView("正在本机分析")
                        } else if jumps.isEmpty {
                            Text("暂无可用的精选片段").foregroundStyle(.secondary)
                        } else {
                            ScrollView(.horizontal) {
                                HStack {
                                    ForEach(jumps) { jump in
                                        Button {
                                            player.seek(to: jump.time)
                                            player.play()
                                        } label: {
                                            VStack {
                                                if jump.isCover, let cover {
                                                    Image(uiImage: cover).resizable().scaledToFit().frame(height: 54)
                                                }
                                                Text(jump.title)
                                                Text(routeDuration(jump.time.seconds)).font(.caption)
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal)
                            }
                        }
                    }
                    .task(id: analyzing) {
                        guard analyzing, !finished else { return }
                        await analyze(player)
                    }
                }
                else if unavailable { ContentUnavailableView("视频暂不可用", systemImage: "video.slash", description: Text("请先在系统相册中加载原视频。")) }
                else { ProgressView("正在打开视频") }
            }
            .navigationTitle("视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .onAppear {
            let token = UUID()
            generation = token
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = false
            request = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                Task { @MainActor in
                    guard generation == token else { return }
                    guard let item else { unavailable = true; return }
                    player = AVPlayer(playerItem: item)
                    player?.play()
                }
            }
        }
        .onDisappear {
            generation = UUID()
            if let request { PHImageManager.default().cancelImageRequest(request) }
            player?.pause()
            player = nil
        }
    }

    private struct Jump: Identifiable {
        let title: String
        let time: CMTime
        var isCover = false
        var id: String { title }
    }

    private func analyze(_ player: AVPlayer) async {
        defer { if !Task.isCancelled { finished = true } }
        guard let file = player.currentItem?.asset as? AVURLAsset, file.url.isFileURL else { return }
        let video = MediaIntelligenceVideoAsset(id: .init(UUID().uuidString), kind: .url(file.url))
        do {
            let (frame, sections) = try await VideoAnalyzer.shared.analyze(
                video, for: KeyFrameAnalysisRequest(), HighlightAnalysisRequest()
            )
            try Task.checkCancellation()
            var result = [Jump]()
            if let time = try? frame.get().timestamp, valid(time) {
                let generator = AVAssetImageGenerator(asset: file)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 320, height: 320)
                if let still = try? await generator.image(at: time) {
                    try Task.checkCancellation()
                    cover = UIImage(cgImage: still.image)
                }
                result.append(Jump(title: "代表画面", time: time, isCover: true))
            }
            if let ranges = try? sections.get().highlights {
                for (index, range) in ranges.filter({ valid($0.start) && $0.duration.seconds > 0 }).prefix(3).enumerated() {
                    result.append(Jump(title: "片段 \(index + 1)", time: range.start))
                }
            }
            if !Task.isCancelled { jumps = result }
        } catch { return }
    }

    private func valid(_ time: CMTime) -> Bool {
        time.seconds.isFinite && time.seconds >= 0 && time.seconds < asset.duration
    }
}
