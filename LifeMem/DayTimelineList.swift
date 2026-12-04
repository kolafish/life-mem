import SwiftUI

struct DayTimelineList<EntryRow: View>: View {
    let date: Date
    let day: RouteReviewDay?
    var stays: [TodayPlaceStay] = []
    @Binding var expandedStays: Set<Date>
    var workoutStays: [TodayPlaceStay] = []
    var loading = false
    var includeWorkouts = true
    var showsGaps = true
    @ViewBuilder let entryContent: (RouteReviewEntry) -> EntryRow
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    private func hasContent(_ entry: RouteReviewEntry) -> Bool {
        entry.kind != .fragment || !entry.memoryKeys.isEmpty || !entry.moves.isEmpty
    }

    @ViewBuilder
    private func entryRow(_ entry: RouteReviewEntry, placements: DayWorkoutPlacements?, gaps: [TimelineGap]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(gaps) { gap in TimelineGapRow(gap: gap, date: date) }
            if hasContent(entry) { entryContent(entry) }
            ForEach(placements?.attached[entry.id] ?? []) { item in
                WorkoutTimelineCard(item: item, routeDay: day).padding(.leading, 16)
            }
        }
        .id(entry.id)
    }

    @ViewBuilder
    var body: some View {
        let placements = includeWorkouts ? DayWorkoutPlacements(date: date, entries: day?.entries ?? [], health: health, calendar: calendar, todayStays: workoutStays) { resolver.label(near: $0, names: names) } : nil
        let buckets = showsGaps ? day?.gapRows ?? [:] : [:]
        let entries = day?.entries ?? []
        let gaps = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, buckets[$0.offset] ?? []) })
        let rows = timeline(placements).filter { row in
            guard case let .entry(entry) = row else { return true }
            return hasContent(entry) || !(gaps[entry.id] ?? []).isEmpty || !(placements?.attached[entry.id] ?? []).isEmpty
        }
        if !rows.isEmpty || !(buckets[entries.count] ?? []).isEmpty {
            ForEach(rows) { row in
                switch row {
                case let .workout(item): WorkoutTimelineCard(item: item, routeDay: day)
                case let .entry(entry):
                    entryRow(entry, placements: placements, gaps: gaps[entry.id] ?? [])
                case let .stay(stay, entries):
                    let visible = entries.filter { hasContent($0) || !(gaps[$0.id] ?? []).isEmpty || !(placements?.attached[$0.id] ?? []).isEmpty }
                    if !visible.isEmpty {
                        let expanded = expandedStays.contains(stay.id)
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                if expanded { expandedStays.remove(stay.id) }
                                else { expandedStays.insert(stay.id) }
                            }
                        } label: {
                            HStack {
                                stayLabel(stay)
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RouteRowButtonStyle())
                        .accessibilityValue(expanded ? "已展开" : "已收起")
                        .accessibilityIdentifier("today-place-stay")
                        if expanded {
                            ForEach(visible) { entry in entryRow(entry, placements: placements, gaps: gaps[entry.id] ?? []) }
                                .padding(.leading, 16)
                        }
                    } else if stay.isSystemOnly {
                        stayLabel(stay).accessibilityIdentifier("today-open-system-visit")
                    } else { stayLabel(stay) }
                    let closed = !expandedStays.contains(stay.id)
                    let workouts = (placements?.standalone ?? []).filter { $0.nearbyStay?.id == stay.id } +
                        (closed ? entries.flatMap { placements?.attached[$0.id] ?? [] } : [])
                    ForEach(workouts.sorted { $0.interval.start < $1.interval.start }) { item in
                        WorkoutTimelineCard(item: item, routeDay: day).padding(.leading, 16)
                    }
                }
            }
            ForEach(buckets[entries.count] ?? []) { gap in TimelineGapRow(gap: gap, date: date) }
        } else if loading {
            ProgressView(calendar.isDateInToday(date) ? "正在读取今天的行程" : "正在读取当天的行程")
        } else {
            Label(calendar.isDateInToday(date) ? "今天还没有行程" : "这一天没有行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private enum Row: Identifiable {
        case workout(DayWorkout)
        case entry(RouteReviewEntry)
        case stay(TodayPlaceStay, [RouteReviewEntry])

        var id: AnyHashable {
            switch self {
            case let .workout(item): AnyHashable(item.id)
            case let .entry(entry): AnyHashable(entry.id)
            case let .stay(stay, _): AnyHashable(stay.id)
            }
        }

        var start: Date {
            switch self {
            case let .workout(item): item.interval.start
            case let .entry(entry): entry.startedAt
            case let .stay(stay, _): stay.startedAt
            }
        }
    }

    private func timeline(_ placements: DayWorkoutPlacements?) -> [Row] {
        var entries = day?.entries ?? []
        var rows = (placements?.standalone ?? []).filter { $0.nearbyStay == nil || stays.isEmpty }.map(Row.workout)
        for stay in stays {
            let covered = entries.filter(stay.covers)
            let ids = Set(covered.map(\.id))
            entries.removeAll { ids.contains($0.id) }
            rows.append(.stay(stay, covered))
        }
        return (rows + entries.map(Row.entry)).sorted { $0.start < $1.start }
    }

    private func stayLabel(_ stay: TodayPlaceStay) -> some View {
        TimelineView(.everyMinute) { tick in
            let end = stay.end ?? tick.date
            let start = min(stay.startedAt, end)
            let time = calendar.isDate(start, inSameDayAs: end)
                ? clockRange(start, end)
                : (start..<end).formatted(.interval.month().day().hour().minute())
            let status = stay.end == nil ? "可能仍在停留" : "可能停留"
            let name = stay.name ?? resolver.label(near: stay.center, names: names)
            ReviewTextRow(title: name.map { "\($0) · \(status)" } ?? status,
                          detail: nil, time: time)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

}
