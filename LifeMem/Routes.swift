import CoreLocation
import Foundation
import SwiftData

struct RouteReviewRevision: Hashable, Sendable {
    struct RouteVersion: Hashable, Codable, Sendable {
        let id: UUID
        let pointCount: Int
        let visitRevision: UUID?
        let endedAtRest: Bool?
        let isAutomatic: Bool?
        let isFinished: Bool
        let arrivalDecision: String?
        let arrivalName: String?
        let sessionStart: Date?
        let previousRoute: UUID?

        init(_ route: RecordedRoute) {
            id = route.id
            pointCount = route.pointCount
            visitRevision = route.visitRevision
            endedAtRest = route.endedAtRest
            isAutomatic = route.isAutomatic
            isFinished = route.isFinished
            arrivalDecision = route.arrivalDecision
            arrivalName = route.arrivalName
            sessionStart = route.automaticSessionStart
            previousRoute = route.previousAutomaticRouteID
        }
    }

    let calendar: Calendar
    let routes: [RouteVersion]

    init(calendar: Calendar, routes: [RecordedRoute]) {
        // Freeze the effective settings before storing a key built from an autoupdating calendar.
        var resolved = Calendar(identifier: calendar.identifier)
        resolved.locale = calendar.locale.map { Locale(identifier: $0.identifier) }
        resolved.timeZone = TimeZone(identifier: calendar.timeZone.identifier) ?? calendar.timeZone
        resolved.firstWeekday = calendar.firstWeekday
        resolved.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        self.calendar = resolved
        self.routes = routes.map(RouteVersion.init)
    }
}

@MainActor
final class RouteReviewCache {
    private var keepsTodaySlices = false
    private var revision: RouteReviewRevision?
    private var contributionCalendar: Calendar?
    private var contributions: [RouteReviewRevision.RouteVersion: RouteReview.Contribution] = [:]
    private var snapshot: RouteReview?
    private var dayNeighbors: (date: Date, revision: RouteReviewRevision, owners: Set<UUID>)?

    private var archiveKey: RouteReviewRevision?
    struct VisitVersion: Hashable {
        let id: UUID
        let received: Date
        let revision: UUID?

        init(_ visit: RecordedVisit) {
            id = visit.id
            received = visit.receivedAt
            revision = visit.editRevision
        }
    }
    private var visitVersions: [VisitVersion] = []
    private var archiveSnapshot: RouteReview?

    func archiveDay(routes: [RecordedRoute], visits: [RecordedVisit], date: Date, calendar: Calendar) -> RouteReview {
        let day = calendar.dateInterval(of: .day, for: date)!
        let start = day.start.addingTimeInterval(-ArrivalMotion.maximumResumption)
        let end = day.end.addingTimeInterval(ArrivalMotion.maximumResumption)
        let inside = routes.filter { start <= $0.startedAt && $0.startedAt < end }
        let outside = routes.filter { $0.startedAt < start || $0.startedAt >= end }
        let revision = RouteReviewRevision(calendar: calendar, routes: outside)
        if dayNeighbors?.date != day.start || dayNeighbors?.revision != revision {
            let ids = try? adjacentOwners(in: outside, from: start, to: end, calendar: calendar)
            dayNeighbors = (day.start, revision, ids ?? Set(outside.map(\.id)))
        }
        let subset = inside + outside.filter { dayNeighbors?.owners.contains($0.id) == true }
        let nearby = visits.filter { ($0.arrivalDate ?? $0.receivedAt) <= end && ($0.departureDate ?? $0.receivedAt) >= start }
        return archive(routes: subset, visits: nearby, calendar: calendar)
    }

    func recall(beforeDay date: Date, routes: [RecordedRoute], visits: [RecordedVisit], including recent: RouteReview, calendar: Calendar) -> VisitRecallIndex {
        let cutoff = calendar.startOfDay(for: date).addingTimeInterval(-ArrivalMotion.maximumResumption)
        let older = archive(routes: routes.filter { $0.startedAt < cutoff },
                            visits: visits.filter { ($0.arrivalDate ?? $0.receivedAt) < cutoff }, calendar: calendar)
        let recentVisits = recent.places.flatMap(\.visits)
        let currentIDs = Set(recentVisits.map(\.id))
        let past = older.places.flatMap(\.visits).filter { $0.endedAt < cutoff && !currentIDs.contains($0.id) }
        return VisitRecallIndex(places: RoutePlace.group(past + recentVisits, within: SegmentBuilder.stayRadius))
    }

    func archive(routes: [RecordedRoute], visits: [RecordedVisit], calendar: Calendar) -> RouteReview {
        let key = RouteReviewRevision(calendar: calendar, routes: routes)
        let versions = visits.map(VisitVersion.init)
        if archiveKey == key, versions == visitVersions, let archiveSnapshot { return archiveSnapshot }
        let result = RouteReview(archive: routes, visits: visits, calendar: key.calendar)
        archiveKey = key
        visitVersions = versions
        archiveSnapshot = result
        return result
    }

    func review(routes: [RecordedRoute], calendar: Calendar) -> RouteReview {
        let current = RouteReviewRevision(calendar: calendar, routes: routes)
        if revision == current, let snapshot { return snapshot }
        selectCalendar(current.calendar)

        var retained: [RouteReviewRevision.RouteVersion: RouteReview.Contribution] = [:]
        let ordered = zip(routes, current.routes).map { route, version in
            let value = contributions[version] ?? RouteReview.contribution(for: route, calendar: current.calendar, keepsTodaySlices: keepsTodaySlices)
            retained[version] = value
            return value
        }
        let result = RouteReview(contributions: ordered, calendar: current.calendar)
        contributions = retained
        revision = current
        snapshot = result
        return result
    }

    func day(routes: [RecordedRoute], containing date: Date, calendar: Calendar) -> RouteReview {
        let midnight = calendar.startOfDay(for: date)
        let end = calendar.dateInterval(of: .day, for: midnight)?.end ?? midnight
        let sameDay = routes.filter { midnight <= $0.startedAt && $0.startedAt < end }
        let outside = routes.filter { $0.startedAt < midnight || $0.startedAt >= end }
        let surrounding = RouteReviewRevision(calendar: calendar, routes: outside)
        if dayNeighbors?.date != midnight || dayNeighbors?.revision != surrounding {
            let owners = try? adjacentOwners(in: outside, from: midnight, to: end, calendar: surrounding.calendar)
            dayNeighbors = (midnight, surrounding, owners ?? Set(outside.map(\.id)))
        }
        var subset = sameDay + outside.filter { dayNeighbors?.owners.contains($0.id) == true }
        let included = Set(subset.map(\.id))
        let linked = Set(subset.compactMap(\.previousAutomaticRouteID)).subtracting(included)
        subset += outside.filter { linked.contains($0.id) }
        return review(routes: legacyOwners(of: subset, among: routes), calendar: calendar)
    }

    /// A route can start well before its first usable fix. Bound the lookup with actual
    /// observations on either side, keeping all overlapping routes and ties in that window.
    private func adjacentOwners(in routes: [RecordedRoute], from start: Date, to end: Date, calendar: Calendar) throws -> Set<UUID> {
        let ids = routes.map(\.id)
        guard routes.count > 2, let context = routes.first?.modelContext else { return Set(ids) }
        selectCalendar(calendar)

        func bound(at edge: Date, before: Bool) throws -> Date? {
            let predicate: Predicate<RoutePoint> = before
                ? #Predicate { $0.timestamp < edge && ($0.route.flatMap { ids.contains($0.id) } ?? false) }
                : #Predicate { $0.timestamp >= edge && ($0.route.flatMap { ids.contains($0.id) } ?? false) }
            var descriptor = FetchDescriptor(predicate: predicate,
                sortBy: [SortDescriptor(\.timestamp, order: before ? .reverse : .forward)])
            descriptor.fetchLimit = 1
            guard let route = try context.fetch(descriptor).first?.route else { return edge }
            let version = RouteReviewRevision.RouteVersion(route)
            let source = contributions[version] ?? RouteReview.contribution(for: route, calendar: calendar, keepsTodaySlices: keepsTodaySlices)
            contributions[version] = source
            // An unusable nearest raw fix may be beyond its route's filtered endpoint.
            // If the entire route is unusable, let the full projection find the neighbor.
            let endpoints = source.spans.flatMap { [$0.first.timestamp, $0.last.timestamp] }
            return before ? endpoints.filter { $0 < edge }.max() : endpoints.filter { $0 >= edge }.min()
        }

        guard let lower = try bound(at: start, before: true), let upper = try bound(at: end, before: false)
        else { return Set(ids) }
        let points = try context.fetch(FetchDescriptor<RoutePoint>(predicate: #Predicate {
            $0.timestamp >= lower && $0.timestamp <= upper && ($0.route.flatMap { ids.contains($0.id) } ?? false)
        }))
        var owners = Set(points.compactMap { $0.route?.id })
        // A saved gap can outlive the observations that currently border this day.
        let past = Date.distantPast
        let accounts = try context.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate {
            (($0.gapStart ?? past) >= start && ($0.gapStart ?? past) < end) ||
            (($0.gapEnd ?? past) >= start && ($0.gapEnd ?? past) < end)
        }))
        for account in accounts {
            if let id = account.owner?.id { owners.insert(id) }
            if let id = account.previous?.id { owners.insert(id) }
        }
        return owners
    }

    func today(routes: [RecordedRoute], now: Date, calendar: Calendar, places: RoutePlaceSnapshot,
               activeSession: Date?) -> (review: RouteReview, stays: [TodayPlaceStay]) {
        if !keepsTodaySlices {
            keepsTodaySlices = true
            contributions.removeAll()
            revision = nil
        }
        let review = day(routes: routes, containing: now, calendar: calendar)
        var slices = Dictionary(uniqueKeysWithValues: contributions.map { ($0.key.id, $0.value.todaySlices) })
        var stays = TodayPlaceStay.project(routes: routes, now: now, calendar: calendar, places: places,
                                           activeSession: activeSession) { route in
            if let cached = slices[route.id] { return cached }
            let earlier = RouteReview.contribution(for: route, calendar: calendar, keepsTodaySlices: true).todaySlices
            slices[route.id] = earlier
            return earlier
        }
        if let last = stays.indices.last, stays[last].end == nil, let id = stays[last].visitID,
           let disposition = review.visitDecisions[id] {
            switch disposition {
            case .ignored: stays.removeLast()
            case let .visit(start): stays[last].startedAt = start
            }
        }
        return (review, stays)
    }

    func detail(for route: RecordedRoute, among routes: [RecordedRoute], calendar: Calendar) -> RouteReview {
        let source = RouteReview.contribution(for: route, calendar: calendar)
        let related = legacyOwners(of: [route], among: routes)
        guard related.count > 1 else { return RouteReview(contributions: [source], calendar: calendar) }
        let context = related.map { $0.id == route.id ? source : RouteReview.contribution(for: $0, calendar: calendar) }
        return RouteReview(contributions: [source], calendar: calendar, keyContext: context)
    }

    // Only the frozen layout reader uses historical ownership links. Load its connected
    // records once and let the historical projection resolve all versions of the rows.
    private func legacyOwners(of selected: [RecordedRoute], among routes: [RecordedRoute]) -> [RecordedRoute] {
        let known = Dictionary(uniqueKeysWithValues: routes.map { ($0.id, $0) })
        var neighbors: [UUID: [UUID]] = [:]
        for route in routes {
            if let previous = route.previousAutomaticRouteID {
                neighbors[route.id, default: []].append(previous)
                neighbors[previous, default: []].append(route.id)
            }
        }
        var result = selected
        var seen = Set(selected.map(\.id))
        var i = 0
        while i < result.count {
            for id in neighbors[result[i].id, default: []] where seen.insert(id).inserted {
                if let route = known[id] { result.append(route) }
            }
            i += 1
        }
        return result
    }

    func summaries(
        for routes: [RecordedRoute],
        revision: RouteReviewRevision,
        indexed: [RouteReviewRevision.RouteVersion: RouteSummaryRecord]
    ) -> [RouteReviewRevision.RouteVersion: RouteSummaryRecord] {
        selectCalendar(revision.calendar)
        let active = Set(revision.routes)
        contributions = contributions.filter { active.contains($0.key) }
        return zip(routes, revision.routes).reduce(into: indexed) { records, pair in
            let (route, version) = pair
            guard records[version] == nil else { return }
            let contribution = contributions[version] ?? RouteReview.contribution(for: route, calendar: revision.calendar, keepsTodaySlices: keepsTodaySlices)
            contributions[version] = contribution
            records[version] = contribution.summary
        }
    }

    func visits(
        for routes: [RecordedRoute],
        revision: RouteReviewRevision,
        indexed: [RouteReviewRevision.RouteVersion: RouteSummaryRecord]
    ) -> [RouteVisit] {
        selectCalendar(revision.calendar)
        return zip(routes, revision.routes).flatMap { route, version in
            if let indexed = indexed[version] { return indexed.visits }
            let contribution = contributions[version] ?? RouteReview.contribution(for: route, calendar: revision.calendar, keepsTodaySlices: keepsTodaySlices)
            contributions[version] = contribution
            return contribution.visits
        }
    }

    private func selectCalendar(_ calendar: Calendar) {
        if contributionCalendar != calendar {
            contributions.removeAll()
            contributionCalendar = calendar
        }
    }
}

