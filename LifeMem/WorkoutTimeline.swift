import CoreLocation
import HealthKit
import SwiftUI
import MapKit

struct DayWorkout: Identifiable {
    let workout: HealthWorkout
    let day: DateInterval
    let interval: DateInterval
    var id: UUID { workout.id }
    var placement: WorkoutPlacement?
    var walkMatch: WalkWorkoutMatch?
    var nearbyStay: (id: Date, name: String?)?

    var fullWorkout: Bool { interval.start == workout.start && interval.end == workout.end }

    func durationLabel(locale: Locale = .autoupdatingCurrent) -> String {
        if fullWorkout { return routeDuration(workout.duration, locale: locale) }
        if let duration = workout.timing.duration(on: day) { return "当天训练 · \(routeDuration(duration, locale: locale))" }
        return "跨日训练 · 全程 \(routeDuration(workout.duration, locale: locale))"
    }

    var metrics: String { fullWorkout ? workout.metrics : durationLabel() }

    static func on(_ date: Date, among workouts: [HealthWorkout], calendar: Calendar) -> [Self] {
        guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
        return workouts.compactMap { workout in
            guard let interval = workout.timing.interval(on: day) else { return nil }
            return Self(workout: workout, day: day, interval: interval)
        }.sorted { ($0.interval.start, $0.workout.start) < ($1.interval.start, $1.workout.start) }
    }
}

extension ReviewWalk {
    @MainActor
    static func groups(in day: RouteReviewDay, health: HealthWorkouts, calendar: Calendar) -> [Self] {
        let items = DayWorkout.on(day.date, among: health.visibleWorkouts, calendar: calendar)
        guard let bounds = items.first?.day else { return groups(in: day) }
        let trainings = items.map { item in
            let workout = item.workout
            let choice = health.choices[item.id]?.link(during: item.interval)
            let target = items.count > 1 ? WorkoutPlacement.resolve(
                timing: workout.timing, day: bounds, motion: workout.motion, entries: day.entries, choice: choice
            )?.entry.id : nil
            return Training(id: item.id, timing: workout.timing, eligible: workout.groupsOutdoorWalk && choice == nil,
                            originalTarget: target)
        }
        return groups(in: day, trainings: trainings, bounds: bounds)
    }
}

@MainActor
struct DayWorkoutPlacements {
    var standalone: [DayWorkout] = []
    var onWalk: [RouteReviewEntry.ID: DayWorkout] = [:]
    var attached: [RouteReviewEntry.ID: [DayWorkout]] = [:]

    // Match against the full day first. Editing a journal may hide its owner or select only one leg.
    func journalItems(for entry: RouteReviewEntry, choices: [UUID: WorkoutChoice]) -> [DayWorkout] {
        let items = attached.values.joined().filter { item in
            item.placement?.appears(in: entry, choice: choices[item.id]?.link(during: item.interval)) == true
        }
        return items.sorted { $0.interval.start < $1.interval.start }
    }

