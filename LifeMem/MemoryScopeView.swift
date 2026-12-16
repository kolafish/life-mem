import SwiftUI

struct MemoryScope: Equatable {
    var window: DateInterval?
    var places: Set<RouteVisit.ID> = []

    var isEmpty: Bool { window == nil && places.isEmpty }

    func selected(in review: RouteReview) -> [RoutePlace] {
        guard !places.isEmpty else { return [] }
        return review.places.filter { place in place.visits.contains { places.contains($0.id) } }
    }
}

struct MemoryScopeBar: View {
    let review: RouteReview
    @Binding var scope: MemoryScope
    @Environment(\.calendar) private var calendar
    @State private var showing = false

    var body: some View {
        HStack {
            Button { showing = true } label: {
                Label(scope.places.isEmpty ? "选择地点" : "已选 \(scope.places.count) 个地点", systemImage: "mappin")
            }
            .accessibilityIdentifier("memory-scope-places")
            Spacer()
            Menu {
                Button("全部日期") { scope.window = nil }
                Button("本月") { scope.window = calendar.dateInterval(of: .month, for: .now) }
                Button("上月") {
                    if let date = calendar.date(byAdding: .month, value: -1, to: .now) {
                        scope.window = calendar.dateInterval(of: .month, for: date)
                    }
                }
                Button("今年") { scope.window = calendar.dateInterval(of: .year, for: .now) }
                Button("自定日期") { showing = true }
            } label: {
                Label(scope.window.map { window in
                    let day = calendar.date(byAdding: .day, value: -1, to: window.end) ?? window.start
                    return window.start.formatted(.dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits)) + " – " + day.formatted(.dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits))
                } ?? "全部日期", systemImage: "calendar")
            }
            if !scope.isEmpty {
                Button("清除", systemImage: "xmark.circle") { scope = .init() }.labelStyle(.iconOnly)
            }
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $showing) { MemoryScopePicker(places: review.places, initial: scope) { scope = $0 } }
    }
}

private struct MemoryScopePicker: View {
    let places: [RoutePlace]
    let apply: (MemoryScope) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var term = ""
    @State private var selection: Set<RouteVisit.ID>
    @State private var custom: Bool
    @State private var start: Date
    @State private var end: Date

    init(places: [RoutePlace], initial: MemoryScope, apply: @escaping (MemoryScope) -> Void) {
        self.places = places
        self.apply = apply
        let current = places.filter { group in
            group.visits.contains { initial.places.contains($0.id) }
        }
        _selection = State(initialValue: Set(current.map(\.id)))
        _custom = State(initialValue: initial.window != nil)
        _start = State(initialValue: initial.window?.start ?? .now)
        _end = State(initialValue: initial.window?.end.addingTimeInterval(-1) ?? .now)
    }

    private func label(_ place: RoutePlace) -> String {
        place.visitName ?? resolver.label(near: place.coordinate, names: names) ?? "停留地点"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("限定日期", isOn: $custom)
                    if custom {
                        DatePicker("开始", selection: $start, displayedComponents: .date)
                        DatePicker("结束", selection: $end, displayedComponents: .date)
                    }
                }
                Section {
                    Button("全部地点") { selection.removeAll() }
                    ForEach(places.filter { term.isEmpty || label($0).localizedStandardContains(term) }) { place in
                        Button {
                            if !selection.insert(place.id).inserted { selection.remove(place.id) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(label(place))
                                    Text("\(place.visits.count) 次 · 最近 \(place.mostRecentVisit.startedAt.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selection.contains(place.id) { Image(systemName: "checkmark") }
                            }
                        }
                        .accessibilityIdentifier("memory-scope-place")
                        .accessibilityAddTraits(selection.contains(place.id) ? .isSelected : [])
                    }
                } header: { Text("地点 · 可多选") }
            }
            .navigationTitle("筛选记忆")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $term, prompt: "查找地点")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        guard let upper = calendar.dateInterval(of: .day, for: end)?.end else { return }
                        let lower = calendar.startOfDay(for: start)
                        guard !custom || lower < upper else { return }
                        apply(.init(window: custom ? DateInterval(start: lower, end: upper) : nil, places: selection))
                        dismiss()
                    }
                    .disabled(custom && calendar.startOfDay(for: start) > calendar.startOfDay(for: end))
                }
            }
        }
    }
}

struct MemoryVisitSummary: View {
    let reviewID: UUID
    let places: [RoutePlace]
    let window: DateInterval?
    let days: [Date: RouteReviewDay]
    @Environment(\.calendar) private var calendar
    @Environment(\.memoryIndexSnapshot) private var snapshot
    @State private var loaded: Totals?
    @State private var expanded = false
    @State private var count = 20

    private struct Input: Equatable {
        let source: String?
        let selected: Set<RouteVisit.ID>
        let window: DateInterval?
        let calendar: Calendar
    }

    private struct Totals {
        let input: Input
        let stats: VisitStats
    }

    var body: some View {
        let current = snapshot?.review == reviewID ? snapshot : nil
        let input = Input(source: current?.batch.source, selected: Set(places.map(\.id)), window: window, calendar: calendar)
        Section("所选地点的到访 · 不限留言内容") {
            if places.isEmpty {
                Text("地点已更新，请重新选择。").foregroundStyle(.secondary)
            } else {
                let visits = places.flatMap(\.visits)
                let stats = loaded.flatMap { $0.input == input && current != nil ? $0.stats : nil } ?? fallback(visits)
                DisclosureGroup(isExpanded: $expanded) {
                    let inRange = visits.filter { MemoryQuery(window: window).includes($0.startedAt) }
                        .sorted { $0.startedAt > $1.startedAt }
                    ForEach(Array(inRange.prefix(count))) { visit in
                        if let day = days[visit.date] {
                            NavigationLink {
                                RouteDayReviewView(day: day, focus: day.entries.first { $0.stay?.visitID == visit.id }?.id)
                            } label: {
                                Text(visit.startedAt, format: .dateTime.year().month().day().hour().minute())
                            }
                        }
                    }
                    if count < inRange.count { Button("更多到访") { count += 20 } }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(stats.count) 次到访 · \(stats.days) 天").font(.headline)
                        Text("累计停留 \(Duration.seconds(stats.duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))")
                        if let latest = stats.latest {
                            Text("最近到访 \(latest.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                .accessibilityIdentifier("memory-visit-stats")
                .task(id: input) {
                    count = 20
                    guard let snapshot = current else { return }
                    let ids = places.compactMap { snapshot.places[$0.id] }
                    guard ids.count == places.count else { return }
                    let query = MemoryQuery(window: window, places: Set(ids))
                    guard let matches = try? await snapshot.index.visits(query, in: snapshot.batch), !Task.isCancelled else { return }
                    let stats = VisitStats(visits: matches.map(\.visit), query: query, calendar: calendar)
                    loaded = .init(input: input, stats: stats)
                }
            }
        }
    }

    private func fallback(_ visits: [RouteVisit]) -> VisitStats {
        let id = UUID()
        let rows = visits.map {
            MemoryVisit(place: id, arrival: $0.startedAt, departure: $0.endedAt, observed: $0.observedSpans)
        }
        return VisitStats(visits: rows, query: .init(window: window), calendar: calendar)
    }
}