struct RouteReview {
    let id = UUID()
    static let placeRadius: CLLocationDistance = 100

    let days: [RouteReviewDay]
    let places: [RoutePlace]
    let journeys: [RouteJourney]

    fileprivate let visitDecisions: [PersistentIdentifier: ResolvedVisitGaps.VisitDecision]

    fileprivate struct Contribution {
        let routeID: UUID
        var retainedKeys: [EarlierRouteLayout: Set<String>] = [:]
        var earlierLayouts: [EarlierRouteLayout: () -> Contribution] = [:]
        var spans: [TimelineGap.Span] = []
        var annotatedKeys: Set<String> = []
        var approachKeys: Set<RouteMemoryKey> = []
        var anchoredMemories: [RouteMemoryKey] = []
        var savedGaps: [TimelineGap] = []
        var todaySlices: [SegmentBuilder.Slice<PersistentIdentifier>] = []
        var boundary: AutomaticVisitBoundary?
        var entriesByDay: [Date: [RouteReviewEntry]] = [:]
        var visits: [RouteVisit] = []
        var journeys: [RouteJourney] = []

        var summary: RouteSummaryRecord {
            let days = entriesByDay.map { date, entries in
                DailySummary(day: RouteReviewDay(date: date, entries: entries))
            }
            return RouteSummaryRecord(days: days, visits: visits, journeys: journeys, boundary: boundary)
        }
    }

    init(routes: [RecordedRoute], calendar: Calendar) {
        self.init(contributions: routes.map { Self.contribution(for: $0, calendar: calendar) }, calendar: calendar)
    }

    fileprivate init(contributions: [Contribution], calendar: Calendar, keyContext: [Contribution]? = nil,
                     usesStopgapRules: Bool = true) {
        var entriesByDay: [Date: [(UUID?, RouteReviewEntry)]] = [:]
        let resolved = ResolvedVisitGaps(contributions.compactMap { item in
            item.boundary.map { ($0, item.visits) }
        }, calendar: calendar, usesStopgapRules: usesStopgapRules)
        visitDecisions = resolved.visitDecisions
        // Link the source trip keys before projecting joined drives into individual days.
        let keyResolver = keyContext.map { sources in
            ResolvedVisitGaps(sources.compactMap { item in item.boundary.map { ($0, item.visits) } },
                              calendar: calendar, usesStopgapRules: usesStopgapRules)
        } ?? resolved
        let routes = (keyContext ?? contributions).compactMap { item -> (UUID, [RouteReviewEntry])? in
            guard let id = item.boundary?.routeID else { return nil }
            return (id, item.entriesByDay.values.flatMap { $0 }.filter { $0.kind == .trip })
        }
        var sharedKeys = keyResolver.sharedTripKeys(routes)
        // A drive can span several route records. When a later record gains a stop,
        // its shortened approach and the preceding legs need a new shared owner.
        let sources = keyContext ?? contributions
        let approaches = sources.flatMap(\.approachKeys).sorted { $0.value < $1.value }
        var shortened: [RouteMemoryKey: RouteMemoryKey] = [:]
        for approach in approaches {
            if let root = sharedKeys[approach] { shortened[root] = approach }
        }
        if !shortened.isEmpty {
            sharedKeys = sharedKeys.mapValues { shortened[$0] ?? $0 }
            sharedKeys.merge(shortened) { _, later in later }
        }
        let inferred = resolved.gaps
        let edges = ConfirmedVisitEdges(visits: inferred)
        // Resolve continuity using the displayed rows, including stays that replace several records.
        var owners: [RouteReviewEntry.ID: (first: UUID, last: UUID)] = [:]
        var pauseSpansByDay: [Date: [PersistentIdentifier: [DateInterval]]] = [:]
        for contribution in contributions {
            for (date, entries) in contribution.entriesByDay {
                entriesByDay[date, default: []] += entries.compactMap { entry in
                    if let stay = entry.stay, resolved.incorporated.contains(stay.visitID) {
                        if !entry.observedPauseSpans.isEmpty {
                            pauseSpansByDay[date, default: [:]][stay.visitID] = entry.observedPauseSpans
                        }
                        return nil
                    }
                    var entry = entry
                    entry.sourceRoutes.insert(contribution.routeID)
                    if let key = entry.memoryKey, let shared = sharedKeys[key] { entry.memoryKey = shared }
                    if let ends = entry.endpoints {
                        entry.endpoints = edges.names(for: contribution.boundary, endpoints: ends,
                                                      start: entry.startedAt, end: entry.endedAt)
                    }
                    owners[entry.id] = (contribution.routeID, contribution.routeID)
                    return (contribution.boundary?.routeID, entry)
                }
            }
        }
        for visit in inferred {
            guard let arrival = visit.sourceArrivalID, let departure = visit.sourceDepartureID else { continue }
            let key = RouteMemoryKey(arrival: arrival, departure: departure)
            let folded = resolved.foldedPauses[visit.id] ?? []
            for (day, stay) in visit.dailyInferredStays(calendar: calendar) {
                let entry = RouteReviewEntry(
                    journalKey: key.value, memoryKey: key,
                    observedVisits: resolved.observedEdges[visit.id] ?? [],
                    observedPauseSpans: folded.flatMap { pauseSpansByDay[day]?[$0] ?? [] }, foldedPauses: folded,
                    kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: stay
                )
                owners[entry.id] = (arrival, visit.lastDepartureID ?? departure)
                entriesByDay[day, default: []].append((nil, entry))
            }
        }
        var timelines: [EarlierRouteLayout: LegacyJournalTimeline] = [:]
        var retainedKeys: [EarlierRouteLayout: Set<String>] = [:]
        for layout in EarlierRouteLayout.allCases where contributions.contains(where: { $0.earlierLayouts[layout] != nil }) {
            timelines[layout] = LegacyJournalTimeline {
                let original = contributions.map {
                    ($0.earlierLayouts[layout] ?? $0.earlierLayouts[.intermediate])?() ?? $0
                }
                let context = keyContext?.map {
                    ($0.earlierLayouts[layout] ?? $0.earlierLayouts[.intermediate])?() ?? $0
                }
                return RouteReview(contributions: original, calendar: calendar, keyContext: context, usesStopgapRules: false).days
            }
            retainedKeys[layout] = Set(contributions.flatMap { $0.retainedKeys[layout] ?? [] })
        }
        if !shortened.isEmpty {
            let annotated = Set(sources.flatMap(\.annotatedKeys))
            retainedKeys[.indoor, default: []].formUnion(shortened.keys.map(\.value).filter(annotated.contains))
        }
        let changedAnnotations = Set(contributions.filter { $0.earlierLayouts[.indoor] != nil }.flatMap(\.annotatedKeys))
        let stayIntervals = inferred.map { DateInterval(start: $0.startedAt, end: $0.endedAt) } +
            entriesByDay.values.flatMap { rows in rows.compactMap { _, entry -> DateInterval? in
                guard let stay = entry.stay else { return nil }
                return DateInterval(start: stay.startedAt, end: stay.endedAt)
            } }
        let gaps = TimelineGap.byDay(spans: contributions.flatMap(\.spans), stays: stayIntervals,
                                     saved: contributions.flatMap(\.savedGaps), calendar: calendar)
        let projected = entriesByDay.keys.sorted(by: >).map { date in
            var entries = resolved.joinDriveLegs(entriesByDay[date, default: []], start: \.startedAt) { first, next in
                guard let from = first.endpoints, let to = next.endpoints else { return nil }
                return .init(journalKey: first.journalKey, journalLegs: first.journalParts + next.journalParts,
                             memoryKey: first.memoryKey,
                             kind: .trip, followsGap: first.followsGap, segments: first.segments + next.segments,
                             endpoints: from.continuing(to: to), stay: nil)
            }
            for index in entries.indices.dropFirst() {
                let previous = entries[index - 1]
                let previousID = previous.journalLegs.last?.id ?? previous.id
                if let left = owners[previousID]?.last, let right = owners[entries[index].id]?.first,
                   left != right && !resolved.continuesDrive(from: left, to: right) {
                    entries[index].followsGap = true
                }
            }
            var retained = retainedKeys
            if !changedAnnotations.isEmpty {
                // Look up missing owners in the actual previous layout, including
                // legs that were already refined before single pauses were recognized.
                let visible = Set(entries.compactMap { $0.memoryKey?.value })
                retained[.indoor, default: []].formUnion(changedAnnotations.subtracting(visible).subtracting(retained[.original] ?? []))
            }
            return RouteReviewDay(date: date, entries: entries, gaps: gaps[date] ?? [], earlierTimelines: timelines, retainedKeys: retained)
        }
        days = usesStopgapRules ? Self.attachMemories(sources.flatMap(\.anchoredMemories), to: projected) : projected
        places = RoutePlace.group(resolved.placeVisits(contributions.flatMap(\.visits)), within: SegmentBuilder.stayRadius)
        journeys = resolved.journeys(contributions.flatMap { item in
            item.journeys.map { (item.boundary?.routeID, edges.applying(to: $0, boundary: item.boundary)) }
        })
    }

