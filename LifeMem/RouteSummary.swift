import Foundation
import SwiftData

struct DailySummary: Codable, Sendable {
    let date: Date
    let movement: [DateInterval]
    let stays: [StayEvent]

    let sensorIntervals: [DateInterval]

    var movingDuration: TimeInterval { movement.reduce(0) { $0 + $1.duration } }

    init(date: Date, inferredStay: StayEvent) {
        self.date = date
        movement = []
        stays = [inferredStay]
        sensorIntervals = inferredStay.sensorCoverage
    }

    init(day: RouteReviewDay) {
        date = day.date
        movement = day.movementIntervals
        stays = day.stays
        sensorIntervals = day.gpsCoverage + day.entries.flatMap { entry in
            entry.stay?.sensorCoverage ?? entry.segments.flatMap(\.sensorIntervals)
        }
    }

    init(date: Date, combining summaries: [DailySummary], excluding incorporated: Set<PersistentIdentifier>) {
        self.date = date
        sensorIntervals = summaries.flatMap(\.sensorIntervals)
        movement = summaries.flatMap(\.movement)
        stays = summaries.flatMap(\.stays).filter { !incorporated.contains($0.visitID) }
    }
}

struct RouteSummaryRecord: Codable, Sendable {
    let days: [DailySummary]
    let visits: [RouteVisit]
    let journeys: [RouteJourney]

    var boundary: AutomaticVisitBoundary? = nil

    fileprivate var hasValidTimes: Bool {
        days.allSatisfy { day in
            day.movement.allSatisfy { $0.duration.isFinite && $0.duration >= 0 } &&
                day.stays.allSatisfy { $0.duration.isFinite && $0.duration >= 0 }
        } && visits.allSatisfy { $0.startedAt <= $0.endedAt } &&
            journeys.allSatisfy { $0.duration.isFinite && $0.duration > 0 }
    }
}

struct RouteSummary: Sendable {
    let id = UUID()
    let days: [DailySummary]
    let recall: VisitRecallIndex
    let places: [RoutePlace]
    let journeys: [RouteJourney]

    init(review: RouteReview) {
        days = review.days.map(DailySummary.init(day:))
        places = review.places
        recall = VisitRecallIndex(places: places)
        journeys = review.journeys
    }

    init(records: [RouteSummaryRecord], calendar: Calendar = .current) {
        let resolved = ResolvedVisitGaps(records.compactMap { item in
            item.boundary.map { ($0, item.visits) }
        }, calendar: calendar)
        let confirmed = resolved.gaps.filter(\.isConfirmed)
        let extra = confirmed.flatMap { visit in
            visit.dailyInferredStays(calendar: calendar).map { DailySummary(date: $0.0, inferredStay: $0.1) }
        }
        let byDate = Dictionary(grouping: records.flatMap(\.days) + extra, by: \.date)
        days = byDate.keys.sorted(by: >).map { DailySummary(date: $0, combining: byDate[$0, default: []], excluding: resolved.incorporated) }
        places = RoutePlace.group(resolved.placeVisits(records.flatMap(\.visits)), within: SegmentBuilder.stayRadius)
        recall = VisitRecallIndex(places: places)
        let edges = ConfirmedVisitEdges(visits: confirmed)
        journeys = resolved.journeys(records.flatMap { item in
            item.journeys.map { (item.boundary?.routeID, edges.applying(to: $0, boundary: item.boundary)) }
        })
    }
}

actor RouteSummaryIndex {
    // Increment when the stored fields or the segmentation and projection rules change.
    private static let version = 17

    private struct Index: Codable {
        let version: Int
        let calendar: Calendar
        let records: [RouteReviewRevision.RouteVersion: RouteSummaryRecord]
    }

    private let file: URL
    private var excludedRoutes: Set<UUID> = []
    private lazy var index: Index? = {
        guard let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(Index.self, from: data),
              decoded.version == Self.version else { return nil }
        return Index(version: decoded.version, calendar: decoded.calendar, records: decoded.records.filter { $0.value.hasValidTimes })
    }()

    init(file: URL) {
        self.file = file
    }

    func records(for revision: RouteReviewRevision) -> [RouteReviewRevision.RouteVersion: RouteSummaryRecord] {
        guard let index, index.version == Self.version, index.calendar == revision.calendar else { return [:] }
        return revision.routes.filter { !excludedRoutes.contains($0.id) }.reduce(into: [:]) { $0[$1] = index.records[$1] }
    }

    func save(
        _ records: [RouteReviewRevision.RouteVersion: RouteSummaryRecord],
        for revision: RouteReviewRevision, after delay: Duration = .zero
    ) async {
        if delay > .zero {
            do { try await Task.sleep(for: delay) } catch { return }
        }
        guard !Task.isCancelled else { return }
        let records = records.filter { !excludedRoutes.contains($0.key.id) }
        if let index, index.version == Self.version, index.calendar == revision.calendar,
           index.records.keys == records.keys { return }
        let updated = Index(version: Self.version, calendar: revision.calendar, records: records)
        do {
            try write(updated)
        } catch {
            // The cache is optional and a later load can reconstruct a failed write.
        }
    }

    func prepareToDelete(routeIDs: Set<UUID>) throws {
        excludedRoutes.formUnion(routeIDs)
        do {
            if let current = index {
                let retained = current.records.filter { !excludedRoutes.contains($0.key.id) }
                try write(Index(version: current.version, calendar: current.calendar, records: retained))
            } else {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                }
            }
        } catch {
            excludedRoutes.subtract(routeIDs)
            throw error
        }
    }

    func cancelDeletion(routeIDs: Set<UUID>) {
        excludedRoutes.subtract(routeIDs)
    }

    private func write(_ updated: Index) throws {
        let data = try JSONEncoder().encode(updated)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        index = updated
    }
}

actor ArchiveSummaryReader {
    private var pendingSave: Task<Void, Never>?
    private var lastCalendar: Calendar?
    private var records: [RouteReviewRevision.RouteVersion: RouteSummaryRecord] = [:]

    func load(_ revision: RouteReviewRevision, container: ModelContainer, index: RouteSummaryIndex) async throws -> RouteSummary? {
        pendingSave?.cancel()
        let disk = await index.records(for: revision)
        try Task.checkCancellation()
        let context = ModelContext(container)
        if lastCalendar != revision.calendar { records = [:] }
        lastCalendar = revision.calendar
        var updated = [RouteReviewRevision.RouteVersion: RouteSummaryRecord]()
        for version in revision.routes {
            try Task.checkCancellation()
            if let cached = records[version] ?? disk[version] {
                updated[version] = cached
                continue
            }
            let id = version.id
            var query = FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })
            query.fetchLimit = 1
            guard let route = try context.fetch(query).first, RouteReviewRevision.RouteVersion(route) == version else { return nil }
            updated[version] = RouteReview.summaryRecord(for: route, calendar: revision.calendar)
        }
        try Task.checkCancellation()
        records = updated
        let summary = RouteSummary(records: revision.routes.compactMap { updated[$0] }, calendar: revision.calendar)
        try Task.checkCancellation()
        pendingSave = Task { [updated] in await index.save(updated, for: revision, after: .seconds(1)) }
        return summary
    }
}
