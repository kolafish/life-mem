import Foundation

/// The end of a user's selected calendar range is exclusive.
struct MemoryQuery: Equatable, Sendable {
    var term = ""
    var filter: MemorySearchFilter = .all
    var window: DateInterval?
    var places: Set<UUID> = []
    var limit = 20

    func includes(_ instant: Date) -> Bool {
        guard let window else { return true }
        return window.start <= instant && instant < window.end
    }

    func includes(place: UUID) -> Bool { places.isEmpty || places.contains(place) }
}

enum MemoryCoverage: Equatable, Sendable {
    case unavailable
    case partial(DateInterval)
    case complete
}

struct MemoryPage<Value> {
    struct Cursor: Equatable {
        let query: MemoryQuery
        let generation: UUID
        let offset: Int
    }

    let values: [Value]
    let next: Cursor?
    let coverage: MemoryCoverage

    static func slice(_ all: [Value], query: MemoryQuery, generation: UUID, after cursor: Cursor? = nil) -> Self? {
        if let cursor, cursor.query != query || cursor.generation != generation { return nil }
        let start = cursor?.offset ?? 0
        guard start >= 0, start <= all.count, query.limit > 0 else { return nil }
        let end = start + min(query.limit, all.count - start)
        let next = end < all.count ? Cursor(query: query, generation: generation, offset: end) : nil
        return Self(values: Array(all[start..<end]), next: next, coverage: .complete)
    }
}

/// A source key may occur on several days. Keep the full destination for navigation.
struct MemoryHit: Equatable {
    let destination: MemorySearchResult.ID
    let snippet: String
    let start: Date

    init(_ result: MemorySearchResult) {
        destination = result.id
        snippet = result.snippet
        start = result.start
    }
}

struct MemoryVisit: Equatable, Sendable {
    let place: UUID
    let arrival: Date
    let departure: Date
    let observed: [DateInterval]?

    func duration(in window: DateInterval?) -> TimeInterval {
        let start = max(arrival, window?.start ?? arrival)
        let end = min(departure, window?.end ?? departure)
        guard start < end else { return 0 }
        guard let observed else { return end.timeIntervalSince(start) }
        var cursor = start
        var seconds: TimeInterval = 0
        for span in observed.sorted(by: { $0.start < $1.start }) {
            let lower = max(cursor, span.start)
            let upper = min(end, span.end)
            if lower < upper {
                seconds += upper.timeIntervalSince(lower)
                cursor = upper
            }
        }
        return seconds
    }
}

struct VisitStats: Equatable, Sendable {
    let count: Int
    let days: Int
    let duration: TimeInterval
    let latest: Date?

    /// Input is one row per eligible arrival, before joining photos or notes.
    init(visits: [MemoryVisit], query: MemoryQuery, calendar: Calendar) {
        var dates: Set<Date> = []
        var seconds: TimeInterval = 0
        var arrivals = 0
        var last: Date?
        for visit in visits where query.includes(place: visit.place) {
            seconds += visit.duration(in: query.window)
            guard query.includes(visit.arrival) else { continue }
            dates.insert(calendar.startOfDay(for: visit.arrival))
            arrivals += 1
            last = max(last ?? visit.arrival, visit.arrival)
        }
        count = arrivals
        days = dates.count
        duration = seconds
        latest = last
    }
}
