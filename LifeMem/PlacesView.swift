import SwiftData
import MapKit
import SwiftUI

struct PlacesView: View {
    let review: RouteReview
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @State private var placeSearch = ""
    @State private var namingTarget: PlaceNamingTarget?
    @State private var ranking = RouteAnalytics.PlaceRanking.visits
    @State private var showsOverview = false

    var body: some View {
        if review.places.isEmpty && placeNames.snapshot.uncategorizedPlaces.isEmpty {
            ContentUnavailableView("暂无停留地点", systemImage: "mappin.circle", description: Text("停留后可查看历次到访。"))
        } else {
            let suggestions = PlaceSuggestions.candidates(in: review.places, calendar: calendar, category: placeNames.category(for:))
            let query = placeSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let totals = Dictionary(uniqueKeysWithValues: review.places.map { place in
                (place.id, place.visits.reduce(0) { $0 + ($1.observedSpans?.reduce(0) { $0 + $1.duration } ?? $1.endedAt.timeIntervalSince($1.startedAt)) })
            })
            let matches = review.places.sorted {
                if ranking == .visits, $0.visits.count != $1.visits.count { return $0.visits.count > $1.visits.count }
                let lhs = totals[$0.id, default: 0], rhs = totals[$1.id, default: 0]
                return lhs != rhs ? lhs > rhs : $0.mostRecentVisit.startedAt > $1.mostRecentVisit.startedAt
            }.filter { place in
                if query.isEmpty { return true }
                let labels: [String?] = place.visitName.map { [$0] } ?? [
                    placeNames.name(for: place.coordinate),
                    placeResolver.label(near: place.coordinate, names: placeNames),
                    placeResolver.cached(near: place.coordinate)?.displayName
                ]
                return labels.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
            }
            let aliases = placeNames.snapshot.uncategorizedPlaces.filter { point in
                query.isEmpty || placeNames.name(for: point.coordinate)?.localizedStandardContains(query) == true
            }
            List {
                overview(matches, suggestions: suggestions, interactive: false)
                    .frame(height: 210)
                    .overlay(alignment: .topTrailing) {
                        Button { showsOverview = true } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: .circle)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("展开地点地图")
                    }
                    .listRowInsets(EdgeInsets())

                if matches.isEmpty && aliases.isEmpty && !query.isEmpty { ContentUnavailableView.search(text: query) }
                if !aliases.isEmpty {
                    Section("已命名地点待分类") {
                        ForEach(aliases, id: \.self) { point in
                            if let name = placeNames.name(for: point.coordinate) {
                                let position = String(format: "%.4f, %.4f", point.latitude, point.longitude)
                                let hint = placeResolver.cached(near: point.coordinate)?.displayName
                                Button {
                                    namingTarget = PlaceNamingTarget(title: "确认地点分类", coordinate: point.coordinate,
                                                                   suggestedCategory: PlaceCategory.suggestion(for: name))
                                } label: {
                                    ReviewTextRow(title: name, detail: [hint, position].compactMap { $0 }.joined(separator: " · "))
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                if query.isEmpty, !suggestions.isEmpty {
                    Section("常用地点建议") {
                        ForEach(suggestions) { item in
                            NavigationLink {
                                RoutePlaceReviewView(place: item.place, days: review.days, suggestedCategory: item.category)
                            } label: {
                                Label {
                                    ReviewTextRow(title: "建议设为\(item.category.title)", detail: "\(item.observedDays) 天有相符的停留")
                                } icon: {
                                    Image(systemName: item.category.symbol).foregroundStyle(item.category.mapColor)
                                }
                            }
                            .accessibilityIdentifier("place-suggestion-\(item.category.rawValue)")
                        }
                    }
                }
                Section {
                    if matches.count > 1 {
                        Picker("地点排序", selection: $ranking) {
                            ForEach(RouteAnalytics.PlaceRanking.allCases) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented)
                    }
                    ForEach(matches) { place in
                        let name = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames)
                        let category = placeNames.category(for: place.coordinate)
                        let visitCount = "\(place.visits.count) 次到访 · " + routeDuration(totals[place.id, default: 0])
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
                                Image(systemName: category?.symbol ?? "mappin.circle.fill")
                                    .foregroundStyle(category?.mapColor ?? RouteStyle.stay)
                            }
                        }
                        .modifier(ItineraryPlaceNames(additional: [StoredCoordinate(place.coordinate)], enabled: place.visitName == nil))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $placeSearch, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点名称或别名")
            .sheet(item: $namingTarget) { target in
                PlaceNamingView(target: target, initialName: placeNames.name(for: target.coordinate),
                                category: placeNames.category(for: target.coordinate) ?? target.suggestedCategory)
            }
            .navigationDestination(isPresented: $showsOverview) {
                overview(matches, suggestions: suggestions, interactive: true)
                    .navigationTitle("地点地图")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func overview(_ matches: [RoutePlace], suggestions: [PlaceSuggestion], interactive: Bool) -> some View {
        Map(interactionModes: interactive ? .all : []) {
            ForEach(matches) { place in
                let category = placeNames.category(for: place.coordinate)
                let suggestion = suggestions.first { $0.place.id == place.id }
                let title = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames) ?? "停留地点"
                Annotation(title, coordinate: RouteMapProjection.standard.coordinate(for: place.coordinate)) {
                    NavigationLink {
                        RoutePlaceReviewView(place: place, days: review.days, suggestedCategory: suggestion?.category)
                    } label: {
                        if let suggestion {
                            Label("设为" + suggestion.category.title + "？", systemImage: suggestion.category.symbol)
                                .font(.caption).padding(6).background(.regularMaterial, in: .capsule)
                        } else {
                            Image(systemName: category?.symbol ?? "mappin")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(category?.mapColor ?? RouteStyle.stay)
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: .circle)
                        }
                    }
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("overview-place")
                }
            }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
    }

}

struct RoutePlaceReviewView: View {
    let place: RoutePlace
    let days: [RouteReviewDay]
    var suggestedCategory: PlaceCategory? = nil

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @State private var namingTarget: PlaceNamingTarget?
    @Environment(\.modelContext) private var context
    @State private var memoryRevision = UUID()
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
                            RouteDayReviewView(day: day, focus: .visit(visit.id), allowsAutomaticLookup: suggestedCategory == nil)
                        } label: {
                            PlaceVisitRow(visit: visit, day: day, revision: memoryRevision)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(name ?? "停留地点")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
            memoryRevision = UUID()
        }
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
        let category = placeNames.category(for: place.coordinate)
        return Map(initialPosition: .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 500, longitudinalMeters: 500)),
                   interactionModes: interactive ? [.pan, .zoom] : []) {
            Marker(name ?? "停留地点", systemImage: category?.symbol ?? "mappin", coordinate: coordinate)
                .tint(category?.mapColor ?? RouteStyle.stay)
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
    }
}

private struct PlaceVisitRow: View {
    let visit: RouteVisit
    let day: RouteReviewDay
    let revision: UUID
    @Environment(\.modelContext) private var context
    @Environment(\.calendar) private var calendar
    @State private var note: String?
    @State private var photo: Data?
    @State private var readFailed = false

    private struct MemoryRequest: Hashable {
        let keys: [RouteMemoryKey]
        let revision: UUID
    }

    var body: some View {
        let duration = visit.observedSpans?.reduce(0) { $0 + $1.duration } ?? visit.endedAt.timeIntervalSince(visit.startedAt)
        let time = visit.startedAt.formatted(.dateTime.hour().minute())
        let keys = day.entries.first { $0.id == .visit(visit.id) }?.memoryKeys ?? []
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                ReviewTextRow(title: visit.startedAt.formatted(.dateTime.year().month().day().weekday(.abbreviated)),
                              detail: time + (duration > 0 ? " · 停留 " + routeDuration(duration) : " · 停留时长未知"))
                    .monospacedDigit()
                if let note {
                    Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                if readFailed {
                    Text("暂时无法读取留言和照片").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: 54, height: 54).photoFrame(radius: 6)
                    .accessibilityLabel("到访照片")
            }
        }
        .task(id: MemoryRequest(keys: keys, revision: revision)) {
            do {
                let memories = try DayMemories.load(keys: keys.map(\.value), in: context.container)
                note = keys.lazy.compactMap { memories.notes[$0.value] }.lazy
                    .compactMap { memory in
                        [memory.text, memory.voiceTranscript ?? ""].first { !$0.isEmpty }
                    }.first
                photo = keys.lazy.flatMap { key in
                    GalleryPhoto.visible(attachments: memories.photos[key.value] ?? [], key: key,
                                         libraryContext: DayLibraryContext(), on: day, calendar: calendar)
                }.compactMap { $0.saved?.thumbnail }.first
                readFailed = false
            } catch {
                note = nil
                photo = nil
                readFailed = true
            }
        }
    }
}