    /// Resolve once for the full observation, even when several days or drive legs share it.
    static func attachMemories(_ memories: [RouteMemoryKey], to days: [RouteReviewDay], preserving existingOwners: Set<UUID> = [],
                               retainingArchivedKeys: Set<String> = []) -> [RouteReviewDay] {
        let parts = days.flatMap(\.entries).flatMap(\.journalParts)
        var owners: [RouteMemoryKey: Set<UUID>] = [:]
        for part in parts {
            if let key = part.memoryKey { owners[key, default: []].formUnion(part.sourceRoutes) }
        }
        var originalAnchors: [RouteMemoryKey: [MemoryAnchor]] = [:]
        var spans: [RouteMemoryKey: [MemoryAnchor]] = [:]
        for part in parts {
            if let key = part.memoryKey {
                spans[key, default: []].append(part.semanticAnchor)
                originalAnchors[key, default: []] += part.sourceAnchors
            }
        }
        var attached: [RouteMemoryKey: [RouteMemoryKey]] = [:]
        for memory in Set(memories) {
            guard let anchor = memory.anchor else { continue }
            var best: (key: RouteMemoryKey, seconds: Double)?
            for (key, intervals) in spans {
                guard key.owner == memory.owner || owners[key]?.contains(memory.owner) == true || intervals.contains(where: { $0.source == memory.owner }) else { continue }
                let current = intervals.compactMap { anchor.overlap(with: $0) }
                let scores = current.isEmpty ? (originalAnchors[key] ?? []).filter { $0.source == memory.owner }.compactMap { anchor.overlap(with: $0) } : current
                guard !scores.isEmpty else { continue }
                let score = scores.reduce(0, +)
                if let best, best.seconds > score ||
                    (best.seconds == score && (best.key == memory || (key != memory && best.key.value < key.value))) { continue }
                best = (key, score)
            }
            // A late location event can reclassify the whole interval, including its original key.
            if best == nil, anchor.kind != .gap {
                for (key, intervals) in spans where key.owner == memory.owner || owners[key]?.contains(memory.owner) == true {
                    let overlap = intervals.filter { $0.kind != anchor.kind }.reduce(0.0) {
                        $0 + max(0, min(anchor.end, $1.end).timeIntervalSince(max(anchor.start, $1.start)))
                    }
                    guard overlap > 0 else { continue }
                    if let best, best.seconds > overlap || (best.seconds == overlap && best.key.value <= key.value) { continue }
                    best = (key, overlap)
                }
            }
            if let best { attached[best.key, default: []].append(memory) }
            else if let original = spans[memory], original.contains(where: { max(anchor.start, $0.start) <= min(anchor.end, $0.end) }) {
                // A still-growing observation can change from a trip into a stay.
                attached[memory, default: []].append(memory)
            }
        }
        let windows = spans.mapValues { intervals in
            intervals.dropFirst().reduce(into: intervals[0]) { $0.include($1) }
        }
        let used = Set(memories.map(\.value))
        func bind(_ row: RouteReviewEntry) -> RouteReviewEntry {
            guard var key = row.memoryKey, !existingOwners.contains(key.owner), let anchor = windows[key] else { return row }
            var copy = row
            copy.stay?.fullAnchor = anchor
            let records = (attached[key] ?? []).sorted {
                if $0 == key { return $1 != key }
                if $1 == key { return false }
                return $0.value < $1.value
            }
            if let first = records.first {
                copy.memoryKey = first
                copy.additionalMemoryKeys = Array(records.dropFirst())
            } else {
                // The original storage key may already own a note anchored to a different row.
                if used.contains(key.value) {
                    key = .init(owner: key.owner, value: key.value + "/segment/" + String(anchor.start.timeIntervalSinceReferenceDate.bitPattern),
                                previous: key.previous, anchor: anchor)
                }
                key.anchor = anchor
                copy.memoryKey = key
            }
            let values = copy.memoryKeys.map(\.value)
            copy.stay?.attachedMemoryValues = values
            copy.journalLegs = row.journalLegs.map(bind)
            return copy
        }
        let bound = Set(attached.values.flatMap { $0 }.map(\.value))
        // Binding can replace a segment's original storage key with an anchored note.
        // Check the final visible keys so an older, unanchored note remains reachable.
        let visibleByDay = days.map { $0.entries.map(bind) }
        return zip(days, visibleByDay).map { day, entries in
            let visible = Set(entries.flatMap(\.journalParts).flatMap(\.memoryKeys).map(\.value))
            var retained = day.retainedKeys.mapValues { $0.subtracting(bound) }
            var remaining = retainingArchivedKeys.subtracting(visible)
            if !remaining.isEmpty, let former = day.archiveFallback?.day(day.date) {
                for layout in EarlierRouteLayout.allCases where !remaining.isEmpty {
                    let historic = layout == .archive ? former : former.earlierTimelines[layout]?.day(day.date)
                    guard let historic else { continue }
                    let actual = Set(historic.entries.flatMap(\.journalParts).flatMap(\.memoryKeys).map(\.value))
                    let found = remaining.intersection(actual)
                    if !found.isEmpty { retained[layout, default: []].formUnion(found); remaining.subtract(found) }
                }
            }
            return RouteReviewDay(date: day.date, entries: entries, gaps: day.gaps, archiveFallback: day.archiveFallback,
                                  earlierTimelines: day.earlierTimelines, retainedKeys: retained, journalLayout: day.journalLayout)
        }
    }

