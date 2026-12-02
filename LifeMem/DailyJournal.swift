import SwiftData
import SwiftUI

enum JournalArchive {
    case loading, ready(RouteReview?)
}
private struct JournalArchiveKey: EnvironmentKey {
    static let defaultValue = JournalArchive.ready(nil)
}
extension EnvironmentValues {
    var journalArchive: JournalArchive {
        get { self[JournalArchiveKey.self] }
        set { self[JournalArchiveKey.self] = newValue }
    }
}

struct JournalLink: View {
    let day: RouteReviewDay?
    var date = Date.now
    var title = "日记"
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: { Text(title) }
            .accessibilityIdentifier("open-journal")
            .sheet(isPresented: $presented) {
                NavigationStack {
                    JournalPresentation(day: day, date: date)
                        .navigationTitle("当日日记").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { presented = false } } }
                }
            }
    }
}

private struct JournalPresentation: View {
    let day: RouteReviewDay?
    let date: Date
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.calendar) private var calendar
    @Environment(\.journalArchive) private var archive
    @Environment(\.currentRouteReview) private var localReview

    private struct Snapshot { let day: RouteReviewDay?; let review: RouteReview? }
    @State private var opened: Snapshot?

    var body: some View {
        Group {
            if let opened {
                if let day = opened.day { DailyJournal(day: day, review: opened.review) }
                else {
                    ContentUnavailableView("今天的日记还是空白", systemImage: "book",
                                           description: Text("记录一段行程或关联当天的训练后，就能在这里回顾。"))
                }
            } else { ProgressView("正在读取日记") }
        }
        .onAppear { capture() }
        .onChange(of: ready) { capture() }
    }

    private var ready: Bool {
        if case .ready = archive { return true }
        return false
    }

    private func capture() {
        guard opened == nil, case let .ready(full) = archive else { return }
        let workout = !DayWorkout.on(date, among: health.visibleWorkouts, calendar: calendar).isEmpty
        let page = day ?? (workout ? RouteReviewDay(date: calendar.startOfDay(for: date), entries: []) : nil)
        opened = Snapshot(day: page, review: full ?? localReview)
    }
}

private struct DailyJournal: View {
    let day: RouteReviewDay
    @Environment(\.todayPlaceStays) private var todayStays
    @Environment(HealthWorkouts.self) private var health
    let review: RouteReview?
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var library = DayPhotoLibrary()
    @AppStorage("matchDayPhotos") private var matchPhotos = false
    @State private var playback = MemoPlayback()
    @State private var mapFocus = UUID()
    @State private var voiceTarget: VoiceTarget?

    private struct VoiceTarget: Identifiable {
        let id = UUID()
        let photo: GalleryPhoto
        let key: RouteMemoryKey
    }

    @Environment(\.calendar) private var calendar
    @Environment(\.journalDirectory) private var directory
    @State private var edition: JournalEdition?
    @State private var loadError: Error?
    @State private var editing = false
    @State private var sharing = false
    private var file: JournalEditionFile { JournalEditionFile(directory: directory, day: day.date, calendar: calendar) }

    private var source: RouteReviewDay { edition?.source(for: day) ?? day }

    private func load() {
        do { edition = try file.read(); loadError = nil }
        catch { edition = nil; loadError = error }
    }

    private func name(_ entry: RouteReviewEntry) -> String {
        day.title(for: entry) { resolver.label(near: $0, names: names) }
    }

