import MapKit
import SwiftData
import SwiftUI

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
    @State private var showsPhotoSettings = false
    @State private var showsPending = false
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
        ScrollViewReader { proxy in
            GeometryReader { area in
                VStack(spacing: 0) {
                    RouteMapContainer(entries: day.entries, selected: selected, focusRequest: selection.request,
                                      openMap: { group in
                        if let group { selection.focus(nil, group: group) }
                        expandedMap = true
                    }) { id in
                        selection.focus(id)
                        expandedMap = true
                    }
                    .frame(height: min(area.size.height * 0.4, 360))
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
                    .simultaneousGesture(DragGesture(minimumDistance: 36).onEnded { drag in
                        if drag.translation.height > 60 { expandedMap = true }
                    })
                    List {
                        DailySummaryCard(day: day)
                        PendingDayPhotosButton()
                        DayTimelineList(date: day.date, day: day, workoutStays: todayStays, includeWorkouts: currentReview != nil) { entry in
                            TimelineSegmentRow(entry: entry, selected: selection.id == entry.id) {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { selection.focus(entry.id) }
                            } nameTarget: { namingTarget = $0 }
                        }
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                    .buttonStyle(.borderless)
                    .environment(\.defaultMinListRowHeight, 0)
                }
                .overlay(alignment: .topLeading) {
                    if selected != nil {
                        Button("显示全天") { selection.focus(nil) }
                            .buttonStyle(.borderedProminent)
                            .padding(6)
                    }
                }
            }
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("照片关联设置") { showsPhotoSettings = true }
                    Button("待选照片") { showsPending = true }
                    ForEach(EarlierRouteLayout.allCases, id: \.self) { layout in
                        if let content = day.retainedContent(for: layout) {
                            NavigationLink(layout == .original ? "旧版行程的留言与照片" : "分站前整趟行程的留言与照片") {
                                RouteDayReviewView(day: content.day, fullPhotoDay: content.fullDay)
                                    .environment(\.currentRouteReview, nil)
                            }
                        }
                    }
                } label: { Label("当天选项", systemImage: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showsPending) { PendingPhotoPicker(destination: nil) }
        .sheet(isPresented: $showsPhotoSettings) {
            NavigationStack {
                Form { PhotoAssociationSettings() }
                    .navigationTitle("照片关联")
                    .toolbar { Button("完成") { showsPhotoSettings = false } }
            }
        }
        .environment(\.dayPhotoActions, photoActions)
        .modifier(DayPhotoSource(day: day, fullPhotoDay: fullPhotoDay, library: photoLibrary, enabled: matchDayPhotos))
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

struct RouteDetailView: View {
    let route: RecordedRoute

    @Environment(\.calendar) private var calendar
    @Query(sort: \RecordedRoute.startedAt, order: .reverse) private var routes: [RecordedRoute]
    @Query(sort: \RecordedVisit.receivedAt) private var systemVisits: [RecordedVisit]
    @State private var cache = RouteReviewCache()
    @AppStorage("matchDayPhotos") private var matchDayPhotos = false
    @State private var selectedDate: Date?

    var body: some View {
        let archive = cache.archive(routes: routes, visits: systemVisits, calendar: calendar)
        let days = archive.days(forShard: route)
        if let day = days.first(where: { $0.date == selectedDate }) ?? days.first {
            let fullDay = matchDayPhotos ? archive.days.first { $0.date == day.date } : nil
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

struct RouteArchiveView: View {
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
