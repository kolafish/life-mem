import MapKit
import SwiftData
import SwiftUI

struct RouteHistoryView: View {
    @Environment(HealthWorkouts.self) private var health
    let review: RouteReview?
    let hasRoutes: Bool
    let recorder: RouteRecorder

    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @State private var placeSearch = ""
    @State private var mode = BrowseMode.timeline
    @State private var showsArchive = false
    @State private var showsHealth = false
    @State private var confirmsAutomaticLookup = false
    @State private var confirmsCacheRemoval = false
    @State private var cacheRemovalFailed = false

    private enum BrowseMode: String, CaseIterable {
        case timeline = "时间线"
        case places = "地点"
        case memories = "记忆"
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasRoutes {
                ReviewModePicker(selection: $mode)
            }
            if let review {
                history(review)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .navigationTitle("回顾")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("健康与运动", systemImage: "figure.run") { showsHealth = true }
                    Button("管理记录", systemImage: "tray.full") { showsArchive = true }
                    if placeResolver.isAutomaticEnabled {
                        Button("关闭自动地名", systemImage: "mappin.slash") {
                            placeResolver.setAutomaticEnabled(false)
                        }
                        if !placeResolver.isPrefetchEnabled {
                            Button("提前准备地名", systemImage: "mappin.and.ellipse") { confirmsAutomaticLookup = true }
                        }
                    } else {
                        Button("开启自动地名", systemImage: "mappin.and.ellipse") {
                            confirmsAutomaticLookup = true
                        }
                    }
                    Button("清除地名建议缓存", systemImage: "trash", role: .destructive) {
                        confirmsCacheRemoval = true
                    }
                } label: {
                    Label("回顾选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
            }
        }
        .alert(placeResolver.isAutomaticEnabled ? "提前准备地名？" : "开启自动地名？", isPresented: $confirmsAutomaticLookup) {
            Button("开启") {
                placeResolver.setAutomaticEnabled(true, includesPrefetch: placeResolver.isAutomaticEnabled)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(placeResolver.isAutomaticEnabled
                 ? "App 在前台时，会使用最近停留的坐标提前向 Apple 地图查找地名。"
                 : "查看行程时，会使用起点、终点和停留位置的坐标向 Apple 地图查找地名。可以随时在回顾选项里关闭。")
        }
        .alert("清除地名建议缓存？", isPresented: $confirmsCacheRemoval) {
            Button("清除", role: .destructive) {
                do {
                    try placeResolver.clearCache()
                } catch {
                    cacheRemovalFailed = true
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会删除缓存的地图建议及查询坐标。你保存的地名仍可使用。")
        }
        .alert("暂时无法清除缓存", isPresented: $cacheRemovalFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查设备的可用存储空间后重试。")
        }
        .sheet(isPresented: $showsHealth) {
            NavigationStack { HealthWorkoutSettings() }
        }
        .sheet(isPresented: $showsArchive) {
            NavigationStack { RouteArchiveView(recorder: recorder) }
        }
    }

    @ViewBuilder
    private func history(_ review: RouteReview) -> some View {
        if (!hasRoutes || mode == .timeline) && (!health.visibleWorkouts.isEmpty || !review.days.isEmpty) {
            timeline(review.days)
        } else if review.days.isEmpty {
            ContentUnavailableView("还没有记录", systemImage: "calendar", description: Text("开始记录后，可以在这里按天回看。"))
        } else if mode == .memories {
            MemorySearchView(days: review.days)
        } else if review.places.isEmpty {
            ContentUnavailableView("暂无停留地点", systemImage: "mappin.circle", description: Text("记录到持续停留后，可以在这里回看历次到访。"))
        } else {
            let suggestions = PlaceSuggestions.candidates(in: review.places, calendar: calendar, category: placeNames.category(for:))
            let query = placeSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = review.places.filter { place in
                if query.isEmpty { return true }
                let labels: [String?] = place.visitName.map { [$0] } ?? [
                    placeNames.name(for: place.coordinate),
                    placeResolver.label(near: place.coordinate, names: placeNames),
                    placeResolver.cached(near: place.coordinate)?.displayName
                ]
                return labels.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
            }
            List {
                if matches.isEmpty { ContentUnavailableView.search(text: query) }
                if query.isEmpty, !suggestions.isEmpty {
                    Section("常用地点建议") {
                        ForEach(suggestions) { item in
                            NavigationLink {
                                RoutePlaceReviewView(place: item.place, days: review.days, suggestedCategory: item.category)
                            } label: {
                                Label {
                                    ReviewTextRow(title: "建议设为\(item.category.title)", detail: "\(item.observedDays) 天有相符的停留")
                                } icon: {
                                    Image(systemName: item.category.symbol).foregroundStyle(.indigo)
                                }
                            }
                            .accessibilityIdentifier("place-suggestion-\(item.category.rawValue)")
                        }
                    }
                }
                Section {
                    ForEach(matches) { place in
                        let name = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames)
                        let visitCount = "\(place.visits.count) 次到访"
                        let lastVisit = "最近 \(place.mostRecentVisit.startedAt.formatted(.dateTime.year().month().day().hour().minute()))"
                        NavigationLink {
                            RoutePlaceReviewView(place: place, days: review.days)
                        } label: {
                            Label {
                                ReviewTextRow(
                                    title: name ?? visitCount,
                                    detail: name == nil ? lastVisit : "\(visitCount) · \(lastVisit)"
                                )
                            } icon: {
                                Image(systemName: "mappin.circle.fill").foregroundStyle(.indigo)
                            }
                        }
                        .modifier(ItineraryPlaceNames(additional: [StoredCoordinate(place.coordinate)], enabled: place.visitName == nil))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $placeSearch, prompt: "搜索地点名称或别名")
        }
    }

    private func timeline(_ days: [RouteReviewDay]) -> some View {
        let routeDays = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0) })
        var starts: [Date: Int] = [:]
        var continuations: Set<Date> = []
        for workout in health.visibleWorkouts {
            starts[calendar.startOfDay(for: workout.start), default: 0] += 1
            continuations.formUnion(workout.timing.days(in: calendar).dropFirst())
        }
        let dates = Set(routeDays.keys).union(starts.keys).union(continuations).sorted(by: >)
        let months = Dictionary(grouping: dates) { calendar.dateInterval(of: .month, for: $0)?.start ?? $0 }
        return List {
            ForEach(months.keys.sorted(by: >), id: \.self) { month in
                Section {
                    ForEach(months[month, default: []], id: \.self) { date in
                        let day = routeDays[date]
                        let detail = [day.map(daySummary), starts[date].map { "\($0) 次训练" },
                                      continuations.contains(date) ? "跨日训练" : nil].compactMap { $0 }.joined(separator: " · ")
                        NavigationLink {
                            if let day {
                                RouteDayReviewView(day: day)
                            } else {
                                WorkoutOnlyDay(date: date)
                            }
                        } label: {
                            ReviewTextRow(title: date.formatted(.dateTime.month().day().weekday(.wide)), detail: detail)
                        }
                        .modifier(ItineraryPlaceNames(day: day))
                        .accessibilityIdentifier("review-day")
                    }
                } header: {
                    Text(month, format: .dateTime.year().month(.wide))
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func daySummary(_ day: RouteReviewDay) -> String {
        day.placeSequence { placeResolver.label(near: $0, names: placeNames) } ?? day.summary
    }

    private struct ReviewModePicker: View {
        @Binding var selection: BrowseMode

        var body: some View {
            Picker("回顾方式", selection: $selection) {
                ForEach(BrowseMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
        }
    }
}

private struct RoutePlaceReviewView: View {
    let place: RoutePlace
    let days: [RouteReviewDay]
    var suggestedCategory: PlaceCategory? = nil

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @State private var namingTarget: PlaceNamingTarget?
    @State private var expandedMap = false

    var body: some View {
        let canLookUp = place.visitName == nil && suggestedCategory == nil && namingTarget == nil
        let name = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames)
        let daysByDate = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0) })
        List {
            Section {
                placeMap(name, interactive: false)
                    .frame(height: 220)
                    .onTapGesture { expandedMap = true }
                    .accessibilityRepresentation {
                        Button { expandedMap = true } label: {
                            Text("打开停留地点全屏地图").frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .accessibilityIdentifier("place-map-preview")
                    }
                    .listRowInsets(EdgeInsets())
                if let suggestedCategory, placeNames.category(for: place.coordinate) == nil {
                    Button("设为\(suggestedCategory.title)") {
                        namingTarget = PlaceNamingTarget(
                            title: "确认地点分类", coordinate: place.coordinate, suggestedCategory: suggestedCategory
                        )
                    }
                    .frame(minHeight: 44, alignment: .leading)
                }
                Button(placeNames.name(for: place.coordinate) == nil ? "给地点命名" : "编辑地名") {
                    namingTarget = PlaceNamingTarget(title: "停留地点", coordinate: place.coordinate)
                }
                .frame(minHeight: 44, alignment: .leading)
            }
            Section("到访记录") {
                ForEach(place.visits.reversed()) { visit in
                    if let day = daysByDate[visit.date] {
                        NavigationLink {
                            RouteDayReviewView(day: day, focus: visit.id, allowsAutomaticLookup: suggestedCategory == nil)
                        } label: {
                            ReviewTextRow(
                                title: visit.startedAt.formatted(.dateTime.year().month().day().weekday(.abbreviated)),
                                detail: visit.startedAt.formatted(.dateTime.hour().minute())
                            )
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(name ?? "停留地点")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ItineraryPlaceNames(additional: [StoredCoordinate(place.coordinate)], enabled: canLookUp))
        .fullScreenCover(isPresented: $expandedMap) {
            NavigationStack {
                placeMap(name, interactive: true)
                    .navigationTitle(name ?? "停留地点")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("返回地点") { expandedMap = false }
                        }
                    }
            }
        }
        .sheet(item: $namingTarget) { target in
            PlaceNamingView(
                target: target,
                initialName: placeNames.name(for: target.coordinate) ?? target.suggestedCategory?.defaultName ?? placeResolver.cached(near: target.coordinate)?.displayName,
                category: placeNames.category(for: target.coordinate) ?? target.suggestedCategory
            )
        }
    }

    private func placeMap(_ name: String?, interactive: Bool) -> some View {
        let coordinate = RouteMapProjection.standard.coordinate(for: place.coordinate)
        return Map(initialPosition: .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 500, longitudinalMeters: 500)),
                   interactionModes: interactive ? [.pan, .zoom] : []) {
            Marker(name ?? "停留地点", coordinate: coordinate).tint(.indigo)
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
    }
}

private struct VisitRecallKey: EnvironmentKey {
    static let defaultValue = VisitRecallIndex()
}

extension EnvironmentValues {
    var visitRecall: VisitRecallIndex {
        get { self[VisitRecallKey.self] }
        set { self[VisitRecallKey.self] = newValue }
    }
}

struct RecordedVisitDestination: View {
    let visit: RouteVisit
    private struct Revision: Equatable {
        let routes: RouteReviewRevision
        let visits: [RouteReviewCache.VisitVersion]
    }
    @Environment(\.calendar) private var calendar
    @Query(filter: #Predicate<RecordedRoute> { $0.pointCount > 0 }, sort: \RecordedRoute.startedAt, order: .reverse)
    private var routes: [RecordedRoute]
    @Query(sort: \RecordedVisit.receivedAt) private var systemVisits: [RecordedVisit]
    @State private var cache = RouteReviewCache()
    @State private var day: RouteReviewDay?
    @State private var loaded = false

    var body: some View {
        let date = calendar.startOfDay(for: visit.startedAt)
        Group {
            if let day, let entry = day.entries.first(where: { $0.stay?.visitID == visit.id }) {
                RouteDayReviewView(day: day, focus: entry.id).environment(\.currentRouteReview, nil)
                    .accessibilityIdentifier("memory-source-\(Int(date.timeIntervalSince1970))")
            } else if loaded {
                ContentUnavailableView("这次到访已更新", systemImage: "calendar")
            } else { ProgressView() }
        }
        .task(id: Revision(routes: RouteReviewRevision(calendar: calendar, routes: routes), visits: systemVisits.map(RouteReviewCache.VisitVersion.init))) {
            day = cache.archive(routes: routes, visits: systemVisits, calendar: calendar).days.first { $0.date == date }
            loaded = true
        }
    }
}

struct VisitMemoryLink: View {
    let stay: StayEvent
    @Environment(\.visitRecall) private var recall
    @Environment(\.calendar) private var calendar

    var body: some View {
        if stay.isCandidate != true, let memory = recall[stay.visitID] {
            NavigationLink {
                RecordedVisitDestination(visit: memory.previous ?? memory.visit)
            } label: {
                if let previous = memory.previous {
                    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: previous.startedAt),
                                                       to: calendar.startOfDay(for: memory.visit.startedAt)).day ?? 0
                    let when = previous.startedAt.formatted(.dateTime.month().day().hour().minute())
                    Text(days > 0 ? "上次记录在 \(days) 天前 · \(when)" : "同日上次到访 · \(when)")
                } else { Text("首次记录到这里") }
            }
            .font(.footnote)
            .accessibilityIdentifier("visit-memory")
        }
    }
}

private struct CurrentReviewKey: EnvironmentKey {
    static let defaultValue: RouteReview? = nil
}

extension EnvironmentValues {
    var currentRouteReview: RouteReview? {
        get { self[CurrentReviewKey.self] }
        set { self[CurrentReviewKey.self] = newValue }
    }
}

struct RouteDayReviewView: View {
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.calendar) private var calendar
    @Environment(\.currentRouteReview) private var currentReview
    @Environment(\.todayPlaceStays) private var todayStays
    private let fullPhotoDay: RouteReviewDay?
    private let initialDay: RouteReviewDay
    private var day: RouteReviewDay {
        currentReview?.days.first { $0.date == initialDay.date } ?? initialDay
    }

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var photoLibrary = DayPhotoLibrary()
    @AppStorage("matchDayPhotos") private var matchDayPhotos = false
    @State private var photoRequest: PhotoMapRequest?
    @State private var expandedMap = false
    @State private var selection: Selection
    @State private var namingTarget: PlaceNamingTarget?
    private let initialFocus: RouteReviewEntry.ID?
    private let allowsAutomaticLookup: Bool

    private struct Selection {
        var id: RouteReviewEntry.ID?
        var groupCoordinate: CLLocationCoordinate2D?
        private(set) var request = UUID()

        mutating func focus(_ id: RouteReviewEntry.ID?, group: CLLocationCoordinate2D? = nil) {
            self.id = id
            groupCoordinate = group
            request = UUID()
        }
    }

    init(day: RouteReviewDay, focus: RouteReviewEntry.ID? = nil, allowsAutomaticLookup: Bool = true, fullPhotoDay: RouteReviewDay? = nil) {
        self.fullPhotoDay = fullPhotoDay
        self.initialDay = day
        initialFocus = focus
        self.allowsAutomaticLookup = allowsAutomaticLookup
        _selection = State(initialValue: Selection(id: focus))
    }

    var body: some View {
        let selected = day.entries.first { $0.id == selection.id }
        let photoActions = DayPhotoActions(destinations: day.photoDestinations(at:), name: { entry in
            day.title(for: entry) { placeResolver.label(near: $0, names: placeNames) }
        }, showMap: { request in
            selection.focus(request.entryID)
            photoRequest = request
            expandedMap = true
        })
        let rowInsets = EdgeInsets(top: 0, leading: RouteStyle.pageMargin, bottom: 0, trailing: RouteStyle.pageMargin)
        ScrollViewReader { proxy in
            List {
                VStack(alignment: .leading, spacing: 8) {
                    DailySummaryCard(day: day)
                    ForEach(EarlierRouteLayout.allCases, id: \.self) { layout in
                        if let content = day.retainedContent(for: layout) {
                            NavigationLink(layout == .original ? "旧版行程的留言与照片" : "分站前整趟行程的留言与照片") {
                                RouteDayReviewView(day: content.day, fullPhotoDay: content.fullDay)
                                    .environment(\.currentRouteReview, nil)
                            }
                        }
                    }
                    DayPhotoControls(enabled: $matchDayPhotos, library: photoLibrary)
                }
                .padding(.bottom, 8)
                .listRowInsets(rowInsets)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                Section {
                    let entries = day.entries
                    let gapRows = day.gapRows
                    let placements = currentReview.map { _ in
                        DayWorkoutPlacements(date: day.date, entries: entries, health: health, calendar: calendar,
                                             todayStays: todayStays) { placeResolver.label(near: $0, names: placeNames) }
                    }
                    let workouts = placements?.standalone ?? []
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        ForEach(workouts.filter { $0.interval.start < entry.startedAt &&
                            (index == 0 || $0.interval.start >= entries[index - 1].startedAt) }) { item in
                            WorkoutTimelineCard(item: item, routeDay: day)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(gapRows[index] ?? []) { gap in TimelineGapRow(gap: gap) }
                            TimelineSegmentRow(entry: entry, selected: selection.id == entry.id) {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                    selection.focus(entry.id)
                                }
                            } nameTarget: { target in
                                namingTarget = target
                            }
                            .padding(.bottom, 10)
                            .padding(.leading, 20)
                            .background(alignment: .leading) {
                                TimelineRail(stay: entry.kind == .visit, selected: selection.id == entry.id,
                                             connectsAbove: index > 0 && !entry.followsGap,
                                             connectsBelow: index + 1 < entries.count && !entries[index + 1].followsGap)
                            }
                            ForEach(placements?.attached[entry.id] ?? []) { item in
                                WorkoutTimelineCard(item: item, routeDay: day)
                                    .padding(.leading, 20)
                            }
                        }
                        .id(entry.id)
                        .listRowInsets(rowInsets)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                    ForEach(gapRows[entries.count] ?? []) { gap in
                        TimelineGapRow(gap: gap).listRowInsets(rowInsets).listRowSeparator(.hidden)
                    }
                    ForEach(workouts.filter { item in entries.last.map { item.interval.start >= $0.startedAt } ?? true }) { item in
                        WorkoutTimelineCard(item: item, routeDay: day)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("时间线").font(.headline).accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 8)
                            if selected != nil {
                                Button("显示全天") { selection.focus(nil) }
                                    .font(.subheadline)
                                    .frame(minHeight: 44)
                            }
                        }
                        .frame(minHeight: 44)
                        RouteMapContainer(entries: day.entries, selected: selected, focusRequest: selection.request,
                                          openMap: { group in
                            if let group { selection.focus(nil, group: group) }
                            expandedMap = true
                        }) { id in
                            selection.focus(id)
                            expandedMap = true
                        }
                        .frame(height: 184)
                        .clipShape(.rect(cornerRadius: RouteStyle.cardRadius))
                        .overlay(alignment: .topTrailing) {
                            Button {
                                expandedMap = true
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .padding(7)
                                    .background(.regularMaterial, in: .circle)
                                    .frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("展开地图")
                        }
                    }
                    .padding(.bottom, 8)
                    .background(RouteStyle.page)
                    .overlay(alignment: .bottom) { Divider() }
                    .listRowInsets(rowInsets)
                    .textCase(nil)
                    .foregroundStyle(.primary)
                }
                .listSectionSeparator(.hidden)
            }
            .listStyle(.plain)
            .buttonStyle(.borderless)
            .environment(\.defaultMinListRowHeight, 0)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, 16, for: .scrollContent)
            .modifier(DayPhotoPicker())
            .modifier(EntryNotePresentation())
            .fullScreenCover(isPresented: $expandedMap, onDismiss: {
                if let id = selection.id {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .bottom) }
                }
                if selection.groupCoordinate != nil { selection.focus(nil) }
                photoRequest = nil
            }) {
                NavigationStack {
                    GeometryReader { area in
                        RouteMapContainer(entries: day.entries, selected: selected, focusRequest: selection.request,
                                          photo: photoRequest?.coordinate, groupCoordinate: selection.groupCoordinate) { id in
                            photoRequest = nil
                            selection.focus(id)
                        }
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if let selected {
                                ViewThatFits(in: .vertical) {
                                    mapCard(selected).fixedSize(horizontal: false, vertical: true)
                                    ScrollView { mapCard(selected) }
                                }
                                .frame(maxHeight: area.size.height * 0.42, alignment: .bottom)
                                .padding(.horizontal, RouteStyle.pageMargin)
                                .padding(.bottom, 8)
                            }
                        }
                    }
                    .navigationTitle("当天地图")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("返回时间线") { expandedMap = false }
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Button("显示全天") { photoRequest = nil; selection.focus(nil) }
                        }
                    }
                }
                .modifier(DayPhotoPicker())
                .modifier(EntryNotePresentation())
            }
            .task {
                if let initialFocus { proxy.scrollTo(initialFocus, anchor: .bottom) }
            }
        }
        .task(id: day.date) {
            if currentReview != nil { await health.refresh() }
        }
        .environment(\.dayPhotoActions, photoActions)
        .modifier(DayPhotoSource(day: day, fullPhotoDay: fullPhotoDay, library: photoLibrary, enabled: matchDayPhotos))
        .accessibilityIdentifier("review-date-\(Int(day.date.timeIntervalSince1970))")
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            if currentReview != nil {
                ToolbarItem(placement: .topBarTrailing) { JournalLink(day: day) }
            }
        }
        .navigationTitle(day.date.formatted(.dateTime.month().day().weekday(.abbreviated)))
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ItineraryPlaceNames(day: day, enabled: allowsAutomaticLookup && namingTarget == nil))
        .sheet(item: $namingTarget) { target in
            PlaceNamingView(
                target: target,
                initialName: placeResolver.label(near: target.coordinate, names: placeNames),
                category: placeNames.category(for: target.coordinate)
            )
        }
    }

    private func mapCard(_ entry: RouteReviewEntry) -> some View {
        TimelineSegmentRow(entry: entry, selected: false, showMemoryActions: true) {
            photoRequest = nil
            selection.focus(entry.id)
        } nameTarget: { _ in }
        .background(.regularMaterial, in: .rect(cornerRadius: RouteStyle.cardRadius))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }

}

