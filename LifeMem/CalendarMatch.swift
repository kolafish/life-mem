import Foundation

struct CalendarMatch: Equatable {
    let identifier: String
    let title: String
    let time: DateInterval
    let distance: Double?
    let location: String
    var excluded = false

    // The two daily slices of an overnight stay can share one RouteMemory.
    static func isSingleDay(_ key: RouteMemoryKey, stay: StayEvent, day: RouteReviewDay, calendar: Calendar) -> Bool {
        guard let interval = calendar.dateInterval(of: .day, for: day.date),
              stay.startedAt >= interval.start, stay.endedAt <= interval.end,
              day.photoContext.dates[key]?.allSatisfy({ interval.start <= $0 && $0 < interval.end }) != false
        else { return false }
        return [stay.fullAnchor, key.anchor].compactMap { $0 }.allSatisfy {
            $0.start >= interval.start && $0.end <= interval.end
        }
    }

    static func suggestion(for window: DateInterval, place: String?, events: [Self]) -> Self? {
        let matches = events.filter { event in
            guard !event.excluded, !event.title.isEmpty, event.time.duration > 0,
                  let overlap = window.intersection(with: event.time),
                  overlap.duration >= max(600, event.time.duration * 0.8) else { return false }
            if let distance = event.distance { return distance <= 150 && distance >= 0 }
            guard let place, place.count >= 2 else { return false }
            return event.location == place
        }
        return matches.count == 1 ? matches.first : nil
    }
}