    init(archive routes: [RecordedRoute], visits systemVisits: [RecordedVisit], calendar: Calendar) {
        // Manual recordings have explicit starts and stops and may overlap one another.
        let manual = RouteReview(routes: routes.filter { $0.isAutomatic != true }, calendar: calendar)
        let automatic = routes.filter { $0.isAutomatic == true }
        let legacyPeriods = Set(systemVisits.filter { $0.recordingSessionStart == nil && $0.sessionStart != .distantPast }.map(\.sessionStart))
        var periods = Dictionary(uniqueKeysWithValues: legacyPeriods.map { ($0, $0) })
        // Early databases only recorded the start of Always monitoring. A GPS shard spanning
        // that grant identifies the already-running automatic recording.
        for route in automatic {
            guard let start = route.automaticSessionStart, let last = route.points.map(\.timestamp).max() else { continue }
            for period in legacyPeriods where start <= period && period <= last {
                periods[period] = max(periods[period] == period ? start : periods[period] ?? start, start)
            }
        }
        let sessionStarts = Set(automatic.compactMap(\.automaticSessionStart) + systemVisits.compactMap(\.recordingSessionStart) + periods.values).sorted()
        func session(at time: Date) -> Date { sessionStarts.last { $0 <= time } ?? .distantPast }
        let sessions = Dictionary(grouping: automatic) { $0.automaticSessionStart ?? session(at: $0.startedAt) }
        let points = automatic.flatMap(\.points)
        let owners = Dictionary(uniqueKeysWithValues: points.compactMap { point in
            point.route.map { (point.persistentModelID, $0.id) }
        })
        var annotations = [RouteMemoryKey]()
        var annotatedKeys = Set<String>()
        var choices = [(UUID, RecordedRoute.StayDecision)]()
        var savedGaps = [TimelineGap]()
        for route in automatic {
            let data = route.annotations()
            annotations += data.anchored
            annotatedKeys.formUnion(data.keys.subtracting(data.gaps.map { $0.key.value }))
            choices += data.decisions.map { (route.id, $0) }
            savedGaps += data.gaps
        }
        typealias Evidence = SegmentBuilder.StayEvidence<PersistentIdentifier>
        let visits: [Evidence] = systemVisits.compactMap { visit in
            guard let start = visit.arrivalDate, let end = visit.departureDate, end > start else { return nil }
            return .init(id: visit.persistentModelID, start: start, end: end,
                         coordinate: .init(latitude: visit.latitude, longitude: visit.longitude), accuracy: visit.horizontalAccuracy, inferred: false)
        }
        for visit in systemVisits {
            let records: [RouteMemory]
            if let container = visit.modelContext?.container {
                let id = visit.id
                records = (try? ModelContext(container).fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.systemVisit?.id == id }))) ?? visit.memories ?? []
            } else { records = visit.memories ?? [] }
            for memory in records {
                if let value = memory.stayDecision, let anchor = memory.anchor {
                    choices.append((visit.id, .init(anchor: anchor, value: value, name: memory.customName, previous: nil)))
                } else if let key = memory.anchoredKey { annotations.append(key) }
            }
        }
        let visitSources = Dictionary(systemVisits.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
        let visitsBySession = Dictionary(grouping: visits) { evidence -> Date in
            guard let visit = visitSources[evidence.id] else { return session(at: evidence.start) }
            if let recording = visit.recordingSessionStart { return recording }
            // Older exports did not include the listening period.
            return periods[visit.sessionStart] ?? session(at: evidence.start)
        }
        let evidenceByID = Dictionary(uniqueKeysWithValues: visits.map { ($0.id, $0) })
        var rows = Dictionary(uniqueKeysWithValues: manual.days.map { ($0.date, $0.entries) })
        var allVisits = manual.places.flatMap(\.visits)
        var journeys = manual.journeys
        var decisions = manual.visitDecisions
        var gaps: [Date: [TimelineGap]] = [:]
        for sessionID in Set(sessions.keys).union(visitsBySession.keys).sorted() {
            let shards = sessions[sessionID] ?? []
            let ordered = SegmentBuilder.automaticPoints(shards.flatMap(\.points).map(\.locationPoint))
            let events = ordered.compactMap { point in
                point.resumedAfterStationaryPause.map { SegmentBuilder.ResumeEvent(point: point.id, stationary: $0) }
            }
            let shardIDs = Set(shards.map(\.id))
            let sessionVisits = visitsBySession[sessionID] ?? []
            // Older layouts could infer a stay in a GPS outage. Its saved semantic anchor
            // is still owned by the original shard even when the new interval contains no fix.
            var priorOwners: [PersistentIdentifier: Set<UUID>] = [:]
            var priorSites: [PersistentIdentifier: [CLLocationCoordinate2D]] = [:]
            let anchors = choices.map { ($0.0, $0.1.anchor) } + annotations.compactMap { key in key.anchor.map { (key.owner, $0) } }
            for (owner, anchor) in anchors where shardIDs.contains(owner) && anchor.kind == .stay {
                guard let site = anchor.coordinate?.coordinate else { continue }
                let matches = sessionVisits.filter { visit in
                    let overlap = min(visit.end, anchor.end).timeIntervalSince(max(visit.start, anchor.start))
                    return overlap > 0 && overlap >= min(visit.end.timeIntervalSince(visit.start), anchor.end.timeIntervalSince(anchor.start)) / 2 &&
                        visit.coordinate.location.distance(from: site.location) <= max(SegmentBuilder.stayRadius, visit.accuracy)
                }
                guard matches.count == 1, let match = matches.first else { continue }
                priorOwners[match.id, default: []].insert(owner)
                priorSites[match.id, default: []].append(site)
            }
            // A saved anchor can identify its owner in a silent window, but cannot improve a sensor fix.
            for visit in sessionVisits {
                guard let sites = priorSites[visit.id], let first = sites.first,
                      sites.allSatisfy({ $0.location.distance(from: first.location) <= SegmentBuilder.stayRadius }),
                      !ordered.contains(where: { visit.start <= $0.timestamp && $0.timestamp <= visit.end }) else {
                    priorOwners[visit.id] = nil
                    continue
                }
            }
            var sites = [TimelineGap.LocatedStay]()
            var spans: [TimelineGap.Span] = []
            for (owner, points) in Dictionary(grouping: ordered, by: { owners[$0.id] }) {
                if let owner { spans += TimelineGap.Span.continuous(points[...], route: owner) }
            }
            func routeSources(_ evidence: Evidence, _ samples: [LocationPoint<PersistentIdentifier>]) -> Set<UUID> {
                Set(samples.compactMap { owners[$0.id] }).union(evidence.pointIDs.compactMap { owners[$0] })
                    .union(evidence.systemIDs.flatMap { priorOwners[$0] ?? [] })
            }
            func originalAnchors(_ evidence: Evidence) -> [MemoryAnchor] {
                evidence.systemIDs.flatMap { id -> [MemoryAnchor] in
                    guard let visit = evidenceByID[id], let source = visitSources[id] else { return [] }
                    let start = max(evidence.start, visit.start), end = min(evidence.end, visit.end)
                    guard start < end else { return [] }
                    let original = MemoryAnchor(start: start, end: end, kind: .stay, coordinate: StoredCoordinate(visit.coordinate), source: source.id)
                    guard let owners = priorOwners[id] else { return [original] }
                    let historic = anchors.compactMap { owner, anchor -> MemoryAnchor? in
                        guard owners.contains(owner), priorSites[id]?.contains(where: { site in
                            anchor.coordinate?.coordinate.location.distance(from: site.location) ?? .infinity <= SegmentBuilder.stayRadius
                        }) == true else { return nil }
                        let a = max(start, anchor.start), b = min(end, anchor.end)
                        guard a < b else { return nil }
                        return MemoryAnchor(start: a, end: b, kind: .stay, coordinate: anchor.coordinate, source: owner)
                    }
                    return [original] + historic
                }
            }
            func decision(for evidence: Evidence, samples: [LocationPoint<PersistentIdentifier>]) -> (owner: UUID, edit: RecordedRoute.StayDecision)? {
                let sources = routeSources(evidence, samples).union(evidence.systemIDs.compactMap { visitSources[$0]?.id })
                let anchor = MemoryAnchor(start: evidence.start, end: evidence.end, kind: .stay,
                                          coordinate: StoredCoordinate(evidence.coordinate))
                let originals = originalAnchors(evidence)
                var best: (owner: UUID, edit: RecordedRoute.StayDecision)?
                var highest = -Double.infinity
                for (owner, edit) in choices where sources.contains(owner) || edit.previous.map(sources.contains) == true {
                    let relevant = originals.filter { $0.source == owner } + [anchor]
                    guard let score = relevant.compactMap({ $0.overlap(with: edit.anchor) }).max(), score > highest else { continue }
                    highest = score
                    best = (owner, edit)
                }
                return best
            }
            let episodes = SegmentBuilder.segment(cleaned: ordered, visits: sessionVisits, events: events) { evidence, samples in
                guard decision(for: evidence, samples: samples)?.edit.value == "ignored" else { return false }
                decisions[evidence.id] = .ignored
                return true
            }
            for (index, episode) in episodes.enumerated() {
                switch episode {
                case let .stay(evidence, samples):
                    let anchor = MemoryAnchor(start: evidence.start, end: evidence.end, kind: .stay,
                                              coordinate: StoredCoordinate(evidence.coordinate))
                    sites.append(.init(interval: .init(start: evidence.start, end: evidence.end), coordinate: evidence.coordinate))
                    let existing = decision(for: evidence, samples: samples)
                    let choice = existing?.edit
                    var visit = RouteVisit(id: evidence.id, date: calendar.startOfDay(for: evidence.start),
                                           startedAt: evidence.start, endedAt: evidence.end, coordinate: evidence.coordinate)
                    visit.isConfirmed = !evidence.inferred || choice?.value == "confirmed"
                    visit.visitName = choice?.name
                    if !evidence.inferred {
                        let gps = samples.first.flatMap { owners[$0.id] }.map { owner in
                            TimelineGap.Span.continuous(samples[...], route: owner).map { DateInterval(start: $0.first.timestamp, end: $0.last.timestamp) }
                        } ?? []
                        let system = evidence.systemIDs.compactMap { evidenceByID[$0] }.map { DateInterval(start: $0.start, end: $0.end) }
                        let covered: [DateInterval] = (gps + system).sorted { $0.start < $1.start }.reduce(into: [DateInterval]()) { coverage, interval in
                            if let last = coverage.last, last.end >= interval.start {
                                coverage[coverage.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
                            } else { coverage.append(interval) }
                        }
                        visit.observedSpans = covered
                    }
                    if visit.isConfirmed { allVisits.append(visit) }
                    let systemOwners = evidence.systemIDs.compactMap { visitSources[$0] }.sorted {
                        if $0.arrivalDate != $1.arrivalDate { return ($0.arrivalDate ?? .distantPast) < ($1.arrivalDate ?? .distantPast) }
                        return $0.id.uuidString < $1.id.uuidString
                    }.map(\.id)
                    let owner = existing?.owner ?? systemOwners.first ?? samples.first.flatMap { owners[$0.id] }
                    let key = owner.map { RouteMemoryKey(owner: $0, start: evidence.start) }
                    for (date, var stay) in visit.dailyInferredStays(calendar: calendar) {
                        let daySpan = DateInterval(start: stay.startedAt, end: stay.endedAt)
                        stay.observedSpans = visit.observedSpans?.compactMap { $0.intersection(with: daySpan) }
                        stay.isInferred = evidence.inferred
                        stay.isCandidate = !visit.isConfirmed
                        stay.semanticOwner = owner
                        stay.decisionAnchor = existing?.edit.anchor
                        stay.fullAnchor = anchor
                        rows[date, default: []].append(.init(journalKey: key?.value ?? String(describing: evidence.id),
                            memoryKey: key, sourceRoutes: routeSources(evidence, samples).union(systemOwners),
                            sourceAnchors: originalAnchors(evidence).compactMap { original in
                                var clipped = original
                                clipped.start = max(original.start, stay.startedAt)
                                clipped.end = min(original.end, stay.endedAt)
                                return clipped.start < clipped.end ? clipped : nil
                            }, kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: stay))
                    }
                    decisions[evidence.id] = .visit(evidence.start)
                case let .move(samples):
                    guard let first = samples.first, let owner = owners[first.id] else { continue }
                    func edge(at i: Int, departure: Bool) -> (point: LocationPoint<PersistentIdentifier>?, stay: RouteJourney.StayConnection, name: String?, confirmed: Bool)? {
                        guard episodes.indices.contains(i), case let .stay(site, content) = episodes[i],
                              let sample = departure ? samples.first : samples.last else { return nil }
                        let time = departure ? site.end : site.start
                        let fix = departure ? content.last : content.first
                        let coordinate = site.coordinate
                        let connected = fix.map { departure ? sample.continuesObservation(after: $0) : $0.continuesObservation(after: sample) } ?? false
                        let sharedEndpoint = fix?.id == sample.id && sample.timestamp == time
                        guard sharedEndpoint || connected || (!site.systemIDs.isEmpty && abs(sample.timestamp.timeIntervalSince(time)) <= LocationSampling.maximumGap &&
                              coordinate.location.distance(from: sample.fix) <= Self.placeRadius) else { return nil }
                        let edit = decision(for: site, samples: content)?.edit
                        guard edit?.value != "ignored" else { return nil }
                        return (connected ? fix : nil, .init(coordinate: coordinate, time: time), edit?.name, !site.inferred || edit?.value == "confirmed")
                    }
                    let leading = edge(at: index - 1, departure: true)
                    let trailing = edge(at: index + 1, departure: false)
                    let segments = SegmentBuilder.group(sortedPoints: samples, inferModes: true,
                                                        leadingStayPoint: leading?.point, trailingStayPoint: trailing?.point)
                    let key = RouteMemoryKey(owner: owner, start: first.timestamp)
                    for (date, pieces) in SegmentBuilder.project(segments, by: calendar) {
                        let moving = pieces.contains { $0.distanceMeters > 0 }
                        let departure = leading.flatMap { calendar.isDate($0.stay.time, inSameDayAs: date) ? $0 : nil }
                        let arrival = trailing.flatMap { calendar.isDate($0.stay.time, inSameDayAs: date) ? $0 : nil }
                        var endpoints = Self.endpoints(in: pieces, previousVisit: departure?.stay.coordinate, nextVisit: arrival?.stay.coordinate)
                        endpoints?.startName = departure?.name
                        endpoints?.endName = arrival?.name
                        rows[date, default: []].append(.init(journalKey: key.value, memoryKey: moving ? key : nil,
                            sourceRoutes: Set(samples.compactMap { owners[$0.id] }), kind: moving ? .trip : .fragment, followsGap: false, segments: pieces,
                            endpoints: endpoints, stay: nil))
                    }
                    if let result = Self.journey(in: segments, points: samples[...], departure: leading?.confirmed == true ? leading?.stay.coordinate : nil,
                                                arrival: trailing?.confirmed == true ? trailing?.stay : nil) {
                        var journey = result.journey
                        if journey.departureStay != nil {
                            journey.departureStay = leading?.stay
                            journey.endpoints.startName = leading?.name
                        }
                        if journey.arrivalStay != nil { journey.endpoints.endName = trailing?.name }
                        journeys.append(journey)
                    }
                }
            }
            let sessionGaps = TimelineGap.byDay(spans: spans, stays: sites.map(\.interval),
                                                saved: savedGaps.filter { shardIDs.contains($0.key.owner) }, calendar: calendar, locatedStays: sites)
            gaps.merge(sessionGaps, uniquingKeysWith: +)
        }
        let manualDays = Dictionary(uniqueKeysWithValues: manual.days.map { ($0.date, $0) })
        let archivedLayout = LegacyJournalTimeline { RouteReview(routes: routes, calendar: calendar).days }
        let projected = Set(rows.keys).union(gaps.keys).sorted(by: >).map { date in
            let dayGaps = (gaps[date] ?? []).filter { $0.isSaved || ($0.endpointDistance ?? 0) > ArrivalMotion.resumptionRadius }
            return RouteReviewDay(date: date, entries: rows[date, default: []].sorted { $0.startedAt < $1.startedAt },
                                  gaps: (manualDays[date]?.gaps ?? []) + dayGaps,
                                  archiveFallback: archivedLayout, earlierTimelines: manualDays[date]?.earlierTimelines ?? [:],
                                  retainedKeys: manualDays[date]?.retainedKeys ?? [:])
        }
        days = Self.attachMemories(annotations, to: projected, preserving: Set(routes.filter { $0.isAutomatic != true }.map(\.id)),
                                   retainingArchivedKeys: annotatedKeys)
        places = RoutePlace.group(allVisits, within: SegmentBuilder.stayRadius)
        self.journeys = journeys.sorted { $0.departedAt < $1.departedAt }
        visitDecisions = decisions
    }

    func days(forShard route: RecordedRoute) -> [RouteReviewDay] {
        let times = Set(route.points.map(\.timestamp))
        guard let start = times.min(), let end = times.max() else { return [] }
        return days.compactMap { day in
            let rows = day.entries.compactMap { row -> RouteReviewEntry? in
                guard row.sourceRoutes.contains(route.id) || (row.sourceRoutes.isEmpty && row.memoryKey?.owner == route.id),
                      row.endedAt >= start, row.startedAt <= end else { return nil }
                var part = row
                if row.stay != nil {
                    part.stay?.startedAt = max(start, row.startedAt)
                    part.stay?.endedAt = min(end, row.endedAt)
                    if let stay = part.stay {
                        let window = DateInterval(start: stay.startedAt, end: stay.endedAt)
                        part.stay?.observedSpans = stay.observedSpans?.compactMap { $0.intersection(with: window) }
                    }
                }
                part.segments = row.segments.compactMap { $0.restricted(to: times) }
                guard part.stay != nil || !part.segments.isEmpty else { return nil }
                if part.stay == nil, let first = part.segments.first, let last = part.segments.last,
                   part.startedAt != row.startedAt || part.endedAt != row.endedAt {
                    var ends = RouteReviewEntry.Endpoints(start: first.firstCoordinate, end: last.lastCoordinate)
                    ends.startName = part.startedAt == row.startedAt ? row.endpoints?.startName : nil
                    ends.endName = part.endedAt == row.endedAt ? row.endpoints?.endName : nil
                    part.endpoints = ends
                }
                return part
            }
            guard !rows.isEmpty else { return nil }
            return RouteReviewDay(date: day.date, entries: rows, gaps: day.gaps.filter { $0.key.owner == route.id || $0.key.previous == route.id })
        }
    }

    static func summaryRecord(for route: RecordedRoute, calendar: Calendar) -> RouteSummaryRecord {
        contribution(for: route, calendar: calendar).summary
    }

    fileprivate static func contribution(for route: RecordedRoute, calendar: Calendar,
                                         keepsTodaySlices: Bool = false, layout: EarlierRouteLayout? = nil) -> Contribution {
        let legacyJournal = layout == .original
        var contribution = Contribution(routeID: route.id)
        if route.isAutomatic == true, layout == nil {
            contribution.earlierLayouts[.original] = { Self.contribution(for: route, calendar: calendar, layout: .original) }
            contribution.earlierLayouts[.intermediate] = { Self.contribution(for: route, calendar: calendar, layout: .intermediate) }
        }
        let annotations = route.annotations()
        contribution.anchoredMemories = annotations.anchored
        contribution.savedGaps = annotations.gaps
        contribution.annotatedKeys = annotations.keys
        let points = route.points
        var ignoredObservations = Set<PersistentIdentifier>()
        var edits = Dictionary(uniqueKeysWithValues: points.compactMap { point in
            point.visitName.map { (point.persistentModelID, $0) }
        })
        var pauseEdits = Dictionary(uniqueKeysWithValues: points.compactMap { point in
            point.pauseVisitDecision.map { (point.persistentModelID, (decision: $0, name: point.pauseVisitName, intermediate: point.choseIntermediatePause == true)) }
        })
        func memoryKey(for slice: SegmentBuilder.Slice<PersistentIdentifier>, refined: Bool) -> RouteMemoryKey {
            let first = slice.points.first!
            if case .pausedStay = slice { return RouteMemoryKey(owner: route.id, pauseAt: first.timestamp) }
            return RouteMemoryKey(owner: route.id, start: first.timestamp, refined: refined)
        }
        func observedSpans(in points: ArraySlice<LocationPoint<PersistentIdentifier>>) -> [DateInterval] {
            TimelineGap.Span.continuous(points, route: route.id).map {
                DateInterval(start: $0.first.timestamp, end: $0.last.timestamp)
            }
        }
        var savedPauseStarts = Set(pauseEdits.keys)
        var savedIntermediate = Set(pauseEdits.compactMap { $0.value.intermediate ? $0.key : nil })
        if !annotations.keys.isEmpty {
            for point in points {
                if annotations.keys.contains(RouteMemoryKey(owner: route.id, pauseAt: point.timestamp, intermediate: true).value) {
                    savedIntermediate.insert(point.persistentModelID)
                    savedPauseStarts.insert(point.persistentModelID)
                } else if annotations.keys.contains(RouteMemoryKey(owner: route.id, pauseAt: point.timestamp).value) {
                    savedPauseStarts.insert(point.persistentModelID)
                }
            }
        }
        let usesIntermediateStops = layout == nil || layout == .intermediate
        let usesStopgapRules = layout == nil
        var refined = Set<PersistentIdentifier>()
        var coalescedStays = false
        var runs = SegmentBuilder.build(points.map(\.locationPoint), automatic: route.isAutomatic == true,
                                        namedVisitStarts: Set(edits.keys), savedPauseStarts: usesIntermediateStops ? savedPauseStarts : [], savedIntermediateStarts: savedIntermediate,
                                        preserveIntermediateLegs: usesIntermediateStops,
                                        usesStopgapRules: usesStopgapRules, legacyJournal: legacyJournal,
                                        observeRun: { contribution.spans += TimelineGap.Span.continuous($0[...], route: route.id) },
                                        didCoalesceStays: { coalescedStays = true },
                                        refinedObservation: { refined.insert($0) },
                                        keepLegacyEntry: { contribution.retainedKeys[.original, default: []].insert(memoryKey(for: $0, refined: false).value) }) { slice, refined in
            let id = slice.points.first!.id
            switch slice {
            case .pausedStay where pauseEdits[id]?.intermediate == false, .stay where edits[id] != nil: return true
            default: return annotations.keys.contains(memoryKey(for: slice, refined: refined).value)
            }
        }
        if layout == nil, coalescedStays {
            contribution.earlierLayouts[.intermediate] = { Self.contribution(for: route, calendar: calendar, layout: .intermediate) }
        }
        var intermediatePauses = Set<PersistentIdentifier>()
        var previousTrips: [PersistentIdentifier: RouteMemoryKey] = [:]
        if route.isAutomatic == true, usesIntermediateStops {
            runs = runs.map { run in
                run.flatMap { slice -> [SegmentBuilder.Slice<PersistentIdentifier>] in
                    guard case let .move(points) = slice else { return [slice] }
                    let parts = SegmentBuilder.intermediateStops(in: points, usesStopgapRules: usesStopgapRules) { anchor in
                        savedIntermediate.contains(anchor.id)
                    }
                    guard parts.count > 1, let first = points.first else { return [slice] }
                    contribution.approachKeys.insert(RouteMemoryKey(owner: route.id, approachStartingAt: first.timestamp))
                    let oldKey = memoryKey(for: slice, refined: refined.contains(first.id))
                    for part in parts {
                        if case let .move(leg) = part, let start = leg.first { previousTrips[start.id] = oldKey }
                        if case let .pausedStay(visit) = part, let start = visit.first { intermediatePauses.insert(start.id) }
                    }
                    if layout == nil, annotations.keys.contains(oldKey.value) {
                        contribution.retainedKeys[.indoor, default: []].insert(oldKey.value)
                    }
                    return parts
                }
            }
            if layout == nil, !previousTrips.isEmpty {
                contribution.earlierLayouts[.indoor] = { Self.contribution(for: route, calendar: calendar, layout: .indoor) }
            }
        }
        // Decisions follow the strongest overlapping stop if the observed first point moves.
        if layout == nil {
            let candidates = runs.flatMap { $0 }.compactMap { slice -> (PersistentIdentifier, MemoryAnchor, Bool)? in
                guard let first = slice.points.first, let last = slice.points.last else { return nil }
                let coordinate: CLLocationCoordinate2D
                let inferred: Bool
                switch slice {
                case .pausedStay: coordinate = first.coordinate; inferred = true
                case .stay: coordinate = slice.visitCoordinate ?? first.coordinate; inferred = false
                case .move: return nil
                }
                return (first.id, .init(start: first.timestamp, end: last.timestamp, kind: .stay,
                                         coordinate: StoredCoordinate(coordinate)), inferred)
            }
            for choice in annotations.decisions where choice.previous == nil {
                let matching = candidates.compactMap { candidate in
                    choice.anchor.overlap(with: candidate.1).map { (candidate, $0) }
                }
                guard let best = matching.max(by: { $0.1 < $1.1 })?.0 else { continue }
                if best.2 {
                    pauseEdits[best.0] = (choice.value, choice.name, intermediatePauses.contains(best.0))
                } else if choice.value == "ignored" {
                    ignoredObservations.insert(best.0)
                } else { edits[best.0] = choice.name }
            }
        }
        pauseEdits = pauseEdits.filter { $0.value.intermediate == intermediatePauses.contains($0.key) }
        if keepsTodaySlices, route.isAutomatic == true { contribution.todaySlices = runs.flatMap { $0 } }
        if route.isAutomatic == true, let session = route.automaticSessionStart,
           let first = runs.first?.first, let last = runs.last?.last,
           let start = first.points.first, let end = last.points.last {
            let choice = layout == nil ? annotations.decisions.first {
                $0.previous != nil && $0.anchor.start <= start.timestamp &&
                    abs($0.anchor.end.timeIntervalSince(start.timestamp)) <= LocationSampling.maximumGap &&
                    ($0.anchor.coordinate?.coordinate.location.distance(from: start.fix) ?? 0) <= RouteReview.placeRadius
            } : nil
            contribution.boundary = AutomaticVisitBoundary(
                routeID: route.id, id: route.persistentModelID, previous: route.previousAutomaticRouteID,
                session: session, start: start.timestamp, end: end.timestamp,
                origin: StoredCoordinate(start.coordinate), destination: StoredCoordinate(end.coordinate),
                startsWithVisit: first.visitCoordinate != nil, endsWithVisit: last.visitCoordinate != nil,
                endedAtRest: route.endedAtRest == true,
                decision: choice?.value ?? route.arrivalDecision, name: choice.map(\.name) ?? route.arrivalName)
            if !legacyJournal, let previous = route.previousAutomaticRouteID {
                contribution.boundary?.hasArrivalMemory = annotations.keys.contains(RouteMemoryKey(arrival: previous, departure: route.id).value)
            }
        }
        for (index, slices) in runs.enumerated() {
            for (sliceIndex, slice) in slices.enumerated() {
                let first = slice.points[slice.points.startIndex]
                let journalKey = RouteMemoryKey(owner: route.id, start: first.timestamp, refined: refined.contains(first.id))
                let previousTrip = previousTrips[first.id]
                let key = previousTrip == journalKey ? RouteMemoryKey(owner: route.id, approachStartingAt: first.timestamp) : journalKey
                let firstDay = calendar.startOfDay(for: first.timestamp)
                let last = slice.points[slice.points.endIndex - 1]
                let lastDay = calendar.startOfDay(for: last.timestamp)
                if case .pausedStay = slice {
                    if pauseEdits[first.id]?.decision == "ignored" { continue }
                    var visit = RouteVisit(id: first.id, date: firstDay, startedAt: first.timestamp,
                                           endedAt: last.timestamp, coordinate: first.coordinate)
                    visit.isConfirmed = pauseEdits[first.id]?.decision == "confirmed"
                    visit.visitName = pauseEdits[first.id]?.name
                    let intermediate = intermediatePauses.contains(first.id)
                    let pauseKey = RouteMemoryKey(owner: route.id, pauseAt: first.timestamp, intermediate: intermediate)
                    if visit.isConfirmed { contribution.visits.append(visit) }
                    if !legacyJournal && !visit.isConfirmed && !annotations.keys.contains(pauseKey.value) {
                        if first.timestamp == contribution.boundary?.start { contribution.boundary?.initialPause = visit }
                        if last.timestamp == contribution.boundary?.end { contribution.boundary?.finalPause = visit }
                    }
                    let observed = observedSpans(in: slice.points).filter { $0.duration > 0 }
                    for (day, var stay) in visit.dailyInferredStays(calendar: calendar) {
                        stay.isIntermediatePause = intermediate
                        let window = DateInterval(start: stay.startedAt, end: stay.endedAt)
                        contribution.entriesByDay[day, default: []].append(RouteReviewEntry(
                            journalKey: pauseKey.value, memoryKey: pauseKey,
                            observedPauseSpans: observed.compactMap { $0.intersection(with: window) },
                            kind: .visit, followsGap: false,
                            segments: [], endpoints: nil, stay: stay
                        ))
                    }
                    continue
                }
                if let visit = slice.visitCoordinate {
                    if ignoredObservations.contains(first.id) { continue }
                    var observation = RouteVisit(id: first.id, date: firstDay, startedAt: first.timestamp, endedAt: last.timestamp, coordinate: visit)
                    observation.visitName = edits[first.id]
                    observation.hasMemory = annotations.keys.contains(key.value)
                    // A compact indoor visit can span a short gap. Preserve its timeline row
                    // while keeping the unsampled time out of coverage, including across midnight.
                    let spans = observedSpans(in: slice.points)
                    observation.observedSpans = spans.count > 1 ? spans : nil
                    contribution.visits.append(observation)
                    let pointsByDay = Dictionary(grouping: slice.points) { calendar.startOfDay(for: $0.timestamp) }
                    for (day, points) in pointsByDay {
                        let segments = SegmentBuilder.group(sortedPoints: points)
                        let dayEnd = calendar.dateInterval(of: .day, for: day)?.end ?? last.timestamp
                        var stay = StayEvent(id: segments[0].id, visitID: first.id, coordinate: visit,
                                             startedAt: max(day, first.timestamp), endedAt: min(dayEnd, last.timestamp))
                        if spans.count > 1 {
                            let window = DateInterval(start: stay.startedAt, end: stay.endedAt)
                            stay.observedSpans = spans.compactMap { $0.intersection(with: window) }
                        }
                        stay.visitName = observation.visitName
                        contribution.entriesByDay[day, default: []].append(RouteReviewEntry(
                            journalKey: key.value, memoryKey: key,
                            kind: .visit, followsGap: index > 0 && sliceIndex == 0 && day == firstDay,
                            segments: segments, endpoints: nil, stay: stay
                        ))
                    }
                    continue
                }

                let previousSlice = sliceIndex > 0 ? slices[sliceIndex - 1] : nil
                let nextSlice = sliceIndex + 1 < slices.count ? slices[sliceIndex + 1] : nil
                let previousCoordinate = previousSlice.flatMap { previous in
                    previous.points.last.flatMap { first.continuesObservation(after: $0) ? previous.visitCoordinate : nil }
                }
                let nextCoordinate = nextSlice.flatMap { next in
                    next.points.first.flatMap { $0.continuesObservation(after: last) ? next.visitCoordinate : nil }
                }
                let leading = previousCoordinate == nil ? nil : previousSlice?.points.last
                let trailing = nextCoordinate == nil ? nil : nextSlice?.points.first
                let completeSegments = SegmentBuilder.group(sortedPoints: Array(slice.points), inferModes: true,
                                                            leadingStayPoint: leading, trailingStayPoint: trailing)
                let departureDay = leading.map { calendar.startOfDay(for: $0.timestamp) }
                let arrivalDay = trailing.map { calendar.startOfDay(for: $0.timestamp) }
                func confirmedCoordinate(of slice: SegmentBuilder.Slice<PersistentIdentifier>?) -> CLLocationCoordinate2D? {
                    guard let slice else { return nil }
                    if case .pausedStay = slice, let anchor = slice.points.first,
                       pauseEdits[anchor.id]?.decision != "confirmed" { return nil }
                    return slice.visitCoordinate
                }
                let startName = leading == nil ? nil : previousSlice?.points.first.flatMap { pauseEdits[$0.id]?.name ?? edits[$0.id] }
                let endName = trailing.flatMap { pauseEdits[$0.id]?.name ?? edits[$0.id] }
                for (day, segments) in SegmentBuilder.project(completeSegments, by: calendar) {
                    let hasMovement = segments.contains { $0.distanceMeters > 0 }
                    guard hasMovement || (firstDay...lastDay).contains(day) else { continue }
                    var endpoints = hasMovement ? Self.endpoints(in: segments, previousVisit: day == departureDay ? previousCoordinate : nil,
                                                                nextVisit: day == arrivalDay ? nextCoordinate : nil) : nil
                    endpoints?.startName = day == departureDay ? startName : nil
                    endpoints?.endName = day == arrivalDay ? endName : nil
                    contribution.entriesByDay[day, default: []].append(RouteReviewEntry(
                        journalKey: journalKey.value, previousTripKey: previousTrip?.value, memoryKey: hasMovement ? key : nil,
                        kind: hasMovement ? .trip : .fragment, followsGap: index > 0 && sliceIndex == 0 && day == firstDay,
                        segments: segments, endpoints: endpoints, stay: nil
                    ))
                }
                let arrival = trailing.flatMap { point in
                    confirmedCoordinate(of: nextSlice).map { RouteJourney.StayConnection(coordinate: $0, time: point.timestamp) }
                }
                let departure = leading == nil ? nil : confirmedCoordinate(of: previousSlice)
                if let result = Self.journey(in: completeSegments, points: slice.points, departure: departure, arrival: arrival) {
                    var journey = result.journey
                    if journey.departureStay != nil { journey.endpoints.startName = startName }
                    if journey.arrivalStay != nil { journey.endpoints.endName = endName }
                    if index == 0, sliceIndex == 0, result.connectedStart {
                        contribution.boundary?.startsDriving = ArrivalMotion.adjacent(in: slice.points, from: first).mode == .automotive
                    }
                    if index == runs.count - 1, sliceIndex == slices.count - 1, result.connectedEnd {
                        contribution.boundary?.endsDriving = ArrivalMotion.adjacent(in: slice.points.reversed(), from: last).mode == .automotive
                    }
                    contribution.journeys.append(journey)
                }
            }
        }
        return contribution
    }

    private static func journey(
        in segments: [RouteActivitySegment], points: ArraySlice<LocationPoint<PersistentIdentifier>>,
        departure: CLLocationCoordinate2D?,
        arrival: RouteJourney.StayConnection?
    ) -> (journey: RouteJourney, connectedStart: Bool, connectedEnd: Bool)? {
        let moving = segments.filter { $0.distanceMeters > 0 }
        guard let first = moving.first, let last = moving.last else { return nil }
        // A zero-distance fix can touch a visit even when the first measured movement is across a signal gap.
        let gaps = points.indices.dropFirst().filter { !points[$0].continuesObservation(after: points[$0 - 1]) }
        let detachedStart = gaps.contains { points[$0].timestamp <= first.movementStartedAt }
        let detachedEnd = gaps.contains { points[$0 - 1].timestamp >= last.endedAt }
        let departure = detachedStart ? nil : departure
        let arrival = detachedEnd ? nil : arrival
        guard let endpoints = endpoints(in: moving, previousVisit: departure, nextVisit: arrival?.coordinate) else { return nil }
        let seconds = last.endedAt.timeIntervalSince(first.movementStartedAt)
        guard seconds > 0 else { return nil }
        let durations = moving.reduce(into: [TravelMode: TimeInterval]()) {
            $0[$1.mode, default: 0] += $1.endedAt.timeIntervalSince($1.movementStartedAt)
        }
        let mode = RouteJourney.dominantMode(in: durations)
        let journey = RouteJourney(
            id: first.id, endpoints: endpoints, departedAt: first.startedAt, duration: seconds, mode: mode,
            departureStay: departure.map { RouteJourney.StayConnection(coordinate: $0, time: first.startedAt) },
            arrivalStay: arrival, modeDurations: durations
        )
        return (journey, !detachedStart, !detachedEnd)
    }

    private static func endpoints(
        in segments: [RouteActivitySegment],
        previousVisit: CLLocationCoordinate2D?,
        nextVisit: CLLocationCoordinate2D?
    ) -> RouteReviewEntry.Endpoints? {
        let movement = segments.filter { $0.mode != .stationary }
        guard let start = movement.first?.firstCoordinate, let end = movement.last?.lastCoordinate else { return nil }
        return RouteReviewEntry.Endpoints(start: place(near: start, visit: previousVisit), end: place(near: end, visit: nextVisit))
    }

    private static func place(near endpoint: CLLocationCoordinate2D, visit: CLLocationCoordinate2D?) -> CLLocationCoordinate2D {
        guard let visit, endpoint.location.distance(from: visit.location) <= placeRadius else { return endpoint }
        return visit
    }
}