    init(date: Date, entries: [RouteReviewEntry], health: HealthWorkouts, calendar: Calendar,
         todayStays: [TodayPlaceStay] = [], walks: [ReviewWalk] = [], named: (CLLocationCoordinate2D) -> String?) {
        let workouts = DayWorkout.on(date, among: health.visibleWorkouts, calendar: calendar)
        var proposals: [RouteReviewEntry.ID: [DayWorkout]] = [:]
        if !walks.isEmpty {
            for var item in workouts where item.workout.indoor != true &&
                (item.workout.activity == .walking || item.workout.activity == .hiking) {
                if let walk = walks.first(where: { $0.trainingID == item.id }) {
                    item.walkMatch = WalkWorkoutMatch(walkID: walk.id, legCount: walk.entries.filter { $0.stay == nil }.count)
                    proposals[walk.id] = [item]
                    continue
                }
                guard let match = WalkWorkoutMatch.resolve(timing: item.workout.timing, day: item.day,
                    walks: walks.filter { $0.trainingID == nil },
                    entries: entries, choice: health.choices[item.id]?.link(during: item.interval)) else { continue }
                item.walkMatch = match
                proposals[match.walkID, default: []].append(item)
            }
        }
        onWalk = proposals.compactMapValues { $0.count == 1 ? $0.first : nil }
        let placed = Set(onWalk.values.map(\.id))
        for var item in workouts where !placed.contains(item.id) {
            let choice = health.choices[item.id]?.link(during: item.interval)
            if let match = WorkoutPlacement.resolve(timing: item.workout.timing, day: item.day,
                                                    motion: item.workout.motion, entries: entries, choice: choice,
                                                    placeName: { $0.visitName ?? named($0.coordinate) }) {
                item.placement = match
                attached[match.entry.id, default: []].append(item)
            } else {
                // Today can show a provisional stay before its departure creates a review entry.
                if choice == nil, calendar.isDateInToday(date), !todayStays.isEmpty, let sport = item.workout.courtSport,
                   let workout = CourtWorkoutWindow(timing: item.workout.timing, day: item.day) {
                    let conflicting = entries.compactMap(\.stay).filter { stop in
                        workout.overlaps(DateInterval(start: stop.startedAt, end: stop.endedAt))
                    }
                    let nearby = todayStays.filter { stay in
                        let end = stay.end ?? .now
                        return stay.startedAt < end && workout.qualifies(DateInterval(start: stay.startedAt, end: end)) &&
                            !conflicting.contains { stop in
                                workout.qualifies(DateInterval(start: stop.startedAt, end: stop.endedAt)) ||
                                    stop.coordinate.location.distance(from: stay.center.location) > RouteReview.placeRadius
                            }
                    }
                    if let stay = sport.uniqueVenue(among: nearby, named: { $0.name ?? named($0.center) }) {
                        item.nearbyStay = (stay.id, stay.name ?? named(stay.center))
                    }
                }
                standalone.append(item)
            }
        }
    }
}

struct WorkoutTimelineCard: View {
    let item: DayWorkout
    var routeDay: RouteReviewDay? = nil
    @Environment(HealthWorkouts.self) private var health
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var choosesEntry = false
    @State private var saveFailed = false
    @State private var expanded = false

