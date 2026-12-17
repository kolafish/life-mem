import SwiftData
import SwiftUI

extension EnvironmentValues {
    @Entry var quickNoteInput: Binding<VoiceInputMode?> = .constant(nil)
}

struct MomentHome<Controls: View>: View {
    let day: RouteReviewDay
    let stays: [TodayPlaceStay]
    let walks: [ReviewWalk]
    let loading: Bool
    let preview: Bool
    let recorder: RouteRecorder
    let openMap: (RouteReviewEntry.ID?) -> Void
    @ViewBuilder let controls: () -> Controls
    @Environment(\.calendar) private var calendar
    @Environment(\.dayMemories) private var memories
    @Environment(\.dayLibrary) private var library
    @Environment(\.siriTimeline) private var timeline
    @Environment(\.currentRouteReview) private var review
    @Environment(\.quickNoteInput) private var quickNote
    @Environment(HealthWorkouts.self) private var health
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    private var moments: [MemoryMoment] {
        let projection = DayTimelineProjection(date: day.date, day: day, stays: stays, walks: walks, siriTimeline: timeline)
        let placements = DayWorkoutPlacements(date: day.date, entries: day.entries, health: health, calendar: calendar,
                                               todayStays: stays.filter { !$0.isSystemOnly }, walks: walks) {
            resolver.label(near: $0, names: names)
        }
        return MemoryMoment.assemble(day: day, projection: projection, placements: placements,
                                     memories: memories, library: library, calendar: calendar)
    }

