import CoreLocation
import ImageIO
import PhotosUI
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PhotoMapRequest: Identifiable {
    let id = UUID()
    let entryID: RouteReviewEntry.ID
    let coordinate: CLLocationCoordinate2D?
    let taken: Date?

    func target(in displayed: [RouteReviewEntry]) -> RouteReviewEntry.ID? {
        TimelineSourceLink.photoTarget(original: entryID, taken: taken, displayed: displayed)
    }
}

struct DayPhotoActions {
    var pick: (RouteMemoryKey) -> Void = { _ in }
    var importing = false
    var view: (RouteReviewDay, RouteReviewEntry, RouteMemoryKey, GalleryPhoto) -> Void = { _, _, _, _ in }
    var recordVoice: (RouteMemoryKey, GalleryPhoto) -> Void = { _, _ in }
    var destinations: (Date?) -> [RouteReviewEntry] = { _ in [] }
    var name: (RouteReviewEntry) -> String = { _ in "" }
    var showMap: (PhotoMapRequest) -> Void = { _ in }
}

private struct DayPhotoKey: EnvironmentKey {
    static let defaultValue = DayPhotoActions()
}
extension EnvironmentValues {
    var dayPhotoActions: DayPhotoActions {
        get { self[DayPhotoKey.self] }
        set { self[DayPhotoKey.self] = newValue }
    }
}

private struct ImportedImage: Transferable {
    let image: Data
    let thumbnail: Data
    let taken: Date?
    let coordinate: CLLocationCoordinate2D?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            try ImportedImage(url: file.file)
        }
    }

    init(url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw CocoaError(.fileReadCorruptFile) }
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        func jpeg(edge: Int) throws -> Data {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                           kCGImageSourceCreateThumbnailWithTransform: true,
                                           kCGImageSourceThumbnailMaxPixelSize: edge]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, primary, options as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
            let bytes = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(output, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
            return bytes as Data
        }
        image = try jpeg(edge: 2304)
        thumbnail = try jpeg(edge: 320)
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, primary, nil) as? [CFString: Any]
        let gps = metadata?[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        if let lat = gps?[kCGImagePropertyGPSLatitude] as? Double, let lon = gps?[kCGImagePropertyGPSLongitude] as? Double,
           let ns = gps?[kCGImagePropertyGPSLatitudeRef] as? String, let ew = gps?[kCGImagePropertyGPSLongitudeRef] as? String {
            let point = CLLocationCoordinate2D(latitude: ns == "S" ? -lat : lat, longitude: ew == "W" ? -lon : lon)
            coordinate = CLLocationCoordinate2DIsValid(point) ? point : nil
        } else { coordinate = nil }
        let exif = metadata?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        if let zone = exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String {
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ssXXXXX"
            taken = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap { formatter.date(from: $0 + zone) }
        } else {
            taken = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap { formatter.date(from: $0) }
        }
    }
}

struct GalleryPhoto: Identifiable {
    let id: String
    let saved: MemoryPhoto?
    let asset: PHAsset?

    init(saved: MemoryPhoto, asset: PHAsset? = nil) {
        id = saved.assetID ?? saved.id.uuidString
        self.saved = saved
        self.asset = asset
    }

    init(asset: PHAsset) {
        id = asset.localIdentifier
        self.asset = asset
        saved = nil
    }
    var taken: Date? { saved?.taken ?? asset?.creationDate }
    var coordinate: CLLocationCoordinate2D? { saved?.coordinate ?? asset?.location?.coordinate }

