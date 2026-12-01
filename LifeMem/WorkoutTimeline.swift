import SwiftUI

struct DayWorkout: Identifiable {
    let workout: HealthWorkout
    let day: DateInterval
    let interval: DateInterval
    var id: UUID { workout.id }

    static func on(_ date: Date, among workouts: [HealthWorkout], calendar: Calendar) -> [Self] {
        guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
        return workouts.compactMap { workout in
            guard let interval = workout.timing.interval(on: day) else { return nil }
            return Self(workout: workout, day: day, interval: interval)
        }.sorted { ($0.interval.start, $0.workout.start) < ($1.interval.start, $1.workout.start) }
    }
}

struct WorkoutTimelineCard: View {
    let item: DayWorkout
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
                Text("来源 · \(item.workout.source)")
                Text("全程 · \(item.workout.metrics)")
                Text(item.workout.start..<item.workout.end, format: .interval.month().day().hour().minute())
            }
        }
        .font(.subheadline)
        .padding(.vertical, 6)
    }
}

struct WorkoutOnlyDay: View {
    let date: Date
    @Environment(\.calendar) private var calendar
    @Environment(HealthWorkouts.self) private var health

    var body: some View {
        let workouts = DayWorkout.on(date, among: health.workouts, calendar: calendar)
        List(workouts) { item in WorkoutTimelineCard(item: item) }
            .overlay {
                if workouts.isEmpty { ContentUnavailableView("暂无可读取的训练", systemImage: "figure.run") }
            }
            .navigationTitle(date.formatted(.dateTime.month().day().weekday(.abbreviated)))
            .navigationBarTitleDisplayMode(.inline)
    }
}
