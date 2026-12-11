import Photos
import SwiftData
import SwiftUI

struct ArchiveRetryBanner: View {
    let retry: () -> Void

    var body: some View {
        Button(action: retry) {
            Label("记录暂未更新，点此重试", systemImage: "arrow.clockwise")
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, RouteStyle.pageMargin)
        }
        .buttonStyle(.plain)
        .background(.regularMaterial)
        .accessibilityIdentifier("retry-archive")
    }
}

struct RouteHistoryView: View {
    let review: RouteReview?
    let summary: RouteSummary?
    let recorder: RouteRecorder
    let archiveFailed: Bool
    let retry: () -> Void
    @State private var query = ""
    private struct PresentedJournal: Identifiable {
        let id: Date
        let day: RouteReviewDay?
        let review: RouteReview
    }
    @State private var journal: PresentedJournal?
    @State private var index: HistoryIndex?

    var body: some View {
        Group {
            if review != nil, let index {
                HistoryFeedView(review: index.review, summary: summary, query: query, index: index) { day, date in
                    journal = PresentedJournal(id: date, day: day, review: index.review)
                }
            }
            else if archiveFailed {
                ContentUnavailableView {
                    Label("暂时无法读取回顾", systemImage: "exclamationmark.circle")
                } actions: { Button("重试", action: retry) }
            } else { ProgressView() }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if archiveFailed && review != nil { ArchiveRetryBanner(retry: retry) }
        }
        .task(id: review?.id) { index = review.map(HistoryIndex.init) }
        .sheet(item: $journal) { sheet in
            NavigationStack {
                JournalPresentation(day: sheet.day, date: sheet.id)
                    .environment(\.journalArchive, .ready(sheet.review))
                    .navigationTitle("当日日记").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { journal = nil } }
            }.tint(Color(uiColor: JournalPalette.readingAccent))
        }
        .navigationTitle("回顾")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点、记忆或日期")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { SettingsView(recorder: recorder) } label: { Label("设置", systemImage: "gearshape") }
            }
        }
        .navigationDestination(for: MemorySearchResult.self) { result in
            if let gap = result.gap {
                GapAccountEditor(gap: gap)
            } else if let full = result.fullPhotoDay {
                RouteDayReviewView(day: result.day, focus: result.entry?.id, fullPhotoDay: full)
                    .environment(\.currentRouteReview, nil)
            } else { RouteDayReviewView(day: result.day, focus: result.entry?.id) }
        }
    }
}

private struct HistoryIndex {
    let review: RouteReview
    let days: [Date: RouteReviewDay]

    init(_ review: RouteReview) {
        self.review = review
        days = Dictionary(uniqueKeysWithValues: review.days.map { ($0.date, $0) })
    }
}