    var body: some View {
        Group {
            if let edition {
                let picked = edition.project(day)
                let dates = source.journalAttachmentDays(in: (review?.days ?? [day]).map { edition.source(for: $0) })
                let workouts = DayWorkoutPlacements(date: day.date, entries: source.entries, health: health, calendar: calendar,
                                                    todayStays: todayStays) { resolver.label(near: $0, names: names) }
                let independent = edition.selected == nil ? workouts.standalone : []
                Group {
                    if picked.entries.isEmpty && independent.isEmpty {
                        ContentUnavailableView {
                            Label("日记里还没有行程", systemImage: "book")
                        } actions: { Button("选择行程") { editing = true } }
                    } else { pages(picked, title: edition.title, dates: dates, workouts: workouts, independent: independent) }
                }
                .modifier(ItineraryPlaceNames(day: picked))
                .toolbar {
                    if !day.entries.isEmpty {
                        ToolbarItemGroup(placement: .topBarLeading) {
                            Button { playback.stop(); editing = true } label: { Label("编辑日记", systemImage: "pencil") }
                            Button { playback.stop(); sharing = true } label: { Label("分享日记", systemImage: "square.and.arrow.up") }
                                .disabled(picked.entries.isEmpty)
                        }
                    }
                }
                .sheet(isPresented: $sharing) {
                    JournalShare(day: source, picked: picked, title: edition.title, dates: dates, name: name)
                }
            } else if let loadError {
                ContentUnavailableView {
                    Label("日记选择暂时无法读取", systemImage: "book.closed")
                } description: {
                    if loadError is DecodingError { Text("可以重新选取行程。保存时会保留原来的选择文件。") }
                } actions: {
                    if loadError is DecodingError { Button("重新选择行程") { editing = true } }
                    Button("重新读取", action: load)
                }
            } else { ProgressView() }
        }
        .task(id: file.url) { load() }
        .modifier(DayPhotoSource(day: source, library: library, enabled: matchPhotos))
        .modifier(MemoPlaybackLifecycle(playback: playback))
        .sheet(isPresented: $editing) {
            JournalEditor(day: day, edition: edition ?? JournalEdition(selected: [], usesIndoorLayout: true, includesIntermediateStops: true, coalescesNearbyStays: true), name: name) { value in
                if loadError is DecodingError { try file.recover(with: value) }
                else { try file.save(value) }
                edition = value
                loadError = nil
                mapFocus = UUID()
            }
        }
        .sheet(item: $voiceTarget) { target in PhotoVoiceEditor(photo: target.photo, key: target.key) }
    }

    private func journalWorkout(_ item: DayWorkout) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            WorkoutHeadline(item: item, journal: true)
            if let name = item.nearbyStay?.name {
                Text("可能停留 · \(name)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(uiColor: JournalPalette.readingAccent).opacity(0.07), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("journal-workout")
    }

    private func pages(_ day: RouteReviewDay, title: String, dates: [RouteMemoryKey: [Date]],
                       workouts: DayWorkoutPlacements, independent: [DayWorkout]) -> some View {
        let placement = JournalMediaPlacement(day: source, picked: day, calendar: calendar)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(day.date.formatted(title.isEmpty ? .dateTime.year().weekday(.wide).locale(Locale(identifier: "zh_CN")) : .dateTime.year().month().day().weekday().locale(Locale(identifier: "zh_CN"))))
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color(uiColor: JournalPalette.readingAccent))
                    Text(title.isEmpty ? day.date.formatted(.dateTime.month(.wide).day().locale(Locale(identifier: "zh_CN"))) : title)
                        .font(.system(.largeTitle, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if !day.entries.isEmpty {
                        Text(day.journalSummary { resolver.label(near: $0, names: names) })
                            .font(.body).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        RouteMapContainer(entries: day.entries, selected: nil, focusRequest: mapFocus) { _ in }
                            .labelStyle(.iconOnly)
                            .allowsHitTesting(false).accessibilityHidden(true)
                            .frame(height: 172).clipShape(.rect(cornerRadius: 12))
                            .padding(.top, 2)
                    }
                }.padding(.bottom, 24)
                ForEach(Array(day.entries.enumerated()), id: \.element.journalKey) { index, entry in
                    ForEach(independent.filter { $0.interval.start < entry.startedAt &&
                        (index == 0 || $0.interval.start >= day.entries[index - 1].startedAt) }) { item in
                        journalWorkout(item).padding(.bottom, 16)
                    }
                    LazyVStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 7) {
                            Divider()
                            Text(clockRange(entry.startedAt, entry.endedAt))
                                .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(Color(uiColor: JournalPalette.readingAccent))
                                .padding(.top, 10)
                            Text(day.title(for: entry) { resolver.label(near: $0, names: names) })
                                .font(.system(.title3, design: .serif, weight: .semibold))
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityIdentifier("journal-entry-title")
                        }
                        ForEach(workouts.journalItems(for: entry, choices: health.choices)) { item in
                            journalWorkout(item).padding(.top, 8)
                        }
                        ForEach(entry.memoryKeys, id: \.self) { key in
                            JournalMemories(key: key, day: day.date, dates: dates[key] ?? [day.date], playback: playback,
                                            placement: placement, entry: entry) { photo in
                                playback.stop()
                                voiceTarget = VoiceTarget(photo: photo, key: key)
                            }
                        }
                    }
                    .padding(.bottom, 18)
                }
                ForEach(independent.filter { item in day.entries.last.map { item.interval.start >= $0.startedAt } ?? true }) { item in
                    journalWorkout(item).padding(.bottom, 16)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 20)
            .frame(maxWidth: 620, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: JournalPalette.readingPaper))
    }
}

