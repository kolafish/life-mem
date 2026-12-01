import SwiftUI

struct DayWorkout: Identifiable {
    let workout: HealthWorkout
    let day: DateInterval
    let interval: DateInterval
    var id: UUID { workout.id }
    var placement: WorkoutPlacement?

    static func on(_ date: Date, among workouts: [HealthWorkout], calendar: Calendar) -> [Self] {
        guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
        return workouts.compactMap { workout in
            guard let interval = workout.timing.interval(on: day) else { return nil }
            return Self(workout: workout, day: day, interval: interval)
        }.sorted { ($0.interval.start, $0.workout.start) < ($1.interval.start, $1.workout.start) }
    }
}

@MainActor
struct DayWorkoutPlacements {
    var standalone: [DayWorkout] = []
    var attached: [RouteReviewEntry.ID: [DayWorkout]] = [:]

    init(date: Date, entries: [RouteReviewEntry], health: HealthWorkouts, calendar: Calendar) {
        for var item in DayWorkout.on(date, among: health.visibleWorkouts, calendar: calendar) {
            let choice = health.choices[item.id]?.link(during: item.interval)
            if let match = WorkoutPlacement.resolve(timing: item.workout.timing, day: item.day,
                                                    motion: item.workout.motion, entries: entries, choice: choice) {
                item.placement = match
                attached[match.entry.id, default: []].append(item)
            } else {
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

    private var metrics: String {
        if item.interval.start == item.workout.start && item.interval.end == item.workout.end {
            return item.workout.metrics
        }
        if let duration = item.workout.timing.duration(on: item.day) { return "当天训练 · \(routeDuration(duration))" }
        return "跨日训练 · 全程 \(routeDuration(item.workout.duration))"
    }

    var body: some View {
        let time = clockRange(item.interval.start, item.interval.end)
        VStack(alignment: .leading, spacing: 6) {
            Button { expanded.toggle() } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(item.workout.title, systemImage: "figure.run").font(.headline)
                        Text(time)
                        Text(metrics)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(RouteRowButtonStyle())
            .accessibilityLabel("\(item.workout.title)，\(time)，\(metrics)")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            .accessibilityIdentifier("workout-card")
            if expanded {
                if let placement = item.placement, let routeDay {
                    let title = routeDay.title(for: placement.entry) { resolver.label(near: $0, names: names) }
                    Text("已关联 · \(title)")
                    if placement.entry.stay == nil {
                        ForEach(placement.observed, id: \.self) { span in
                            Text("匹配的移动时段 · \(clockRange(span.start, span.end))")
                        }
                    }
                }
                Text("来源 · \(item.workout.source)")
                Text("全程 · \(item.workout.metrics)")
                Text(item.workout.start..<item.workout.end, format: .interval.month().day().hour().minute())
                if let routeDay, routeDay.entries.contains(where: { $0.workoutTarget != nil }) {
                    Button(item.placement == nil ? "关联到…" : "更改关联") { choosesEntry = true }
                        .frame(minHeight: 44)
                }
            }
        }
        .font(.subheadline)
        .padding(.vertical, 6)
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

struct WorkoutOnlyDay: View {
    let date: Date
    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health

    var body: some View {
        let workouts = DayWorkout.on(date, among: health.visibleWorkouts, calendar: calendar)
        List(workouts) { item in WorkoutTimelineCard(item: item) }
            .overlay {
                if workouts.isEmpty { ContentUnavailableView("暂无可读取的训练", systemImage: "figure.run") }
            }
            .task(id: date) { await health.refresh() }
            .navigationTitle(date.formatted(.dateTime.month().day().weekday(.abbreviated)))
            .navigationBarTitleDisplayMode(.inline)
    }
}
