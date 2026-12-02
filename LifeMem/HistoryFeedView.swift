import SwiftData
import SwiftUI

struct RouteHistoryView: View {
    let review: RouteReview?
    let summary: RouteSummary?
    let recorder: RouteRecorder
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
            else { ProgressView() }
        }
        .task(id: review?.id) { index = review.map(HistoryIndex.init) }
        .sheet(item: $journal) { sheet in
            NavigationStack {
                JournalPresentation(day: sheet.day, date: sheet.id)
                    .environment(\.journalArchive, .ready(sheet.review))
                    .navigationTitle("当日日记").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { journal = nil } }
            }
        }
        .navigationTitle("回顾")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点、记忆或日期")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { SettingsView(recorder: recorder) } label: { Label("设置", systemImage: "gearshape") }
            }
        }
        .navigationDestination(for: MemorySearchResult.self) { result in
            if let full = result.fullPhotoDay {
                RouteDayReviewView(day: result.day, focus: result.entry.id, fullPhotoDay: full)
                    .environment(\.currentRouteReview, nil)
            } else { RouteDayReviewView(day: result.day, focus: result.entry.id) }
        }
    }
}

private struct HistoryIndex {
    let review: RouteReview
    let days: [Date: RouteReviewDay]
    let keyDates: [String: [Date]]

    init(_ review: RouteReview) {
        self.review = review
        days = Dictionary(uniqueKeysWithValues: review.days.map { ($0.date, $0) })
        var datesByKey: [String: [Date]] = [:]
        for day in review.days {
            for key in Set(day.entries.flatMap(\.memoryKeys).map(\.value)) {
                datesByKey[key, default: []].append(day.date)
            }
        }
        keyDates = datesByKey
    }
}

private struct HistoryFeedView: View {
    let review: RouteReview
    let summary: RouteSummary?
    let query: String
    let index: HistoryIndex
    let openJournal: (RouteReviewDay?, Date) -> Void
    @Environment(\.isSearching) private var searching
    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var week = Date.now
    @State private var filter = MemorySearchFilter.all
    @State private var shortcut: Shortcut?

