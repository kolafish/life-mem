import MapKit
import SwiftUI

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
    @State private var date: Date
    private var day: RouteReviewDay {
        currentReview?.days.first { $0.date == date }
            ?? (date == initialDay.date ? initialDay : RouteReviewDay(date: date, entries: []))
    }

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var photoLibrary = DayPhotoLibrary()
    @State private var playback = MemoPlayback()
    @AppStorage("matchDayPhotos") private var matchDayPhotos = false
    @State private var showsPhotoSettings = false
    @State private var showsPending = false
    @State private var photoRequest: PhotoMapRequest?
    @State private var expandedMap = false
    @State private var mapCardHeight: CGFloat?
    @State private var recallAfterMap: RouteVisit?
    @State private var recalledVisit: RouteVisit?
    private enum DetailTab: String, CaseIterable, Identifiable {
        case timeline = "时间线"
        case journal = "日记"
        case stats = "数据"

        var id: Self { self }
    }

    @State private var detailTab = DetailTab.timeline
    @State private var pendingTimelineScroll: UUID?
    @State private var selection: Selection
    @State private var namingTarget: PlaceNamingTarget?
    @State private var mapNamingTarget: PlaceNamingTarget?
    private let initialFocus: RouteReviewEntry.ID?
    private let allowsAutomaticLookup: Bool

    private struct Selection {
        var id: RouteReviewEntry.ID?
        var walkID: RouteReviewEntry.ID?
        private(set) var request = UUID()

        mutating func focus(_ id: RouteReviewEntry.ID?, walkID: RouteReviewEntry.ID? = nil) {
            self.walkID = walkID
            self.id = id
            request = UUID()
        }
    }

    init(day: RouteReviewDay, focus: RouteReviewEntry.ID? = nil, allowsAutomaticLookup: Bool = true, fullPhotoDay: RouteReviewDay? = nil) {
        self.fullPhotoDay = fullPhotoDay
        self.initialDay = day
        initialFocus = focus
        self.allowsAutomaticLookup = allowsAutomaticLookup
        _date = State(initialValue: day.date)
        _selection = State(initialValue: Selection(id: focus))
    }

    private var displayWalks: [ReviewWalk] {
        currentReview == nil ? ReviewWalk.groups(in: day) : ReviewWalk.groups(in: day, health: health, calendar: calendar)
    }

    var body: some View {
        let walks = displayWalks
        let displayed = ReviewWalk.displayedEntries(in: day, walks: walks)
        let focusedWalk = walks.first { $0.id == selection.walkID }
        let selected = displayed.first { $0.id == selection.id }
        let photoActions = DayPhotoActions(destinations: day.photoDestinations(at:), name: { entry in
            day.title(for: entry) { placeResolver.label(near: $0, names: placeNames) }
        }, showMap: { request in
            selection.focus(request.target(in: displayed))
            photoRequest = request
            playback.stop()
            expandedMap = true
        })
        ScrollViewReader { proxy in
            GeometryReader { area in
                VStack(spacing: 0) {
                    if !day.entries.isEmpty && detailTab != .journal {
                        RouteMapContainer(entries: focusedWalk?.entries ?? displayed, selected: selected,
                                          focusRequest: selection.request, overview: .dayDetail,
                                          walk: focusedWalk, walkDay: focusedWalk == nil ? nil : day,
                                          preview: true) { id in
                            selection.focus(id)
                            detailTab = .timeline
                            pendingTimelineScroll = UUID()
                        }
                        .frame(height: min(area.size.height * 0.34, 300))
                        .clipShape(RoundedRectangle(cornerRadius: RouteStyle.cardRadius, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            MapOverlayButton(title: "展开地图", symbol: "arrow.up.left.and.arrow.down.right", iconOnly: true) {
                                playback.stop()
                                expandedMap = true
                            }
                        }
                        .overlay(alignment: .topLeading) {
                            if selected != nil || focusedWalk != nil {
                                MapOverlayButton(title: "显示全天", symbol: "arrow.counterclockwise") { selection.focus(nil) }
                            }
                        }
                        .padding(.horizontal, RouteStyle.pageMargin)
                        .padding(.bottom, 6)
                    }

                    if detailTab == .journal && currentReview != nil {
                        detailTabPicker
                            .padding(.horizontal, RouteStyle.pageMargin)
                            .padding(.vertical, 8)

                        JournalPresentation(day: day, date: date, embedded: true)
                            .id(date)
                            .tint(Color(uiColor: JournalPalette.readingAccent))
                    } else if detailTab == .stats {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if currentReview != nil { dateNavigation }
                                editorialHeader
                                if !day.entries.isEmpty { DailySummaryCard(day: day).routeCard() }
                                detailTabPicker
                                dayStatsView
                            }
                            .padding(.horizontal, RouteStyle.pageMargin)
                            .padding(.vertical, 8)
                        }
                    } else {
                        List {
                            Group {
                                if currentReview != nil { dateNavigation.id("day-start") }
                                editorialHeader
                                if !day.entries.isEmpty { DailySummaryCard(day: day).routeCard() }
                                detailTabPicker
                                PendingDayPhotosButton()
                            }
                            .listRowInsets(EdgeInsets(top: 5, leading: RouteStyle.pageMargin, bottom: 5, trailing: RouteStyle.pageMargin))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)

                            DayTimelineList(date: day.date, day: day, expandedStays: .constant([:]), workoutStays: todayStays,
                                            fullDay: currentReview != nil, walks: walks,
                                            focusedWalkID: focusedWalk?.id, showWalk: { selection.focus(nil, walkID: $0) },
                                            focusedEntry: selection.id, focusRequest: selection.request) { entry, notes in
                                TimelineSegmentRow(day: day, entry: entry, selected: selection.id == entry.id, siriNotes: notes,
                                                   walk: walks.first { $0.entries.contains { $0.id == entry.id } }) {
                                    withAnimation(reduceMotion ? nil : DesignSystem.Motion.spring) { selection.focus(entry.id) }
                                } nameTarget: { namingTarget = $0 }
                            }
                            .listRowInsets(EdgeInsets(top: 0, leading: RouteStyle.pageMargin, bottom: 0, trailing: RouteStyle.pageMargin))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }
                        .id(day.date)
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .buttonStyle(.borderless)
                        .environment(\.defaultMinListRowHeight, 0)
                        .task(id: pendingTimelineScroll) {
                            guard pendingTimelineScroll != nil else { return }
                            pendingTimelineScroll = nil
                            scrollToSelection(using: proxy)
                        }
                    }
                }
            }
            .modifier(DayPhotoPicker())
            .modifier(EntryNotePresentation())
            .modifier(EntryVoicePresentation(playback: playback, playbackActive: !expandedMap))
            .fullScreenCover(isPresented: $expandedMap, onDismiss: {
                if selection.id != nil { pendingTimelineScroll = UUID() }
                playback.stop()
                playback.error = nil
                photoRequest = nil
                mapCardHeight = nil
                recalledVisit = recallAfterMap
                recallAfterMap = nil
            }) {
                NavigationStack {
                    GeometryReader { area in
                        RouteMapContainer(entries: focusedWalk?.entries ?? displayed, selected: selected,
                                          focusRequest: selection.request, overview: .dayDetail,
                                          walk: focusedWalk, walkDay: focusedWalk == nil ? nil : day,
                                          photo: photoRequest?.coordinate) { id in
                            photoRequest = nil
                            selection.focus(id)
                        }
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if let selected {
                                let maxHeight = area.size.height * 0.44
                                let cardHeight = min(mapCardHeight ?? 96, maxHeight)
                                ScrollView {
                                    mapCard(selected)
                                        .id(selected.id)
                                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                            if selection.id == selected.id { mapCardHeight = $0 }
                                        }
                                }
                                .accessibilityIdentifier("map-entry-card")
                                .frame(height: cardHeight)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: cardHeight)
                                .padding(.horizontal, RouteStyle.pageMargin)
                                .padding(.bottom, 8)
                            }
                        }
                    }
                    .navigationTitle("当天地图")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("返回时间线") { dismissMap() }
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Button("显示全天") { photoRequest = nil; selection.focus(nil) }
                        }
                    }
                }
                .modifier(DayPhotoPicker())
                .modifier(EntryNotePresentation())
                .modifier(EntryVoicePresentation(playback: playback))
                .sheet(item: $mapNamingTarget) { namingEditor($0) }
            }
            .task {
                if initialFocus != nil { scrollToSelection(using: proxy) }
            }
        }
        .task {
            if currentReview != nil { await health.refreshIfNeeded() }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("照片关联设置") { showsPhotoSettings = true }
                    Button("待选照片") { showsPending = true }
                    ForEach(EarlierRouteLayout.allCases, id: \.self) { layout in
                        if let content = day.retainedContent(for: layout) {
                            NavigationLink(layout == .original ? "早期保存的留言与照片" : "整趟行程的留言与照片") {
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
        .background(RouteStyle.page)
        .toolbar {
            if currentReview != nil && detailTab != .journal {
                ToolbarItem(placement: .topBarTrailing) { JournalLink(day: day, date: date) }
            }
        }
        .onChange(of: detailTab) {
            playback.stop()
            MemoPlayback.stopActive()
        }
        .navigationTitle(day.date.formatted(.dateTime.month().day().weekday(.abbreviated)))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: Binding(
            get: { recalledVisit != nil }, set: { if !$0 { recalledVisit = nil } }
        )) {
            if let recalledVisit { RecordedVisitDestination(visit: recalledVisit) }
        }
        .onChange(of: day.entries.map(\.id)) {
            if (selection.id != nil && selected == nil) || (selection.walkID != nil && focusedWalk == nil) {
                photoRequest = nil
                selection.focus(nil)
            }
        }
        .modifier(ItineraryPlaceNames(day: day, enabled: allowsAutomaticLookup && namingTarget == nil && mapNamingTarget == nil))
        .sheet(item: $namingTarget) { namingEditor($0) }
    }

    private var availableTabs: [DetailTab] {
        currentReview == nil ? [.timeline, .stats] : DetailTab.allCases
    }

    private var detailTabPicker: some View {
        Picker("查看方式", selection: $detailTab) {
            ForEach(availableTabs) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private var editorialHeader: some View {
        let distance = routeDistanceParts(day.movingDistanceMeters)
        let duration = routeDurationParts(day.movingDuration)
        return VStack(alignment: .leading, spacing: 6) {
            Text(day.date.formatted(.dateTime.year()) + " · " + day.date.formatted(.dateTime.weekday(.abbreviated)))
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.brand)
            Text(day.date, format: .dateTime.month().day())
                .font(DesignSystem.Typography.serif(.title, weight: .semibold))
                .foregroundStyle(DesignSystem.Colors.ink)
            if !day.entries.isEmpty {
                HStack(spacing: 16) {
                    if day.stationarySummary == nil {
                        MetricView(value: distance.value, unit: distance.unit, label: "里程", layout: .compact, alignment: .leading)
                        MetricView(value: duration.value, unit: duration.unit, label: "移动", layout: .compact, alignment: .leading)
                    }
                    MetricView(value: "\(day.stopCount)", unit: "次", label: "停留", layout: .compact, alignment: .leading)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    private var dayStatsView: some View {
        let moves = day.entries.flatMap(\.moves)
        let byMode: [(TravelMode, Double, TimeInterval)] = [TravelMode.walking, .cycling, .automotive, .unknown].compactMap { mode in
            let group = moves.filter { $0.mode == mode }
            guard !group.isEmpty else { return nil }
            return (mode, group.reduce(0) { $0 + $1.distanceMeters }, group.reduce(0) { $0 + $1.duration })
        }
        let maxMeters = max(1, byMode.map(\.1).max() ?? 1)

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text("出行方式")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                if byMode.isEmpty {
                    Text("当天没有移动分段。")
                        .font(.footnote)
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                } else {
                    ForEach(byMode, id: \.0) { mode, meters, seconds in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Label(mode.recordedTitle, systemImage: mode.symbol)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(mode.mapColor)
                                Spacer()
                                Text("\(routeDistance(meters)) · \(routeDuration(seconds))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                            }
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(DesignSystem.Colors.hairline)
                                    Capsule()
                                        .fill(mode.mapColor)
                                        .frame(width: max(8, proxy.size.width * (meters / maxMeters)))
                                }
                            }
                            .frame(height: 6)
                            .accessibilityHidden(true)
                        }
                    }
                }
            }
            .surfaceCard()

            if let first = day.entries.first?.startedAt, let last = day.entries.map(\.endedAt).max() {
                VStack(alignment: .leading, spacing: 6) {
                    Text("活动时段")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                    Text(clockRange(first, last))
                        .font(DesignSystem.Typography.numeric(.title3, weight: .bold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                    Text("共 \(day.entries.count) 条记录，其中 \(day.stopCountLabel)。")
                        .font(.caption)
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
                .surfaceCard()
            }
        }
    }

    private var dateNavigation: some View {
        ViewThatFits(in: .horizontal) {
            HStack { dateButtons }
            VStack(alignment: .leading) { dateButtons }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .accessibilityIdentifier("day-navigation")
    }

    @ViewBuilder
    private var dateButtons: some View {
        Button { changeDate(-1) } label: {
            Label("前一天", systemImage: "chevron.left")
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 44, minHeight: 44)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        Button { changeDate(1) } label: {
            Label("后一天", systemImage: "chevron.right")
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 44, minHeight: 44)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .disabled(date >= max(calendar.startOfDay(for: .now), initialDay.date))
    }

    private func changeDate(_ direction: Int) {
        guard let next = calendar.date(byAdding: .day, value: direction, to: date) else { return }
        playback.stop()
        photoLibrary.reset()
        selection.focus(nil)
        date = next
    }

    private func scrollToSelection(using proxy: ScrollViewProxy) {
        guard let id = selection.id else { return }
        let walk = displayWalks.first { $0.entries.contains { $0.id == id } }
        let target = walk?.id ?? day.timelineGroups.first { $0.count > 1 && $0.contains { $0.id == id } }?.first?.id ?? id
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(target, anchor: .top) }
    }

    private func namingEditor(_ target: PlaceNamingTarget) -> some View {
        PlaceNamingView(
            target: target,
            initialName: placeResolver.label(near: target.coordinate, names: placeNames),
            category: placeNames.category(for: target.coordinate)
        )
    }

    private func mapCard(_ entry: RouteReviewEntry) -> some View {
        TimelineSegmentRow(day: day, entry: entry, selected: true,
                           walk: displayWalks.first { $0.entries.contains { $0.id == entry.id } },
                           showMemoryActions: true, openVisitRecall: { visit in
            recallAfterMap = visit
            dismissMap()
        }) {
            photoRequest = nil
            selection.focus(entry.id)
        } nameTarget: { mapNamingTarget = $0 }
        .background(.regularMaterial, in: .rect(cornerRadius: RouteStyle.cardRadius))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }

    private func dismissMap() {
        playback.stop()
        playback.error = nil
        detailTab = .timeline
        if selection.id != nil { pendingTimelineScroll = UUID() }
        expandedMap = false
    }
}
