import Photos
import SwiftData
import SwiftUI

struct DayLibraryRevision: Equatable {
    typealias Entry = RouteReviewEntry.PhotoMatchingRevision
    let date: Date
    let entries: [Entry]
    let enabled: Bool
    let adjacentEdges: [RouteReviewDay.PhotoEdge]
    let detail: [Entry]?
    let assignedIDs: Set<String>
    let active: Bool
    let revision: Int
}

@MainActor @Observable
final class PhotoLibraryChanges: NSObject, PHPhotoLibraryChangeObserver {
    private(set) var revision = 0
    @ObservationIgnored private var observing = false

    deinit {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.revision &+= 1 }
    }

    func observe(_ value: Bool) {
        guard value != observing else { return }
        observing = value
        if value { PHPhotoLibrary.shared().register(self) }
        else { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }
}

@MainActor @Observable
final class DayPhotoLibrary {
    private let changes = PhotoLibraryChanges()
    var revision: Int { changes.revision }
    private(set) var assets = DayPhotoAssets()
    private(set) var loadedDate: Date?
    var available: [String: PHAsset] { assets.available }
    private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private var cachedDay: Date?
    private var cachedRevision = -1
    private var cachedAssets: [PHAsset] = []

    func observe(_ value: Bool) {
        changes.observe(value)
        if !value {
            cachedDay = nil
            cachedAssets = []
        }
    }

    func reset() {
        loadedDate = nil
        assets = DayPhotoAssets()
        cachedDay = nil
        cachedAssets = []
    }

    func refresh(_ day: RouteReviewDay, detail: RouteReviewDay?, enabled: Bool, assignedIDs: Set<String>) async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status != authorization || (loadedDate != nil && loadedDate != day.date) { reset() }
        authorization = status
        guard enabled || !assignedIDs.isEmpty, authorization == .authorized || authorization == .limited,
              let interval = Calendar.current.dateInterval(of: .day, for: day.date) else {
            self.assets = DayPhotoAssets()
            observe(false)
            return
        }
        observe(true)
        let version = revision
        let assets: [PHAsset]
        if !enabled {
            assets = []
        } else if cachedDay == interval.start && cachedRevision == version {
            assets = cachedAssets
        } else {
            assets = await DayPhotoAssets.fetchAssets(in: interval)
            guard !Task.isCancelled else { return }
            cachedDay = interval.start
            cachedRevision = version
            cachedAssets = assets
        }
        guard !Task.isCancelled else { return }
        if let result = try? await DayPhotoAssets.match(assets, day: day, detail: detail, assignedIDs: assignedIDs), !Task.isCancelled {
            self.assets = result
            loadedDate = day.date
        }
    }
}

struct DayPhotoAssets {
    var matches: [RouteMemoryKey: [PHAsset]] = [:]
    var pending: [PHAsset] = []
    var available: [String: PHAsset] = [:]

    static func match(_ assets: [PHAsset], day: RouteReviewDay, detail: RouteReviewDay?, assignedIDs: Set<String>) async throws -> Self {
        try Task.checkCancellation()
        var grouped: [RouteMemoryKey: [PHAsset]] = [:]
        var others: [PHAsset] = []
        for asset in assets {
            try Task.checkCancellation()
            guard let time = asset.creationDate else { continue }
            switch day.placement(forPhotoAt: time, coordinate: asset.location?.coordinate, in: detail) {
            case .record(let key): grouped[key, default: []].append(asset)
            case .pending: others.append(asset)
            case .outsideDetail: break
            }
        }
        var visible = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, $0) })
        let pinned = await referencedAssets(assignedIDs.subtracting(visible.keys))
        try Task.checkCancellation()
        visible.merge(pinned) { current, _ in current }
        return Self(matches: grouped, pending: others, available: visible)
    }

    static func referencedAssets(_ ids: Set<String>) async -> [String: PHAsset] {
        guard !ids.isEmpty else { return [:] }
        return await Task.detached {
            let found = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
            var visible: [String: PHAsset] = [:]
            found.enumerateObjects { asset, _, _ in
                if !asset.isHidden { visible[asset.localIdentifier] = asset }
            }
            return visible
        }.value
    }

    static func fetchAssets(in interval: DateInterval) async -> [PHAsset] {
        await Task.detached {
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", interval.start as NSDate, interval.end as NSDate)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            var assets: [PHAsset] = []
            result.enumerateObjects { asset, _, _ in
                if !asset.mediaSubtypes.contains(.photoScreenshot) && !asset.isHidden { assets.append(asset) }
            }
            return assets
        }.value
    }

}