    private enum Shortcut: Hashable { case places, report }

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
        let datesByKey = index.keyDates
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollViewReader { proxy in
            List {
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
                        return date.formatted(.dateTime.year().month().day().weekday(.wide)).localizedStandardContains(term)
                            || String(format: "%04d-%02d-%02d", calendar.component(.year, from: date), calendar.component(.month, from: date), calendar.component(.day, from: date)).contains(term)
                    }
                    if !matchingDates.isEmpty {
                        Section(term.isEmpty ? "那年今日" : "日期") {
                            ForEach(matchingDates, id: \.self) { date in dayLink(date, day: days[date], keyDates: datesByKey, workouts: workoutLabels[date]) }
                        }
                    }
                    Section(term.isEmpty && filter == .all ? "最近的留言与照片" : "记忆") {
                        MemoryResults(days: review.days, term: term, filter: filter, recent: term.isEmpty && filter == .all)
                    }
                } else {
                    HStack {
                        Button { shortcut = .places } label: { Label("地点", systemImage: "mappin") }
                        Spacer()
                        Button { shortcut = .report } label: { Label("本周报告", systemImage: "chart.bar") }
                        Spacer()
                        journalButton(for: dates.first ?? .now, days: days)
                    }
                    .buttonStyle(.borderless)
                    .font(.subheadline.weight(.medium))
                    if dates.isEmpty {
                        ContentUnavailableView("还没有记录", systemImage: "calendar")
                    } else {
                        weekBar(days: days, dates: Set(dates)) { proxy.scrollTo($0, anchor: .top) }
                        let weeks = Dictionary(grouping: dates) { calendar.dateInterval(of: .weekOfYear, for: $0)?.start ?? $0 }
                        ForEach(weeks.keys.sorted(by: >), id: \.self) { start in
                            let dates = weeks[start] ?? []
                            NavigationLink {
                                AnalyticsView(summary: summary ?? RouteSummary(review: review), review: review, anchor: dates.first ?? start)
                            } label: {
                                HistoryWeekCard(start: start, days: dates.compactMap { days[$0] }, summary: summary)
                            }
                            .accessibilityIdentifier("history-week-report")
                            ForEach(dates, id: \.self) { date in
                                VStack(alignment: .leading, spacing: 4) {
                                    if let day = days[date] {
                                        dayLink(date, day: day, keyDates: datesByKey, workouts: workoutLabels[date]).modifier(JournalPreviewMenu(day: day) { openJournal(day, date) })
                                    } else { dayLink(date, day: nil, keyDates: datesByKey, workouts: workoutLabels[date]) }
                                    journalButton(for: date, days: days)
                                        .font(.caption).buttonStyle(.borderless)
                                }
                                .id(date)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
        .navigationDestination(item: $shortcut) { destination in
            switch destination {
            case .places: PlacesView(review: review).navigationTitle("地点")
            case .report: AnalyticsView(summary: summary ?? RouteSummary(review: review), review: review)
            }
        }
    }

    private func journalButton(for date: Date, days: [Date: RouteReviewDay]) -> some View {
        Button("日记") { openJournal(days[date], date) }.accessibilityIdentifier("open-journal")
    }

    private func dayLink(_ date: Date, day: RouteReviewDay?, keyDates: [String: [Date]], workouts: String?) -> some View {
        NavigationLink {
            if let day { RouteDayReviewView(day: day) }
            else { WorkoutOnlyDay(date: date) }
        } label: {
            if let day {
                VStack(alignment: .leading, spacing: 4) {
                    HistoryDayCard(day: day, keyDates: keyDates)
                    if let workouts { Label(workouts, systemImage: "figure.run").font(.caption) }
                }
            } else {
                Label(date.formatted(.dateTime.month().day().weekday(.wide)) + " · " + (workouts ?? "体能训练"), systemImage: "figure.run")
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("review-day")
    }

    private func weekBar(days: [Date: RouteReviewDay], dates: Set<Date>, select: @escaping (Date) -> Void) -> some View {
        let start = calendar.dateInterval(of: .weekOfYear, for: week)?.start ?? week
        return VStack {
            HStack {
                Button { moveWeek(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                    .accessibilityLabel("上一周")
                Spacer()
                DatePicker("跳到日期", selection: Binding(get: { week }, set: { chosen in
                    week = chosen
                    let date = calendar.startOfDay(for: chosen)
                    if dates.contains(date) { select(date) }
                }), displayedComponents: .date).labelsHidden()
                Spacer()
                Button { moveWeek(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                    .accessibilityLabel("下一周")
            }
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { offset in
                    if let date = calendar.date(byAdding: .day, value: offset, to: start) {
                        Button { select(date) } label: {
                            VStack(spacing: 4) {
                                Text(date, format: .dateTime.weekday(.narrow)).font(.caption)
                                Text(date, format: .dateTime.day()).monospacedDigit()
                                Circle().fill(dates.contains(date) ? RouteStyle.accent.opacity(0.45 + min((days[date]?.movingDistanceMeters ?? 0) / 10000, 0.55)) : .clear)
                                    .frame(width: 6, height: 6)
                            }.frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityLabel(date.formatted(.dateTime.month().day().weekday()))
                        .disabled(!dates.contains(date))
                    }
                }
            }
        }.buttonStyle(.borderless)
    }

    private func moveWeek(_ count: Int) {
        if let next = calendar.date(byAdding: .weekOfYear, value: count, to: week) { week = next }
    }
}

private struct HistoryDayCard: View {
    let day: RouteReviewDay
    let keyDates: [String: [Date]]
    @State private var library = DayPhotoLibrary()
    @AppStorage("matchDayPhotos") private var enabled = false

    var body: some View {
        HistoryCardContent(day: day, keyDates: keyDates)
            .modifier(DayPhotoSource(day: day, library: library, enabled: enabled))
    }
}

private struct HistoryCardContent: View {
    let day: RouteReviewDay
    let keyDates: [String: [Date]]
    @Environment(\.dayMemories) private var memories
    @Environment(\.dayLibrary) private var library
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    var body: some View {
        let keys = Set(day.entries.flatMap(\.memoryKeys))
        var seen: Set<String> = []
        let photos = keys.sorted { $0.value < $1.value }.flatMap { key in
            GalleryPhoto.visible(attachments: memories.photos[key.value] ?? [], key: key, libraryContext: library)
                .filter { RouteReviewDay.journalDay(for: $0.taken, on: (keyDates[key.value] ?? []).sorted(), calendar: calendar) == day.date }
        }.filter { seen.insert($0.id).inserted }
        let note = day.entries.flatMap(\.memoryKeys).compactMap { memories.notes[$0.value]?.text }.first { !$0.isEmpty } ?? ""
        return HStack(alignment: .top, spacing: 12) {
            FootprintSnapshot(drawing: FootprintDrawing(days: [day]))
                .frame(width: 90, height: 90).clipShape(.rect(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text(day.date, format: .dateTime.month().day().weekday(.wide)).font(.headline)
                Text("\(routeDistance(day.movingDistanceMeters)) · \(day.stays.count) 处停留 · \(photos.count) 张照片")
                    .font(.caption).foregroundStyle(.secondary)
                if let sequence = day.placeSequence(named: { resolver.label(near: $0, names: names) }) {
                    Text(sequence.components(separatedBy: " → ").prefix(3).joined(separator: " → ")).font(.subheadline).lineLimit(2)
                }
                if !photos.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(photos.prefix(3))) { photo in
                            photo.image(full: false).frame(width: 32, height: 32).photoFrame(radius: 5)
                        }
                    }
                } else if !note.isEmpty { Text(note).font(.caption).lineLimit(1) }
            }
        }
        .modifier(ItineraryPlaceNames(day: day))
    }
}

private struct HistoryWeekCard: View {
    let start: Date
    let days: [RouteReviewDay]
    let summary: RouteSummary?
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var top: [RoutePlace] = []
    @State private var newCount = 0

    var body: some View {
        let end = calendar.date(byAdding: .weekOfYear, value: 1, to: start) ?? start
        HStack {
            FootprintSnapshot(drawing: FootprintDrawing(days: days))
                .frame(width: 90, height: 72).clipShape(.rect(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(start.formatted(.dateTime.month().day()) + " 当周小结").font(.headline)
                Text(routeDistance(days.reduce(0) { $0 + $1.movingDistanceMeters }) + " · " + "\(newCount) 个新地点")
                    .font(.subheadline)
                if !top.isEmpty {
                    Text(top.map { $0.visitName ?? resolver.label(near: $0.coordinate, names: names) ?? "停留地点" }.joined(separator: "、"))
                        .font(.caption).lineLimit(2)
                }
            }
        }
        .task(id: summary?.id) {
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
