import AVKit
import MediaIntelligence
import Photos
import SwiftUI

struct EntryVideos: View {
    let day: RouteReviewDay
    let entry: RouteReviewEntry
    @AppStorage("matchDayPhotos") private var photos = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.calendar) private var calendar
    @Environment(\.dayLibrary) private var library
    @State private var changes = PhotoLibraryChanges()
    @State private var videos: [PHAsset] = []
    @State private var playing: PHAsset?
    @State private var selections = ReviewVideoSelections()

    var body: some View {
        let active = photos && phase == .active && hasAccess
        let matches = active ? videos : []
        let source = library.fullPhotoDay ?? day
        let request = DayLibraryRevision(date: day.date, entries: source.entries.map(DayLibraryRevision.Entry.init),
                                         enabled: photos, adjacentEdges: source.photoContext.adjacentEdges,
                                         detail: [DayLibraryRevision.Entry(entry)], assignedIDs: [], active: active,
                                         revision: changes.revision)
        VStack(alignment: .leading) {
            if !matches.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(matches, id: \.localIdentifier) { video in
                            let selection = selections[revision(video)]
                            Button {
                                MemoPlayback.stopActive()
                                playing = video
                            } label: {
                                thumbnail(video, selection: selection)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("播放视频，" + routeDuration(video.duration))
                            .accessibilityValue(status(selection))
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        .task(id: matches.map(revision), priority: .utility) {
            await selections.prepare(matches, revision: revision, analyze: LocalVideoAnalysis.analyze)
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard active, let interval = calendar.dateInterval(of: .day, for: day.date) else {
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
            if let playing {
                LocalVideoPlayer(asset: playing, selection: selections[revision(playing)])
            }
        }
    }

    private func status(_ selection: ReviewVideoHighlights?) -> String {
        guard let selection else { return "正在精选" }
        if !selection.starts.isEmpty { return "精选 \(selection.starts.count) 段" }
        return selection.isEmpty ? "" : "代表画面"
    }

    private func thumbnail(_ asset: PHAsset, selection: ReviewVideoHighlights?) -> some View {
        ZStack {
            if let cover = selection?.cover {
                Image(decorative: cover, scale: 1).resizable().scaledToFill()
            } else {
                LibraryImage(asset: asset, fullSize: false)
            }
        }
        .frame(width: 104, height: 76)
        .overlay { Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.white, .black.opacity(0.55)) }
        .overlay(alignment: .bottomTrailing) {
            let label = status(selection)
            if !label.isEmpty {
                Text(label).font(.caption2).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: .capsule)
                    .padding(4)
            }
        }
        .clipShape(.rect(cornerRadius: 8))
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
    let selection: ReviewVideoHighlights?
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var unavailable = false
    @State private var request: PHImageRequestID?
    @State private var generation = UUID()

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VStack {
                        VideoPlayer(player: player)
                        if let selection {
                            if selection.isEmpty {
                                Text("暂无可用的精选片段").foregroundStyle(.secondary)
                            } else {
                                ScrollView(.horizontal) {
                                    HStack {
                                        if let frame = selection.frame {
                                            jump("代表画面", to: frame, player: player, cover: selection.cover)
                                        }
                                        ForEach(selection.starts.indices, id: \.self) { index in
                                            jump("片段 \(index + 1)", to: selection.starts[index], player: player)
                                        }
                                    }
                                    .padding(.horizontal)
                                }
                            }
                        } else {
                            ProgressView("正在本机精选视频")
                        }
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

    private func jump(_ title: String, to time: CMTime, player: AVPlayer, cover: CGImage? = nil) -> some View {
        Button {
            player.seek(to: time)
            player.play()
        } label: {
            VStack {
                if let cover {
                    Image(decorative: cover, scale: 1).resizable().scaledToFit().frame(height: 54)
                }
                Text(title)
                Text(routeDuration(time.seconds)).font(.caption)
            }
        }
    }
}

private enum LocalVideoAnalysis {
    static func analyze(_ asset: PHAsset) async -> ReviewVideoHighlights? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !Task.isCancelled, status == .authorized || status == .limited,
              let file = await localFile(asset), !Task.isCancelled else { return nil }
        let video = MediaIntelligenceVideoAsset(id: .init(UUID().uuidString), kind: .url(file.url))
        do {
            let (frame, sections) = try await VideoAnalyzer.shared.analyze(
                video, for: KeyFrameAnalysisRequest(), HighlightAnalysisRequest()
            )
            try Task.checkCancellation()
            let time = try? frame.get().timestamp
            let ranges = try? sections.get().highlights
            guard time != nil || ranges != nil else { return nil }
            var result = ReviewVideoHighlights(duration: asset.duration, frame: time, ranges: ranges ?? [])
            if let time = result.frame {
                let generator = AVAssetImageGenerator(asset: file)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 320, height: 320)
                result.cover = try? await generator.image(at: time).image
            }
            return result
        } catch { return nil }
    }

    private static func localFile(_ asset: PHAsset) async -> AVURLAsset? {
        let files = AsyncStream<AVURLAsset> { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = false
            let request = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { value, _, _ in
                if let file = value as? AVURLAsset, file.url.isFileURL { continuation.yield(file) }
                continuation.finish()
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason { PHImageManager.default().cancelImageRequest(request) }
            }
        }
        for await file in files { return file }
        return nil
    }
}