private struct LibraryContextKey: EnvironmentKey {
    static let defaultValue = DayLibraryContext()
}

struct DayLibraryContext {
    var fullPhotoDay: RouteReviewDay?
    var assets = DayPhotoAssets()
    var excluded: Set<String> = []

    @MainActor func pending(during entry: RouteReviewEntry? = nil) -> [PHAsset] {
        assets.pending.filter { asset in
            guard !excluded.contains(asset.localIdentifier) else { return false }
            guard let entry else { return true }
            guard let time = asset.creationDate else { return false }
            return entry.startedAt <= time && time <= entry.endedAt
        }
    }
}

extension EnvironmentValues {
    var dayLibrary: DayLibraryContext {
        get { self[LibraryContextKey.self] }
        set { self[LibraryContextKey.self] = newValue }
    }
}

struct PendingDayPhotosButton: View {
    @Environment(\.dayLibrary) private var libraryContext
    @State private var choose = false
    @State private var dismissedIDs: Set<String> = []

    var body: some View {
        let ids = Set(libraryContext.pending().map(\.localIdentifier))
        if !ids.isEmpty && ids != dismissedIDs {
            HStack {
                Button { choose = true } label: { Text("有 \(ids.count) 张照片待归档").frame(minHeight: 44) }
                Spacer()
                Button { dismissedIDs = ids } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("关闭提示")
                    .frame(width: 44, height: 44)
            }
                .sheet(isPresented: $choose) { PendingPhotoPicker(destination: nil) }
        }
    }
}