private struct TimelineRail: View {
    let stay: Bool
    let selected: Bool
    let connectsAbove: Bool
    let connectsBelow: Bool

    var body: some View {
        GeometryReader { area in
            let center = CGPoint(x: 6, y: 32)
            Path { path in
                path.move(to: CGPoint(x: center.x, y: connectsAbove ? 0 : center.y))
                path.addLine(to: CGPoint(x: center.x, y: connectsBelow ? area.size.height : center.y))
            }
            .stroke(Color.secondary.opacity(0.4), lineWidth: 1)
            Circle()
                .fill(stay || selected ? Color.indigo : RouteStyle.page)
                .strokeBorder(selected ? Color.indigo : Color.secondary, lineWidth: 1.5)
                .frame(width: 10, height: 10)
                .position(center)
        }
        .frame(width: 12)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct RouteDetailView: View {
    let route: RecordedRoute

    @Environment(\.calendar) private var calendar
    @Query(sort: \RecordedRoute.startedAt, order: .reverse) private var routes: [RecordedRoute]
    @Query(sort: \RecordedVisit.receivedAt) private var systemVisits: [RecordedVisit]
    @State private var cache = RouteReviewCache()
    @State private var archiveCache = RouteReviewCache()
    @AppStorage("matchDayPhotos") private var matchDayPhotos = false
    @State private var selectedDate: Date?

    var body: some View {
        let times = route.points.map(\.timestamp)
        let window = times.min().flatMap { start in times.max().map { DateInterval(start: start, end: $0) } }
        let visits = systemVisits.filter { visit in
            guard route.isAutomatic == true, let window, let arrival = visit.arrivalDate, let departure = visit.departureDate else { return false }
            return (visit.recordingSessionStart == nil || route.automaticSessionStart == nil || visit.recordingSessionStart == route.automaticSessionStart) &&
                arrival <= window.end && window.start <= departure
        }
        let days = cache.archive(routes: [route], visits: visits, calendar: calendar, within: window).days
        if let day = days.first(where: { $0.date == selectedDate }) ?? days.first {
            let fullDay = matchDayPhotos ? archiveCache.archive(routes: routes, visits: systemVisits, calendar: calendar).days.first { $0.date == day.date } : nil
            RouteDayReviewView(day: day, fullPhotoDay: fullDay)
                .environment(\.currentRouteReview, nil)
                .id(day.id)
                .toolbar {
                    if days.count > 1 {
                        ToolbarItem(placement: .topBarTrailing) {
                            DayPickerHeader(
                                days: days,
                                selection: Binding(get: { day.date }, set: { selectedDate = $0 })
                            )
                        }
                    }
                }
        } else {
            ContentUnavailableView("这条路线没有定位记录", systemImage: "map")
                .navigationTitle("路线回看")
        }
    }
}

private struct RouteArchiveView: View {
    let recorder: RouteRecorder

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \RecordedRoute.startedAt, order: .reverse)
    private var routes: [RecordedRoute]
    @State private var routeToDelete: RecordedRoute?
    @State private var deleteFailed = false

    var body: some View {
        Group {
            if routes.isEmpty {
                ContentUnavailableView("没有可管理的记录", systemImage: "tray")
            } else {
                List(routes) { route in
                    NavigationLink {
                        RouteDetailView(route: route)
                    } label: {
                        ReviewTextRow(
                            title: route.startedAt.formatted(date: .abbreviated, time: .shortened),
                            detail: route.isFinished ? route.formattedDistance : "未结束 · \(route.pointCount == 0 ? "还没有定位点" : route.formattedDistance)"
                        )
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        if recorder.canDelete(route) {
                            Button(role: .destructive) { routeToDelete = route } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("管理记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") { dismiss() }
            }
        }
        .confirmationDialog("删除这条路线？", isPresented: Binding(
            get: { routeToDelete != nil },
            set: { if !$0 { routeToDelete = nil } }
        ), titleVisibility: .visible, presenting: routeToDelete) { route in
            Button("删除路线", role: .destructive) { Task { await delete(route) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这条路线及其所有日期的定位点将从手机中删除。")
        }
        .alert("暂时无法删除路线", isPresented: $deleteFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查设备的可用存储空间后重试。")
        }
    }

    private func delete(_ route: RecordedRoute) async {
        do {
            try await recorder.delete(route)
        } catch {
            deleteFailed = true
        }
    }
}

private extension RouteReviewDay {
    var summary: String {
        let counts = Dictionary(grouping: entries.filter { $0.stay?.isCandidate != true }, by: \.kind).mapValues(\.count)
        var parts: [String] = []
        if let trips = counts[.trip] { parts.append("\(trips) 趟行程") }
        if let visits = counts[.visit] { parts.append("\(visits) 次停留") }
        if parts.isEmpty { parts.append("\(entries.count) 段记录") }
        return parts.joined(separator: " · ")
    }
}
