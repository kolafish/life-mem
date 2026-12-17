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
            } else if archiveFailed {
                ContentUnavailableView {
                    Label("暂时无法读取回顾", systemImage: "exclamationmark.circle")
                } actions: { Button("重试", action: retry) }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RouteStyle.page)
            }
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
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点、留言、语音或日期")
        .navigationDestination(for: MemorySearchResult.self) { MemorySearchDestination(result: $0) }
    }
}

private struct HistoryIndex {
    let review: RouteReview
    let days: [Date: RouteReviewDay]
    let firstVisits: Set<RouteVisit.ID>

    init(_ review: RouteReview) {
        self.review = review
        firstVisits = Set(review.places.compactMap { $0.visits.first?.id })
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
    @Environment(\.siriTimeline) private var siriTimeline
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @AppStorage("matchDayPhotos") private var matchPhotos = false
    @AppStorage("reviewVision") private var reviewVision = true
    @State private var photoChanges = PhotoLibraryChanges()
    @State private var photoCache = HistoryPhotoCache()
    @State private var photoVersion = 0
    @State private var photoReadFailed = false
    @State private var editingGap: TimelineGap?
    @State private var displayedMonth = Date.now
    @State private var emptyDate: Date?
    @State private var filter = MemorySearchFilter.all
    @State private var scope = MemoryScope()
    @State private var asking: VoiceInputMode?
    @State private var shortcut: Shortcut?

    private enum Shortcut: Hashable { case week(Date), day(Date), candidate(Date) }

    var body: some View {
        let days = index.days
        var starts: [Date: [String]] = [:]
        var continuations: Set<Date> = []
        for workout in health.visibleWorkouts {
            starts[calendar.startOfDay(for: workout.start), default: []].append(workout.title)
            continuations.formUnion(workout.timing.days(in: calendar).dropFirst())
        }
        let workoutDates = Set(starts.keys).union(continuations)
        let workoutLabels = Dictionary(uniqueKeysWithValues: workoutDates.map { date in
            let started = starts[date].map { titles in
                let unique = Array(Set(titles)).sorted()
                let names = unique.prefix(2).joined(separator: "、") + (unique.count > 2 ? "等" : "")
                return titles.count == 1 ? names : "\(names) · \(titles.count) 次训练"
            }
            return (date, [started, continuations.contains(date) ? "跨日训练" : nil].compactMap { $0 }.joined(separator: " · "))
        })
        let noteDates = Set((siriTimeline?.days ?? [:]).keys)
        let routeAndWorkoutDates = Set(days.keys).union(workoutDates)
        let gaps = Set(days.values.filter(\.needsGapAccount).map(\.date)).subtracting(workoutDates)
        let recordedDates = routeAndWorkoutDates.subtracting(gaps)
        let dates = routeAndWorkoutDates.union(noteDates).sorted(by: >)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let onThisDayDates = dates.filter { date in
            (recordedDates.contains(date) || noteDates.contains(date)) && !calendar.isDateInToday(date)
                && calendar.component(.month, from: date) == calendar.component(.month, from: .now)
                && calendar.component(.day, from: date) == calendar.component(.day, from: .now)
        }

        return ScrollViewReader { proxy in
            List {
                Group {
                    if searching {
                        Picker("记忆筛选", selection: $filter) {
                            ForEach(MemorySearchFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                        MemoryScopeBar(review: review, scope: $scope)
                        Button("问问记忆", systemImage: "text.bubble") { asking = .keyboard }
                            .accessibilityIdentifier("memory-ask-search")
                        let selected = scope.selected(in: review)
                        if !scope.places.isEmpty {
                            MemoryVisitSummary(reviewID: review.id, places: selected, window: scope.window, days: days)
                        }
                        if !term.isEmpty && scope.isEmpty {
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
                        let matchingDates = term.isEmpty ? onThisDayDates : dates.filter { date in
                            let style = Date.FormatStyle.dateTime.year().month().day().weekday(.wide)
                            return date.formatted(style.locale(locale)).localizedStandardContains(term)
                                || date.formatted(style.locale(Locale(identifier: "zh_CN"))).localizedStandardContains(term)
                                || String(format: "%04d-%02d-%02d", calendar.component(.year, from: date), calendar.component(.month, from: date), calendar.component(.day, from: date)).contains(term)
                        }
                        if scope.isEmpty && !matchingDates.isEmpty {
                            Section(term.isEmpty ? "那年今日" : "日期") {
                                ForEach(matchingDates, id: \.self) { date in
                                    searchDayRow(date, day: days[date], workouts: workoutLabels[date])
                                }
                            }
                        }
                        let recent = term.isEmpty && filter == .all && scope.isEmpty
                        Section(recent ? "最近的留言与照片" : "记忆") {
                            MemoryResults(days: review.days, daysByDate: days, reviewID: review.id, term: term,
                                          filter: filter, recent: recent, scope: scope,
                                          visitIDs: Set(selected.flatMap { $0.visits.map(\.id) }))
                        }
                    } else {
                        if dates.isEmpty {
                            ContentUnavailableView(
                                "还没有记录",
                                systemImage: "calendar",
                                description: Text("记录路线后，走过的轨迹和记忆都会沉淀在这里。")
                            )
                            .listRowBackground(Color.clear)
                        } else {
                            MonthHeatmapCard(
                                month: $displayedMonth,
                                emptyDate: $emptyDate,
                                days: days,
                                recordedDates: recordedDates,
                                noteDates: noteDates
                            ) { target in
                                if !recordedDates.contains(target) { shortcut = .day(target) }
                                else { proxy.scrollTo(target, anchor: .top) }
                            }
                            // iOS 17 can repeatedly resize this row as the grid accepts the list's proposed height.
                            .fixedSize(horizontal: false, vertical: true)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 6, leading: RouteStyle.pageMargin, bottom: 8, trailing: RouteStyle.pageMargin))

                            if let pastDate = onThisDayDates.first {
                                OnThisDayCard(date: pastDate, day: days[pastDate], workouts: workoutLabels[pastDate],
                                              note: notePreview(pastDate)) {
                                    shortcut = .day(pastDate)
                                }
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 2, leading: RouteStyle.pageMargin, bottom: 10, trailing: RouteStyle.pageMargin))
                            }

                            let weeks = Dictionary(grouping: dates) { calendar.dateInterval(of: .weekOfYear, for: $0)?.start ?? $0 }
                            ForEach(weeks.keys.sorted(by: >), id: \.self) { start in
                                let weekDates = weeks[start] ?? []
                                Button { shortcut = .week(weekDates.first ?? start) } label: {
                                    HistoryWeekHeader(start: start, days: weekDates.compactMap { days[$0] }, summary: summary)
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 14, leading: RouteStyle.pageMargin, bottom: 6, trailing: RouteStyle.pageMargin))
                                .accessibilityIdentifier("history-week-report")

                                ForEach(weekDates, id: \.self) { date in
                                    dayFeedRow(date, day: days[date], workouts: workoutLabels[date])
                                        .listRowBackground(Color.clear)
                                        .listRowInsets(EdgeInsets(top: 6, leading: RouteStyle.pageMargin, bottom: 6, trailing: RouteStyle.pageMargin))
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
        .sheet(item: $editingGap) { gap in
            NavigationStack { GapAccountEditor(gap: gap) }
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
        .toolbar {
            if !searching {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("问问记忆") { asking = .keyboard }
                        .accessibilityIdentifier("memory-ask")
                    Button("语音提问", systemImage: "mic.fill") { asking = .speech }
                        .accessibilityIdentifier("memory-ask-voice")
                }
            }
        }
        .sheet(item: $asking) { MemoryQuestionView(scope: scope, input: $0) }
        .navigationDestination(item: $shortcut) { destination in
            switch destination {
            case .day(let date):
                if let day = days[date] {
                    RouteDayReviewView(day: day)
                } else if workoutDates.contains(date) && !noteDates.contains(date) {
                    WorkoutOnlyDay(date: date)
                } else {
                    RouteDayReviewView(day: RouteReviewDay(date: date, entries: []))
                }
            case .candidate(let date):
                if let day = days[date] {
                    RouteDayReviewView(day: day, focus: day.candidateEntries.first?.id)
                } else {
                    WorkoutOnlyDay(date: date)
                }
            case .week(let anchor): AnalyticsView(summary: summary, review: review, anchor: anchor)
            }
        }
    }

    private func notePreview(_ date: Date) -> String? {
        guard let first = siriTimeline?.days[date]?.first else { return nil }
        return first.text.isEmpty ? first.source.title : first.text
    }

    @ViewBuilder
    private func dayFeedRow(_ date: Date, day: RouteReviewDay?, workouts: String?) -> some View {
        if let day {
            VStack(alignment: .leading, spacing: 6) {
                Button { shortcut = .day(date) } label: {
                    if day.hasOnlyGaps {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(date.formatted(.dateTime.month().day().weekday(.abbreviated)))
                                .font(.headline)
                            if let workouts { Label(workouts, systemImage: "figure.run") }
                            Label(day.needsGapAccount ? (workouts == nil && notePreview(date) == nil ? "仅有空档" : "手机轨迹空档") : "手动补记", systemImage: "clock.badge.questionmark")
                                .foregroundStyle(.secondary)
                            if let note = notePreview(date) { Label(note, systemImage: "text.bubble").lineLimit(2) }
                        }
                        .padding(.trailing, 54)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .surfaceCard(padding: 16)
                    } else {
                        HistoryStoryCard(
                            day: day, firstVisits: index.firstVisits,
                            workouts: workouts,
                            siriNote: notePreview(date),
                            cache: photoCache,
                            request: .init(
                                review: review.id,
                                date: date,
                                calendar: calendar,
                                enabled: matchPhotos,
                                analyze: reviewVision,
                                version: photoVersion,
                                libraryVersion: photoChanges.revision
                            ),
                            active: scenePhase == .active,
                            readFailed: $photoReadFailed
                        )
                    }
                }
                .buttonStyle(TactilePressButtonStyle())
                .accessibilityIdentifier("review-day")
                .modifier(JournalPreviewMenu(day: day) { openJournal(day, date) })
                .overlay(alignment: .topTrailing) {
                    FloatingButton(title: "日记", symbol: "book.closed") {
                        openJournal(day, date)
                    }
                    .accessibilityValue(date.formatted(.dateTime.year().month().day()))
                    .accessibilityIdentifier("open-journal")
                    .padding(10)
                }

                if day.needsGapAccount, day.gaps.count == 1, let gap = day.gaps.first {
                    Button { editingGap = gap } label: {
                        Label("补记地点与经过", systemImage: "square.and.pencil").frame(minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("history-gap-edit")
                }
                if !day.candidateEntries.isEmpty {
                    PillButton(title: "查看待确认", symbol: "mappin.and.ellipse", style: .tinted) {
                        shortcut = .candidate(date)
                    }
                }
            }
        } else if workouts == nil, let note = notePreview(date) {
            Button { shortcut = .day(date) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(date.formatted(.dateTime.month().day().weekday(.abbreviated)))
                        .font(.headline)
                    Label(note, systemImage: "text.bubble").lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .surfaceCard(padding: 16)
            }
            .buttonStyle(TactilePressButtonStyle())
            .accessibilityIdentifier("review-day")
        } else {
            HStack(spacing: 12) {
                Button { shortcut = .day(date) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "figure.run")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(DesignSystem.Colors.exercise)
                            .frame(width: 40, height: 40)
                            .background(DesignSystem.Colors.exercise.opacity(0.14), in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            let note = notePreview(date)
                            Text(date.formatted(.dateTime.month().day().weekday(.abbreviated)) + (note == nil ? " · 仅训练" : ""))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.ink)
                            Text(workouts ?? "体能训练")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignSystem.Colors.inkSecondary)
                            if let note { Label(note, systemImage: "text.bubble").lineLimit(2) }
                        }
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("review-day")

                Button { openJournal(nil, date) } label: {
                    Image(systemName: "book.closed")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.brand)
                        .frame(width: 44, height: 44)
                        .background(DesignSystem.Colors.brandSoft, in: Circle())
                }
                .buttonStyle(TactilePressButtonStyle())
                .accessibilityLabel("日记")
                .accessibilityValue(date.formatted(.dateTime.year().month().day()))
                .accessibilityIdentifier("open-journal")
            }
            .surfaceCard(padding: 12)
        }
    }

    private func searchDayRow(_ date: Date, day: RouteReviewDay?, workouts: String?) -> some View {
        Button { shortcut = .day(date) } label: {
            if let day {
                VStack(alignment: .leading, spacing: 3) {
                    Text(day.date, format: .dateTime.year().month().day().weekday(.abbreviated))
                        .font(.subheadline.weight(.semibold))
                    Text((day.stationarySummary ?? "\(routeDistance(day.movingDistanceMeters)) · \(day.stopCountLabel)") + (workouts.map { " · \($0)" } ?? ""))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                let noteTitle = siriTimeline?.days[date]?.first?.source.title
                Label(date.formatted(.dateTime.month().day().weekday(.wide)) + " · " + (noteTitle ?? workouts ?? "体能训练"),
                      systemImage: noteTitle != nil ? "text.bubble" : "figure.run")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("review-day")
    }
}

private struct MonthHeatmapCard: View {
    @Binding var month: Date
    @Binding var emptyDate: Date?
    let days: [Date: RouteReviewDay]
    let recordedDates: Set<Date>
    let noteDates: Set<Date>
    @Environment(\.siriTimeline) private var timeline
    let select: (Date) -> Void

    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorScheme) private var colorScheme

    private let weekdaySymbols = ["一", "二", "三", "四", "五", "六", "日"]

    var body: some View {
        let interval = calendar.dateInterval(of: .month, for: month) ?? DateInterval(start: month, duration: 86_400)
        let monthStart = calendar.startOfDay(for: interval.start)
        let dayCount = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 30
        let monthDates = (0..<dayCount).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: monthStart).map { calendar.startOfDay(for: $0) }
        }
        let recordedInMonth = monthDates.filter { recordedDates.contains($0) }
        let missing = monthDates.filter { !recordedDates.contains($0) && days[$0]?.needsGapAccount == true }.count
        let totalMeters = recordedInMonth.reduce(0.0) { $0 + (days[$1]?.movingDistanceMeters ?? 0) }
        let distanceParts = routeDistanceParts(totalMeters)
        let firstWeekday = (calendar.component(.weekday, from: monthStart) + 5) % 7 // Monday = 0
        let sameYear = calendar.component(.year, from: monthStart) == calendar.component(.year, from: .now)
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Text(monthStart, format: sameYear ? .dateTime.month(.wide) : .dateTime.year().month())
                    .font(DesignSystem.Typography.serif(.title3, weight: .semibold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button { moveMonth(-1) } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一月")

                Button { moveMonth(1) } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("下一月")
            }

            layout {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已记录 \(recordedInMonth.count) 天")
                        .font(.caption)
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)

                    if missing > 0 {
                        Text("仅空档 \(missing) 天").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: textSize.isAccessibilitySize ? 4 : 12)

                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(distanceParts.value)
                            .font(DesignSystem.Typography.numeric(.title, weight: .bold))
                            .foregroundStyle(DesignSystem.Colors.ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(distanceParts.unit)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    }
                }
                .frame(maxWidth: textSize.isAccessibilitySize ? .infinity : 112, alignment: .leading)

                // Measure all weeks together. Lazy row estimates can oscillate during list sizing on iOS 17.
                Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                    GridRow {
                        ForEach(weekdaySymbols, id: \.self) { symbol in
                            Text(symbol)
                                .font(.caption2)
                                .foregroundStyle(DesignSystem.Colors.inkTertiary)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    ForEach(0..<((firstWeekday + monthDates.count + 6) / 7), id: \.self) { week in
                        GridRow {
                            ForEach(0..<7, id: \.self) { weekday in
                                let index = week * 7 + weekday - firstWeekday
                                if monthDates.indices.contains(index) {
                                    calendarCell(for: monthDates[index])
                                } else {
                                    Color.clear.aspectRatio(1, contentMode: .fit)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }

            if let emptyDate {
                Text("\(emptyDate.formatted(.dateTime.month().day()))没有记录")
                    .font(.footnote)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .surfaceCard()
    }

    private func calendarCell(for date: Date) -> some View {
        let recorded = recordedDates.contains(date)
        let gap = !recorded && days[date]?.needsGapAccount == true
        let hasNote = !recorded && noteDates.contains(date)
        let noteLabel = timeline?.days[date]?.allSatisfy { $0.source == .siri } == true ? "有 Siri 留言" : "有随记"
        let available = recorded || gap || hasNote
        let meters = days[date]?.movingDistanceMeters ?? 0
        let intensity = recorded ? min(1.0, 0.22 + meters / 25_000) : 0
        // On a white card, the smoke-violet heatmap crosses equal black/white contrast at 87.5% opacity.
        let recordedInk: Color = colorScheme == .dark || intensity >= 0.875 ? .white : .black
        let isToday = calendar.isDateInToday(date)
        let isFuture = date > calendar.startOfDay(for: .now)
        let dayNumber = calendar.component(.day, from: date)

        return Button {
            emptyDate = available ? nil : date
            if available { select(date) }
        } label: {
            Text("\(dayNumber)")
                .font(.caption2.monospacedDigit().weight(recorded ? .semibold : .regular))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .foregroundStyle(
                    recorded
                        ? recordedInk
                        : (isFuture ? DesignSystem.Colors.inkTertiary : DesignSystem.Colors.inkSecondary)
                )
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .background(
                    recorded
                        ? DesignSystem.Colors.brandFill.opacity(intensity)
                        : DesignSystem.Colors.hairline.opacity(isFuture ? 0.5 : 1),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay {
                    if gap {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(DesignSystem.Colors.inkSecondary, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                    if isToday {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(DesignSystem.Colors.brand, lineWidth: 1.5)
                    }
                }
                .overlay(alignment: .bottom) {
                    if hasNote {
                        Circle().fill(DesignSystem.Colors.brand).frame(width: 4, height: 4).padding(.bottom, 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(date.formatted(.dateTime.month().day().weekday()))
        .accessibilityValue(hasNote ? (gap ? noteLabel + "，轨迹空档可补记" : noteLabel) :
                            gap ? "仅有空档，可补记" : (recorded ? "有记录" : "没有记录"))
    }

    private func moveMonth(_ offset: Int) {
        emptyDate = nil
        if let next = calendar.date(byAdding: .month, value: offset, to: month) {
            month = next
        }
    }
}

private struct OnThisDayCard: View {
    let date: Date
    let day: RouteReviewDay?
    let workouts: String?
    let note: String?
    let open: () -> Void

    @Environment(\.calendar) private var calendar
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    var body: some View {
        let year = calendar.component(.year, from: date)
        let shape = RoundedRectangle(cornerRadius: DesignSystem.Radius.card, style: .continuous)
        let summaryText: String = {
            if let day {
                if day.hasOnlyGaps, let workouts { return workouts }
                let sequence = day.storyStops(firstVisits: [], places: names.snapshot) {
                    resolver.label(near: $0, names: names)
                }
                let status = day.stationarySummary ?? routeDistance(day.movingDistanceMeters)
                return [sequence, status].compactMap { $0 }.joined(separator: " · ")
            }
            return note ?? workouts ?? "体能训练"
        }()

        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.home)
                    .frame(width: 44, height: 44)
                    .background(DesignSystem.Colors.home.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("那年今日 · \(String(year))")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(DesignSystem.Colors.home)
                    Text(summaryText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.inkTertiary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .background(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [DesignSystem.Colors.surface, DesignSystem.Colors.surfaceElevated]
                        : [DesignSystem.Colors.surfaceElevated, DesignSystem.Colors.brandSoft],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: shape
            )
            .overlay {
                if colorScheme == .dark {
                    shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.05), radius: 6, y: 3)
        }
        .buttonStyle(TactilePressButtonStyle())
    }
}

private struct HistoryWeekHeader: View {
    let start: Date
    let days: [RouteReviewDay]
    let summary: RouteSummary?

    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var newCount: Int?

    var body: some View {
        let end = calendar.date(byAdding: .weekOfYear, value: 1, to: start) ?? start
        let lastDay = calendar.date(byAdding: .day, value: -1, to: end) ?? start
        let isCurrentWeek = calendar.isDate(start, equalTo: .now, toGranularity: .weekOfYear)
        let totalMeters = days.reduce(0.0) { $0 + $1.movingDistanceMeters }
        let title = isCurrentWeek ? "本周" : "\(start.formatted(.dateTime.month().day())) – \(lastDay.formatted(.dateTime.month().day()))"
        let subtitle = (totalMeters > 0 ? routeDistance(totalMeters) : "没有移动里程") + (newCount.flatMap { $0 > 0 ? " · \($0) 个新地点" : nil } ?? "")

        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                if let summary, let memory = WeeklyMemory.make(anchor: start, days: days, places: summary.places,
                                                               health: health, calendar: calendar, names: names,
                                                               resolver: resolver, now: .now),
                   let name = memory.place.visitName ?? resolver.label(near: memory.place.coordinate, names: names) {
                    Text(memory.title(at: name))
                        .font(.subheadline).foregroundStyle(DesignSystem.Colors.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                Text("周报")
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(DesignSystem.Colors.brand)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .task(id: summary?.id) {
            newCount = nil
            guard let summary else { return }
            let result = await Task.detached(priority: .utility) {
                summary.places.filter { place in
                    guard let time = place.visits.first?.startedAt else { return false }
                    return start <= time && time < min(end, .now)
                }.count
            }.value
            guard !Task.isCancelled else { return }
            newCount = result
        }
    }
}

private struct HistoryPhotoRequest: Hashable {
    let review: UUID
    let date: Date
    let calendar: Calendar
    let enabled: Bool
    let analyze: Bool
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

    func read(_ request: HistoryPhotoRequest, day: RouteReviewDay, in container: ModelContainer,
              preview: (HistoryPhotoSummary) -> Void) async throws -> HistoryPhotoSummary {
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
        var available: [String: GalleryPhoto] = [:]
        var candidates: [ReviewPhotoCandidate] = []
        var owners: [RouteMemoryKey: String] = [:]
        for entry in day.entries {
            guard let first = entry.memoryKeys.first else { continue }
            for key in entry.memoryKeys { owners[key] = first.value }
        }
        for key in keys {
            let photos = GalleryPhoto.visible(
                attachments: memories.photos[key.value] ?? [],
                key: key,
                libraryContext: library,
                on: day,
                calendar: request.calendar
            )
            for photo in photos where seen.insert(photo.id).inserted {
                guard photo.asset != nil || photo.saved?.thumbnail != nil || photo.saved?.image != nil else { continue }
                available[photo.id] = photo
                candidates.append(photo.candidate(id: photo.id, event: owners[key] ?? key.value,
                                                  noted: memories.notes[key.value]?.text.isEmpty == false))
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
        func summary(_ selection: [String]) -> HistoryPhotoSummary {
            let previews: [HistoryPhotoPreview] = selection.compactMap { id in
                guard let photo = available[id] else { return nil }
                return HistoryPhotoPreview(id: id, asset: photo.asset, thumbnail: photo.saved?.thumbnail ?? photo.saved?.image)
            }
            return HistoryPhotoSummary(count: seen.count, previews: previews, note: note, recording: recording)
        }
        let shortlist = ReviewPhotoCandidate.shortlist(candidates)
        var result = summary(ReviewPhotoCandidate.select(shortlist))
        if request.analyze, shortlist.count > 1 {
            preview(result)
            try await Task.sleep(for: .milliseconds(350))
            let inputs = shortlist.compactMap { item in
                available[item.id].map { ReviewPhotoAnalysis.Input(item, photo: $0) }
            }
            let selected = try await ReviewPhotoAnalysis.shared.select(inputs)
            try Task.checkCancellation()
            result = summary(selected)
        }
        recent.append((request, result))
        if recent.count > 24 { recent.removeFirst() }
        return result
    }
}

private struct HistoryStoryCard: View {
    let day: RouteReviewDay
    let firstVisits: Set<RouteVisit.ID>
    let workouts: String?
    let siriNote: String?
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
        let distance = routeDistanceParts(day.movingDistanceMeters)
        let sequence = day.storyStops(firstVisits: firstVisits, places: names.snapshot) {
            resolver.label(near: $0, names: names)
        }

        MapCard(heroHeight: textSize.isAccessibilitySize ? 140 : 168) {
            FootprintSnapshot(days: [day], reviewID: request.review, wide: true)
        } heroOverlay: {
            VStack {
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(day.date, format: .dateTime.month().day())
                            .font(DesignSystem.Typography.serif(.title2, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(day.date, format: .dateTime.weekday(.abbreviated))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !textSize.isAccessibilitySize {
                        HStack(spacing: 5) {
                            if let status = day.stationarySummary {
                                statBadge(status)
                            } else {
                                statBadge("\(distance.value) \(distance.unit)")
                                statBadge(day.stopCountLabel)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 10) {
                if textSize.isAccessibilitySize || (summary?.count ?? 0) > 0 {
                    Text(footerMetricsText(summary: summary))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }

                if let workouts {
                    Label(workouts, systemImage: "figure.run")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.exercise)
                }

                if let note = summary?.note ?? siriNote {
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(DesignSystem.Colors.brand)
                            .frame(width: 2.5)
                        Text(note)
                            .font(DesignSystem.Typography.serif(.subheadline, weight: .regular))
                            .foregroundStyle(DesignSystem.Colors.ink)
                            .lineLimit(2)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }

                if let recording = summary?.recording {
                    Label(recording, systemImage: "waveform")
                        .font(.caption)
                        .foregroundStyle(DesignSystem.Colors.brand)
                        .lineLimit(2)
                }

                if let sequence {
                    Text(sequence)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.ink)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                }

                if let summary, !summary.previews.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(summary.previews.enumerated()), id: \.element.id) { index, photo in
                            Color.clear
                                .frame(height: 70)
                                .overlay {
                                    photo.image
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                                .overlay {
                                    if index == 2 && summary.count > 3 {
                                        ZStack {
                                            Color.black.opacity(0.45)
                                            Text("+\(summary.count - 3)")
                                                .font(.subheadline.weight(.bold).monospacedDigit())
                                                .foregroundStyle(.white)
                                        }
                                        .accessibilityHidden(true)
                                    }
                                }
                                .clipped()
                                .photoFrame(radius: 10)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .task(id: active ? request : nil) {
            guard active else { return }
            do {
                let result = try await cache.read(request, day: day, in: context.container) { preview in
                    if !Task.isCancelled { loaded = (request, preview) }
                }
                if !Task.isCancelled { loaded = (request, result) }
            } catch {
                if !Task.isCancelled { readFailed = true }
            }
        }
        .onDisappear { loaded = nil }
        .modifier(ItineraryPlaceNames(day: day))
    }

    private func footerMetricsText(summary: HistoryPhotoSummary?) -> String {
        var parts: [String] = []
        if textSize.isAccessibilitySize {
            if let status = day.stationarySummary {
                parts.append(status)
            } else {
                parts.append(routeDistance(day.movingDistanceMeters))
                parts.append(day.stopCountLabel)
            }
        }
        if let summary, summary.count > 0 {
            parts.append("\(summary.count) 张照片")
        }
        return parts.joined(separator: " · ")
    }

    private func statBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.monospacedDigit().weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