struct AutomaticVisitBoundary: Codable, Sendable {
    let routeID: UUID
    let id: PersistentIdentifier
    let previous: UUID?
    let session: Date
    let start: Date
    let end: Date
    let origin: StoredCoordinate
    let destination: StoredCoordinate
    let startsWithVisit: Bool
    let endsWithVisit: Bool
    let endedAtRest: Bool

    var hasArrivalMemory: Bool?
    var initialPause: RouteVisit?
    var finalPause: RouteVisit?
    var startsDriving = false
    var endsDriving = false

    var decision: String?
    var name: String?

    func continuesDrive(from previous: Self, usesStopgapRules: Bool = true) -> Bool {
        let gap = start.timeIntervalSince(previous.end)
        let allowedGap: Bool
        if usesStopgapRules {
            allowedGap = previous.endedAtRest
                ? (0..<SegmentBuilder.minimumPausedVisitDuration).contains(gap)
                : (0..<AutomaticTrips.shortStop).contains(gap)
        } else {
            allowedGap = previous.endedAtRest && (0...ArrivalMotion.maximumResumption).contains(gap)
        }
        return self.previous == previous.routeID && session == previous.session &&
            previous.endsDriving && startsDriving && !previous.endsWithVisit && !startsWithVisit &&
            decision != "confirmed" && hasArrivalMemory != true && allowedGap &&
            previous.destination.coordinate.location.distance(from: origin.coordinate.location) <= RouteReview.placeRadius
    }

