import Foundation

struct HealthPeriod: Hashable, Sendable {
    let start: Date
    let end: Date
    let previous: Date
    let count: Int
    let calendar: Calendar

    init?(range: ClosedRange<Date>, now: Date, calendar: Calendar) {
        let lower = calendar.startOfDay(for: range.lowerBound)
        guard let upper = calendar.dateInterval(of: .day, for: range.upperBound)?.end else { return nil }
        let completed = min(upper, calendar.startOfDay(for: now))
        guard let days = calendar.dateComponents([.day], from: lower, to: completed).day,
              (4...100).contains(days),
              let prior = calendar.date(byAdding: .day, value: -days, to: lower) else { return nil }
        start = lower
        end = completed
        previous = prior
        count = days
        self.calendar = calendar
    }

    // Join nearby stages, counting only their union. Retain the longest sleep ending each day.
    func nights(_ asleep: [DateInterval]) -> [Date: TimeInterval] {
        var nights: [Date: TimeInterval] = [:]
        var finish: Date?
        var duration: TimeInterval = 0
        func save() {
            guard let finish, finish >= previous, finish < end, duration >= 3 * 3600 else { return }
            let date = calendar.startOfDay(for: finish)
            nights[date] = max(nights[date] ?? 0, duration)
        }
        for span in asleep.sorted(by: { $0.start < $1.start }) where span.duration > 0 {
            if let last = finish, span.start.timeIntervalSince(last) > 90 * 60 {
                save()
                duration = 0
            }
            let covered = max(finish ?? span.start, span.start)
            duration += max(0, span.end.timeIntervalSince(covered))
            finish = max(finish ?? span.end, span.end)
        }
        save()
        return nights
    }

    func finding(sleep: [Date: TimeInterval], daylight: [Date: TimeInterval]) -> String? {
        for (values, label, threshold) in [(sleep, "主要睡眠", 30), (daylight, "日照", 15)] {
            let usable = values.filter { $0.value.isFinite && $0.value > 0 && $0.value <= 25 * 3600 }
            let recent = usable.filter { start <= $0.key && $0.key < end }
            let prior = usable.filter { previous <= $0.key && $0.key < start }
            let minimum = max(4, (count * 2 + 2) / 3)
            guard recent.count >= minimum, prior.count >= minimum else { continue }
            let current = recent.values.reduce(0, +) / Double(recent.count)
            let before = prior.values.reduce(0, +) / Double(prior.count)
            let difference = Int(((current - before) / 60).rounded())
            guard abs(difference) >= threshold else { continue }
            let direction = difference > 0 ? "多" : "少"
            return "本期日均\(label)比此前\(count)天\(direction)了\(abs(difference))分钟。两期分别有\(recent.count)天和\(prior.count)天记录。"
        }
        return nil
    }
}