struct PhotoAssociationSettings: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("matchDayPhotos") private var enabled = false
    @AppStorage("reviewVision") private var reviewVision = true
    @AppStorage("matchDayVideos") private var includeVideos = true
    @State private var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var permission = false
    @State private var denied = false

    var body: some View {
        Group {
            Toggle("自动关联当天照片", isOn: Binding(get: {
                enabled && (status == .authorized || status == .limited)
            }, set: { value in
                if value { permission = true } else { enabled = false }
            }))
            Toggle("用图像分析精选照片", isOn: $reviewVision)
            if reviewVision {
                Text("在本机比较画面质量和相似度，为回顾、时间线和日记精选照片。时间线和日记保留所有带原声的照片，可展开查看全部。不会删除照片或改变分享范围。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if enabled && (status == .authorized || status == .limited) {
                Toggle("选中行程时关联当天视频", isOn: $includeVideos)
                if includeVideos {
                    Text("自动在本机精选代表画面和精彩片段。不会下载或修改视频。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if status == .limited {
                Button("管理可见照片") { settings() }
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active { status = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
        }
        .alert("关联当天拍摄的照片？", isPresented: $permission) {
            Button("取消", role: .cancel) {}
            Button("继续") {
                Task {
                    status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                    if status == .authorized || status == .limited { enabled = true }
                    else { denied = true }
                }
            }
        } message: {
            if includeVideos {
                Text("Life Mem 在本机根据拍摄时间和可用的位置关联照片。选中行程时还会关联视频并精选片段。你可以只允许部分访问，或单独关闭视频关联。")
            } else {
                Text("Life Mem 在本机根据拍摄时间和可用的位置关联照片。你可以只允许部分照片，随时关闭。")
            }
        }
        .alert("没有照片访问权限", isPresented: $denied) {
            Button("好", role: .cancel) {}
            Button("打开设置") { settings() }
        } message: { Text("仍可在停留或行程中手选照片。") }

    }

    private func settings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

struct PendingPhotoPicker: View {
    let destination: RouteReviewEntry?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.dayPhotoActions) private var actions
    @Environment(\.dayLibrary) private var libraryContext
    @State private var failed = false

    var body: some View {
        let pending = libraryContext.pending(during: destination)
        NavigationStack {
            ScrollView {
                if destination != nil && !pending.isEmpty {
                    Text("点选照片即可关联到这次停留")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.top)
                }
                LazyVGrid(columns: [.init(.adaptive(minimum: 92))], spacing: 8) {
                    ForEach(pending, id: \.localIdentifier) { asset in
                        if let destination {
                            Button { assign(asset, to: destination) } label: { thumbnail(asset) }
                                .accessibilityLabel("关联到这次停留")
                                .accessibilityValue(asset.creationDate?.formatted(date: .omitted, time: .shortened) ?? "")
                        } else {
                            Menu {
                                ForEach(actions.destinations(asset.creationDate)) { entry in
                                    Button(actions.name(entry) + " · " + clockRange(entry.startedAt, entry.endedAt)) {
                                        assign(asset, to: entry)
                                    }
                                }
                            } label: { thumbnail(asset) }
                            .accessibilityLabel("为照片选择记录")
                            .accessibilityValue(asset.creationDate?.formatted(date: .omitted, time: .shortened) ?? "")
                        }
                    }
                }.padding()
            }
            .overlay { if pending.isEmpty { ContentUnavailableView("没有待选照片", systemImage: "photo") } }
            .navigationTitle(destination.map(actions.name) ?? "待选照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .alert("未能保存关联", isPresented: $failed) { Button("好") {} }
        }
    }

    private func thumbnail(_ asset: PHAsset) -> some View {
        VStack(spacing: 3) {
            LibraryImage(asset: asset, fullSize: false)
                .frame(height: 88).photoFrame(radius: 8)
            if let time = asset.creationDate {
                Text(time, style: .time).font(.caption.monospacedDigit())
            }
        }
        .contentShape(Rectangle())
    }

    private func assign(_ asset: PHAsset, to entry: RouteReviewEntry) {
        guard let key = entry.memoryKey else { return }
        do {
            try key.update(in: context.container) { memory, writer in
                let photo = try memory.attachment(for: asset.localIdentifier, in: writer)
                photo.retainLocation(asset.location?.coordinate)
                if photo.taken == nil { photo.taken = asset.creationDate }
                photo.hidden = false
            }
        } catch { failed = true }
    }
}

struct LibraryImage: View {
    let asset: PHAsset
    let fullSize: Bool
    var fitPreview = false
    var previewPixels = 320
    @State private var image: UIImage?
    @State private var unavailable = false
    @State private var request: PHImageRequestID?
    @State private var token = UUID()

    var body: some View {
        GeometryReader { geo in
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: fullSize || fitPreview ? .fit : .fill)
                    .frame(width: geo.size.width, height: geo.size.height).clipped()
            } else {
                VStack {
                    Image(systemName: unavailable ? "icloud" : "photo")
                }.frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(.secondary)
            }
        }
        .overlay(alignment: .bottom) {
            if fullSize && unavailable {
                Text("原图在本机不可用，可在系统照片中下载后重试。")
                    .font(.footnote).padding(8).background(.regularMaterial, in: .rect(cornerRadius: 8))
            }
        }
        .onAppear { load() }
        .onChange(of: fullSize) { load(keepPreview: true) }
        .onChange(of: asset) { load() }
        .onDisappear { cancel() }
    }

    private func cancel(keepPreview: Bool = false) {
        token = UUID()
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
        if !keepPreview { image = nil }
    }

    private func load(keepPreview: Bool = false) {
        cancel(keepPreview: keepPreview)
        unavailable = false
        let current = token
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .opportunistic
        let size = fullSize ? 2048 : previewPixels
        request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: size, height: size),
                                                         contentMode: fullSize || fitPreview ? .aspectFit : .aspectFill, options: options) { value, info in
            DispatchQueue.main.async {
                guard token == current else { return }
                if let value { image = value }
                if info?[PHImageResultIsDegradedKey] as? Bool != true { unavailable = value == nil }
                else if fullSize && info?[PHImageResultIsInCloudKey] as? Bool == true { unavailable = true }
            }
        }
    }
}