    var body: some View {
        let cards = moments
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 8) {
                    header
                    controls()
                }
                if preview {
                    Text("正在读取完整记录，片段暂时只能预览。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("moment-preview")
                }
                ForEach(cards) { card in
                    MomentCard(day: day, moment: card, preview: preview, openMap: openMap)
                }
                if cards.isEmpty {
                    if loading {
                        ProgressView("正在读取今天的记录")
                    } else if !day.entries.isEmpty || !stays.isEmpty {
                        routeSummary
                    } else {
                        empty
                    }
                }
                if timeline?.hiddenDates.contains(day.date) == true {
                    HiddenSiriNotesButton(date: day.date)
                }
                if !cards.isEmpty || !day.entries.isEmpty || !day.gaps.isEmpty {
                    NavigationLink { MomentDayDetail(date: day.date) } label: {
                        Label("查看完整时间线", systemImage: "list.bullet")
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .disabled(preview)
                    .accessibilityIdentifier("moment-timeline")
                }
            }
            .padding(DesignSystem.Spacing.pageMargin)
        }
        .background(DesignSystem.Colors.canvas)
        .tint(DesignSystem.Colors.brand)
        .accessibilityIdentifier("moment-home")
    }

    private var header: some View {
        HStack(spacing: 8) {
            NavigationLink {
                MomentDayDetail(date: day.date)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("今天").font(DesignSystem.Typography.serif(.largeTitle, weight: .bold))
                    HStack(spacing: 4) {
                        Text(day.date, format: .dateTime.month().day().weekday(.wide))
                        Image(systemName: "chevron.right").font(.caption2.bold())
                    }
                    .font(.subheadline).foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
            }
            .disabled(preview)
            .accessibilityIdentifier("moment-date")
            Spacer(minLength: 0)
            JournalLink(day: day, date: day.date, title: "今日日记", floating: true)
                .disabled(preview)
            Button { openMap(nil) } label: { icon("map") }
                .accessibilityLabel("今天的地图").accessibilityIdentifier("moment-map")
            NavigationLink { SettingsView(recorder: recorder) } label: { icon("person") }
                .accessibilityLabel("设置")
        }
        .buttonStyle(.plain)
        .foregroundStyle(DesignSystem.Colors.ink)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .frame(width: 44, height: 44)
            .background(DesignSystem.Colors.surface, in: Circle())
    }

    private var routeSummary: some View {
        Button { openMap(nil) } label: {
            VStack(alignment: .leading, spacing: 12) {
                if let review, !day.entries.isEmpty {
                    FootprintSnapshot(days: [day], reviewID: review.id, wide: true)
                        .frame(height: 190).clipShape(.rect(cornerRadius: 16))
                }
                Label("今天的足迹", systemImage: "map").font(.headline)
                Text(day.stationarySummary ?? (routeDistance(day.movingDistanceMeters) + " · " + day.stopCountLabel))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .surfaceCard(padding: 16)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("moment-route")
    }

    private var empty: some View {
        VStack(spacing: 18) {
            Image(systemName: "quote.opening")
                .font(.largeTitle).foregroundStyle(DesignSystem.Colors.brand)
            Text("今天想记住什么？").font(DesignSystem.Typography.serif(.title2))
            Text("一句话，也可以是今天的第一个片段。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button { quickNote.wrappedValue = .speech } label: {
                Label("说一句", systemImage: "mic.fill").frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            Button("写下来") { quickNote.wrappedValue = .keyboard }.frame(minHeight: 44)
        }
        .padding(.vertical, 32).frame(maxWidth: .infinity)
        .surfaceCard(padding: 16)
    }
}

private struct MomentCard: View {
    let day: RouteReviewDay
    let moment: MemoryMoment
    let preview: Bool
    let openMap: (RouteReviewEntry.ID?) -> Void
    @Environment(\.dayPhotoActions) private var actions
    @Environment(\.timelinePlayback) private var playback
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var expanded = false

    private var title: String {
        if let entry = moment.entry {
            if entry.stay == nil, moment.workouts.count == 1, let workout = moment.workouts.first {
                return workout.workout.title
            }
            return actions.name(entry)
        }
        if let stay = moment.stay { return stay.name ?? "可能停留" }
        if let workout = moment.workouts.first { return workout.workout.title }
        return moment.gap == nil ? "随记" : "空档补记"
    }

    var body: some View {
        let cover = moment.cover
        VStack(alignment: .leading, spacing: 0) {
            if let cover {
                let place = cover.photo.coordinate.flatMap { resolver.label(near: $0, names: names) }
                Button {
                    playback?.stop()
                    actions.view(day, cover.source.entry, cover.source.key, cover.photo)
                } label: {
                    Color.clear.aspectRatio(1.65, contentMode: .fit)
                        .overlay { cover.photo.image(full: false) }
                        .overlay(alignment: .bottomLeading) {
                            heading(place: place, taken: cover.photo.taken)
                                .foregroundStyle(.white).padding(16)
                                .background(LinearGradient(colors: [.clear, .black.opacity(0.72)],
                                                           startPoint: .top, endPoint: .bottom))
                        }
                        .clipped()
                        // A portrait scaled to fill can extend well beyond the
                        // visible crop. Keep the header and adjacent cards tappable.
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel((place ?? title) + "，查看照片")
                .disabled(preview)
                .accessibilityIdentifier("moment-cover")
                .overlay(alignment: .topTrailing) {
                    if !preview && cover.photo.saved?.voiceDuration == nil {
                        Button { actions.recordVoice(cover.source.key, cover.photo) } label: {
                            Label("给照片录音", systemImage: "mic.fill").labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                                .foregroundStyle(.white).background(.black.opacity(0.55), in: Circle())
                        }
                        .padding(10)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                if cover == nil && (moment.entry != nil || moment.stay != nil) {
                    heading()
                }
                SiriNoteRows(notes: moment.notes, standalone: moment.entry == nil, moment: true)
                ForEach(moment.attachments) { source in
                    let entry = source.entry
                    EntryMemoryView(entry: entry, key: source.key, title: actions.name(entry),
                                    time: clockRange(entry.startedAt, entry.endedAt), moment: true)
                        .tint(DesignSystem.Colors.ink)
                        .disabled(preview)
                    EntryVoiceMemo(key: source.key).disabled(preview)
                }
                if let playback {
                    ForEach(moment.pictures) { item in
                        if let saved = item.photo.saved, let duration = saved.voiceDuration {
                            MemoPlayButton(playback: playback, id: item.id, duration: duration, journal: true) { saved.voiceAudio }
                                .accessibilityHint("照片原声")
                        }
                    }
                }
                ForEach(moment.workouts) { workout in
                    WorkoutTimelineCard(item: workout, routeDay: day).disabled(preview)
                }
                if let gap = moment.gap {
                    TimelineGapRow(gap: gap, date: day.date, initiallyExpanded: true).disabled(preview)
                }
                if expanded && !preview {
                    gallery
                }
                if moment.entry != nil || cover != nil || !moment.pictures.isEmpty {
                    HStack {
                        Button(expanded ? "收起详情" : "片段详情") { expanded.toggle() }
                            .disabled(preview)
                            .accessibilityIdentifier("moment-detail")
                        Spacer()
                        if let entry = moment.entry {
                            Button { openMap(entry.id) } label: { Label("地图", systemImage: "map") }
                                .accessibilityIdentifier("moment-source-map")
                        }
                    }
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignSystem.Colors.surface)
        .clipShape(.rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("memory-moment")
    }

    private func heading(place: String? = nil, taken: Date? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let place {
                Label(place, systemImage: "mappin.and.ellipse").font(.headline)
            } else {
                Text(title).font(.headline)
            }
            Spacer()
            Text(taken ?? moment.start, format: .dateTime.hour().minute()).font(.subheadline.monospacedDigit())
        }
    }

    private var gallery: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !moment.pictures.isEmpty {
                Text("照片 · \(moment.pictures.count)").font(.caption.bold()).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96))]) {
                    ForEach(moment.pictures) { item in
                        Button {
                            playback?.stop()
                            actions.view(day, item.source.entry, item.source.key, item.photo)
                        } label: {
                            Color.clear.aspectRatio(1, contentMode: .fit)
                                .overlay { item.photo.image(full: false) }.clipShape(.rect(cornerRadius: 10))
                        }
                        .accessibilityLabel("查看照片").accessibilityIdentifier("moment-photo")
                    }
                }
            }
            if let entry = moment.entry {
                NavigationLink {
                    MomentDayDetail(date: day.date, focus: entry.id)
                } label: {
                    Label("查看原始记录", systemImage: "clock.arrow.circlepath").frame(minHeight: 44)
                }
            }
        }
    }
}

/// Resolve history only after navigation. The manual recorder's map cache includes
/// today and boundary neighbors, which cannot answer the detail view's date picker.
private struct MomentDayDetail: View {
    let date: Date
    var focus: RouteReviewEntry.ID?
    @Environment(\.journalArchive) private var archive
    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health
    @Query(filter: #Predicate<RecordedRoute> { $0.pointCount > 0 }, sort: \RecordedRoute.startedAt, order: .reverse)
    private var routes: [RecordedRoute]
    @State private var manualCache = RouteReviewCache()
    @State private var missingSource = false

    var body: some View {
        switch archive {
        case .loading:
            ProgressView("正在读取完整记录")
        case let .ready(automatic):
            let review = automatic ?? manualCache.review(routes: routes, calendar: calendar)
            let day = review.days.first { $0.date == date } ?? RouteReviewDay(date: date, entries: [])
            let target = focus.flatMap { id -> RouteReviewEntry.ID? in
                let walks = ReviewWalk.groups(in: day, health: health, calendar: calendar)
                return ReviewWalk.displayedEntries(in: day, walks: walks).contains { $0.id == id } ? id : nil
            }
            RouteDayReviewView(day: day, focus: target)
                .environment(\.currentRouteReview, review)
                .onAppear { missingSource = focus != nil && target == nil }
                .alert("原记录已变化，已打开当天时间线", isPresented: $missingSource) {
                    Button("好", role: .cancel) {}
                }
        }
    }
}