    /// True when layout-invariant session, timing, and distance bounds allow joining under current or earlier layouts.
    func couldContinueDrive(from previous: Self) -> Bool {
        let gap = start.timeIntervalSince(previous.end)
        let allowedGap = previous.endedAtRest
            ? (0...ArrivalMotion.maximumResumption).contains(gap)
            : (0..<AutomaticTrips.shortStop).contains(gap)
        return self.previous == previous.routeID && session == previous.session &&
            decision != "confirmed" && allowedGap &&
            previous.destination.coordinate.location.distance(from: origin.coordinate.location) <= RouteReview.placeRadius
    }

    static func candidates(in sources: [UUID: Self], continuing: [UUID: UUID], calendar: Calendar,
                           usesStopgapRules: Bool = true) -> [RouteVisit] {
        return sources.values.compactMap { departure in
            guard continuing[departure.routeID] == nil, let previous = departure.previous, let arrival = sources[previous],
                  arrival.endedAtRest, arrival.session == departure.session,
                  departure.decision != "ignored" || arrival.finalPause != nil || departure.initialPause != nil,
                  departure.decision == "confirmed" || departure.hasArrivalMemory == true || ((!arrival.endsWithVisit || arrival.finalPause != nil) &&
                      (!departure.startsWithVisit || departure.initialPause != nil))
            else { return nil }
            let duration = departure.start.timeIntervalSince(arrival.end)
            guard duration >= AutomaticTrips.shortStop, duration <= 24 * 3600 else { return nil }
            let distance = arrival.destination.coordinate.location.distance(from: departure.origin.coordinate.location)
            // Overnight GPS drift or leaving a large campus/mall from another entrance can exceed 100 m.
            let allowedRadius: CLLocationDistance
            if !usesStopgapRules {
                allowedRadius = RouteReview.placeRadius
            } else if duration >= 3600 && (arrival.endsDriving || departure.startsDriving) {
                allowedRadius = 220
            } else if duration >= 3 * 3600 {
                allowedRadius = 160
            } else {
                allowedRadius = RouteReview.placeRadius
            }
            guard distance <= allowedRadius else { return nil }
            if arrival.finalPause != nil || departure.initialPause != nil {
                let from = arrival.finalPause?.coordinate ?? arrival.destination.coordinate
                let to = departure.initialPause?.coordinate ?? departure.origin.coordinate
                guard from.location.distance(from: to.location) <= SegmentBuilder.stayRadius || departure.decision == "confirmed" || departure.hasArrivalMemory == true else { return nil }
            }
            var visit = RouteVisit(id: departure.id, date: calendar.startOfDay(for: arrival.end), startedAt: arrival.end,
                                   endedAt: departure.start, coordinate: arrival.destination.coordinate)
            visit.isConfirmed = departure.decision == "confirmed"
            visit.visitName = departure.name
            visit.sourceArrivalID = previous
            visit.sourceDepartureID = departure.routeID
            visit.departurePosition = departure.origin
            return visit
        }
    }
}

