import SwiftData
import SwiftUI

enum JournalArchive {
    case loading, ready(RouteReview?)
}
private struct JournalArchiveKey: EnvironmentKey {
    static let defaultValue = JournalArchive.ready(nil)
}
private struct ArchiveFailureKey: EnvironmentKey {
    static var defaultValue: (() -> Void)? { nil }
}

extension EnvironmentValues {
    var retryFailedArchive: (() -> Void)? {
        get { self[ArchiveFailureKey.self] }
        set { self[ArchiveFailureKey.self] = newValue }
    }

    var journalArchive: JournalArchive {
        get { self[JournalArchiveKey.self] }
        set { self[JournalArchiveKey.self] = newValue }
    }
}

struct JournalLink: View {
    let day: RouteReviewDay?
    var date = Date.now
    var title = "日记"
    var floating = false
    @State private var presented = false

    var body: some View {
        Group {
            if floating {
                FloatingButton(title: title, symbol: "book.closed", showsTitle: false) {
                    MemoPlayback.stopActive()
                    presented = true
                }
            } else {
                Button {
                    MemoPlayback.stopActive()
                    presented = true
                } label: { Text(title).frame(minWidth: 44, minHeight: 44) }
            }
        }
        .accessibilityIdentifier("open-journal")
        .sheet(isPresented: $presented) {
            NavigationStack {
                JournalPresentation(day: day, date: date)
                    .navigationTitle("当日日记").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { presented = false } } }
            }.tint(Color(uiColor: JournalPalette.readingAccent))
        }
    }
}

struct JournalPresentation: View {
    let day: RouteReviewDay?
    let date: Date
    var embedded = false
    var showsActions = true
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.calendar) private var calendar
    @Environment(\.journalArchive) private var archive
    @Environment(\.retryFailedArchive) private var retryFailedArchive
    @Environment(\.currentRouteReview) private var localReview

    private struct Snapshot { let day: RouteReviewDay?; let review: RouteReview? }
    @State private var opened: Snapshot?

    var body: some View {
        Group {
            if let opened {
                if let day = opened.day { DailyJournal(day: day, review: opened.review, embedded: embedded, showsActions: showsActions) }
                else {
                    ContentUnavailableView(calendar.isDateInToday(date) ? "今天的日记还是空白" : "这一天的日记还是空白", systemImage: "book",
                                           description: Text("记录一段行程或关联当天的训练后，就能在这里回顾。"))
                }
            } else if let retryFailedArchive {
                ContentUnavailableView {
                    Label("暂时无法读取日记", systemImage: "exclamationmark.circle")
                } actions: { Button("重试", action: retryFailedArchive) }
            } else { ProgressView("正在读取日记") }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if opened != nil, let retryFailedArchive { ArchiveRetryBanner(retry: retryFailedArchive) }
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
        let hasRecords = day.map { !$0.entries.isEmpty || $0.gaps.contains(where: \.isSaved) } == true
        let page = hasRecords || workout ? (day ?? RouteReviewDay(date: calendar.startOfDay(for: date), entries: [])) : nil
        opened = Snapshot(day: page, review: full ?? localReview)
    }
}

private struct DailyJournal: View {
    let day: RouteReviewDay
    @Environment(\.todayPlaceStays) private var todayStays
    @Environment(HealthWorkouts.self) private var health
    let review: RouteReview?
    var embedded = false
    var showsActions = true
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
                let editionDates = review.map { source.journalAttachmentDays(in: $0.days.map { edition.source(for: $0) }) } ?? source.photoContext.dates
                let dates = editionDates.merging(day.photoContext.dates) { _, accessible in accessible }
                let workouts = DayWorkoutPlacements(date: day.date, entries: source.entries, health: health, calendar: calendar,
                                                    todayStays: todayStays) { resolver.label(near: $0, names: names) }
                let independent = edition.selected == nil ? workouts.standalone : []
                let hasSelectedContent = !picked.entries.isEmpty || picked.gaps.contains(where: \.isSaved)
                Group {
                    if !hasSelectedContent && independent.isEmpty {
                        ContentUnavailableView {
                            Label("日记里还没有行程", systemImage: "book")
                        } actions: { Button("选择行程") { editing = true } }
                    } else {
                        JournalPaper(source: source, day: picked, title: edition.title, dates: dates,
                                     workouts: workouts, independent: independent, mapFocus: mapFocus, playback: playback) { item in
                            playback.stop()
                            voiceTarget = VoiceTarget(photo: item.photo, key: item.key)
                        }
                    }
                }
                .modifier(ItineraryPlaceNames(day: picked))
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsActions && (!day.entries.isEmpty || day.gaps.contains(where: \.isSaved)) {
                        if embedded {
                            HStack(spacing: 10) {
                                PillButton(title: "编辑日记", symbol: "pencil", style: .subtle) {
                                    playback.stop()
                                    editing = true
                                }
                                PillButton(title: "分享日记", symbol: "square.and.arrow.up", style: .prominent) {
                                    playback.stop()
                                    sharing = true
                                }
                                .disabled(!hasSelectedContent)
                            }
                            .padding(.horizontal, DesignSystem.Spacing.pageMargin)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .background(.ultraThinMaterial)
                        } else {
                            Button {
                                playback.stop()
                                sharing = true
                            } label: {
                                Label("分享日记 · 长图 / 视频", systemImage: "square.and.arrow.up")
                                    .font(DesignSystem.Typography.label(.subheadline, weight: .semibold))
                                    .multilineTextAlignment(.center)
                                    .foregroundStyle(DesignSystem.Colors.surface)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                                    .frame(maxWidth: .infinity, minHeight: 48)
                                    .background(DesignSystem.Colors.ink, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(TactilePressButtonStyle())
                            .disabled(!hasSelectedContent)
                            .accessibilityLabel("分享日记")
                            .padding(.horizontal, 20)
                            .padding(.top, 10)
                            .padding(.bottom, 12)
                            .background(
                                LinearGradient(
                                    colors: [
                                        Color(uiColor: JournalPalette.readingPaper).opacity(0),
                                        Color(uiColor: JournalPalette.readingPaper)
                                    ],
                                    startPoint: .top,
                                    endPoint: .center
                                )
                                .ignoresSafeArea(edges: .bottom)
                            )
                        }
                    }
                }
                .toolbar {
                    if showsActions && !embedded && (!day.entries.isEmpty || day.gaps.contains(where: \.isSaved)) {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { playback.stop(); editing = true } label: { Label("编辑日记", systemImage: "pencil") }
                        }
                    }
                }
                .sheet(isPresented: $sharing) {
                    JournalShare(day: source, picked: picked, title: edition.title, dates: dates)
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
        .modifier(DayPhotoSource(day: source, library: library, enabled: matchPhotos))
    }

}

struct JournalPreviewMenu: ViewModifier {
    let day: RouteReviewDay
    let open: () -> Void

    func body(content: Content) -> some View {
        content.contextMenu {
            Button("打开日记", systemImage: "book.pages", action: open)
        } preview: {
            JournalPresentation(day: day, date: day.date, showsActions: false).frame(width: 320, height: 420)
        }
    }
}