private struct JournalMemories: View {
    let key: RouteMemoryKey
    let day: Date
    let dates: [Date]
    let playback: MemoPlayback
    @Environment(\.dayMemories) private var memories
    @Environment(\.dayLibrary) private var library
    @Environment(\.calendar) private var calendar
    let placement: JournalMediaPlacement
    let entry: RouteReviewEntry
    let openPhoto: (GalleryPhoto) -> Void

    var body: some View {
        if placement.includes(key, entry: entry), let text = memories.notes[key.value]?.text, !text.isEmpty {
            Text(text).font(.body).lineSpacing(5).textSelection(.enabled).padding(.top, 8)
        }
        let photos = GalleryPhoto.forJournal(attachments: memories.photos[key.value] ?? [], key: key, library: library, date: day, dates: dates, calendar: calendar,
                                             placement: placement, entry: entry)
        ForEach(photos, id: \.journalID) { photo in
            VStack(alignment: .leading, spacing: 4) {
                Button { openPhoto(photo) } label: {
                    photo.journalImage
                        .photoFrame(radius: 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看照片和语音留言")
                if let saved = photo.saved, let duration = saved.voiceDuration {
                    MemoPlayButton(playback: playback, id: saved.id.uuidString, duration: duration) { saved.voiceAudio }
                    if let words = saved.voiceTranscript, !words.isEmpty {
                        Text(words).font(.body).lineSpacing(4).textSelection(.enabled)
                            .padding(.leading, 12)
                            .overlay(alignment: .leading) { Capsule().fill(.tint.opacity(0.38)).frame(width: 2) }
                            .accessibilityLabel("语音转写，\(words)")
                    }
                }
            }.padding(.top, 12)
        }
    }
}

private extension GalleryPhoto {
    var journalID: String { saved?.id.uuidString ?? id }

    @ViewBuilder var journalImage: some View {
        if let asset {
            let ratio = CGFloat(asset.pixelWidth) / CGFloat(max(1, asset.pixelHeight))
            Color.clear.aspectRatio(min(2, max(0.8, ratio)), contentMode: .fit)
                .overlay { LibraryImage(asset: asset, fullSize: false, previewPixels: 1200) }.clipped()
        } else if let data = saved?.image, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().scaledToFit()
        } else {
            Label("照片当前不可用", systemImage: "photo")
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 100)
                .background(Color(uiColor: .secondarySystemBackground))
        }
    }
}

extension GalleryPhoto {
    @MainActor static func forJournal(attachments: [MemoryPhoto], key: RouteMemoryKey, library: DayLibraryContext,
                                      date: Date, dates: [Date], calendar: Calendar,
                                      placement: JournalMediaPlacement, entry: RouteReviewEntry) -> [GalleryPhoto] {
        visible(attachments: attachments, key: key, libraryContext: library).filter {
            RouteReviewDay.journalDay(for: $0.taken, on: dates, calendar: calendar) == date &&
                placement.includes(key, entry: entry, taken: $0.taken)
        }
    }
}

struct JournalPreviewMenu: ViewModifier {
    let day: RouteReviewDay
    @State private var presentsJournal = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button("打开日记", systemImage: "book.pages") { presentsJournal = true }
            } preview: {
                JournalPresentation(day: day, date: day.date).frame(width: 320, height: 420)
            }
            .sheet(isPresented: $presentsJournal) {
                NavigationStack {
                    JournalPresentation(day: day, date: day.date)
                        .navigationTitle("当日日记")
                        .toolbar { Button("完成") { presentsJournal = false } }
                }
            }
    }
}