/// A confirmed gap remains editable after a new detector recognizes additional dwell on either edge.
struct ResolvedVisitGaps {
    enum VisitDecision { case ignored, visit(Date) }
    private(set) var visitDecisions: [PersistentIdentifier: VisitDecision] = [:]
    private let continuing: [UUID: UUID]
    private(set) var incorporated = Set<PersistentIdentifier>()
    private(set) var foldedPauses: [PersistentIdentifier: Set<PersistentIdentifier>] = [:]
    private(set) var observedEdges: [PersistentIdentifier: [RouteVisit]] = [:]
    private(set) var gaps: [RouteVisit] = []

    init(_ routes: [(AutomaticVisitBoundary, [RouteVisit])], calendar: Calendar, usesStopgapRules: Bool = true) {
        let byRoute = Dictionary(uniqueKeysWithValues: routes.map { ($0.0.routeID, $0.1) })
        let sources = Dictionary(uniqueKeysWithValues: routes.map { ($0.0.routeID, $0.0) })
        continuing = Dictionary(uniqueKeysWithValues: sources.values.compactMap { next -> (UUID, UUID)? in
            guard let id = next.previous, let previous = sources[id],
                  next.continuesDrive(from: previous, usesStopgapRules: usesStopgapRules) else { return nil }
            return (next.routeID, id)
        })
        let candidates = AutomaticVisitBoundary.candidates(in: sources, continuing: continuing, calendar: calendar,
                                                           usesStopgapRules: usesStopgapRules)
        // One recording can be both the departure of one gap and the arrival of the
        // next. Join through it only when the same compact pause covers the whole route.
        // The first boundary owns the editable decision. A separately edited later
        // boundary keeps its own row and attachments.
        var chains: [[RouteVisit]] = []
        for candidate in candidates.sorted(by: { $0.startedAt < $1.startedAt }) {
            if let last = chains.indices.last, let previous = chains[last].last,
               let middleID = candidate.sourceArrivalID, previous.sourceDepartureID == middleID,
               let middle = sources[middleID], let pause = middle.initialPause, pause.id == middle.finalPause?.id,
               let nextID = candidate.sourceDepartureID, let next = sources[nextID],
               next.decision == nil, next.hasArrivalMemory != true,
               chains[last][0].coordinate.location.distance(from: candidate.coordinate.location) <= SegmentBuilder.stayRadius {
                chains[last].append(candidate)
            } else { chains.append([candidate]) }
        }
        for chain in chains {
            let first = chain[0], last = chain[chain.count - 1]
            let ignored = first.sourceDepartureID.flatMap { sources[$0]?.decision } == "ignored"
            var start = first.startedAt
            var end = last.endedAt
            var componentIDs: [PersistentIdentifier] = []
            for link in chain {
                let left = link.sourceArrivalID.flatMap { sources[$0]?.finalPause }
                let right = link.sourceDepartureID.flatMap { sources[$0]?.initialPause }
                for pause in [left, right].compactMap({ $0 }) where
                    pause.coordinate.location.distance(from: link.coordinate.location) <= SegmentBuilder.stayRadius {
                    guard incorporated.insert(pause.id).inserted else { continue }
                    componentIDs.append(pause.id)
                    if !ignored { foldedPauses[first.id, default: []].insert(pause.id) }
                    start = min(start, pause.startedAt)
                    end = max(end, pause.endedAt)
                }
            }
            if ignored {
                for id in componentIDs { visitDecisions[id] = .ignored }
                continue
            }
            if first.isConfirmed {
                let before = first.sourceArrivalID.flatMap { byRoute[$0]?.last }
                let after = last.sourceDepartureID.flatMap { byRoute[$0]?.first }
                for (edge, anchor) in [(before, first.coordinate), (after, last.departurePosition?.coordinate ?? first.coordinate)] {
                    guard let edge, !edge.isConfirmed, edge.visitName == nil, edge.hasMemory != true else { continue }
                    guard edge.coordinate.location.distance(from: anchor.location) <= RouteReview.placeRadius,
                          edge.endedAt == first.startedAt || edge.startedAt == last.endedAt,
                          incorporated.insert(edge.id).inserted else { continue }
                    componentIDs.append(edge.id)
                    observedEdges[first.id, default: []].append(edge)
                    start = min(start, edge.startedAt)
                    end = max(end, edge.endedAt)
                }
            }
            var visit = RouteVisit(id: first.id, date: calendar.startOfDay(for: start), startedAt: start,
                                   endedAt: end, coordinate: first.coordinate)
            visit.isConfirmed = first.isConfirmed
            visit.visitName = first.visitName
            visit.sourceArrivalID = first.sourceArrivalID
            visit.sourceDepartureID = first.sourceDepartureID
            visit.lastDepartureID = last.sourceDepartureID
            visit.departurePosition = last.departurePosition
            for id in componentIDs { visitDecisions[id] = .visit(start) }
            gaps.append(visit)
        }
    }

    func continuesDrive(from previous: UUID, to next: UUID) -> Bool {
        continuing[next] == previous
    }

    func sharedTripKeys(_ routes: [(UUID, [RouteReviewEntry])]) -> [RouteMemoryKey: RouteMemoryKey] {
        guard !continuing.isEmpty else { return [:] }
        let trips = Dictionary(uniqueKeysWithValues: routes)
        var links: [RouteMemoryKey: RouteMemoryKey] = [:]
        for (next, previous) in continuing {
            guard let tail = trips[previous]?.max(by: { $0.endedAt < $1.endedAt })?.memoryKey,
                  let head = trips[next]?.min(by: { $0.startedAt < $1.startedAt })?.memoryKey else { continue }
            links[head] = tail
        }
        var resolved: [RouteMemoryKey: RouteMemoryKey] = [:]
        for key in links.keys where resolved[key] == nil {
            var path = Set<RouteMemoryKey>()
            var first = key
            while let previous = links[first], path.insert(first).inserted {
                if let known = resolved[previous] { first = known; break }
                first = previous
            }
            for part in path { resolved[part] = first }
        }
        return resolved
    }