    var body: some View {
        let time = clockRange(item.interval.start, item.interval.end)
        VStack(alignment: .leading, spacing: 6) {
            Button { expanded.toggle() } label: {
                HStack {
                    if item.walkMatch != nil {
                        Label("训练详情", systemImage: "heart.text.square")
                    } else {
                        WorkoutHeadline(item: item)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(RouteRowButtonStyle())
            .accessibilityLabel("\(item.workout.title)，\(time)，\(item.metrics)")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            .accessibilityIdentifier("workout-card")
            if item.walkMatch == nil, item.placement == nil,
               item.workout.groupsOutdoorWalk,
               !(routeDay?.entries ?? []).contains(where: { entry in
                   entry.moves.contains { $0.mode == .walking && $0.startedAt < item.interval.end && item.interval.start < $0.endedAt }
               }) {
                Text("这段时间没有手机步行轨迹").font(.caption).foregroundStyle(.secondary)
            }
            if expanded {
                if let match = item.walkMatch {
                    Text("已关联 · \(match.legCount) 段步行")
                        .accessibilityIdentifier("walk-workout-link")
                }
                if let placement = item.placement, let routeDay {
                    let title = routeDay.title(for: placement.entry) { resolver.label(near: $0, names: names) }
                    Text("已关联 · \(title)")
                    if placement.entry.stay == nil {
                        ForEach(placement.observed, id: \.self) { span in
                            Text("匹配的移动时段 · \(clockRange(span.start, span.end))")
                        }
                    }
                }
                if let nearby = item.nearbyStay {
                    Text(nearby.name.map { "同期可能停留 · \($0)" } ?? "同期可能停留")
                }
                if let ascent = item.workout.ascent, ascent.isFinite, ascent > 0 {
                    Text("全程爬升 \(Int(ascent.rounded())) 米")
                }
                if !health.enabledDetails.isDisjoint(with: [.heartRate, .energy]) {
                    TrainingDetails(id: item.id).id(item.id)
                }
                if health.enabledDetails.contains(.routes) { WorkoutRoutePreview(id: item.id) }
                Text("来源 · \(item.workout.source)")
                Text("全程 · \(item.workout.metrics)")
                Text(item.workout.start..<item.workout.end, format: .interval.month().day().hour().minute())
                if item.placement != nil || item.nearbyStay != nil || health.choices[item.id]?.link(during: item.interval) != nil ||
                    routeDay?.entries.contains(where: { $0.workoutTarget != nil }) == true {
                    Button(item.placement == nil && item.walkMatch == nil && item.nearbyStay == nil ? "关联到…" : "更改关联") { choosesEntry = true }
                        .frame(minHeight: 44)
                }
            }
        }
        .font(.subheadline)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RouteStyle.accent.opacity(0.07), in: .rect(cornerRadius: 12))
        .sheet(isPresented: $choosesEntry) {
            NavigationStack {
                List {
                    if let routeDay {
                        ForEach(routeDay.entries) { entry in
                            if let target = entry.workoutLink(during: item.interval) {
                                Button { choose(target) } label: {
                                    ReviewTextRow(title: routeDay.title(for: entry) { resolver.label(near: $0, names: names) },
                                                  detail: nil, time: clockRange(entry.startedAt, entry.endedAt))
                                }
                                .accessibilityIdentifier("workout-target")
                            }
                        }
                    }
                    Button("解除关联") { choose(.independent) }
                    if health.choices[item.id]?.link(during: item.interval) != nil {
                        Button("恢复自动匹配") { choose(nil) }
                    }
                }
                .navigationTitle("关联到行程或停留")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { choosesEntry = false } } }
                .alert("暂时无法保存关联", isPresented: $saveFailed) { Button("好", role: .cancel) {} }
            }
        }
    }

    private func choose(_ link: WorkoutChoice.Link?) {
        do {
            try health.updateChoice(for: item.id) { $0.setLink(link, during: item.interval) }
            choosesEntry = false
        } catch { saveFailed = true }
    }
}

struct WorkoutHeadline: View {
    let item: DayWorkout
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 34