private struct DayMemoriesKey: EnvironmentKey {
    static let defaultValue = DayMemories()
}

extension EnvironmentValues {
    var dayMemories: DayMemories {
        get { self[DayMemoriesKey.self] }
        set { self[DayMemoriesKey.self] = newValue }
    }
}

struct DayPhotoSource: ViewModifier {
    let day: RouteReviewDay
    var fullPhotoDay: RouteReviewDay? = nil
    let library: DayPhotoLibrary
    let enabled: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @State private var stored: (date: Date, contents: DayMemories)?
    @State private var decisions: (request: Request, excluded: Set<String>)?
    @State private var version = 0
    @State private var loadFailed = false

    private struct Request: Equatable {
        let values: [String]
        let version: Int
    }

    private struct DayContentsRequest: Equatable {
        let date: Date
        let request: Request
    }

    func body(content: Content) -> some View {
        let matchingDay = fullPhotoDay ?? day
        let keys = DayMemories.keys(for: day)
        let contents = stored?.date == day.date ? stored?.contents ?? DayMemories() : DayMemories()
        let assets = library.loadedDate == matchingDay.date ? library.assets : DayPhotoAssets()
        let candidateIDs = assets.available.keys.sorted()
        let assignedIDs = Set(contents.photos.values.flatMap { $0.compactMap(\.assetID) })
        let decisionRequest = Request(values: candidateIDs, version: version)
        // Hold automatic matches until cross-day moves and hides have been checked.
        let excluded = decisions.flatMap { $0.request == decisionRequest ? $0.excluded : nil } ?? Set(candidateIDs)
        content
            .environment(\.dayMemories, contents)
            .environment(\.dayLibrary, DayLibraryContext(fullPhotoDay: fullPhotoDay, assets: assets, excluded: excluded))
            .task(id: DayContentsRequest(date: day.date, request: Request(values: keys, version: version))) {
                do {
                    #if DEBUG && targetEnvironment(simulator)
                    if version == 0, ProcessInfo.processInfo.environment["LIFEMEM_UI_TEST_FAIL_DAY_READ"] == "1" {
                        throw CocoaError(.fileReadUnknown)
                    }
                    #endif
                    stored = (day.date, try DayMemories.load(keys: keys, in: context.container))
                } catch { loadFailed = true }
            }
            .task(id: decisionRequest) {
                do {
                    let reader = ModelContext(context.container)
                    let rows = candidateIDs.isEmpty ? [] : try reader.fetch(DayMemories.decisions(for: candidateIDs))
                    decisions = (decisionRequest, Set(rows.compactMap(\.assetID)))
                } catch {
                    loadFailed = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
                version += 1
            }
            .alert("暂时无法读取这一天的文字和照片", isPresented: $loadFailed) {
                Button("重试") { version += 1 }
                Button("关闭", role: .cancel) {}
            }
            .task(id: DayLibraryRevision(date: matchingDay.date, entries: matchingDay.entries.map(DayLibraryRevision.Entry.init),
                                         enabled: enabled, adjacentEdges: matchingDay.photoContext.adjacentEdges,
                                         detail: fullPhotoDay == nil ? nil : day.entries.map(DayLibraryRevision.Entry.init), assignedIDs: assignedIDs, active: scenePhase == .active, revision: library.revision)) {
                if scenePhase == .active { await library.refresh(matchingDay, detail: fullPhotoDay == nil ? nil : day, enabled: enabled, assignedIDs: assignedIDs) }
                else { library.observe(false) }
            }
            .onDisappear { library.observe(false) }
    }
}
