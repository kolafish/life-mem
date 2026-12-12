import Foundation

struct CalendarMatch: Equatable {
    let identifier: String
    let title: String
    let time: DateInterval
    let distance: Double?
    let location: String
    var excluded = false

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