    /// Join only explicitly linked neighbours, keeping every recorded geometry break.
    func joinDriveLegs<T>(_ items: [(UUID?, T)], start: KeyPath<T, Date>, combine: (T, T) -> T?) -> [T] {
        var result: [T] = []
        var previousOwner: UUID?
        for (owner, item) in items.sorted(by: { $0.1[keyPath: start] < $1.1[keyPath: start] }) {
            if let owner, let previousOwner, continuing[owner] == previousOwner,
               let index = result.indices.last, let joined = combine(result[index], item) {
                result[index] = joined
            } else {
                result.append(item)
            }
            previousOwner = owner
        }
        return result
    }

    func journeys(_ items: [(UUID?, RouteJourney)]) -> [RouteJourney] {
        joinDriveLegs(items, start: \.departedAt) { first, next in
            let durations = first.modeDurations.merging(next.modeDurations, uniquingKeysWith: +)
            return RouteJourney(id: first.id, endpoints: first.endpoints.continuing(to: next.endpoints), departedAt: first.departedAt,
                                duration: next.departedAt.addingTimeInterval(next.duration).timeIntervalSince(first.departedAt),
                                mode: RouteJourney.dominantMode(in: durations), departureStay: first.departureStay,
                                arrivalStay: next.arrivalStay, modeDurations: durations)
        }
    }

    func placeVisits(_ observations: [RouteVisit]) -> [RouteVisit] {
        observations.filter { !incorporated.contains($0.id) } + gaps.filter(\.isConfirmed)
    }
}

extension RouteVisit {
    func dailyInferredStays(calendar: Calendar) -> [(Date, StayEvent)] {
        var result: [(Date, StayEvent)] = []
        var day = calendar.startOfDay(for: startedAt)
        while day < endedAt, let end = calendar.dateInterval(of: .day, for: day)?.end {
            var stay = StayEvent(id: id, visitID: id, coordinate: coordinate,
                                 startedAt: max(day, startedAt), endedAt: min(end, endedAt))
            stay.isInferred = true
            stay.isCandidate = !isConfirmed
            stay.sourceArrivalID = sourceArrivalID
            stay.visitName = visitName
            result.append((day, stay))
            day = end
        }
        return result
    }
}

struct ConfirmedVisitEdges {
    private let starts: [UUID: RouteVisit]
    private let ends: [UUID: RouteVisit]

    init(visits: [RouteVisit]) {
        let confirmed = visits.filter(\.isConfirmed)
        starts = Dictionary(confirmed.compactMap { v in (v.lastDepartureID ?? v.sourceDepartureID).map { ($0, v) } }, uniquingKeysWith: { first, _ in first })
        ends = Dictionary(confirmed.compactMap { v in v.sourceArrivalID.map { ($0, v) } }, uniquingKeysWith: { first, _ in first })
    }

    private func matches(_ time: Date, _ position: CLLocationCoordinate2D, _ edge: Date, _ anchor: CLLocationCoordinate2D) -> Bool {
        abs(time.timeIntervalSince(edge)) <= LocationSampling.maximumGap &&
            position.location.distance(from: anchor.location) <= RouteReview.placeRadius
    }

    func names(for boundary: AutomaticVisitBoundary?, endpoints: RouteReviewEntry.Endpoints,
               start: Date, end: Date) -> RouteReviewEntry.Endpoints {
        guard let boundary else { return endpoints }
        var updated = endpoints
        if let visit = starts[boundary.routeID],
           matches(start, endpoints.start, visit.endedAt, visit.departurePosition?.coordinate ?? visit.coordinate) {
            updated.startName = visit.visitName
        }
        if let visit = ends[boundary.routeID], matches(end, endpoints.end, visit.startedAt, visit.coordinate) {
            updated.endName = visit.visitName
        }
        return updated
    }

    func applying(to journey: RouteJourney, boundary: AutomaticVisitBoundary?) -> RouteJourney {
        guard let boundary else { return journey }
        var updated = journey
        let end = journey.departedAt.addingTimeInterval(journey.duration)
        updated.endpoints = names(for: boundary, endpoints: journey.endpoints, start: journey.departedAt, end: end)
        if let visit = starts[boundary.routeID],
           matches(journey.departedAt, journey.endpoints.start, visit.endedAt, visit.departurePosition?.coordinate ?? visit.coordinate) {
            updated.departureStay = .init(coordinate: visit.coordinate, time: visit.endedAt)
        }
        if let visit = ends[boundary.routeID], matches(end, journey.endpoints.end, visit.startedAt, visit.coordinate) {
            updated.arrivalStay = .init(coordinate: visit.coordinate, time: visit.startedAt)
        }
        return updated
    }
}

/// A Today-only inference. The archive continues to own every observation and editable entry.
struct TodayPlaceStay: Identifiable {
    var id: Date { startedAt }
    fileprivate(set) var startedAt: Date
    let name: String?
    var end: Date?
    let center: CLLocationCoordinate2D
    private var lastSeen: Date
    fileprivate var visitID: PersistentIdentifier?
    private let session: Date?

    static func live(in review: RouteReview, routes: [RecordedRoute], now: Date, places: RoutePlaceSnapshot,
                     activeSession: Date?) -> [Self] {
        guard let activeSession, let route = routes.first, route.isAutomatic == true,
              route.automaticSessionStart == activeSession,
              let last = route.points.max(by: { $0.timestamp < $1.timestamp })?.locationPoint else { return [] }
        let tail = review.days.first?.entries.last?.stay
        let stopped = (route.automaticPauseAt != nil && route.endedAtRest == true) || (tail?.endedAt == last.timestamp && !route.isFinished)
        guard var live = Self(run: [last][...], places: places, session: activeSession, stopped: stopped, legacyEnd: false) else { return [] }
        if let tail, tail.endedAt >= last.timestamp, tail.startedAt <= now,
           tail.coordinate.location.distance(from: last.fix) <= SegmentBuilder.stayRadius {
            live.startedAt = tail.fullAnchor?.start ?? tail.startedAt
            live.visitID = tail.visitID
        }
        return [live]
    }

    private func contains(_ point: LocationPoint<PersistentIdentifier>, places: RoutePlaceSnapshot) -> Bool {
        guard center.location.distance(from: point.fix) <= RouteReview.placeRadius else { return false }
        if let other = places.savedPlace(near: point.coordinate) {
            return other.center.latitude == center.latitude && other.center.longitude == center.longitude
        }
        return name == nil
    }

    private mutating func observe(_ run: ArraySlice<LocationPoint<PersistentIdentifier>>,
                                  places: RoutePlaceSnapshot) -> Bool {
        let nearby = run.prefix { contains($0, places: places) }
        if let last = nearby.last { lastSeen = last.timestamp }
        return nearby.endIndex == run.endIndex
    }

    private init?(run: ArraySlice<LocationPoint<PersistentIdentifier>>, places: RoutePlaceSnapshot,
                  session: Date?, stopped: Bool, legacyEnd: Bool) {
        guard let first = run.first, let last = run.last else { return nil }
        let place = places.savedPlace(near: last.coordinate)
        guard stopped || (legacyEnd && place != nil) else { return nil }
        self.session = session
        name = place?.name
        center = place?.center ?? last.coordinate
        lastSeen = last.timestamp
        startedAt = last.timestamp
        if run.allSatisfy({ contains($0, places: places) }) { startedAt = first.timestamp }
    }

    @MainActor fileprivate static func project(
        routes: [RecordedRoute], now: Date, calendar: Calendar, places: RoutePlaceSnapshot, activeSession: Date?,
        slicesFor: (RecordedRoute) -> [SegmentBuilder.Slice<PersistentIdentifier>]
    ) -> [Self] {
        let midnight = calendar.startOfDay(for: now)
        var result: [Self] = []
        var pending: Self?

        func finish() {
            if var stay = pending, stay.lastSeen >= midnight,
               stay.lastSeen.timeIntervalSince(stay.startedAt) >= AutomaticTrips.shortStop {
                stay.end = stay.lastSeen
                result.append(stay)
            }
            pending = nil
        }

        // Follow same-place recordings back past midnight to find the original arrival.
        let current = routes.prefix { $0.startedAt >= midnight }
        var relevant = Array(current)
        var overnightPlace: Self?
        for route in routes.dropFirst(current.count) {
            guard route.isAutomatic == true else { break }
            let slices = slicesFor(route)
            guard let tail = slices.last?.points.suffix(1) else { break }
            if overnightPlace == nil {
                overnightPlace = Self(run: tail, places: places, session: route.automaticSessionStart,
                                      stopped: true, legacyEnd: false)
            }
            guard let overnightPlace else { break }
            if let session = overnightPlace.session, route.startedAt < session { break }
            relevant.append(route)
            if route.arrivalDecision == "ignored" || !slices.allSatisfy({ slice in
                slice.points.allSatisfy { overnightPlace.contains($0, places: places) }
            }) { break }
        }
        for route in relevant.reversed() {
            guard route.isAutomatic == true else { finish(); continue }
            // Early automatic routes predate the session field. Link only when their time is
            // covered by the same switch-on as the next recording.
            if let previous = pending, let session = route.automaticSessionStart,
               previous.session.map({ $0 != session }) ?? (previous.startedAt < session) {
                finish()
            }
            if route.arrivalDecision == "ignored" { finish() }
            let slices = slicesFor(route)
            for (index, slice) in slices.enumerated() {
                if slice.visitCoordinate != nil {
                    let points = slice.points
                    finish()
                    // A completed visit has its own review row. At the live tail, Today
                    // can still extend the stay while the recorder is resting here.
                    let observed: Bool = if case .stay = slice { true } else { false }
                    if route.id == relevant.first?.id, index == slices.count - 1, route.endedAtRest == true || (observed && !route.isFinished),
                       let activeSession, activeSession == route.automaticSessionStart, let anchor = points.first,
                       !route.points.contains(where: { $0.persistentModelID == anchor.id && $0.pauseVisitDecision == "ignored" }) {
                        pending = Self(run: points, places: places, session: activeSession, stopped: true, legacyEnd: false)
                        pending?.visitID = anchor.id
                    }
                    continue
                }
                let points = slice.points
                var start = points.startIndex
                while start < points.endIndex {
                    let next = points[(start + 1)...].firstIndex { $0.startsRecordingRun == true } ?? points.endIndex
                    let run = points[start..<next]
                    if pending?.observe(run, places: places) == false { finish() }
                    if pending == nil {
                        let final = index == slices.count - 1 && next == points.endIndex
                        pending = Self(run: run, places: places, session: route.automaticSessionStart,
                                       stopped: final && route.endedAtRest == true,
                                       legacyEnd: final && route.isFinished && route.endedAtRest == nil)
                    }
                    start = next
                }
            }
        }
        if let stay = pending, let activeSession, stay.startedAt >= activeSession,
           stay.session == nil || stay.session == activeSession, stay.lastSeen <= now {
            result.append(stay)
        } else { finish() }
        return result
    }
}