    var body: some View {
        let accent = RouteStyle.accent
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.workout.symbol)
                .font(.body.weight(.medium)).foregroundStyle(accent)
                .frame(width: iconSize, height: iconSize)
                .background(accent.opacity(0.11), in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.workout.title)
                    .font(.headline)
                Text(item.metrics).font(.subheadline.weight(.medium)).monospacedDigit()
                Text(clockRange(item.interval.start, item.interval.end))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct WorkoutOnlyDay: View {
    let date: Date
    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health

    @Environment(\.todayPlaceStays) private var todayStays
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    var body: some View {
        let placements = DayWorkoutPlacements(date: date, entries: [], health: health, calendar: calendar,
                                             todayStays: todayStays) { resolver.label(near: $0, names: names) }
        let workouts = placements.standalone
        List(workouts) { item in WorkoutTimelineCard(item: item) }
            .overlay {
                if workouts.isEmpty { ContentUnavailableView("暂无可读取的训练", systemImage: "figure.run") }
            }
            .task(id: date) { await health.refreshIfNeeded() }
            .navigationTitle(date.formatted(.dateTime.month().day().weekday(.abbreviated)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { JournalLink(day: nil, date: date) } }
    }
}

extension WeeklyMemory {
    @MainActor
    static func make(anchor: Date, days: [RouteReviewDay], places: [RoutePlace], health: HealthWorkouts,
                     calendar: Calendar, names: RoutePlaceNames, resolver: PlaceResolver, now: Date) -> Self? {
        guard let week = calendar.dateInterval(of: .weekOfYear, for: anchor) else { return nil }
        let sessions: [Session] = health.isReady ? health.visibleWorkouts.compactMap { workout in
            guard week.start <= workout.start, workout.start < week.end,
                  let day = calendar.dateInterval(of: .day, for: workout.start),
                  let interval = workout.timing.interval(on: day),
                  let active = workout.timing.duration(on: day), active > 0 else { return nil }
            let entries = days.first { $0.date == day.start }?.entries ?? []
            let placement = WorkoutPlacement.resolve(timing: workout.timing, day: day,
                motion: workout.motion, entries: entries, choice: health.choices[workout.id]?.link(during: interval),
                placeName: { $0.visitName ?? resolver.label(near: $0.coordinate, names: names) })
            let stay = placement?.entry.stay
            return Session(id: workout.id, start: workout.start, end: workout.end, sport: workout.title,
                           visit: stay?.isCandidate == true ? nil : stay?.visitID)
        } : []
        return choose(week: week, now: now, places: places, sessions: sessions, calendar: calendar) { place in
            guard place.visits.contains(where: { $0.endedAt >= week.start && $0.startedAt < week.end }) else { return false }
            let name = place.visitName ?? resolver.label(near: place.coordinate, names: names)
            return name != nil && !names.snapshot.isJournalHome(near: place.coordinate, visitName: place.visitName)
                && names.category(for: place.coordinate) != .work
        }
    }
}

private struct WorkoutRoutePreview: View {
    let id: UUID
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.scenePhase) private var phase
    @State private var result: Result<[[CLLocationCoordinate2D]], Error>?
    @State private var retry = UUID()

    private struct Load: Hashable {
        let id: UUID
        let revision: UUID
        let retry: UUID
        let active: Bool
    }

    var body: some View {
        let load = Load(id: id, revision: health.detailRevision, retry: retry, active: phase == .active)
        VStack(alignment: .leading, spacing: 6) {
            if load.active {
                switch result {
                case let .success(lines) where !lines.isEmpty:
                    Text("全程训练路线").font(.caption.weight(.medium))
                    Map {
                        ForEach(lines.indices, id: \.self) { index in
                            MapPolyline(coordinates: lines[index]).stroke(RouteStyle.accent, lineWidth: 4)
                        }
                    }
                    .id(load)
                    .frame(height: 195)
                    .clipShape(.rect(cornerRadius: 10))
                    .accessibilityIdentifier("health-route-map")
                case .success, .failure:
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("重新读取路线") { retry = UUID() }
                case nil: ProgressView("正在读取训练路线")
                }
            }
        }
        .task(id: load) {
            result = nil
            guard load.active else { return }
            do {
                let lines = try await health.routeLines(for: id)
                guard !Task.isCancelled, health.detailRevision == load.revision else { return }
                result = .success(lines)
            } catch {
                guard !Task.isCancelled else { return }
                result = .failure(error)
            }
        }
    }

    private var message: String {
        if case .failure = result { return "暂时无法读取路线，请解锁后重试。" }
        return "暂无可读取的训练路线。可在同步完成后重试。"
    }
}

private struct TrainingDetails: View {
    let id: UUID
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.scenePhase) private var phase
    @State private var details: [String] = []

    var body: some View {
        VStack(alignment: .leading) {
            if phase == .active, !details.isEmpty {
                Text("全程 · " + details.joined(separator: " · "))
                    .accessibilityIdentifier("workout-details")
            }
        }
        .task(id: phase == .active ? health.detailRevision : nil) {
            details = []
            guard phase == .active else { return }
            let loaded = try? await health.trainingDetails(for: id)
            if !Task.isCancelled { details = loaded ?? [] }
        }
    }
}
