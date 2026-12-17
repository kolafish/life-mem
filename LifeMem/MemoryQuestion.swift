import Foundation

struct MemoryScope: Equatable, Sendable {
    var window: DateInterval?
    var places: Set<RouteVisit.ID> = []

    var isEmpty: Bool { window == nil && places.isEmpty }

    func selected(in review: RouteReview) -> [RoutePlace] {
        guard !places.isEmpty else { return [] }
        return review.places.filter { place in place.visits.contains { places.contains($0.id) } }
    }
}

/// A temporarily unavailable archive (e.g. a permission sheet) cannot widen a query.
struct MemoryQuestionSession {
    var scope: MemoryScope
    var needsConfirmation = false
    private(set) var reviewID: UUID?

    mutating func update(_ id: UUID?) {
        guard let id else { return }
        if let reviewID, id != reviewID { labelsChanged() }
        reviewID = id
    }

    mutating func labelsChanged() {
        if !scope.isEmpty { needsConfirmation = true }
    }

    mutating func clear() {
        scope = MemoryScope()
        needsConfirmation = false
    }
}

/// Transient. The UI owns the conversation, not the database or Siri.
struct MemoryQuestion {
    enum Channel { case app, siri }
    let id = UUID()
    let text: String
    let now: Date
    let calendar: Calendar
    var channel: Channel = .app
    var scope = MemoryScope()
}

struct MemoryQuestionPlan: Equatable {
    enum Metric: Hashable { case count, days, duration, latest, latestDuration }

    struct Lookup: Equatable {
        var term = ""
        var filter: MemorySearchFilter = .all
        var notesOnly = false
        var photoVoiceOnly = false
        var lastVisitOnly = false
    }

    var scope: MemoryScope
    var metrics: Set<Metric> = []
    var lookup: Lookup?

    // Empty scope means all places in ordinary search. Never widen a failed
    // place selection or a request for the latest visit into a global lookup.
    func accepts(_ places: [RoutePlace]) -> Bool {
        guard !metrics.isEmpty || lookup != nil else { return false }
        if scope.places.isEmpty {
            return metrics.isEmpty && lookup?.lastVisitOnly == false && places.isEmpty
        }
        return Set(places.map(\.id)) == scope.places
    }
}

struct MemoryQuestionPlace: Identifiable, Equatable {
    let id: RouteVisit.ID
    let name: String
    var aliases: [String] = []
    var labels: [String] { [name] + aliases }
}

enum MemoryQuestionResolution {
    case ready(MemoryQuestionPlan)
    case choose(MemoryQuestionPlan, [MemoryQuestionPlace])
    case clarify(String)
    case unsupported(String)
    case noPlace
}

struct MemoryVisitReport {
    let arrivals: [RouteVisit]
    let stats: VisitStats

    init(visits: [RouteVisit], window: DateInterval?, calendar: Calendar) {
        let query = MemoryQuery(window: window)
        arrivals = visits.filter { query.includes($0.startedAt) }.sorted { $0.startedAt > $1.startedAt }
        stats = Self.statistics(visits, window: window, calendar: calendar)
    }

    static func statistics(_ selected: [RouteVisit], window: DateInterval?, calendar: Calendar) -> VisitStats {
        // The supplied visits already belong to the selected places.
        let group = UUID()
        let rows = selected.map {
            MemoryVisit(place: group, arrival: $0.startedAt, departure: $0.endedAt, observed: $0.observedSpans)
        }
        return VisitStats(visits: rows, query: .init(window: window), calendar: calendar)
    }
}

struct MemoryAnswer {
    let requestID: UUID
    let reviewID: UUID
    let plan: MemoryQuestionPlan
    let visits: MemoryVisitReport?
    let records: [MemorySearchResult]
}

enum MemoryQuestionOutcome {
    case answer(MemoryAnswer)
    case noMatch
    case needsForeground
    case blocked
}
