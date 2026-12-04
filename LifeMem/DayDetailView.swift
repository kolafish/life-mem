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
                    RouteMapContainer(entries: day.entries, selected: selected, focusRequest: selection.request, overview: .dayDetail,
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
                        Group {
                            DailySummaryCard(day: day)
                            PendingDayPhotosButton()
                            DayTimelineList(date: day.date, day: day, expandedStays: .constant([]), workoutStays: todayStays,
                                            includeWorkouts: currentReview != nil, focusedEntry: selection.id) { entry in
                                TimelineSegmentRow(day: day, entry: entry, selected: selection.id == entry.id) {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { selection.focus(entry.id) }
                                } nameTarget: { namingTarget = $0 }
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 5, leading: RouteStyle.pageMargin, bottom: 5, trailing: RouteStyle.pageMargin))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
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
                        RouteMapContainer(entries: day.entries, selected: selected, focusRequest: selection.request, overview: .dayDetail,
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
        .background(RouteStyle.page)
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
        TimelineSegmentRow(day: day, entry: entry, selected: false, showMemoryActions: true) {
            photoRequest = nil
            selection.focus(entry.id)
        } nameTarget: { _ in }
        .background(.regularMaterial, in: .rect(cornerRadius: RouteStyle.cardRadius))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }

}
