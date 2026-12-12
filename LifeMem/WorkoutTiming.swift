import Foundation

struct WorkoutTiming: Hashable, Sendable {
    let start: Date
    let end: Date
    let duration: TimeInterval
    let active: [DateInterval]?

    init(start: Date, end: Date, duration: TimeInterval, transitions: [(time: Date, paused: Bool)] = []) {
        self.start = start
        self.end = max(start, end)
        self.duration = max(0, duration)
        var since: Date? = start
        var spans: [DateInterval] = []
        for change in transitions.sorted(by: { $0.time < $1.time }) where change.time >= start && change.time <= end {
            if change.paused, let from = since {
                if from < change.time { spans.append(DateInterval(start: from, end: change.time)) }
                since = nil
            } else if !change.paused && since == nil {
                since = change.time
            }
        }
        if let since, since < end { spans.append(DateInterval(start: since, end: end)) }
        // Some sources provide a shorter duration without specifying when the workout paused.
        let measured = spans.reduce(0) { $0 + $1.duration }
        active = abs(measured - duration) <= 1 ? spans : nil
    }

    func days(in calendar: Calendar) -> [Date] {
        var date = calendar.startOfDay(for: start)
        var result = [date]
        while let next = calendar.dateInterval(of: .day, for: date)?.end, next > date, next < end {
            result.append(next)
            date = next
        }
        return result
    }

    func interval(on day: DateInterval) -> DateInterval? {
        if start == end { return day.start <= start && start < day.end ? DateInterval(start: start, duration: 0) : nil }
        let from = max(start, day.start), to = min(end, day.end)
        return from < to ? DateInterval(start: from, end: to) : nil
    }

    func duration(on day: DateInterval) -> TimeInterval? {
        if day.start <= start && end <= day.end { return duration }
        return active?.reduce(0) { $0 + ($1.intersection(with: day)?.duration ?? 0) }
    }
}