    @MainActor static func visible(attachments: [MemoryPhoto], key: RouteMemoryKey, libraryContext: DayLibraryContext,
                                   on day: RouteReviewDay, calendar: Calendar, ownerDays: [Date]? = nil) -> [GalleryPhoto] {
        let library = libraryContext.assets
        var result: [GalleryPhoto] = attachments.compactMap { item in
            guard !item.hidden else { return nil }
            let asset = item.assetID.flatMap { library.available[$0] }
            guard asset != nil || item.thumbnail != nil || item.image != nil || item.voiceDuration != nil else { return nil }
            return GalleryPhoto(saved: item, asset: asset)
        }
        let dates = ownerDays ?? day.photoContext.dates[key] ?? [day.date]
        result = result.filter { RouteReviewDay.journalDay(for: $0.taken, on: dates, calendar: calendar) == day.date }
        if let assets = library.matches[key] {
            result += assets.filter { asset in
                !libraryContext.excluded.contains(asset.localIdentifier) &&
                    asset.creationDate.map { calendar.isDate($0, inSameDayAs: day.date) } == true
            }.map { GalleryPhoto(asset: $0) }
        }
        return result.sorted { ($0.taken ?? $0.saved?.added ?? .distantPast) < ($1.taken ?? $1.saved?.added ?? .distantPast) }
    }

