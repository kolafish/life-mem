import Photos
import SwiftData
import MapKit
import SwiftUI

struct PlacesTabView: View {
    let review: RouteReview?
    let archiveFailed: Bool
    let retry: () -> Void

    var body: some View {
        Group {
            if let review {
                PlacesView(review: review)
            } else if archiveFailed {
                ContentUnavailableView {
                    Label("暂时无法读取地点", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("重试", action: retry)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RouteStyle.page)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if archiveFailed && review != nil { ArchiveRetryBanner(retry: retry) }
        }
        .navigationTitle("地点")
    }
}

struct PlacesView: View {
    let review: RouteReview
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    private struct PlaceDestination: Hashable {
        let place: RoutePlace
        let suggestedCategory: PlaceCategory?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.place.id == rhs.place.id && lhs.suggestedCategory == rhs.suggestedCategory
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(place.id)
            hasher.combine(suggestedCategory)
        }
    }

    @Environment(HealthWorkouts.self) private var health
    @Environment(\.modelContext) private var context
    @State private var emptyKeys = Set<String>()
    @State private var revision = UUID()
    @State private var showAll = false
    @State private var organizing = false
    @State private var organizationTarget: PlaceNamingTarget?
    @State private var organizationDestination: PlaceDestination?
    @State private var placeSearch = ""
    @State private var selectedCategory: PlaceCategory?
    @State private var selectedDestination: PlaceDestination?
    @State private var namingTarget: PlaceNamingTarget?
    @State private var ranking = RouteAnalytics.PlaceRanking.visits
    @State private var showsOverview = false
    @State private var showsHomeOrganizer = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if !organizing && review.places.isEmpty && placeNames.snapshot.uncategorizedPlaces.isEmpty && !placeNames.snapshot.hasDuplicateHomeNames {
            ContentUnavailableView("暂无停留地点", systemImage: "mappin.circle", description: Text("停留后可查看历次到访。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RouteStyle.page)
        } else {
            let suggestions = PlaceSuggestions.candidates(in: review.places, calendar: calendar, category: placeNames.category(for:))
            let query = placeSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let stops = trainingStops()
            let keys = Set(stops.values.flatMap { $0 })
            let visible = showAll || !query.isEmpty ? review.places : review.places.filter {
                !$0.foldsDuringTraining(stops: stops, emptyKeys: emptyKeys, saved: isSaved($0))
            }
            let activeCategories = PlaceCategory.allCases.filter { category in
                visible.contains { (placeNames.category(for: $0.coordinate) ?? .other) == category }
            }
            let effectiveCategory = selectedCategory.flatMap { activeCategories.contains($0) ? $0 : nil }
            let totals = Dictionary(uniqueKeysWithValues: review.places.map { place in
                (place.id, place.visits.reduce(0) { $0 + ($1.observedSpans?.reduce(0) { $0 + $1.duration } ?? $1.endedAt.timeIntervalSince($1.startedAt)) })
            })
            let matches = visible.sorted {
                if ranking == .visits, $0.visits.count != $1.visits.count { return $0.visits.count > $1.visits.count }
                let lhs = totals[$0.id, default: 0], rhs = totals[$1.id, default: 0]
                return lhs != rhs ? lhs > rhs : $0.mostRecentVisit.startedAt > $1.mostRecentVisit.startedAt
            }.filter { place in
                if let effectiveCategory {
                    let placeCategory = placeNames.category(for: place.coordinate) ?? .other
                    if placeCategory != effectiveCategory { return false }
                }
                if query.isEmpty { return true }
                let labels: [String?] = [
                    place.visitName, relativeVisitLabel(place.mostRecentVisit.startedAt),
                    placeNames.name(for: place.coordinate),
                    placeResolver.label(near: place.coordinate, names: placeNames),
                    placeResolver.cached(near: place.coordinate)?.displayName
                ]
                return labels.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
            }
            let aliases = placeNames.snapshot.uncategorizedPlaces.filter { point in
                effectiveCategory == nil && (query.isEmpty || placeNames.name(for: point.coordinate)?.localizedStandardContains(query) == true)
            }
            let browsing = query.isEmpty && effectiveCategory == nil && !showAll
            let recent = Array(matches.sorted { $0.mostRecentVisit.startedAt > $1.mostRecentVisit.startedAt }.prefix(5))
            let ranked = browsing ? matches.filter { isSaved($0) || $0.repeatsAcrossDays } : matches
            let featured = Set((recent + ranked).map(\.id))
            let others = Dictionary(grouping: matches.filter { !featured.contains($0.id) }, by: { $0.mostRecentVisit.date })
            let maxVisits = max(1, matches.map(\.visits.count).max() ?? 1)
            let maxDuration = max(1.0, matches.map { totals[$0.id, default: 0] }.max() ?? 1.0)
            let rowInsets = EdgeInsets(top: 5, leading: RouteStyle.pageMargin, bottom: 5, trailing: RouteStyle.pageMargin)

            List {
                if placeNames.snapshot.hasDuplicateHomeNames {
                    Button {
                        showsHomeOrganizer = true
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("整理同名住址", systemImage: "house.circle")
                                .font(.headline)
                            Text("多个地址都叫「家」。可以保留旧址，也可以合并重复的地名。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .surfaceCard(padding: 14)
                    }
                    .accessibilityIdentifier("organize-homes")
                    .listRowInsets(rowInsets)
                    .listRowBackground(Color.clear)
                }
                overview(matches, suggestions: suggestions, interactive: false)
                    .frame(height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: RouteStyle.cardRadius, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        let countLabel = matches.count == review.places.count
                            ? "\(review.places.count) 个地点"
                            : "\(matches.count) / \(review.places.count) 个地点"
                        Text(countLabel)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(DesignSystem.Colors.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                            .floatingShadow()
                            .padding(10)
                            .allowsHitTesting(false)
                    }
                    .overlay(alignment: .topTrailing) {
                        MapOverlayButton(title: "展开地点地图", symbol: "arrow.up.left.and.arrow.down.right", iconOnly: true) {
                            showsOverview = true
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: RouteStyle.pageMargin, bottom: 8, trailing: RouteStyle.pageMargin))

                if query.isEmpty, effectiveCategory == nil, !aliases.isEmpty || !suggestions.isEmpty {
                    Button { organizing = true } label: {
                        HStack {
                            Label("待分类与常用地点建议", systemImage: "tag")
                            Spacer()
                            Text("\(aliases.count + suggestions.count)").monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("organize-places")
                    .listRowBackground(Color.clear)
                    .listRowInsets(rowInsets)
                }
                if !activeCategories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            PillButton(title: "全部", style: .selectable(isSelected: effectiveCategory == nil)) {
                                selectedCategory = nil
                            }
                            ForEach(activeCategories) { category in
                                PillButton(
                                    title: category.title,
                                    symbol: category.symbol,
                                    symbolColor: category.mapColor,
                                    style: .selectable(isSelected: effectiveCategory == category)
                                ) {
                                    selectedCategory = effectiveCategory == category ? nil : category
                                }
                            }
                        }
                        .padding(.horizontal, RouteStyle.pageMargin)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 6, trailing: 0))
                }

                if matches.isEmpty && aliases.isEmpty && (!query.isEmpty || effectiveCategory != nil) {
                    Group {
                        if !query.isEmpty {
                            ContentUnavailableView.search(text: query)
                        } else {
                            ContentUnavailableView("该分类下暂无地点", systemImage: "mappin.slash")
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(rowInsets)
                }

                if query.isEmpty, effectiveCategory == nil, !review.places.isEmpty {
                    Button {
                        showAll.toggle()
                    } label: {
                        HStack {
                            Label(showAll ? "返回地点概览" : "全部到访", systemImage: showAll ? "arrow.backward" : "list.bullet")
                            Spacer()
                            Text("\(review.places.count) 个地点 · \(review.places.reduce(0) { $0 + $1.visits.count }) 次")
                                .font(.subheadline.monospacedDigit())
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("all-place-visits")
                    .listRowBackground(Color.clear)
                    .listRowInsets(rowInsets)
                }
                if browsing, !matches.isEmpty {
                    Section {
                        ForEach(recent) { place in
                            recentLink(place)
                                .listRowInsets(rowInsets)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    } header: {
                        sectionHeader("最近去过")
                    }
                }
                if !ranked.isEmpty {
                    Section {
                        if ranked.count > 1 {
                            Picker("地点排序", selection: $ranking) {
                                ForEach(RouteAnalytics.PlaceRanking.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .padding(.bottom, 4)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(rowInsets)
                        }
                        ForEach(ranked) { place in
                            let name = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames)
                            let category = placeNames.category(for: place.coordinate)
                            let total = totals[place.id, default: 0]
                            let ratio = ranking == .visits
                                ? Double(place.visits.count) / Double(maxVisits)
                                : total / maxDuration
                            Button {
                                selectedDestination = PlaceDestination(place: place, suggestedCategory: nil)
                            } label: {
                                placeRankRow(place: place, name: name, category: category, total: total, ratio: ratio)
                            }
                            .buttonStyle(TactilePressButtonStyle())
                            .modifier(ItineraryPlaceNames(additional: [StoredCoordinate(place.coordinate)], enabled: place.visitName == nil))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(rowInsets)
                        }
                    } header: {
                        sectionHeader(browsing ? "已命名与常去" : "全部到访")
                    }
                }

                if browsing, !others.isEmpty {
                    Section {
                        ForEach(others.keys.sorted(by: >), id: \.self) { date in
                            let group = others[date] ?? []
                            DisclosureGroup("\(relativeVisitLabel(date)) · \(group.count) 个地点") {
                                ForEach(group) { place in
                                    recentLink(place)
                                }
                            }
                            .listRowInsets(rowInsets)
                            .listRowBackground(Color.clear)
                        }
                    } header: {
                        sectionHeader("其他到访")
                    }
                }
                if !aliases.isEmpty && !query.isEmpty {
                    aliasSection(aliases, target: $namingTarget, rowInsets: rowInsets)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(RouteStyle.page)
            .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
                emptyKeys = []
                revision = UUID()
            }
            .task(id: Check(keys: keys, revision: revision)) {
                guard !keys.isEmpty else { emptyKeys = []; return }
                // Attachments have a RouteMemory owner. Fetch only its key and
                // conservatively keep visits with any stored content or decision.
                var query = DayMemories.notes(for: Array(keys))
                query.propertiesToFetch = [\.key]
                do {
                    let present = try context.fetch(query).map(\.key)
                    emptyKeys = keys.subtracting(present)
                } catch { emptyKeys = [] }
            }
            .onChange(of: activeCategories) { _, categories in
                if let selectedCategory, !categories.contains(selectedCategory) {
                    self.selectedCategory = nil
                }
            }
            .searchable(text: $placeSearch, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索地点名称或别名")
            .sheet(isPresented: $showsHomeOrganizer) {
                HomeOrganizer(places: placeNames.snapshot)
            }
            .sheet(item: $namingTarget) { target in
                PlaceNamingView(target: target, initialName: placeNames.name(for: target.coordinate),
                                category: placeNames.category(for: target.coordinate) ?? target.suggestedCategory)
            }
            .navigationDestination(isPresented: $organizing) {
                organizer(aliases: placeNames.snapshot.uncategorizedPlaces, suggestions: suggestions, rowInsets: rowInsets)
            }
            .navigationDestination(item: $selectedDestination) { destination in
                RoutePlaceReviewView(place: destination.place, days: review.days, suggestedCategory: destination.suggestedCategory)
            }
            .navigationDestination(isPresented: $showsOverview) {
                overview(matches, suggestions: suggestions, interactive: true)
                    .navigationTitle("地点地图")
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    private func aliasSection(_ aliases: [StoredCoordinate], target: Binding<PlaceNamingTarget?>,
                              rowInsets: EdgeInsets) -> some View {
        Section {
            ForEach(aliases, id: \.self) { point in
                if let name = placeNames.name(for: point.coordinate) {
                    let position = String(format: "%.4f, %.4f", point.latitude, point.longitude)
                    let hint = placeResolver.cached(near: point.coordinate)?.displayName
                    Button {
                        target.wrappedValue = PlaceNamingTarget(title: "确认地点分类", coordinate: point.coordinate)
                    } label: {
                        ReviewTextRow(title: name, detail: [hint, position].compactMap { $0 }.joined(separator: " · "))
                            .surfaceCard(padding: 14)
                    }
                    .buttonStyle(TactilePressButtonStyle())
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(rowInsets)
                }
            }
        } header: {
            sectionHeader("已命名地点待分类")
        }
    }

    // Own the destination independently of the row that disappears on save.
    private func organizer(aliases: [StoredCoordinate], suggestions: [PlaceSuggestion], rowInsets: EdgeInsets) -> some View {
        List {
            if !aliases.isEmpty {
                aliasSection(aliases, target: $organizationTarget, rowInsets: rowInsets)
            }
            if !suggestions.isEmpty {
                Section {
                    ForEach(suggestions) { item in
                        Button {
                            organizationDestination = PlaceDestination(place: item.place, suggestedCategory: item.category)
                        } label: {
                            suggestionBanner(item)
                        }
                        .buttonStyle(TactilePressButtonStyle())
                        .accessibilityIdentifier("place-suggestion-\(item.category.rawValue)")
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(rowInsets)
                    }
                } header: {
                    sectionHeader("常用地点建议")
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RouteStyle.page)
        .overlay {
            if aliases.isEmpty && suggestions.isEmpty {
                ContentUnavailableView("地点已整理完", systemImage: "checkmark.circle")
            }
        }
        .navigationTitle("待分类与建议")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $organizationTarget) { target in
            PlaceNamingView(target: target, initialName: placeNames.name(for: target.coordinate),
                            category: placeNames.category(for: target.coordinate))
        }
        .navigationDestination(item: $organizationDestination) { destination in
            RoutePlaceReviewView(place: destination.place, days: review.days, suggestedCategory: destination.suggestedCategory)
        }
    }

    private struct Check: Equatable {
        let keys: Set<String>
        let revision: UUID
    }

    private func isSaved(_ place: RoutePlace) -> Bool {
        place.visitName != nil || placeNames.name(for: place.coordinate) != nil || placeNames.category(for: place.coordinate) != nil
    }

    private func trainingStops() -> [RouteVisit.ID: Set<String>] {
        let dates = Set(health.visibleWorkouts.filter(\.groupsOutdoorWalk).map { calendar.startOfDay(for: $0.start) })
        guard !dates.isEmpty, placeNames.loadIssue == nil else { return [:] }
        let visits = review.places.filter { $0.visits.count == 1 }.map(\.mostRecentVisit)
        let indexed = Dictionary(uniqueKeysWithValues: visits.map { ($0.id, $0) })
        let walks = review.days.filter { dates.contains($0.date) }.flatMap {
            ReviewWalk.groups(in: $0, health: health, calendar: calendar)
        }
        return RoutePlace.trainingStops(in: walks, visits: indexed)
    }

    @ViewBuilder
    private func recentLink(_ place: RoutePlace) -> some View {
        let visit = place.mostRecentVisit
        let name = visit.visitName ?? placeResolver.label(near: visit.coordinate, names: placeNames)
        let cached = placeResolver.cached(near: visit.coordinate)
        let area = [cached?.district, cached?.city].compactMap { $0 }.first { name?.contains($0) != true }
        let time = relativeVisitLabel(visit.startedAt) + " " + visit.startedAt.formatted(.dateTime.hour().minute())
        let duration = visit.observedSpans?.reduce(0) { $0 + $1.duration } ?? visit.endedAt.timeIntervalSince(visit.startedAt)
        let detail = [name == nil ? nil : time, area, "停留 " + routeDuration(duration)].compactMap { $0 }.joined(separator: " · ")
        NavigationLink {
            if let day = review.days.first(where: { $0.date == visit.date }) {
                RouteDayReviewView(day: day, focus: day.entries.first { $0.stay?.visitID == visit.id }?.id)
            } else {
                RoutePlaceReviewView(place: place, days: review.days, suggestedCategory: nil)
            }
        } label: {
            ReviewTextRow(title: name ?? time, detail: detail).surfaceCard(padding: 12)
        }
        .accessibilityIdentifier("recent-place")
        .modifier(ItineraryPlaceNames(additional: [StoredCoordinate(visit.coordinate)], enabled: visit.visitName == nil))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(DesignSystem.Colors.inkSecondary)
            .textCase(nil)
    }

    private func suggestionBanner(_ item: PlaceSuggestion) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignSystem.Radius.card, style: .continuous)
        return HStack(spacing: 12) {
            Image(systemName: item.category.symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.symbolOnColor)
                .frame(width: 40, height: 40)
                .background(item.category.mapColor, in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("这里像是你的\(item.category.title)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                Text("\(item.observedDays) 天有相符的停留")
                    .font(.caption)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
            Spacer(minLength: 4)
            Text("设为\(item.category.title)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DesignSystem.Colors.brandFill, in: Capsule())
        }
        .padding(14)
        .background(
            LinearGradient(
                colors: [DesignSystem.Colors.brandSoft, DesignSystem.Colors.surface],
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
        .accessibilityElement(children: .combine)
    }

    private func placeRankRow(place: RoutePlace, name: String?, category: PlaceCategory?, total: TimeInterval, ratio: Double) -> some View {
        let color = category?.mapColor ?? RouteStyle.stay
        let visitCount = "\(place.visits.count) 次"
        let duration = routeDuration(total)
        let lastLabel = relativeVisitLabel(place.mostRecentVisit.startedAt)
        return HStack(spacing: 12) {
            Image(systemName: category?.symbol ?? "mappin.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.symbolOnColor)
                .frame(width: 38, height: 38)
                .background(color, in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name ?? relativeVisitLabel(place.mostRecentVisit.startedAt) + "的停留")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(ranking == .visits ? visitCount : duration)
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(DesignSystem.Colors.hairline)
                        Capsule()
                            .fill(color)
                            .frame(width: max(8, proxy.size.width * min(1, max(0, ratio))))
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)

                Text(ranking == .visits ? "共 \(duration) · 上次 \(lastLabel)" : "\(place.visits.count) 次到访 · 上次 \(lastLabel)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
        }
        .surfaceCard(padding: 14)
        .accessibilityElement(children: .combine)
    }

    private func relativeVisitLabel(_ date: Date) -> String {
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month().day())
        }
        return date.formatted(.dateTime.year().month().day())
    }

    private func overview(_ matches: [RoutePlace], suggestions: [PlaceSuggestion], interactive: Bool) -> some View {
        let maxVisits = max(1, matches.map(\.visits.count).max() ?? 1)
        return Map(interactionModes: interactive ? .all : []) {
            ForEach(matches) { place in
                let category = placeNames.category(for: place.coordinate)
                let suggestion = suggestions.first { $0.place.id == place.id }
                let title = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames) ?? "停留地点"
                let ratio = Double(place.visits.count) / Double(maxVisits)
                let diameter = CGFloat(28 + ratio * 16)
                let pinColor = category?.mapColor ?? RouteStyle.stay
                Annotation(title, coordinate: RouteMapProjection.standard.coordinate(for: place.coordinate)) {
                    NavigationLink {
                        RoutePlaceReviewView(place: place, days: review.days, suggestedCategory: suggestion?.category)
                    } label: {
                        if let suggestion {
                            Label("设为" + suggestion.category.title + "？", systemImage: suggestion.category.symbol)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.ink)
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(.regularMaterial, in: .capsule)
                                .floatingShadow()
                        } else {
                            Image(systemName: category?.symbol ?? "mappin")
                                .font(.system(size: diameter * 0.44, weight: .semibold))
                                .foregroundStyle(DesignSystem.Colors.symbolOnColor)
                                .frame(width: diameter, height: diameter)
                                .background(pinColor, in: Circle())
                                .overlay { Circle().strokeBorder(Color.white, lineWidth: 2.5) }
                                .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Circle())
                        }
                    }
                    .accessibilityLabel(suggestion.map { "\(title)，建议设为\($0.category.title)" } ?? title)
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
    @Environment(\.currentRouteReview) private var currentReview
    @State private var memoryRevision = UUID()
    @State private var expandedMap = false
    @AppStorage("matchDayPhotos") private var matchesPhotos = false
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scenePhase
    @State private var changes = PhotoLibraryChanges()
    @State private var librarySession = 0
    @State private var reader = PlaceVisitMediaReader()
    @State private var previews: PlaceVisitMedia?
    @State private var loadedMemoryKeys: Set<String> = []
    @State private var changedMemoryKeys: Set<String> = []
    @State private var photoDecisionRevision = UUID()
    @State private var photoDecisionVersions: [String: UUID] = [:]
    @State private var readFailed = false

    private struct PreviewRequest: Hashable {
        let keys: [String]
        let revision: UUID
    }

    var body: some View {
        let canLookUp = place.visitName == nil && suggestedCategory == nil && namingTarget == nil
        let name = place.visitName ?? placeResolver.label(near: place.coordinate, names: placeNames)
        let visibleDays = currentReview?.days ?? days
        let daysByDate = Dictionary(uniqueKeysWithValues: visibleDays.map { ($0.date, $0) })
        let slices = visitSlices(in: daysByDate)
        let keys = Set(slices.values.flatMap { $0.flatMap { $0.entry.memoryKeys.map(\.value) } })
        let library = PlacePhotoLibraryVersion(session: librarySession, revision: changes.revision,
                                               authorization: PHPhotoLibrary.authorizationStatus(for: .readWrite))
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
                if readFailed {
                    Button { refreshMemories(keys) } label: {
                        Label("暂时无法读取留言和照片，点此重试", systemImage: "arrow.clockwise").frame(minHeight: 44)
                    }
                }
                ForEach(place.visits.reversed()) { visit in
                    if let day = daysByDate[visit.date] {
                        let parts = slices[visit.id] ?? []
                        NavigationLink {
                            RouteDayReviewView(day: day, focus: parts.first { $0.day.date == day.date }?.entry.id,
                                               allowsAutomaticLookup: suggestedCategory == nil)
                        } label: {
                            PlaceVisitRow(visit: visit, slices: parts,
                                          previews: previews, matchesPhotos: matchesPhotos,
                                          decisionRevision: photoDecisionRevision, decisionVersions: photoDecisionVersions,
                                          libraryVersion: library, active: scenePhase == .active,
                                          reader: reader, container: context.container)
                        }
                        .accessibilityIdentifier("place-visit")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(name ?? "停留地点")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { notification in
            guard let scope = RouteMemoryChange.scope(of: notification) else {
                refreshMemories(keys)
                photoDecisionRevision = UUID()
                photoDecisionVersions.removeAll()
                return
            }
            refreshMemories(keys.intersection(scope.keys))
            if !scope.assets.isEmpty {
                let version = UUID()
                for id in scope.assets { photoDecisionVersions[id] = version }
            }
        }
        .task(id: PreviewRequest(keys: keys.sorted(), revision: memoryRevision)) {
            loadedMemoryKeys.formIntersection(keys)
            let needed = keys.subtracting(loadedMemoryKeys).union(changedMemoryKeys.intersection(keys))
            guard previews == nil || !needed.isEmpty else { return }
            let revision = memoryRevision
            do {
                let result = try await reader.read(keys: needed.sorted(), in: context.container)
                guard !Task.isCancelled, revision == memoryRevision else { return }
                var updated = previews ?? .init()
                for key in needed {
                    updated.notes[key] = result.notes[key]
                    updated.photos[key] = result.photos[key]
                }
                previews = updated
                loadedMemoryKeys.formUnion(needed)
                changedMemoryKeys.subtract(needed)
                readFailed = false
            } catch {
                if !Task.isCancelled { readFailed = true }
            }
        }
        .onChange(of: scenePhase) { librarySession &+= 1 }
        .task(id: library) { await reader.advanceLibrary(to: library) }
        .task(id: scenePhase) {
            let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            changes.observe(scenePhase == .active && (authorization == .authorized || authorization == .limited))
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

    private func refreshMemories(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        changedMemoryKeys.formUnion(keys)
        memoryRevision = UUID()
    }

    private func visitSlices(in days: [Date: RouteReviewDay]) -> [RouteVisit.ID: [PlaceVisitSlice]] {
        guard let latest = days.keys.max() else { return [:] }
        return Dictionary(uniqueKeysWithValues: place.visits.map { visit in
            var parts: [PlaceVisitSlice] = []
            var date = visit.date
            let end = min(visit.endedAt, latest)
            while date <= end {
                if let day = days[date] {
                    parts += day.entries.filter { $0.stay?.visitID == visit.id }.map { PlaceVisitSlice(day: day, entry: $0) }
                }
                guard let next = calendar.dateInterval(of: .day, for: date)?.end, next > date else { break }
                date = next
            }
            return (visit.id, parts)
        })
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

private struct PlaceVisitSlice {
    let day: RouteReviewDay
    let entry: RouteReviewEntry
}

private struct PlacePhotoLibraryVersion: Equatable {
    let session: Int
    let revision: Int
    let authorization: PHAuthorizationStatus

    var canRead: Bool { authorization == .authorized || authorization == .limited }
    var generation: (Int, Int) { (session, revision) }

    func matchingRevision(for day: RouteReviewDay) -> DayLibraryRevision {
        DayLibraryRevision(date: day.date, entries: day.entries.map(DayLibraryRevision.Entry.init),
                           enabled: true, adjacentEdges: day.photoContext.adjacentEdges, detail: nil,
                           assignedIDs: [], active: true, revision: revision)
    }
}

private struct PlaceVisitMedia: Sendable {
    struct Photo: Equatable, Sendable {
        let assetID: String?
        let taken: Date?
        let added: Date
        let thumbnail: Data?
    }

    var notes: [String: String] = [:]
    var photos: [String: [Photo]] = [:]
}

private actor PlaceVisitMediaReader {
    private struct Match {
        let id = UUID()
        let version: PlacePhotoLibraryVersion
        let calendar: Calendar
        let request: DayLibraryRevision
        let task: Task<DayPhotoAssets, Error>
        var finished = false
    }

    private var decisionRevision: UUID?
    private var decisions: [String: (version: UUID?, excluded: Bool)] = [:]
    private var generation: (Int, Int)?
    private var matchedDays: [Match] = []

    func advanceLibrary(to version: PlacePhotoLibraryVersion) {
        guard !Task.isCancelled, generation.map({ $0 < version.generation }) ?? true else { return }
        generation = version.generation
        for match in matchedDays where !match.finished { match.task.cancel() }
        matchedDays.removeAll()
    }

    func matchingPhotos(on day: RouteReviewDay, request: DayLibraryRevision, calendar: Calendar,
                        version: PlacePhotoLibraryVersion) async throws -> DayPhotoAssets {
        try Task.checkCancellation()
        advanceLibrary(to: version)
        guard generation.map({ $0 == version.generation }) == true else { throw CancellationError() }
        guard let interval = calendar.dateInterval(of: .day, for: day.date) else { return .init() }
        let match: Match
        if let cached = matchedDays.first(where: { $0.version == version && $0.calendar == calendar && $0.request == request }) {
            match = cached
        } else {
            let task = Task {
                let assets = await DayPhotoAssets.fetchAssets(in: interval)
                return try await DayPhotoAssets.match(assets, day: day, detail: nil, assignedIDs: [])
            }
            match = Match(version: version, calendar: calendar, request: request, task: task)
            matchedDays.append(match)
        }
        let assets: DayPhotoAssets
        do { assets = try await match.task.value }
        catch {
            matchedDays.removeAll { $0.id == match.id }
            throw error
        }
        if let index = matchedDays.firstIndex(where: { $0.id == match.id }) {
            matchedDays[index].finished = true
            if matchedDays.lazy.filter(\.finished).count > 12, let oldest = matchedDays.firstIndex(where: \.finished) {
                matchedDays.remove(at: oldest)
            }
        }
        try Task.checkCancellation()
        guard generation.map({ $0 == version.generation }) == true else { throw CancellationError() }
        return assets
    }

    func read(keys: [String], in container: ModelContainer) throws -> PlaceVisitMedia {
        guard !keys.isEmpty else { return .init() }
        let reader = ModelContext(container)
        var notes = DayMemories.notes(for: keys)
        notes.propertiesToFetch = [\.key, \.text, \.voiceTranscript, \.voiceDuration]
        var photos = DayMemories.photos(for: keys)
        photos.propertiesToFetch = [\.memory, \.assetID, \.taken, \.added, \.thumbnail]
        photos.relationshipKeyPathsForPrefetching = [\.memory]
        let previews = try reader.fetch(photos).compactMap { item -> (String, PlaceVisitMedia.Photo)? in
            guard let key = item.memory?.key else { return nil }
            return (key, .init(assetID: item.assetID, taken: item.taken, added: item.added, thumbnail: item.thumbnail))
        }
        return PlaceVisitMedia(
            notes: try Dictionary(uniqueKeysWithValues: reader.fetch(notes).compactMap { memory in
                let note = [memory.text, memory.voiceTranscript ?? ""].first { !$0.isEmpty }
                    ?? (memory.voiceDuration != nil ? "停留原声" : nil)
                return note.map { (memory.key, $0) }
            }),
            photos: Dictionary(grouping: previews, by: { $0.0 }).mapValues { $0.map(\.1) }
        )
    }

    func exclusions(for assets: Set<String>, revision: UUID, versions: [String: UUID], in container: ModelContainer) throws -> Set<String> {
        try Task.checkCancellation()
        if decisionRevision != revision {
            decisionRevision = revision
            decisions.removeAll()
        }
        let pending = assets.filter { id in
            guard let cached = decisions[id] else { return true }
            return cached.version != versions[id]
        }
        if !pending.isEmpty {
            var query = DayMemories.decisions(for: Array(pending))
            query.propertiesToFetch = [\.assetID]
            let excluded = try Set(ModelContext(container).fetch(query).compactMap(\.assetID))
            for id in pending { decisions[id] = (versions[id], excluded.contains(id)) }
        }
        return assets.filter { decisions[$0]?.excluded == true }
    }
}

private struct PlaceVisitRow: View {
    let visit: RouteVisit
    let slices: [PlaceVisitSlice]
    let previews: PlaceVisitMedia?
    let matchesPhotos: Bool
    let decisionRevision: UUID
    let decisionVersions: [String: UUID]
    let libraryVersion: PlacePhotoLibraryVersion
    let active: Bool
    let reader: PlaceVisitMediaReader
    let container: ModelContainer
    @Environment(\.calendar) private var calendar
    @State private var matched: (request: MatchRequest, assets: [PHAsset])?
    @State private var loaded: (request: PreviewRequest, preview: Preview?)?

    private enum Preview {
        case thumbnail(UIImage)
        case library(PHAsset)
    }

    private struct MatchRequest: Equatable {
        let calendar: Calendar
        let library: PlacePhotoLibraryVersion
        let days: [DayLibraryRevision]
        let keysByDay: [[RouteMemoryKey]]
    }

    private struct PreviewRequest: Equatable {
        let calendar: Calendar
        let photos: [RouteMemoryKey: [PlaceVisitMedia.Photo]]
        let dates: [RouteMemoryKey: [Date]]
        let visitDates: [RouteMemoryKey: Set<Date>]
        let decisionRevision: UUID
        let candidateVersions: [String: UUID]
        let match: MatchRequest?
        let libraryVersion: PlacePhotoLibraryVersion
    }

    var body: some View {
        let duration = visit.observedSpans?.reduce(0) { $0 + $1.duration } ?? visit.endedAt.timeIntervalSince(visit.startedAt)
        let time = visit.startedAt.formatted(.dateTime.hour().minute())
        let note = slices.lazy.flatMap { $0.entry.memoryKeys }.compactMap { previews?.notes[$0.value] }.first
        let matchRequest = active && matchesPhotos && libraryVersion.canRead
            ? MatchRequest(calendar: calendar, library: libraryVersion,
                           days: slices.map { libraryVersion.matchingRevision(for: $0.day) },
                           keysByDay: slices.map { $0.entry.memoryKeys }) : nil
        let automatic = matched.flatMap { $0.request == matchRequest ? $0.assets : nil }
        let request = active && (matchRequest == nil || automatic != nil)
            ? previewRequest(match: matchRequest, automatic: automatic ?? []) : nil
        let shown = loaded.flatMap { $0.request == request ? $0.preview : nil }
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                ReviewTextRow(title: visit.startedAt.formatted(.dateTime.year().month().day().weekday(.abbreviated)),
                              detail: time + (duration > 0 ? " · 停留 " + routeDuration(duration) : " · 停留时长未知"))
                    .monospacedDigit()
                if let note { Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case let .thumbnail(image)? = shown {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: 54, height: 54).photoFrame(radius: 6).accessibilityLabel("到访照片")
            } else if case let .library(asset)? = shown {
                LibraryImage(asset: asset, fullSize: false)
                    .frame(width: 54, height: 54).photoFrame(radius: 6).accessibilityLabel("到访照片")
            }
        }
        .task(id: matchRequest) {
            guard let matchRequest, matched?.request != matchRequest else { return }
            do {
                let assets = try await matchingAssets(for: matchRequest)
                try Task.checkCancellation()
                matched = (matchRequest, assets)
            } catch { return }
        }
        .task(id: request) {
            guard let request, loaded?.request != request else { return }
            do {
                let preview = try await loadPhoto(for: request, automatic: automatic ?? [])
                try Task.checkCancellation()
                loaded = (request, preview)
            } catch { return }
        }
    }

    private func matchingAssets(for request: MatchRequest) async throws -> [PHAsset] {
        var assets: [String: PHAsset] = [:]
        for (slice, revision) in zip(slices, request.days) {
            let library = try await reader.matchingPhotos(on: slice.day, request: revision, calendar: request.calendar,
                                                         version: request.library)
            for key in slice.entry.memoryKeys {
                for asset in library.matches[key] ?? [] { assets[asset.localIdentifier] = asset }
            }
        }
        return Array(assets.values)
    }

    private func previewRequest(match: MatchRequest?, automatic: [PHAsset]) -> PreviewRequest? {
        guard let previews else { return nil }
        var photos: [RouteMemoryKey: [PlaceVisitMedia.Photo]] = [:]
        var dates: [RouteMemoryKey: [Date]] = [:]
        var visitDates: [RouteMemoryKey: Set<Date>] = [:]
        for slice in slices {
            for key in slice.entry.memoryKeys {
                photos[key] = previews.photos[key.value]
                dates[key] = slice.day.photoContext.dates[key] ?? [slice.day.date]
                visitDates[key, default: []].insert(slice.day.date)
            }
        }
        let versions = automatic.reduce(into: [String: UUID]()) { result, asset in
            result[asset.localIdentifier] = decisionVersions[asset.localIdentifier]
        }
        return PreviewRequest(calendar: calendar, photos: photos, dates: dates, visitDates: visitDates, decisionRevision: decisionRevision,
                              candidateVersions: versions, match: match, libraryVersion: libraryVersion)
    }

    private func loadPhoto(for request: PreviewRequest, automatic: [PHAsset]) async throws -> Preview? {
        var available = Dictionary(uniqueKeysWithValues: automatic.map { ($0.localIdentifier, $0) })
        if request.libraryVersion.canRead {
            let assigned = Set(request.photos.values.flatMap { $0.compactMap(\.assetID) })
            available.merge(await DayPhotoAssets.referencedAssets(assigned.subtracting(available.keys))) { current, _ in current }
        }
        try Task.checkCancellation()
        let assetIDs = Set(automatic.map(\.localIdentifier))
        let excluded: Set<String>
        do {
            excluded = assetIDs.isEmpty ? [] : try await reader.exclusions(for: assetIDs, revision: request.decisionRevision,
                                                                           versions: request.candidateVersions, in: container)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            excluded = assetIDs
        }
        var candidates: [(Date, Data?, PHAsset?)] = []
        for (key, photos) in request.photos {
            for photo in photos {
                let asset = photo.assetID.flatMap { available[$0] }
                let taken = photo.taken ?? asset?.creationDate
                if let day = RouteReviewDay.journalDay(for: taken, on: request.dates[key] ?? [], calendar: request.calendar),
                   request.visitDates[key]?.contains(day) == true,
                   photo.thumbnail != nil || asset != nil {
                    candidates.append((taken ?? photo.added, photo.thumbnail, asset))
                }
            }
        }
        for photo in automatic where !excluded.contains(photo.localIdentifier) {
            if let taken = photo.creationDate { candidates.append((taken, nil, photo)) }
        }
        for (_, thumbnail, candidate) in candidates.sorted(by: { $0.0 < $1.0 }) {
            let decoded = await Task.detached { GalleryPhoto.preview(thumbnail, maxPixels: 180) }.value
            try Task.checkCancellation()
            if let decoded { return .thumbnail(decoded) }
            if let candidate { return .library(candidate) }
        }
        return nil
    }
}

private struct HomeOrganizer: View {
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(\.dismiss) private var dismiss
    @State private var places: RoutePlaceSnapshot
    @State private var selected: StoredCoordinate?
    @State private var action: RoutePlaceNames.HomeResolution?
    @State private var failure: String?

    init(places: RoutePlaceSnapshot) {
        _places = State(initialValue: places)
    }

    var body: some View {
        let homes = places.namedHomes
        NavigationStack {
            List {
                Section {
                    Map(interactionModes: [.pan, .zoom]) {
                        ForEach(homes.indices, id: \.self) { index in
                            let location = homes[index]
                            Marker("住址 \(index + 1)", coordinate: RouteMapProjection.standard.coordinate(for: location.coordinate))
                                .tint(selected == location ? RouteStyle.accentFill : DesignSystem.Colors.cycle)
                        }
                    }
                    .mapStyle(.standard(emphasis: .muted))
                    .frame(height: 205)
                    .listRowInsets(EdgeInsets())
                    ForEach(homes.indices, id: \.self) { index in
                        let home = homes[index]
                        Button {
                            selected = home
                        } label: {
                            addressRow(home, number: index + 1)
                        }
                        .accessibilityIdentifier("home-address-\(index)")
                        .accessibilityAddTraits(selected == home ? .isSelected : [])
                    }
                } header: {
                    Text("选择保留为「家」的地址")
                } footer: {
                    Text("只处理名称为「家」的地址。修改后会重新计算历史地点、日记和居家统计，原始轨迹和留言不变。")
                }
                Section {
                    Button("迁移「家」分类，保留旧址") { action = .move }
                        .accessibilityIdentifier("move-home")
                        .disabled(selected == nil)
                } footer: {
                    Text("适合搬家。其他同名地址改名为「旧家」，原来为「家」或未分类的改为「其他」。")
                }
                Section {
                    Button("合并重复地名", role: .destructive) { action = .merge }
                        .accessibilityIdentifier("merge-homes")
                        .disabled(selected == nil)
                } footer: {
                    Text("适合重复标注。只保留所选地址的地名，移除其余同名地址的名称和分类。")
                }
            }
            .navigationTitle("整理同名住址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .alert("确认整理住址？", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
                   presenting: action) { choice in
                if choice == .move {
                    Button("确认迁移") { resolve(choice) }
                } else {
                    Button("确认合并", role: .destructive) { resolve(choice) }
                }
                Button("取消", role: .cancel) {}
            } message: { choice in
                if let selected, let index = homes.firstIndex(of: selected) {
                    let changes = choice == .move ? "将其余 \(homes.count - 1) 个同名地址改为「旧家」。" :
                        "移除其余 \(homes.count - 1) 个同名地址的名称和分类。此操作无法撤销。"
                    Text("将住址 \(index + 1) 设为「家」。\(changes)")
                }
            }
            .alert("暂时无法整理住址", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("好") {}
            } message: { Text(failure ?? "") }
        }
    }

    private func addressRow(_ home: StoredCoordinate, number: Int) -> some View {
        let hint = resolver.cached(near: home.coordinate)?.displayName
        let category = places.category(for: home.coordinate)?.title ?? "未分类"
        let location = String(format: "%.4f, %.4f", home.latitude, home.longitude)
        return HStack {
            ReviewTextRow(title: "住址 \(number) · \(category)", detail: hint ?? location)
            Spacer()
            Image(systemName: selected == home ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected == home ? Color.accentColor : Color.secondary)
        }
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
    }

    private func resolve(_ choice: RoutePlaceNames.HomeResolution) {
        guard let selected else { return }
        do {
            try names.resolveHomes(keeping: selected, revision: places.revision, action: choice)
            dismiss()
        } catch RoutePlaceNames.HomeResolutionError.changed {
            places = names.snapshot
            self.selected = nil
            failure = "地名已有变化，请重新选择地址。"
        } catch {
            failure = "未修改任何地名。请检查设备可用空间后重试。"
        }
    }
}