private struct HistoryFeedView: View {
    let review: RouteReview
    let summary: RouteSummary?
    let query: String
    let index: HistoryIndex
    let openJournal: (RouteReviewDay?, Date) -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.isSearching) private var searching
    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @AppStorage("matchDayPhotos") private var matchPhotos = false
    @State private var photoChanges = PhotoLibraryChanges()
    @State private var photoCache = HistoryPhotoCache()
    @State private var photoVersion = 0
    @State private var photoReadFailed = false
    @State private var week = Date.now
    @State private var emptyDate: Date?
    @State private var filter = MemorySearchFilter.all
    @State private var shortcut: Shortcut?

    private enum Shortcut: Hashable { case places, report, week(Date), day(Date), candidate(Date) }

    var body: some View {
        let days = index.days
        var starts: [Date: Int] = [:]
        var continuations: Set<Date> = []
        for workout in health.visibleWorkouts {
            starts[calendar.startOfDay(for: workout.start), default: 0] += 1
            continuations.formUnion(workout.timing.days(in: calendar).dropFirst())
        }
        let workoutDates = Set(starts.keys).union(continuations)
        let workoutLabels = Dictionary(uniqueKeysWithValues: workoutDates.map { date in
            (date, [starts[date].map { "\($0) 次训练" }, continuations.contains(date) ? "跨日训练" : nil].compactMap { $0 }.joined(separator: " · "))
        })
        let dates = Set(days.keys).union(workoutDates).sorted(by: >)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollViewReader { proxy in
            List {
                Group {
                    if searching {
                        Picker("记忆筛选", selection: $filter) {
                            ForEach(MemorySearchFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                        if !term.isEmpty {
                            let matches = review.places.filter { place in
                                [place.visitName, names.name(for: place.coordinate), resolver.label(near: place.coordinate, names: names)]
                                    .compactMap { $0 }.contains { $0.localizedStandardContains(term) }
                            }
                            if !matches.isEmpty {
                                Section("地点") {
                                    ForEach(matches) { place in
                                        NavigationLink { RoutePlaceReviewView(place: place, days: review.days) } label: {
                                            Label(place.visitName ?? resolver.label(near: place.coordinate, names: names) ?? "停留地点", systemImage: "mappin")
                                        }
                                        .accessibilityIdentifier("search-place")
                                    }
                                }
                            }
                        }
                        let matchingDates = dates.filter { date in
                            if term.isEmpty {
                                return !calendar.isDateInToday(date) && calendar.component(.month, from: date) == calendar.component(.month, from: .now)
                                    && calendar.component(.day, from: date) == calendar.component(.day, from: .now)
                            }
                            let style = Date.FormatStyle.dateTime.year().month().day().weekday(.wide)
                            return date.formatted(style.locale(locale)).localizedStandardContains(term)
                                || date.formatted(style.locale(Locale(identifier: "zh_CN"))).localizedStandardContains(term)
                                || String(format: "%04d-%02d-%02d", calendar.component(.year, from: date), calendar.component(.month, from: date), calendar.component(.day, from: date)).contains(term)
                        }
                        if !matchingDates.isEmpty {
                            Section(term.isEmpty ? "那年今日" : "日期") {
                                ForEach(matchingDates, id: \.self) { date in dayLink(date, day: days[date], workouts: workoutLabels[date]) }
                            }
                        }
                        Section(term.isEmpty && filter == .all ? "最近的留言与照片" : "记忆") {
                            MemoryResults(days: review.days, term: term, filter: filter, recent: term.isEmpty && filter == .all)
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { shortcuts(date: dates.first ?? .now, days: days) }
                            VStack(spacing: 8) { shortcuts(date: dates.first ?? .now, days: days) }
                        }
                        .buttonStyle(.plain)
                        .font(.subheadline.weight(.medium))
                        .listRowBackground(Color.clear)
                        if dates.isEmpty {
                            ContentUnavailableView("还没有记录", systemImage: "calendar")
                        } else {
                            weekBar(days: days, dates: Set(dates)) { proxy.scrollTo($0, anchor: .top) }
                                .listRowBackground(Color.clear)
                            let weeks = Dictionary(grouping: dates) { calendar.dateInterval(of: .weekOfYear, for: $0)?.start ?? $0 }
                            ForEach(weeks.keys.sorted(by: >), id: \.self) { start in
                                let dates = weeks[start] ?? []
                                Button { shortcut = .week(dates.first ?? start) } label: {
                                    HistoryWeekCard(reviewID: review.id, start: start, days: dates.compactMap { days[$0] }, summary: summary)
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(Color.clear)
                                .accessibilityIdentifier("history-week-report")
                                ForEach(dates, id: \.self) { date in
                                    VStack(alignment: .leading, spacing: 4) {
                                        let day = days[date]
                                        let preview = dayPreview(dayLink(date, day: day, workouts: workoutLabels[date]), day: day, date: date)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        // Choose a stable layout as previews and place names arrive.
                                        if textSize.isAccessibilitySize {
                                            VStack(alignment: .trailing, spacing: 4) {
                                                journalButton(for: date, days: days)
                                                preview
                                            }
                                        } else {
                                            HStack(alignment: .top, spacing: 4) {
                                                preview
                                                journalButton(for: date, days: days, compact: true)
                                            }
                                        }
                                        if let day, !day.candidateEntries.isEmpty {
                                            Button { shortcut = .candidate(date) } label: {
                                                Label("查看待确认", systemImage: "mappin.and.ellipse").frame(minHeight: 44)
                                            }
                                            .font(.subheadline).buttonStyle(.borderless)
                                        }
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RouteStyle.surface, in: .rect(cornerRadius: RouteStyle.cardRadius))
                                    .listRowBackground(Color.clear)
                                    .id(date)
                                }
                            }
                        }
                    }
                }
                .listRowSeparator(searching ? .automatic : .hidden)
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollContentBackground(.hidden)
            .background(RouteStyle.page)
        }
        .task(id: scenePhase) {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            photoChanges.observe(scenePhase == .active && (status == .authorized || status == .limited))
            photoVersion += 1
        }
        .onDisappear { photoChanges.observe(false) }
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
            photoVersion += 1
        }
        .alert("暂时无法读取回顾里的文字和照片", isPresented: $photoReadFailed) {
            Button("重试") { photoVersion += 1 }
            Button("关闭", role: .cancel) {}
        }
        .navigationDestination(item: $shortcut) { destination in
            switch destination {
            case .day(let date):
                RouteDayReviewView(day: days[date] ?? RouteReviewDay(date: date, entries: []))
            case .candidate(let date):
                if let day = days[date] {
                    RouteDayReviewView(day: day, focus: day.candidateEntries.first?.id)
                } else {
                    WorkoutOnlyDay(date: date)
                }
            case .places: PlacesView(review: review).navigationTitle("地点")
            case .report: AnalyticsView(summary: summary, review: review)
            case .week(let anchor): AnalyticsView(summary: summary, review: review, anchor: anchor)
            }
        }
    }

    @ViewBuilder
    private func shortcuts(date: Date, days: [Date: RouteReviewDay]) -> some View {
        Button { shortcut = .places } label: { shortcutLabel("地点", symbol: "mappin") }
        Button { shortcut = .report } label: { shortcutLabel("本周报告", symbol: "chart.bar") }
        Button { openJournal(days[date], date) } label: { shortcutLabel("日记", symbol: "book") }
            .accessibilityValue(date.formatted(.dateTime.year().month().day()))
            .accessibilityIdentifier("open-journal")
    }

    private func shortcutLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 8)
            .background(RouteStyle.accent.opacity(0.08), in: .capsule)
            .contentShape(Capsule())
            .foregroundStyle(RouteStyle.accent)
    }

    private func journalButton(for date: Date, days: [Date: RouteReviewDay], compact: Bool = false) -> some View {
        Button { openJournal(days[date], date) } label: {
            Group {
                if compact { Label("日记", systemImage: "book").labelStyle(.iconOnly) }
                else { Label("日记", systemImage: "book") }
            }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, compact ? 0 : 10)
                .frame(minWidth: 44, minHeight: 44)
                .background(RouteStyle.accent.opacity(0.08), in: .capsule)
                .foregroundStyle(RouteStyle.accent)
        }
        .buttonStyle(.plain)
        .accessibilityValue(date.formatted(.dateTime.year().month().day()))
        .accessibilityIdentifier("open-journal")
    }

    @ViewBuilder
    private func dayPreview(_ link: some View, day: RouteReviewDay?, date: Date) -> some View {
        if let day {
            link.modifier(JournalPreviewMenu(day: day) { openJournal(day, date) })
        } else { link }
    }

    private func dayLink(_ date: Date, day: RouteReviewDay?, workouts: String?) -> some View {
        Button { shortcut = .day(date) } label: {
            if let day {
                VStack(alignment: .leading, spacing: 4) {
                    HistoryDayCard(day: day, cache: photoCache,
                                   request: .init(review: review.id, date: date, calendar: calendar, enabled: matchPhotos,
                                                  version: photoVersion, libraryVersion: photoChanges.revision),
                                   active: scenePhase == .active, readFailed: $photoReadFailed)
                    if let workouts { Label(workouts, systemImage: "figure.run").font(.caption) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                Label(date.formatted(.dateTime.month().day().weekday(.wide)) + " · " + (workouts ?? "体能训练"), systemImage: "figure.run")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("review-day")
    }

    private func weekBar(days: [Date: RouteReviewDay], dates: Set<Date>, select: @escaping (Date) -> Void) -> some View {
        let start = calendar.dateInterval(of: .weekOfYear, for: week)?.start ?? week
        return VStack {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                Button { moveWeek(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                    .accessibilityLabel("上一周")
                Spacer()
                DatePicker("跳到日期", selection: Binding(get: { week }, set: { chosen in
                    week = chosen
                    let date = calendar.startOfDay(for: chosen)
                    emptyDate = dates.contains(date) ? nil : date
                    if emptyDate == nil { select(date) }
                }), displayedComponents: .date).labelsHidden()
                Spacer()
                Button { moveWeek(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                    .accessibilityLabel("下一周")
            }
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { offset in
                    if let date = calendar.date(byAdding: .day, value: offset, to: start) {
                        Button {
                            emptyDate = dates.contains(date) ? nil : date
                            if emptyDate == nil { select(date) }
                        } label: {
                            VStack(spacing: 4) {
                                Text(date, format: .dateTime.weekday(.narrow)).font(.caption)
                                Text(date, format: .dateTime.day()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                                Circle().fill(dates.contains(date) ? RouteStyle.accent.opacity(0.45 + min((days[date]?.movingDistanceMeters ?? 0) / 10000, 0.55)) : .clear)
                                    .frame(width: 6, height: 6)
                            }.frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityLabel(date.formatted(.dateTime.month().day().weekday()))
                        .foregroundStyle(dates.contains(date) ? Color.primary : Color.secondary)
                        .accessibilityValue(dates.contains(date) ? "有记录" : "没有记录")
                    }
                }
            }
            if let emptyDate {
                Text("\(emptyDate.formatted(.dateTime.month().day()))没有记录")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }.buttonStyle(.borderless)
    }

    private func moveWeek(_ count: Int) {
        emptyDate = nil
        if let next = calendar.date(byAdding: .weekOfYear, value: count, to: week) { week = next }
    }
}

private struct HistoryPhotoRequest: Hashable {
    let review: UUID
    let date: Date
    let calendar: Calendar
    let enabled: Bool
    let version: Int
    let libraryVersion: Int
}

private struct HistoryPhotoPreview: Identifiable {
    let id: String
    let asset: PHAsset?
    let thumbnail: Data?

    @ViewBuilder var image: some View {
        if let thumbnail, let image = UIImage(data: thumbnail) {
            Image(uiImage: image).resizable().scaledToFill()
        } else if let asset { LibraryImage(asset: asset, fullSize: false) }
        else { Image(systemName: "photo") }
    }
}

private struct HistoryPhotoSummary {
    let count: Int
    let previews: [HistoryPhotoPreview]
    let note: String?
    let recording: String?
}

@MainActor private final class HistoryPhotoCache {
    private var recent: [(request: HistoryPhotoRequest, summary: HistoryPhotoSummary)] = []

    func read(_ request: HistoryPhotoRequest, day: RouteReviewDay, in container: ModelContainer) async throws -> HistoryPhotoSummary {
        if let entry = recent.first(where: { $0.request == request }) { return entry.summary }
        let keys = day.photoKeys.sorted { $0.value < $1.value }
        let memories = try DayMemories.load(keys: keys.map(\.value), in: container)
        let assigned = Set(memories.photos.values.flatMap { $0.compactMap(\.assetID) })
        var library = DayLibraryContext()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if (request.enabled || !assigned.isEmpty), status == .authorized || status == .limited,
           let interval = request.calendar.dateInterval(of: .day, for: day.date) {
            let photos = request.enabled ? await DayPhotoAssets.fetchAssets(in: interval) : []
            library.assets = try await DayPhotoAssets.match(photos, day: day, detail: nil, assignedIDs: assigned)
            let ids = Array(library.assets.available.keys)
            if !ids.isEmpty {
                let reader = ModelContext(container)
                library.excluded = Set(try reader.fetch(DayMemories.decisions(for: ids)).compactMap(\.assetID))
            }
        }
        try Task.checkCancellation()
        var seen: Set<String> = []
        var previews: [HistoryPhotoPreview] = []
        for key in keys {
            let photos = GalleryPhoto.visible(attachments: memories.photos[key.value] ?? [], key: key, libraryContext: library,
                                              on: day, calendar: request.calendar)
            for photo in photos {
                if seen.insert(photo.id).inserted && previews.count < 3 {
                    previews.append(.init(id: photo.id, asset: photo.asset, thumbnail: photo.saved?.thumbnail ?? photo.saved?.image))
                }
            }
        }
        let entryKeys = day.entries.flatMap(\.memoryKeys)
        let note = entryKeys.lazy.compactMap { memories.notes[$0.value]?.text }.first { !$0.isEmpty }
        var seenRecordings = Set<RouteMemoryKey>()
        let recordings = entryKeys.compactMap { key -> RouteMemory? in
            guard seenRecordings.insert(key).inserted else { return nil }
            let dates = day.photoContext.dates[key] ?? [day.date]
            guard RouteReviewDay.journalDay(for: nil, on: dates, calendar: request.calendar) == day.date,
                  let memory = memories.notes[key.value], memory.voiceDuration != nil else { return nil }
            return memory
        }
        let transcript = recordings.lazy.compactMap(\.voiceTranscript).first { !$0.isEmpty }
        let recording = transcript ?? (recordings.isEmpty ? nil : "\(recordings.count) 段停留原声")
        let result = HistoryPhotoSummary(count: seen.count, previews: previews, note: note, recording: recording)
        recent.append((request, result))
        if recent.count > 24 { recent.removeFirst() }
        return result
    }
}

private struct HistoryDayCard: View {
    let day: RouteReviewDay
    let cache: HistoryPhotoCache
    let request: HistoryPhotoRequest
    let active: Bool
    @Binding var readFailed: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.modelContext) private var context
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var loaded: (HistoryPhotoRequest, HistoryPhotoSummary)?

    var body: some View {
        let summary = loaded.flatMap { active && $0.0 == request ? $0.1 : nil }
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return layout {
            FootprintSnapshot(days: [day], reviewID: request.review)
                .frame(width: 76, height: 76).photoFrame(radius: 6)
            VStack(alignment: .leading, spacing: 5) {
                Text(day.date, format: .dateTime.month().day().weekday(.wide)).font(.headline)
                Text("\(routeDistance(day.movingDistanceMeters)) · \(day.stopCountLabel)" + (summary.map { " · \($0.count) 张照片" } ?? ""))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let sequence = day.placeSequence(limit: 3, named: { resolver.label(near: $0, names: names) }) {
                    Text(sequence.components(separatedBy: " → ").prefix(3).joined(separator: " → "))
                        .font(.subheadline).lineLimit(textSize.isAccessibilitySize ? nil : 2)
                }
                if let summary, !summary.previews.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(summary.previews) { photo in
                            photo.image.frame(width: 32, height: 32).photoFrame(radius: 5)
                        }
                    }
                }
                if let note = summary?.note { Text(note).font(.caption).lineLimit(2) }
                if let recording = summary?.recording {
                    Label(recording, systemImage: "waveform").font(.caption).lineLimit(2)
                }
            }
        }
        .task(id: active ? request : nil) {
            guard active else { return }
            do {
                let result = try await cache.read(request, day: day, in: context.container)
                if !Task.isCancelled { loaded = (request, result) }
            } catch {
                if !Task.isCancelled { readFailed = true }
            }
        }
        .onDisappear { loaded = nil }
        .modifier(ItineraryPlaceNames(day: day))
    }
}

private struct HistoryWeekCard: View {
    let reviewID: UUID
    let start: Date
    let days: [RouteReviewDay]
    let summary: RouteSummary?
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var top: [RoutePlace] = []
    @State private var newCount: Int?

    var body: some View {
        let end = calendar.date(byAdding: .weekOfYear, value: 1, to: start) ?? start
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) :
            AnyLayout(HStackLayout(spacing: 10))
        layout {
            FootprintSnapshot(days: days, reviewID: reviewID)
                .frame(width: 90, height: 72).photoFrame(radius: 6)
            VStack(alignment: .leading, spacing: 4) {
                Text(start.formatted(.dateTime.month().day()) + " 当周小结").font(.headline)
                Text(routeDistance(days.reduce(0) { $0 + $1.movingDistanceMeters }) + (newCount.map { " · \($0) 个新地点" } ?? ""))
                    .font(.subheadline.monospacedDigit())
                if !top.isEmpty {
                    Text(top.map { $0.visitName ?? resolver.label(near: $0.coordinate, names: names) ?? "停留地点" }.joined(separator: "、"))
                        .font(.caption).lineLimit(textSize.isAccessibilitySize ? nil : 2)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RouteStyle.surface, in: .rect(cornerRadius: RouteStyle.cardRadius))
        .task(id: summary?.id) {
            top = []
            newCount = nil
            guard let summary else { return }
            let upper = calendar.startOfDay(for: end.addingTimeInterval(-1))
            let calendar = calendar
            let snapshot = names.snapshot
            let result = await Task.detached(priority: .utility) {
                let data = RouteAnalytics(summary: summary, range: start...upper, calendar: calendar, now: .now, category: snapshot.category(for:))
                let new = summary.places.filter { place in
                    guard let time = place.visits.first?.startedAt else { return false }
                    return start <= time && time < min(end, .now)
                }
                return (data.topPlaces(by: .visits).prefix(3).map(\.place), new.count)
            }.value
            guard !Task.isCancelled else { return }
            (top, newCount) = result
        }
    }
}