    static func preview(_ data: Data?, maxPixels: Int) -> UIImage? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                   options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    private static func size(of data: Data?) -> CGSize? {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat, let height = props[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        let rotated = (5...8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1)
        return rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    var journalSize: CGSize? {
        Self.size(of: saved?.image) ?? Self.size(of: saved?.thumbnail) ??
            asset.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
    }

    struct PreviewSource: Hashable {
        let image: Data?
        let thumbnail: Data?
        let pixels: Int

        private final class Key: NSObject {
            let source: PreviewSource
            init(_ source: PreviewSource) { self.source = source }
            override var hash: Int { source.hashValue }
            override func isEqual(_ object: Any?) -> Bool { (object as? Key)?.source == source }
        }

        @MainActor private static let cache: NSCache<Key, UIImage> = {
            let cache = NSCache<Key, UIImage>()
            cache.totalCostLimit = 16 * 1024 * 1024
            return cache
        }()

        @MainActor func load() async -> UIImage? {
            guard image != nil || thumbnail != nil else { return nil }
            let key = Key(self)
            if let cached = Self.cache.object(forKey: key) { return cached }
            let result = await Task.detached {
                GalleryPhoto.preview(image, maxPixels: pixels) ?? GalleryPhoto.preview(thumbnail, maxPixels: pixels)
            }.value
            if let result, let cg = result.cgImage {
                Self.cache.setObject(result, forKey: key, cost: cg.bytesPerRow * cg.height + (image?.count ?? 0) + (thumbnail?.count ?? 0))
            }
            return result
        }
    }

    func previewSource(maxPixels: Int) -> PreviewSource {
        PreviewSource(image: saved?.image, thumbnail: saved?.thumbnail, pixels: maxPixels)
    }

    @ViewBuilder func image(full: Bool, fitPreview: Bool = false) -> some View {
        if let data = full ? (saved?.image ?? saved?.thumbnail) : (saved?.thumbnail ?? saved?.image), let image = UIImage(data: data) {
            GeometryReader { area in
                Image(uiImage: image).resizable().aspectRatio(contentMode: full || fitPreview ? .fit : .fill)
                    .frame(width: area.size.width, height: area.size.height).clipped()
            }
        } else if let asset { LibraryImage(asset: asset, fullSize: full, fitPreview: fitPreview) }
        else { ContentUnavailableView("照片不可用", systemImage: "photo") }
    }
}

struct EntryPhotosView: View {
    @Environment(\.matchedAttachment) private var matchedAttachment
    let day: RouteReviewDay
    @Environment(\.calendar) private var calendar
    @Environment(\.dayPhotoActions) private var actions
    @Environment(\.dayLibrary) private var libraryContext
    let entry: RouteReviewEntry
    let key: RouteMemoryKey
    @Environment(\.dayMemories) private var memories

    @Environment(\.timelinePlayback) private var playback

    private var photos: [GalleryPhoto] {
        GalleryPhoto.visible(attachments: memories.photos[key.value] ?? [], key: key, libraryContext: libraryContext,
                             on: day, calendar: calendar)
    }

    private func prioritizingMatch(in shown: [GalleryPhoto], visible: [GalleryPhoto]) -> [GalleryPhoto] {
        guard let matchedAttachment,
              let match = visible.first(where: { $0.saved?.id == matchedAttachment }) else { return shown }
        return [match] + shown.filter { $0.id != match.id }
    }

    var body: some View {
        let visible = photos
        if !visible.isEmpty {
            CuratedPhotos(items: visible, photo: { $0 }) { shown in
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0, maximum: 84), spacing: 5,
                                                            alignment: .top), count: 3), alignment: .leading, spacing: 5) {
                    ForEach(prioritizingMatch(in: shown, visible: visible)) { photo in
                        VStack(spacing: 2) {
                            Button {
                                playback?.stop()
                                actions.view(day, entry, key, photo)
                            } label: {
                                Color.clear.aspectRatio(1, contentMode: .fit)
                                    .frame(maxWidth: 84)
                                    .overlay { photo.image(full: false) }
                                    .photoFrame(radius: 6)
                                    .overlay {
                                        if let matchedAttachment, photo.saved?.id == matchedAttachment {
                                            RoundedRectangle(cornerRadius: 6).strokeBorder(RouteStyle.accent, lineWidth: 3)
                                        }
                                    }
                                    .overlay(alignment: .topLeading) {
                                        if photo.saved?.voiceDuration != nil {
                                            Image(systemName: "waveform")
                                                .font(.caption2.weight(.semibold)).padding(4)
                                                .foregroundStyle(.white).background(.black.opacity(0.65), in: .capsule)
                                                .padding(3)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(photo.saved?.voiceDuration == nil ? "查看照片" : "查看带原声的照片")
                            .accessibilityIdentifier("查看照片")
                            if let playback, let memo = photo.saved, memo.voiceDuration != nil {
                                Button {
                                    playback.toggle(memo.voiceAudio, id: photo.id)
                                } label: {
                                    Label(playback.playing == photo.id ? "停止照片原声" : "播放照片原声",
                                          systemImage: playback.playing == photo.id ? "stop.circle.fill" : "play.circle")
                                        .labelStyle(.iconOnly)
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.borderless)
                            } else if photo.saved?.voiceDuration == nil {
                                Button { actions.recordVoice(key, photo) } label: {
                                    Label("给照片录音", systemImage: "mic.fill")
                                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .id(key.value)
        }
    }
}

// Present from the day, since moving or hiding a photo can recycle the row that opened it.
struct DayPhotoPicker: ViewModifier {
    private struct Gallery: Identifiable {
        let id = UUID()
        let day: RouteReviewDay
        let entry: RouteReviewEntry
        let key: RouteMemoryKey
        let first: GalleryPhoto
    }

    @Environment(\.dayPhotoActions) private var actions
    @Environment(\.dayMemories) private var memories
    @Environment(\.dayLibrary) private var library
    @Environment(\.calendar) private var calendar
    private struct VoiceTarget: Identifiable {
        let key: RouteMemoryKey
        let photo: GalleryPhoto
        var id: String { photo.id }
    }

    @State private var voice: VoiceTarget?
    @State private var viewing: Gallery?
    @State private var mapRequest: PhotoMapRequest?
    @Environment(\.modelContext) private var context
    @State private var destination: RouteMemoryKey?
    @State private var showing = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .transformEnvironment(\.dayPhotoActions) { actions in
                actions.importing = importing
                actions.view = { day, entry, key, photo in viewing = Gallery(day: day, entry: entry, key: key, first: photo) }
                actions.recordVoice = { key, photo in
                    MemoPlayback.stopActive()
                    voice = VoiceTarget(key: key, photo: photo)
                }
                actions.pick = { key in
                    destination = key
                    showing = true
                }
            }
            .sheet(item: $voice) { target in
                PhotoVoiceEditor(photo: target.photo, key: target.key, startOnOpen: true)
            }
            .fullScreenCover(item: $viewing, onDismiss: {
                if let request = mapRequest { mapRequest = nil; actions.showMap(request) }
            }) { gallery in
                let photos = GalleryPhoto.visible(attachments: memories.photos[gallery.key.value] ?? [], key: gallery.key,
                                                  libraryContext: library, on: gallery.day, calendar: calendar)
                MemoryPhotoViewer(entry: gallery.entry, photos: photos, first: gallery.first, close: { viewing = nil }) { request in
                    mapRequest = request
                    viewing = nil
                }
            }
            .photosPicker(isPresented: $showing, selection: $picked, maxSelectionCount: nil,
                          selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current,
                          photoLibrary: .shared())
            .onChange(of: picked) { _, items in
                guard !items.isEmpty, !importing, let destination else { return }
                importing = true
                Task { await add(items, to: destination) }
            }
            .alert("照片未能保存", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好") {}
            } message: { Text(error ?? "") }
    }

    @MainActor private func add(_ items: [PhotosPickerItem], to key: RouteMemoryKey) async {
        defer { picked = []; importing = false }
        var failures = 0
        for item in items {
            do {
                guard let imported = try await item.loadTransferable(type: ImportedImage.self) else { throw CocoaError(.fileReadUnknown) }
                try key.update(in: context.container) { memory, writer in
                    let photo = try memory.attachment(for: item.itemIdentifier, in: writer)
                    photo.hidden = false
                    photo.image = imported.image
                    photo.thumbnail = imported.thumbnail
                    photo.taken = imported.taken
                    photo.latitude = imported.coordinate?.latitude
                    photo.longitude = imported.coordinate?.longitude
                }
            } catch { failures += 1 }
        }
        if failures > 0 { error = "有 \(failures) 张照片未能添加，请检查照片是否可读取及手机可用空间，然后重新选择。" }
    }
}

private struct MemoryPhotoViewer: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dayPhotoActions) private var actions
    let close: () -> Void
    let entry: RouteReviewEntry
    let photos: [GalleryPhoto]
    let onMap: (PhotoMapRequest) -> Void
    @State private var selection: String
    @State private var moving = false
    @State private var failure: String?
    @State private var voicePhoto: GalleryPhoto?
    @State private var confirmHide: GalleryPhoto?

    init(entry: RouteReviewEntry, photos: [GalleryPhoto], first: GalleryPhoto, close: @escaping () -> Void, onMap: @escaping (PhotoMapRequest) -> Void) {
        self.entry = entry
        self.photos = photos
        self.close = close
        self.onMap = onMap
        _selection = State(initialValue: first.id)
    }

    var body: some View {
        NavigationStack {
            gallery
                .onChange(of: photos.map(\.id)) { _, ids in
                    guard !moving, !ids.contains(selection) else { return }
                    if let first = ids.first { selection = first } else { close() }
                }
                .navigationTitle(actions.name(entry)).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { close() }.tint(.white)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button("移到其他记录") { moving = true }
                            Button("从记录中隐藏") {
                                guard let current = photos.first(where: { $0.id == selection }) else { return }
                                if current.saved?.voiceDuration != nil { confirmHide = current }
                                else { change(current, to: nil) }
                            }
                        } label: { Label("照片选项", systemImage: "ellipsis.circle") }
                        .tint(.white)
                    }
                }
                .navigationDestination(isPresented: $moving) {
                    destinationPicker
                }
                .alert("隐藏照片并移除留言？", isPresented: Binding(get: { confirmHide != nil }, set: { if !$0 { confirmHide = nil } }),
                       presenting: confirmHide) { photo in
                    Button("取消", role: .cancel) {}
                    Button("隐藏并移除留言", role: .destructive) { change(photo, to: nil) }
                } message: { _ in Text("这张照片会从记录中隐藏，随照片保存的原声和转写将永久删除。") }
                .sheet(item: $voicePhoto) { photo in
                    if let key = entry.memoryKey { PhotoVoiceEditor(photo: photo, key: key, startOnOpen: true) }
                }
        }
        .alert("未能更新照片", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") {}
        } message: { Text(failure ?? "") }
    }

    private var gallery: some View {
        GeometryReader { area in
            TabView(selection: $selection) {
                ForEach(photos) { item in
                    item.image(full: item.id == selection, fitPreview: true)
                        .accessibilityLabel("照片").tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .safeAreaInset(edge: .bottom) {
                if let i = photos.firstIndex(where: { $0.id == selection }) {
                    ViewThatFits(in: .vertical) {
                        photoControls(at: i).fixedSize(horizontal: false, vertical: true)
                        ScrollView { photoControls(at: i) }
                            .frame(height: area.size.height * 0.5)
                    }
                    .frame(maxHeight: area.size.height * 0.5, alignment: .bottom)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(.thinMaterial, in: .rect(cornerRadius: RouteStyle.cardRadius))
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .toolbarBackground(Color.black, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    private var destinationPicker: some View {
        let destinations = actions.destinations(photos.first { $0.id == selection }?.taken)
            .filter { $0.memoryKey != entry.memoryKey }
        return List(destinations) { other in
            Button {
                if let current = photos.first(where: { $0.id == selection }) { change(current, to: other.memoryKey) }
            } label: {
                ReviewTextRow(title: actions.name(other), detail: clockRange(other.startedAt, other.endedAt))
            }
        }
        .overlay {
            if destinations.isEmpty {
                ContentUnavailableView("当天没有其他可选记录", systemImage: "list.bullet")
            }
        }
        .navigationTitle("移到哪段记录")
    }

    private func photoControls(at index: Int) -> some View {
        let photo = photos[index]
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(index + 1) / \(photos.count)").fontWeight(.semibold)
                Spacer(minLength: 6)
                if let taken = photo.taken { Text(taken.formatted()).foregroundStyle(.secondary) }
            }
            .font(.caption.monospacedDigit())
            ViewThatFits(in: .horizontal) {
                HStack { photoActions(photo).fixedSize(horizontal: true, vertical: false) }
                VStack(alignment: .leading, spacing: 0) { photoActions(photo) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .tint(.white)
    }

    @ViewBuilder
    private func photoActions(_ photo: GalleryPhoto) -> some View {
        if entry.memoryKey != nil {
            Button { voicePhoto = photo } label: {
                Label(photo.saved?.voiceDuration == nil ? "给照片录音" : "查看语音留言", systemImage: photo.saved?.voiceDuration == nil ? "mic.fill" : "waveform")
                    .frame(minHeight: 44)
            }
        }
        Button { onMap(.init(entryID: entry.originalID ?? entry.id, coordinate: photo.coordinate, taken: photo.taken)) } label: {
            Label(photo.coordinate == nil ? "在地图上看这段记录" : "在地图上看拍摄位置", systemImage: "map")
                .frame(minHeight: 44)
        }
    }

    private func change(_ selected: GalleryPhoto, to target: RouteMemoryKey?) {
        guard let key = target ?? entry.memoryKey else { return }
        do {
            try key.update(in: context.container, alsoAffecting: entry.memoryKey) { destination, writer in
                let photo: MemoryPhoto
                if let saved = selected.saved {
                    let id = saved.id
                    guard let found = try writer.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.id == id })).first
                    else { throw VisitCorrection.Failure.sourceUnavailable }
                    photo = found
                } else if let asset = selected.asset {
                    photo = try destination.attachment(for: asset.localIdentifier, in: writer)
                } else { throw VisitCorrection.Failure.sourceUnavailable }
                if target != nil {
                    photo.retainLocation(selected.coordinate)
                    if photo.taken == nil { photo.taken = selected.taken }
                    photo.hidden = false
                    try photo.move(to: destination, in: writer)
                } else { photo.hide(in: writer) }
            }
            close()
        } catch MemoryPhoto.MoveError.bothHaveVoice {
            failure = "两段记录中的这张照片各有一条留言。请先移除其中一条，再移动照片。"
        } catch { failure = "请检查可用空间后重试。" }
    }
}
