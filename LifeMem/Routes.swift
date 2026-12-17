import CoreLocation
import Foundation
import SwiftData

struct RouteReviewRevision: Hashable, Sendable {
    struct RouteVersion: Hashable, Codable, Sendable {
        let id: UUID
        private(set) var pointCount: Int
        let visitRevision: UUID?
        let endedAtRest: Bool?
        let isAutomatic: Bool?
        let isFinished: Bool
        let arrivalDecision: String?
        let arrivalName: String?
        let sessionStart: Date?
        let previousRoute: UUID?

        func canDisplay(whileAppending newer: Self) -> Bool {
            guard newer.pointCount >= pointCount else { return false }
            var updated = self
            updated.pointCount = newer.pointCount
            return updated == newer
        }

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
    let savedPlaces: RoutePlaceSnapshot?

    let courtTrainings: [CourtTraining]

    init(calendar: Calendar, routes: [RecordedRoute], savedPlaces: RoutePlaceSnapshot? = nil,
         courtTrainings: [CourtTraining] = []) {
        self.savedPlaces = savedPlaces
        self.courtTrainings = courtTrainings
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

// Historical layouts can share a row key in either direction along these explicit links.
private struct LegacyRouteLinks {
    private let known: [UUID: RecordedRoute]
    private var neighbors: [UUID: [UUID]] = [:]

    init(_ routes: [RecordedRoute]) {
        known = Dictionary(uniqueKeysWithValues: routes.map { ($0.id, $0) })
        for route in routes {
            if let previous = route.previousAutomaticRouteID {
                neighbors[route.id, default: []].append(previous)
                neighbors[previous, default: []].append(route.id)
            }
        }
    }

    func owners(of selected: [RecordedRoute]) -> [RecordedRoute] {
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
}

@MainActor
final class RouteReviewCache {
    private var keepsTodaySlices = false
    private var revision: RouteReviewRevision?
    private var contributionCalendar: Calendar?
    private var contributions: [RouteReviewRevision.RouteVersion: RouteReview.Contribution] = [:]
    private var snapshot: RouteReview?
    private var dayNeighbors: (date: Date, revision: RouteReviewRevision, owners: Set<UUID>)?

    struct VisitVersion: Hashable, Sendable {
        let arrival, departure, recording: Date?
        let period: Date
        let latitude, longitude, accuracy: Double
        let id: UUID
        let received: Date
        let revision: UUID?

        init(_ visit: RecordedVisit) {
            arrival = visit.arrivalDate
            departure = visit.departureDate
            recording = visit.recordingSessionStart
            period = visit.sessionStart
            latitude = visit.latitude
            longitude = visit.longitude
            accuracy = visit.horizontalAccuracy
            id = visit.id
            received = visit.receivedAt
            revision = visit.editRevision
        }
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
        return review(routes: LegacyRouteLinks(routes).owners(of: subset), calendar: calendar)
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
        let related = LegacyRouteLinks(routes).owners(of: [route])
        guard related.count > 1 else { return RouteReview(contributions: [source], calendar: calendar) }
        let context = related.map { $0.id == route.id ? source : RouteReview.contribution(for: $0, calendar: calendar) }
        return RouteReview(contributions: [source], calendar: calendar, keyContext: context)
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
    private(set) var id = UUID()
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
        var gpsCoverage: [Date: [DateInterval]] = [:]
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
                DailySummary(day: RouteReviewDay(date: date, entries: entries, gpsCoverage: gpsCoverage[date] ?? []))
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
        let coverage = contributions.reduce(into: [Date: [DateInterval]]()) { $0.merge($1.gpsCoverage, uniquingKeysWith: +) }
        let projected = Set(entriesByDay.keys).union(gaps.keys).sorted(by: >).map { date in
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
            return RouteReviewDay(date: date, entries: entries, gaps: gaps[date] ?? [], earlierTimelines: timelines, retainedKeys: retained, gpsCoverage: coverage[date] ?? [])
        }
        let bound = usesStopgapRules ? Self.attachMemories(sources.flatMap(\.anchoredMemories), to: projected, calendar: calendar) : projected
        days = RouteReviewDay.indexingPhotos(bound, calendar: calendar, resolveRetained: usesStopgapRules)
        places = RoutePlace.group(resolved.placeVisits(contributions.flatMap(\.visits)), within: SegmentBuilder.stayRadius)
        journeys = resolved.journeys(contributions.flatMap { item in
            item.journeys.map { (item.boundary?.routeID, edges.applying(to: $0, boundary: item.boundary)) }
        })
    }

    /// Resolve once for the full observation, even when several days or drive legs share it.
    static func attachMemories(_ memories: [RouteMemoryKey], to days: [RouteReviewDay], calendar: Calendar = .current,
                               preserving existingOwners: Set<UUID> = [],
                               retainingArchivedKeys: Set<String> = [], archiveDayRanges: [String: ClosedRange<Date>] = [:]) -> [RouteReviewDay] {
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
        // Spoken notes identify one instant. Keep the ordinary editor and attachment keys intact.
        var spoken: [Date: [RouteMemoryKey]] = [:]
        for memory in Set(memories) {
            guard let anchor = memory.anchor else { continue }
            if memory.isQuickNote {
                spoken[calendar.startOfDay(for: anchor.end), default: []].append(memory)
                continue
            }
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
            var records = attached[key] ?? []
            if row.stay != nil, !row.previousVisitKeys.isEmpty,
               retainingArchivedKeys.contains(key.value), !used.contains(key.value) {
                // A legacy note without an anchor still belongs to this known visit key.
                var original = key
                original.anchor = anchor
                records.append(original)
            }
            records.sort {
                if $0 == key { return $1 != key }
                if $1 == key { return false }
                return $0.value < $1.value
            }
            if let first = records.first {
                copy.memoryKey = first
                copy.additionalMemoryKeys = Set(records.dropFirst() + row.additionalMemoryKeys)
                    .filter { $0 != first }.sorted { $0.value < $1.value }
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
        let unscoped = retainingArchivedKeys.subtracting(archiveDayRanges.keys)
        var keysByDay: [Date: Set<String>] = [:]
        for (key, range) in archiveDayRanges {
            if range.lowerBound == range.upperBound {
                keysByDay[range.lowerBound, default: []].insert(key)
            } else {
                for day in days where range.contains(day.date) { keysByDay[day.date, default: []].insert(key) }
            }
        }
        return days.map { day in
            var entries = day.entries.map(bind)
            if let notes = spoken[day.date] { attachSpokenNotes(notes, to: &entries) }
            let visible = Set(entries.flatMap(\.journalParts).flatMap(\.memoryKeys).map(\.value))
            var retained = day.retainedKeys.mapValues { $0.subtracting(bound) }
            var remaining = unscoped.union(keysByDay[day.date] ?? []).subtracting(visible)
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
                                  earlierTimelines: day.earlierTimelines, retainedKeys: retained, journalLayout: day.journalLayout, gpsCoverage: day.gpsCoverage)
        }
    }

    private static func attachSpokenNotes(_ notes: [RouteMemoryKey], to entries: inout [RouteReviewEntry]) {
        // Re-evaluate when a live trip grows or becomes a stay. Never reach across a gap,
        // a different recording or midnight to select a convenient nearby row.
        let ordered = notes.sorted {
            if $0.anchor?.end == $1.anchor?.end { return $0.value < $1.value }
            return ($0.anchor?.end ?? .distantPast) < ($1.anchor?.end ?? .distantPast)
        }
        for note in ordered {
            guard let anchor = note.anchor, let position = anchor.coordinate?.coordinate.location else { continue }
            var stays: [Int] = []
            var trips: [Int] = []
            for i in entries.indices {
                let row = entries[i]
                guard let key = row.memoryKey, key.owner == note.owner || row.sourceRoutes.contains(note.owner),
                      row.startedAt <= anchor.end, row.endedAt >= anchor.start else { continue }
                if let stay = row.stay {
                    if (row.endedAt >= anchor.end || anchor.kind == .stay) &&
                        stay.coordinate.location.distance(from: position) <= SegmentBuilder.stayRadius { stays.append(i) }
                } else if row.kind == .trip, anchor.kind == .trip, row.segments.contains(where: {
                    guard let fix = $0.coordinate(at: max(anchor.start, row.startedAt)) else { return false }
                    return fix.location.distance(from: position) <= SegmentBuilder.stayRadius
                }) {
                    trips.append(i)
                }
            }
            let matches = stays.isEmpty ? trips : stays
            guard matches.count == 1, let index = matches.first else { continue }
            entries[index].additionalMemoryKeys.append(note)
        }
    }

    fileprivate init(_ values: ArchiveValues, fallback: LegacyJournalTimeline) {
        id = values.id
        days = values.days.map { $0.day(fallback: fallback) }
        places = values.places
        journeys = values.journeys
        visitDecisions = values.decisions
    }

    /// Assemble independently segmented recording sessions using the same daily ordering and place grouping.
    fileprivate init(combining reviews: [RouteReview], calendar: Calendar, revision: RouteReviewRevision? = nil) {
        let grouped = Dictionary(grouping: reviews.flatMap(\.days), by: \.date)
        var combined = grouped.keys.sorted(by: >).map { date in
            let parts = grouped[date]!
            var retained: [EarlierRouteLayout: Set<String>] = [:]
            for part in parts {
                for (layout, keys) in part.retainedKeys { retained[layout, default: []].formUnion(keys) }
            }
            let rows = parts.flatMap(\.entries).sorted {
                $0.startedAt == $1.startedAt ? $0.journalKey < $1.journalKey : $0.startedAt < $1.startedAt
            }
            var photos = RouteReviewDay.PhotoContext()
            for part in parts {
                photos.dates.merge(part.photoContext.dates) { Set($0).union($1).sorted() }
            }
            return RouteReviewDay(date: date, entries: rows, gaps: parts.flatMap(\.gaps).sorted { $0.interval.start < $1.interval.start },
                                  retainedKeys: retained, photoContext: photos, gpsCoverage: parts.flatMap(\.gpsCoverage))
        }
        // Resolve against the complete day, after all recording sessions have been combined.
        // Keep raw session blocks reusable when a watch syncs or a link is edited.
        let venues = CourtTraining.venues(for: revision?.courtTrainings ?? [], in: combined, calendar: calendar,
                                          places: revision?.savedPlaces)
        var visits = reviews.flatMap(\.places).flatMap(\.visits)
        var trips = reviews.flatMap(\.journeys)
        if !venues.isEmpty {
            for index in combined.indices {
                let day = combined[index]
                var rows = day.entries
                for i in rows.indices {
                    if let visit = rows[i].stay?.visitID { rows[i].stay?.courtCenter = venues[visit] }
                    rows[i].endpoints?.applyVenues(venues)
                }
                combined[index] = RouteReviewDay(date: day.date, entries: rows, gaps: day.gaps, retainedKeys: day.retainedKeys,
                                                 photoContext: day.photoContext, gpsCoverage: day.gpsCoverage)
            }
            for index in visits.indices {
                if let center = venues[visits[index].id] { visits[index].savedCenter = center }
            }
            for index in trips.indices {
                var trip = trips[index]
                trip.endpoints.applyVenues(venues)
                if let id = trip.endpoints.startVisitID, let site = venues[id], let stay = trip.departureStay {
                    trip.departureStay = .init(coordinate: site.coordinate, time: stay.time)
                }
                if let id = trip.endpoints.endVisitID, let site = venues[id], let stay = trip.arrivalStay {
                    trip.arrivalStay = .init(coordinate: site.coordinate, time: stay.time)
                }
                trips[index] = trip
            }
        }
        let evidence = StayEvidence(runs: reviews.flatMap { $0.stayEvidence.runs }, sites: reviews.flatMap { $0.stayEvidence.sites })
        if let revision {
            Self.groupContinuousVisits(in: &combined, visits: &visits, journeys: &trips, places: revision.savedPlaces, evidence: evidence)
        } else {
            stayEvidence = evidence
        }
        days = RouteReviewDay.indexingPhotos(combined, calendar: calendar, resolveRetained: false)
        places = RoutePlace.group(visits, within: SegmentBuilder.stayRadius)
        journeys = trips.sorted { $0.departedAt < $1.departedAt }
        visitDecisions = reviews.reduce(into: [:]) { $0.merge($1.visitDecisions, uniquingKeysWith: { old, _ in old }) }
    }

    /// Carry the source observations through the session cache. Day-level grouping must
    /// also see fixes and short or open system visits that did not produce timeline rows.
    private struct StayEvidence {
        typealias Point = LocationPoint<PersistentIdentifier>
        struct SystemSite {
            let start: Date
            let end: Date?
            let accuracy: CLLocationAccuracy
            let coordinate: CLLocationCoordinate2D
        }

        var runs: [[Point]] = []
        var sites: [SystemSite] = []

        func supports(_ left: StayEvent, _ right: StayEvent, places: RoutePlaceSnapshot, overnight: Bool) -> Bool {
            let start = left.endedAt, end = right.startedAt
            // Manual stays have an editing anchor too. The archive adds a venue observation only for automatic stays.
            let manual = left.venueObservation == nil
            let a = left.venueObservation?.coordinate ?? left.coordinate
            let b = right.venueObservation?.coordinate ?? right.coordinate
            let category = places.category(for: a)
            let trusted = category == .home || category == .work
            let usualLimit: TimeInterval = manual ? 3 * 3600 : ArrivalMotion.maximumResumption
            let limit: TimeInterval = trusted ? (overnight ? 12 * 3600 : usualLimit) : 3600
            guard start <= end, end.timeIntervalSince(start) <= limit,
                  manual == (right.venueObservation == nil),
                  !manual || (left.isInferred != true && right.isInferred != true),
                  left.visitName == nil, right.visitName == nil,
                  let site = places.savedPlace(near: a), let other = places.savedPlace(near: b),
                  StoredCoordinate(site.center) == StoredCoordinate(other.center),
                  // The duration/accuracy tie-breaker may resolve an automatic visit
                  // to a different venue than its nearest raw observation.
                  manual || (StoredCoordinate(left.coordinate) == StoredCoordinate(site.center) &&
                             StoredCoordinate(right.coordinate) == StoredCoordinate(site.center)) else { return false }
            let center = site.center.location
            func nearby(_ coordinate: CLLocationCoordinate2D) -> Bool {
                let radius = manual && overnight ? 15 : (manual || !trusted ? 25 : SegmentBuilder.stayRadius)
                guard coordinate.location.distance(from: center) <= radius else { return false }
                guard let match = places.savedPlace(near: coordinate) else { return true }
                return StoredCoordinate(match.center) == StoredCoordinate(site.center)
            }
            guard nearby(a), nearby(b), !sites.contains(where: {
                $0.start < end && ($0.end ?? $0.start) > start && !nearby($0.coordinate)
            }) else { return false }
            if start == end && !manual { return true }

            // Each run is sorted. Check the closest bracketing fixes and all intervening
            // points, including those from other sessions and otherwise invisible fragments.
            var before: Point?, after: Point?
            var walkingFixes = 0
            var observedInside = false
            for run in runs {
                guard let first = run.first, let last = run.last,
                      first.timestamp <= right.endedAt, last.timestamp >= left.startedAt else { continue }
                var lo = 0, hi = run.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if run[mid].timestamp < start { lo = mid + 1 } else { hi = mid }
                }
                for point in run[max(0, lo - 1)...] {
                    if point.timestamp > right.endedAt { break }
                    if point.timestamp < left.startedAt { continue }
                    if point.timestamp <= start, before == nil || before!.timestamp < point.timestamp { before = point }
                    if point.timestamp > start && point.timestamp < end { observedInside = true }
                    if (manual || !trusted) && point.timestamp >= start && point.timestamp <= end && point.mode == .walking {
                        walkingFixes += 1
                        if walkingFixes > 2 { return false }
                    }
                    if point.timestamp >= end {
                        if after == nil || point.timestamp < after!.timestamp { after = point }
                        break
                    }
                    if point.timestamp >= start,
                       point.mode == .automotive || point.mode == .cycling || !nearby(point.coordinate) { return false }
                }
            }
            // Other saved places require positive evidence inside a quiet interval.
            // Grouping must never turn a candidate into a confirmed visit.
            guard trusted || start == end || observedInside else { return false }
            if let before, let after {
                if manual && (before.timestamp != start || after.timestamp != end) { return false }
                return nearby(before.coordinate) && nearby(after.coordinate) &&
                    SegmentBuilder.supportsSameSiteGap(before, after, center: center)
            }
            // During sleep the system may report the next visit before GPS restarts.
            // Accept a precise, closed system boundary on just one side of the gap.
            guard overnight, trusted, !manual, let point = before ?? after,
                  nearby(point.coordinate), point.mode != .automotive, point.mode != .cycling else { return false }
            return sites.contains { site in
                guard let departure = site.end, site.start < departure, (0...30).contains(site.accuracy),
                      nearby(site.coordinate), point.fix.distance(from: site.coordinate.location) <= SegmentBuilder.stayRadius else { return false }
                return before == nil ? (left.isInferred != true && departure == start) :
                    (right.isInferred != true && site.start == end)
            }
        }
    }

    private var stayEvidence = StayEvidence()

    /// Apply only after sorting *all* sessions and resolving venues. The fragments stay
    /// independently addressable for edits, coverage, workout links and journal selection.
    private static func groupContinuousVisits(in days: inout [RouteReviewDay], visits: inout [RouteVisit], journeys: inout [RouteJourney],
                                              places: RoutePlaceSnapshot?, evidence: StayEvidence) {
        guard let places, visits.count > 1 else { return }
        let positions = Dictionary(uniqueKeysWithValues: visits.indices.map { (visits[$0].id, $0) })
        var roots: [RouteVisit.ID: RouteVisit.ID] = [:]
        var indoorJourneys = Set<RouteJourney.ID>()
        var previous: StayEvent?
        var priorDay: Int?
        for d in days.indices.reversed() {
            let original = RouteReviewDay.Recording(entries: days[d].entries, gaps: days[d].gaps)
            var fragments: [Int] = []
            var redundant = Set<Int>()
            for i in days[d].entries.indices {
                let row = days[d].entries[i]
                guard var stay = row.stay else {
                    if (row.kind == .fragment && row.memoryKeys.isEmpty && row.moves.isEmpty) ||
                        (row.isUnannotatedManualMove && row.additionalMemoryKeys.isEmpty && row.moves.allSatisfy({ $0.mode == .walking || $0.mode == .unknown })) {
                        fragments.append(i)
                    } else {
                        previous = nil
                        fragments.removeAll()
                    }
                    continue
                }
                let source = stay.visitID
                let manual = stay.venueObservation == nil
                let category = places.category(for: stay.venueObservation?.coordinate ?? stay.coordinate)
                let ordinary = category != .home && category != .work
                let between = fragments.map { days[d].entries[$0] }
                let priorIndex = priorDay ?? d
                let overnight = priorIndex != d
                let affected = overnight ? [d, priorIndex] : [d]
                let gaps = affected.flatMap { days[$0].gaps }.filter {
                    $0.interval.start < stay.endedAt && (previous?.startedAt ?? stay.startedAt) < $0.interval.end
                }
                if let root = roots[source] {
                    stay.originalVisitID = source
                    // Continuation of a visit already joined on the previous day.
                    stay.visitID = root
                } else if let prior = previous, prior.courtCenter == nil, stay.courtCenter == nil,
                          between.allSatisfy({ $0.startedAt >= prior.endedAt && $0.endedAt <= stay.startedAt }),
                          between.flatMap(\.moves).reduce(0, { $0 + $1.distanceMeters }) <= (manual ? 120 : 0),
                          gaps.allSatisfy({ (manual || ordinary || overnight) && !$0.isSaved && prior.endedAt <= $0.interval.start &&
                              $0.interval.end <= stay.startedAt && ($0.endpointDistance ?? .infinity) <= SegmentBuilder.stayRadius }),
                          let first = positions[prior.visitID], let next = positions[source], first != next,
                          visits[first].savedCenter == visits[next].savedCenter,
                          visits[first].endedAt == prior.endedAt, visits[next].startedAt == stay.startedAt,
                          evidence.supports(prior, stay, places: places, overnight: overnight) {
                    redundant.formUnion(fragments)
                    indoorJourneys.formUnion(between.flatMap(\.moves).map { $0.id })
                    let quiet = Set(gaps.map(\.key))
                    if overnight && days[priorIndex].recording == nil {
                        days[priorIndex].recording = .init(entries: days[priorIndex].entries, gaps: days[priorIndex].gaps)
                    }
                    for day in affected { days[day].gaps.removeAll { quiet.contains($0.key) } }
                    if !overnight { days[d].entries[i].previousStayID = prior.id }
                    var visit = visits[first]
                    let part = visits[next]
                    var spans = visit.observedSpans ?? [DateInterval(start: visit.startedAt, end: visit.endedAt)]
                    spans += part.observedSpans ?? [DateInterval(start: part.startedAt, end: part.endedAt)]
                    visit.observedSpans = spans
                    visit.endedAt = part.endedAt
                    visits[first] = visit
                    roots[source] = visit.id
                    stay.originalVisitID = source
                    stay.visitID = visit.id
                }
                days[d].entries[i].stay = stay
                previous = stay
                priorDay = d
                fragments.removeAll()
            }
            // Carry only a trailing stay. Never jump over a movement or an empty day.
            if !fragments.isEmpty || days[d].entries.isEmpty { previous = nil }
            if !redundant.isEmpty || days[d].entries.contains(where: { $0.stay?.originalVisitID != nil }) {
                days[d].recording = original
            }
            if !redundant.isEmpty {
                days[d].entries = days[d].entries.enumerated().compactMap { redundant.contains($0.offset) ? nil : $0.element }
            }
        }
        visits.removeAll { roots[$0.id] != nil }
        journeys.removeAll { indoorJourneys.contains($0.id) }
    }

    struct ShardInput {
        let points: [LocationPoint<PersistentIdentifier>]
        let annotations: (keys: Set<String>, gaps: [TimelineGap], anchored: [RouteMemoryKey], decisions: [RecordedRoute.StayDecision])

        init(_ route: RecordedRoute) {
            points = route.points.map(\.locationPoint)
            annotations = route.annotations()
        }
    }

    // Only an observation break resets both mode inference and the connecting edge.
    // Midnight and storage shard boundaries can fall inside a continuous run.
    final class MovementCache {
        typealias Point = LocationPoint<PersistentIdentifier>
        private struct Run {
            let points: [Point]
            let leading, trailing: Point?
            let segments: [RouteActivitySegment]
        }
        private var previous: [PersistentIdentifier: Run] = [:]
        private var current: [PersistentIdentifier: Run] = [:]
        private(set) var reusedRuns = 0

        func group(_ samples: [Point], leading: Point?, trailing: Point?) -> [RouteActivitySegment] {
            var segments: [RouteActivitySegment] = []
            var start = 0
            while start < samples.count {
                var end = start + 1
                while end < samples.count, samples[end].continuesObservation(after: samples[end - 1]) { end += 1 }
                let first = samples[start].id
                let before = start == 0 ? leading : nil
                let after = end == samples.count ? trailing : nil
                let run: Run
                if let cached = previous[first], cached.leading == before, cached.trailing == after,
                   cached.points.elementsEqual(samples[start..<end]) {
                    run = cached
                    reusedRuns += 1
                } else {
                    let points = Array(samples[start..<end])
                    run = Run(points: points, leading: before, trailing: after,
                              segments: SegmentBuilder.group(sortedPoints: points, inferModes: true,
                                                             leadingStayPoint: before, trailingStayPoint: after))
                }
                current[first] = run
                segments += run.segments
                start = end
            }
            return segments
        }

        func finishProjection() {
            previous = current
            current = [:]
        }
    }

    init(archive routes: [RecordedRoute], visits systemVisits: [RecordedVisit], calendar: Calendar,
         savedPlaces: RoutePlaceSnapshot? = nil, knownSession: Date? = nil, prepared: [UUID: ShardInput] = [:],
         archiveFallback: LegacyJournalTimeline? = nil, movements: MovementCache? = nil, deferVisitGrouping: Bool = false) {
        defer { movements?.finishProjection() }
        // Manual recordings have explicit starts and stops and may overlap one another.
        let manual = RouteReview(routes: routes.filter { $0.isAutomatic != true }, calendar: calendar)
        let automatic = routes.filter { $0.isAutomatic == true }
        let periods = knownSession == nil ? ArchivePeriods(routes: automatic, visits: systemVisits) { $0.points.map(\.timestamp).max() } : nil
        let sessions = Dictionary(grouping: automatic) { knownSession ?? periods!.session(for: $0) }
        let inputs = Dictionary(uniqueKeysWithValues: automatic.map { ($0.id, prepared[$0.id] ?? ShardInput($0)) })
        let owners = Dictionary(uniqueKeysWithValues: inputs.flatMap { route, input in input.points.map { ($0.id, route) } })
        var annotations = [RouteMemoryKey]()
        var pendingKeys: [UUID: Set<String>] = [:]
        var choices = [(UUID, RecordedRoute.StayDecision)]()
        var savedGaps = [TimelineGap]()
        for route in automatic {
            let data = inputs[route.id]!.annotations
            annotations += data.anchored
            let keys = data.keys.subtracting(data.gaps.map { $0.key.value })
            if !keys.isEmpty { pendingKeys[route.id] = keys }
            choices += data.decisions.map { (route.id, $0) }
            savedGaps += data.gaps
        }
        var annotatedKeys = Set(pendingKeys.values.joined())
        var archiveDayRanges: [String: ClosedRange<Date>] = [:]
        if !pendingKeys.isEmpty {
            let links = LegacyRouteLinks(automatic)
            for route in automatic where pendingKeys[route.id] != nil {
                let component = links.owners(of: [route])
                let keys = component.compactMap { pendingKeys.removeValue(forKey: $0.id) }.joined()
                let times = component.lazy.flatMap { inputs[$0.id]!.points.lazy.map(\.timestamp) }
                guard let first = times.min(), let last = times.max() else { continue }
                let range = calendar.startOfDay(for: first)...calendar.startOfDay(for: last)
                for key in keys { archiveDayRanges[key] = range }
            }
        }
        typealias Evidence = SegmentBuilder.StayEvidence<PersistentIdentifier>
        let visits: [Evidence] = systemVisits.compactMap { visit in
            guard let start = visit.arrivalDate, let end = visit.departureDate, end > start else { return nil }
            return .init(id: visit.persistentModelID, start: start, end: end,
                         coordinate: .init(latitude: visit.latitude, longitude: visit.longitude), accuracy: visit.horizontalAccuracy, inferred: false)
        }
        var editedVisits: Set<PersistentIdentifier> = []
        for visit in systemVisits {
            let records: [RouteMemory]
            if let container = visit.modelContext?.container {
                let id = visit.id
                records = (try? ModelContext(container).fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.systemVisit?.id == id }))) ?? visit.memories ?? []
            } else { records = visit.memories ?? [] }
            annotatedKeys.formUnion(records.lazy.filter { !$0.isQuickNote && $0.isAnnotated }.map(\.key))
            if records.contains(where: { !$0.isQuickNote && ($0.isAnnotated || $0.stayDecision != nil) }) { editedVisits.insert(visit.persistentModelID) }
            for memory in records where !memory.isQuickNote || memory.isAnnotated {
                if let value = memory.stayDecision, let anchor = memory.anchor {
                    choices.append((visit.id, .init(anchor: anchor, value: value, name: memory.customName, previous: nil)))
                } else if let key = memory.anchoredKey { annotations.append(key) }
            }
        }
        var visitSources = Dictionary(systemVisits.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
        let visitsBySession = Dictionary(grouping: visits) { evidence -> Date in
            if let knownSession { return knownSession }
            return visitSources[evidence.id].map { periods!.session(for: $0) } ?? .distantPast
        }
        let rawBySession = Dictionary(grouping: systemVisits) { knownSession ?? periods!.session(for: $0) }
        let closedByID = Dictionary(uniqueKeysWithValues: visits.map { ($0.id, $0) })
        var rows = Dictionary(uniqueKeysWithValues: manual.days.map { ($0.date, $0.entries) })
        var allVisits = manual.places.flatMap(\.visits)
        // Manual and automatic runs can visit the same saved place.
        if let savedPlaces {
            for index in allVisits.indices where allVisits[index].visitName == nil {
                let visit = allVisits[index]
                if let match = savedPlaces.savedPlace(near: visit.coordinate) {
                    allVisits[index].savedCenter = StoredCoordinate(match.center)
                }
            }
        }
        var journeys = manual.journeys
        var decisions = manual.visitDecisions
        var coverage = Dictionary(uniqueKeysWithValues: manual.days.map { ($0.date, $0.gpsCoverage) })
        var gaps: [Date: [TimelineGap]] = [:]
        var distinctVisitGapKeys: Set<RouteMemoryKey> = []
        var evidence = StayEvidence()
        if savedPlaces != nil {
            for route in routes where route.isAutomatic != true {
                evidence.runs.append(route.points.map(\.locationPoint).sorted { $0.timestamp < $1.timestamp })
            }
        }
        evidence.sites = systemVisits.map {
            .init(start: $0.arrivalDate ?? $0.departureDate ?? $0.receivedAt, end: $0.departureDate,
                  accuracy: $0.horizontalAccuracy, coordinate: .init(latitude: $0.latitude, longitude: $0.longitude))
        }
        for sessionID in Set(sessions.keys).union(visitsBySession.keys).sorted() {
            let shards = sessions[sessionID] ?? []
            let raw = shards.flatMap { inputs[$0.id]!.points }.sorted { $0.timestamp < $1.timestamp }
            if savedPlaces != nil { evidence.runs.append(raw) }
            let outliers = SegmentBuilder.geometryOutliers(raw)
            let ordered = SegmentBuilder.automaticPoints(raw.filter { !outliers.contains($0.id) })
            for (index, point) in raw.enumerated() where outliers.contains(point.id) {
                guard let owner = owners[point.id] else { continue }
                let key = RouteMemoryKey(owner: owner, start: point.timestamp)
                guard annotatedKeys.contains(key.value) else { continue }
                let run = raw[index...].prefix { outliers.contains($0.id) }
                let sources = Set(run.compactMap { owners[$0.id] })
                for (day, entry) in Self.archivedGeometryMemory(run, key: key, sources: sources, calendar: calendar) {
                    rows[day, default: []].append(entry)
                }
            }
            let events = ordered.compactMap { point in
                point.resumedAfterStationaryPause.map { SegmentBuilder.ResumeEvent(point: point.id, stationary: $0) }
            }
            let shardIDs = Set(shards.map(\.id))
            let rawVisits = (rawBySession[sessionID] ?? []).filter { visit in
                if editedVisits.contains(visit.persistentModelID) { return true }
                let site = CLLocationCoordinate2D(latitude: visit.latitude, longitude: visit.longitude)
                return ![visit.arrivalDate, visit.departureDate].compactMap { $0 }.contains {
                    SegmentBuilder.contradictsVisit(at: $0, site: site, accuracy: visit.horizontalAccuracy, points: ordered)
                }
            }
            let anchors = choices.map { ($0.0, $0.1.anchor) } + annotations.filter { !$0.isQuickNote }.compactMap { key in key.anchor.map { (key.owner, $0) } }
            let sessionOwners = shardIDs.union(rawVisits.map(\.id))
            let protected = anchors.compactMap { owner, anchor -> DateInterval? in
                guard sessionOwners.contains(owner), anchor.start <= anchor.end else { return nil }
                return DateInterval(start: anchor.start, end: anchor.end)
            }
            let acceptedVisits = Set(rawVisits.map(\.persistentModelID))
            var sessionVisits = (visitsBySession[sessionID] ?? []).filter { acceptedVisits.contains($0.id) }
            let outages = zip(ordered, ordered.dropFirst()).filter {
                $1.timestamp.timeIntervalSince($0.timestamp) > SegmentBuilder.maximumOpenObservationGap
            }
            let sessionSpans = shards.first.map { TimelineGap.Span.continuous(ordered[...], route: $0.id) } ?? []
            let spanStarts = Dictionary(uniqueKeysWithValues: sessionSpans.map { ($0.last.id, $0.first.timestamp) })
            let spanEnds = Dictionary(uniqueKeysWithValues: sessionSpans.map { ($0.first.id, $0.last.timestamp) })
            var unsupportedGaps: Set<DateInterval> = []
            func staysNearSite(from start: Date, to end: Date, near center: CLLocation) -> Bool {
                ordered.lazy.drop(while: { $0.timestamp < start }).prefix(while: { $0.timestamp <= end }).allSatisfy {
                    $0.fix.distance(from: center) <= SegmentBuilder.stayRadius + $0.accuracy
                }
            }
            func keepGap(between before: LocationPoint<PersistentIdentifier>, and after: LocationPoint<PersistentIdentifier>,
                         near center: CLLocation, radius: CLLocationDistance, requiresBothEndpoints: Bool = true) {
                let nearBefore = before.fix.distance(from: center) <= radius + before.accuracy
                let nearAfter = after.fix.distance(from: center) <= radius + after.accuracy
                guard requiresBothEndpoints ? nearBefore && nearAfter : nearBefore || nearAfter else { return }
                unsupportedGaps.insert(DateInterval(start: before.timestamp, end: after.timestamp))
            }
            for visit in sessionVisits {
                if visit.end.timeIntervalSince(visit.start) < AutomaticTrips.shortStop && !editedVisits.contains(visit.id) { continue }
                // An actual system visit covers its interval. The surrounding parts of
                // a nearby GPS outage remain missing even with a final fix after departure.
                let lower = visit.start.addingTimeInterval(-LocationSampling.maximumGap)
                let upper = visit.end.addingTimeInterval(LocationSampling.maximumGap)
                let measuredSite = visit.accuracy > SegmentBuilder.stayRadius ?
                    SegmentBuilder.ongoingStays(ordered, arrival: visit.start, until: visit.end, includesEnd: true,
                                                site: visit.coordinate, accuracy: visit.accuracy)
                        .max { $0.end.timeIntervalSince($0.start) < $1.end.timeIntervalSince($1.start) }?.coordinate : nil
                let center = (measuredSite ?? visit.coordinate).location
                let trustedSite = visit.accuracy <= SegmentBuilder.stayRadius || measuredSite != nil
                let radius = trustedSite ? ArrivalMotion.resumptionRadius : SegmentBuilder.stayRadius
                for (before, after) in outages {
                    let observedFrom = spanStarts[before.id] ?? before.timestamp
                    let observedUntil = spanEnds[after.id] ?? after.timestamp
                    guard observedFrom <= upper && lower <= observedUntil else { continue }
                    if before.timestamp > visit.end && !staysNearSite(from: visit.end, to: before.timestamp, near: center) { continue }
                    if after.timestamp < visit.start && !staysNearSite(from: after.timestamp, to: visit.start, near: center) { continue }
                    keepGap(between: before, and: after, near: center, radius: radius, requiresBothEndpoints: false)
                }
            }
            let arrivals = rawVisits.filter { $0.arrivalDate != nil }
                .sorted { lhs, rhs in
                    if lhs.arrivalDate != rhs.arrivalDate { return lhs.arrivalDate! < rhs.arrivalDate! }
                    return lhs.id.uuidString < rhs.id.uuidString
                }
            var openWindows: [UUID: [Evidence]] = [:]
            for (index, visit) in arrivals.enumerated() where visit.departureDate == nil {
                let next = arrivals.dropFirst(index + 1).first?.arrivalDate
                let site = CLLocationCoordinate2D(latitude: visit.latitude, longitude: visit.longitude)
                let potential = SegmentBuilder.ongoingStays(ordered, arrival: visit.arrivalDate!,
                                                             until: next, site: site, accuracy: visit.horizontalAccuracy,
                                                             protectedIntervals: protected)
                let departure = rawVisits.compactMap { event -> Date? in
                    guard let end = event.departureDate, end > visit.arrivalDate!,
                          (0...200).contains(event.horizontalAccuracy) else { return nil }
                    let departureSite = CLLocation(latitude: event.latitude, longitude: event.longitude)
                    let reference = potential.last(where: { $0.start < end })?.coordinate ?? site
                    let distance = departureSite.distance(from: reference.location)
                    guard distance <= max(SegmentBuilder.stayRadius, event.horizontalAccuracy) + min(visit.horizontalAccuracy, 30) else { return nil }
                    if event.horizontalAccuracy > SegmentBuilder.stayRadius {
                        let corroborated = ordered.contains { point in
                            abs(point.timestamp.timeIntervalSince(end)) <= LocationSampling.maximumGap &&
                                point.fix.distance(from: reference.location) <= SegmentBuilder.stayRadius + point.accuracy &&
                                point.fix.distance(from: departureSite) <= event.horizontalAccuracy + point.accuracy
                        }
                        guard corroborated else { return nil }
                    }
                    return end
                }.min()
                let cutoff = [next, departure].compactMap { $0 }.min()
                let outageCutoff = cutoff == next ? cutoff : cutoff?.addingTimeInterval(LocationSampling.maximumGap)
                var evidenceCutoff = cutoff
                if let cutoff, cutoff != next,
                   let prior = ordered.last(where: { $0.timestamp <= cutoff }),
                   let outageCutoff {
                    let stillAtSite = ordered.drop(while: { $0.timestamp <= cutoff }).prefix {
                        $0.timestamp <= outageCutoff && $0.timestamp < (next ?? .distantFuture) &&
                        $0.fix.distance(from: prior.fix) <= max(4, $0.accuracy + prior.accuracy)
                    }
                    evidenceCutoff = stillAtSite.last?.timestamp ?? cutoff
                }
                let windows = cutoff == next ? potential : SegmentBuilder.ongoingStays(ordered, arrival: visit.arrivalDate!,
                                                                                      until: evidenceCutoff, includesEnd: true, site: site,
                                                                                      accuracy: visit.horizontalAccuracy, protectedIntervals: protected)
                let originalLimit = visit.arrivalDate!.addingTimeInterval(ArrivalMotion.maximumResumption)
                let maximumEnd = min(outageCutoff ?? .distantFuture, max(originalLimit, windows.last?.end ?? originalLimit))
                let reportedCenter = site.location
                let initialFix = ordered.first { point in
                    let delay = point.timestamp.timeIntervalSince(visit.arrivalDate!)
                    return (0...LocationSampling.maximumGap).contains(delay) &&
                        point.fix.distance(from: reportedCenter) <= SegmentBuilder.stayRadius + point.accuracy
                }
                let center = initialFix?.fix ?? windows.first?.coordinate.location ?? reportedCenter
                let observedArrival = initialFix?.timestamp ?? windows.first?.start ?? visit.arrivalDate!
                let radius = max(ArrivalMotion.resumptionRadius, visit.horizontalAccuracy)
                for (before, after) in outages where !windows.isEmpty && observedArrival <= before.timestamp {
                    if visit.horizontalAccuracy <= SegmentBuilder.stayRadius &&
                        SegmentBuilder.supportsSameSiteGap(before, after, center: reportedCenter) { continue }
                    let spanStart = spanStarts[before.id] ?? before.timestamp
                    guard spanStart <= maximumEnd,
                          staysNearSite(from: observedArrival, to: before.timestamp, near: center) else { continue }
                    keepGap(between: before, and: after, near: center, radius: radius)
                }
                for (index, interval) in windows.enumerated() {
                    let id = index == 0 ? visit.persistentModelID : interval.id
                    guard index == 0 || visitSources[id] == nil else { continue }
                    visitSources[id] = visit
                    let evidence = Evidence(id: id, start: interval.start, end: interval.end,
                                            coordinate: interval.coordinate, accuracy: visit.horizontalAccuracy,
                                            openArrival: visit.persistentModelID)
                    sessionVisits.append(evidence)
                    openWindows[visit.id, default: []].append(evidence)
                }
            }
            let evidenceByID = Dictionary(sessionVisits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Older layouts could infer a stay in a GPS outage. Its saved semantic anchor
            // is still owned by the original shard even when the new interval contains no fix.
            var priorOwners: [PersistentIdentifier: Set<UUID>] = [:]
            var priorSites: [PersistentIdentifier: [CLLocationCoordinate2D]] = [:]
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
            func decision(for evidence: Evidence, samples: [LocationPoint<PersistentIdentifier>],
                          matching: (RecordedRoute.StayDecision) -> Bool = { _ in true }) -> (owner: UUID, edit: RecordedRoute.StayDecision)? {
                let sources = routeSources(evidence, samples).union(evidence.systemIDs.compactMap { visitSources[$0]?.id })
                let anchor = MemoryAnchor(start: evidence.start, end: evidence.end, kind: .stay,
                                          coordinate: StoredCoordinate(evidence.coordinate))
                let originals = originalAnchors(evidence)
                var best: (owner: UUID, edit: RecordedRoute.StayDecision)?
                var highest = -Double.infinity
                for (owner, edit) in choices where sources.contains(owner) || edit.previous.map(sources.contains) == true {
                    guard matching(edit) else { continue }
                    let relevant = originals.filter { $0.source == owner } + [anchor]
                    guard let score = relevant.compactMap({ $0.overlap(with: edit.anchor) }).max(), score > highest else { continue }
                    highest = score
                    best = (owner, edit)
                }
                return best
            }
            // An explicit edit is evidence for the old card, even when its GPS interval is short.
            let savedShortStays = choices.filter { $0.1.confirmsVisit }.map { ($0.0, $0.1.anchor) }
                + annotations.compactMap { key in annotatedKeys.contains(key.value) ? key.anchor.map { (key.owner, $0) } : nil }
            func keepsShortStay(_ evidence: Evidence) -> Bool {
                if !evidence.systemIDs.isDisjoint(with: editedVisits) { return true }
                let measured = ordered.filter { $0.timestamp >= evidence.start && $0.timestamp <= evidence.end }
                let sources = routeSources(evidence, measured)
                if sources.contains(where: { annotatedKeys.contains(RouteMemoryKey(owner: $0, start: evidence.start).value) }) { return true }
                let fragment = MemoryAnchor(start: evidence.start, end: evidence.end, kind: .stay, coordinate: StoredCoordinate(evidence.coordinate))
                return savedShortStays.contains { owner, anchor in
                    guard sources.contains(owner), let overlap = anchor.overlap(with: fragment) else { return false }
                    return overlap > 0 && overlap >= anchor.end.timeIntervalSince(anchor.start) / 2
                }
            }
            func savedOverlap(for id: PersistentIdentifier, during span: DateInterval) -> TimeInterval {
                guard let owner = visitSources[id]?.id else { return 0 }
                return anchors.lazy.filter { $0.0 == owner && $0.1.kind == .stay }.map { _, anchor in
                    max(0, min(anchor.end, span.end).timeIntervalSince(max(anchor.start, span.start)))
                }.max() ?? 0
            }
            func confirmedTimeSources(_ evidence: Evidence) -> Set<PersistentIdentifier>? {
                let measured = ordered.filter { evidence.start <= $0.timestamp && $0.timestamp <= evidence.end }
                var supported = evidence
                for visit in rawVisits {
                    guard let arrival = visit.arrivalDate,
                          arrival < evidence.end && evidence.start < (visit.departureDate ?? .distantFuture),
                          CLLocation(latitude: visit.latitude, longitude: visit.longitude).distance(from: evidence.coordinate.location) <= SegmentBuilder.stayRadius else { continue }
                    supported.systemIDs.insert(visit.persistentModelID)
                }
                let choice = decision(for: supported, samples: measured) { edit in
                    edit.value == "confirmedTime" && edit.anchor.start <= evidence.start && evidence.end <= edit.anchor.end
                }
                guard let choice else { return nil }
                return Set(supported.systemIDs.filter { visitSources[$0]?.id == choice.owner })
            }
            let reconciledVisits = sessionVisits.map {
                $0.inferred ? $0 : SegmentBuilder.reconciledVisit($0, points: ordered)
            }
            let revisedEnds = Set(reconciledVisits.compactMap { visit -> PersistentIdentifier? in
                guard let original = closedByID[visit.id], visit.end != original.end else { return nil }
                return visit.id
            })
            let revisedStarts = Set(reconciledVisits.compactMap { visit -> PersistentIdentifier? in
                guard let original = closedByID[visit.id], visit.start != original.start else { return nil }
                return visit.id
            })
            let formerStartsByVisit = Dictionary(uniqueKeysWithValues: reconciledVisits.compactMap { visit -> (PersistentIdentifier, Set<Date>)? in
                guard let original = closedByID[visit.id] else { return nil }
                let preceding = (visitsBySession[sessionID] ?? []).filter {
                    $0.id != visit.id && $0.start < original.start && original.start < $0.end && $0.end < original.end &&
                        $0.coordinate.location.distance(from: original.coordinate.location) > SegmentBuilder.stayRadius
                }
                let precedingBoundaryChanged = preceding.contains { revisedEnds.contains($0.id) || !acceptedVisits.contains($0.id) }
                guard revisedStarts.contains(visit.id) || precedingBoundaryChanged else { return nil }
                return (visit.id, Set(preceding.map(\.end) + [original.start]))
            })
            func trustedSite(_ coordinate: CLLocationCoordinate2D) -> StoredCoordinate? {
                guard let savedPlaces, let category = savedPlaces.category(for: coordinate),
                      category == .home || category == .work,
                      let place = savedPlaces.savedPlace(near: coordinate) else { return nil }
                return StoredCoordinate(place.center)
            }
            func resolvedPlace(_ evidence: Evidence, edit: RecordedRoute.StayDecision?) -> (center: StoredCoordinate?, confirmed: Bool) {
                let confirmed = !evidence.inferred || edit?.confirmsVisit == true ||
                    (edit == nil && trustedSite(evidence.coordinate) != nil)
                guard edit?.name == nil else { return (nil, confirmed) }
                let accuracy = evidence.systemIDs.compactMap { evidenceByID[$0]?.accuracy }.min() ?? evidence.accuracy
                let center = savedPlaces?.visitCenter(near: evidence.coordinate, accuracy: accuracy,
                                                       duration: evidence.end.timeIntervalSince(evidence.start))
                return (center.map(StoredCoordinate.init), confirmed)
            }
            let episodes = SegmentBuilder.segment(cleaned: ordered, visits: reconciledVisits, events: events,
                                                   keepsShortStay: keepsShortStay, recordedVisits: closedByID,
                                                   unsupportedVisitGaps: Array(unsupportedGaps),
                                                   confirmedTimeSources: confirmedTimeSources,
                                                   savedOverlap: savedOverlap, protectedIntervals: protected,
                                                   trustedSite: trustedSite) { evidence, samples in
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
                    let match = resolvedPlace(evidence, edit: choice)
                    var visit = RouteVisit(id: evidence.id, date: calendar.startOfDay(for: evidence.start),
                                           startedAt: evidence.start, endedAt: evidence.end, coordinate: evidence.coordinate)
                    visit.savedCenter = match.center
                    visit.accuracy = evidence.systemIDs.compactMap { evidenceByID[$0]?.accuracy }.min() ?? samples.map(\.accuracy).min()
                    visit.isConfirmed = match.confirmed
                    visit.visitName = choice?.name
                    let gps = samples.first.flatMap { owners[$0.id] }.map { owner in
                        TimelineGap.Span.continuous(samples[...], route: owner).map { DateInterval(start: $0.first.timestamp, end: $0.last.timestamp) }
                    } ?? []
                    let system = evidence.systemIDs.compactMap { closedByID[$0] }.map { DateInterval(start: $0.start, end: $0.end) }
                    let window = DateInterval(start: evidence.start, end: evidence.end)
                    let clipped = (gps + system).compactMap { $0.intersection(with: window) }.filter { $0.duration > 0 }
                    let covered: [DateInterval] = clipped.sorted { $0.start < $1.start }.reduce(into: [DateInterval]()) { coverage, interval in
                        if let last = coverage.last, last.end >= interval.start {
                            coverage[coverage.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
                        } else { coverage.append(interval) }
                    }
                    if !evidence.inferred { visit.observedSpans = covered }
                    if visit.isConfirmed { allVisits.append(visit) }
                    let systemOwners = evidence.systemIDs.compactMap { visitSources[$0] }.sorted {
                        if $0.arrivalDate != $1.arrivalDate { return ($0.arrivalDate ?? .distantPast) < ($1.arrivalDate ?? .distantPast) }
                        return $0.id.uuidString < $1.id.uuidString
                    }.map(\.id)
                    let owner = existing?.owner ?? systemOwners.first ?? samples.first.flatMap { owners[$0.id] }
                    let systemID = owner.flatMap { id in evidence.systemIDs.first { visitSources[$0]?.id == id } }
                    let formerStarts = systemID.flatMap { formerStartsByVisit[$0] } ?? []
                    let formerKeys = owner.map { id in formerStarts.sorted().map { RouteMemoryKey(owner: id, start: $0) } } ?? []
                    let current = owner.map { RouteMemoryKey(owner: $0, start: evidence.start) }
                    let key = current.map { current in
                        if annotatedKeys.contains(current.value) { return current }
                        if let annotated = formerKeys.first(where: { annotatedKeys.contains($0.value) }) { return annotated }
                        return formerStarts.contains(evidence.start) ? current : formerKeys.first ?? current
                    }
                    // Any overlapping visit may have supplied the old trim, depending on which
                    // visits survived filtering. The key still belongs to this same system visit.
                    let aliases = Set(formerKeys + [current].compactMap { $0 }).filter { $0 != key }.sorted { $0.value < $1.value }
                    let previous = Set(aliases.map { "visit/" + $0.value })
                    let additional = aliases.filter { annotatedKeys.contains($0.value) }
                    let correctedBoundary = !formerStarts.isEmpty || system.contains { $0.start < window.start || window.end < $0.end }
                    for (date, var stay) in visit.dailyInferredStays(calendar: calendar) {
                        let daySpan = DateInterval(start: stay.startedAt, end: stay.endedAt)
                        stay.observedSpans = visit.observedSpans?.compactMap { $0.intersection(with: daySpan) }
                        if evidence.inferred { stay.inferredSensorSpans = covered.compactMap { $0.intersection(with: daySpan) } }
                        stay.venueObservation = StoredCoordinate(evidence.coordinate)
                        stay.venueAccuracy = visit.accuracy
                        stay.isInferred = evidence.inferred
                        stay.isCandidate = !visit.isConfirmed
                        stay.automaticallyConfirmed = evidence.inferred && visit.isConfirmed && choice == nil
                        stay.semanticOwner = owner
                        stay.explicitlyConfirmedTime = choice?.value == "confirmedTime"
                        stay.decisionAnchor = existing?.edit.anchor
                        stay.fullAnchor = anchor
                        let arrivals = openWindows.keys.filter { id in
                            let windows = openWindows[id, default: []]
                            guard let first = windows.first, let last = windows.last,
                                  first.start < evidence.end, evidence.start < last.end else { return false }
                            return windows.contains {
                                $0.coordinate.location.distance(from: evidence.coordinate.location) <= SegmentBuilder.stayRadius
                            }
                        }
                        rows[date, default: []].append(.init(journalKey: key?.value ?? String(describing: evidence.id),
                            previousVisitKeys: previous, visitBoundaryWasCorrected: correctedBoundary, memoryKey: key,
                            sourceRoutes: routeSources(evidence, samples).union(systemOwners),
                            sourceAnchors: originalAnchors(evidence).compactMap { original in
                                var clipped = original
                                clipped.start = max(original.start, stay.startedAt)
                                clipped.end = min(original.end, stay.endedAt)
                                return clipped.start < clipped.end ? clipped : nil
                            }, additionalMemoryKeys: additional,
                            candidateArrival: stay.isCandidate == true && arrivals.count == 1 ? arrivals.first : nil,
                            kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: stay))
                    }
                    decisions[evidence.id] = .visit(evidence.start)
                case let .move(samples):
                    guard let first = samples.first, let last = samples.last, let owner = owners[first.id] else { continue }
                    func edge(at i: Int, departure: Bool) -> (point: LocationPoint<PersistentIdentifier>?, stay: RouteJourney.StayConnection, name: String?, confirmed: Bool, reconciled: Bool, visitID: PersistentIdentifier)? {
                        guard episodes.indices.contains(i), case let .stay(site, content) = episodes[i],
                              let sample = departure ? samples.first : samples.last else { return nil }
                        let time = departure ? site.end : site.start
                        let fix = departure ? content.last : content.first
                        let edit = decision(for: site, samples: content)?.edit
                        guard edit?.value != "ignored" else { return nil }
                        let match = resolvedPlace(site, edit: edit)
                        let coordinate = match.center?.coordinate ?? site.coordinate
                        let garageDeparture = departure && match.confirmed && savedPlaces?.category(for: coordinate) == .home &&
                            (0...300).contains(sample.timestamp.timeIntervalSince(time)) &&
                            sample.fix.distance(from: coordinate.location) <= 400
                        let connected = fix.map { departure ? sample.continuesObservation(after: $0) : $0.continuesObservation(after: sample) } ?? false
                        let sharedEndpoint = fix?.id == sample.id && sample.timestamp == time
                        guard sharedEndpoint || connected || garageDeparture ||
                              (!site.systemIDs.isEmpty && abs(sample.timestamp.timeIntervalSince(time)) <= LocationSampling.maximumGap &&
                               site.coordinate.location.distance(from: sample.fix) <= Self.placeRadius) else { return nil }
                        let edgeFix = connected ? fix : nil
                        let reconciled = connected && site.systemIDs.contains {
                            guard let closed = closedByID[$0], closed.accuracy <= SegmentBuilder.stayRadius else { return false }
                            return departure ? revisedEnds.contains($0) : revisedStarts.contains($0)
                        }
                        return (edgeFix, .init(coordinate: coordinate, time: time), edit?.name, match.confirmed, reconciled, site.id)
                    }
                    let leading = edge(at: index - 1, departure: true)
                    let trailing = edge(at: index + 1, departure: false)
                    // Preserve annotated fragments. Otherwise an indoor walk at
                    // either edge of a saved stay contributes no travel.
                    if let center = (leading ?? trailing).flatMap({ trustedSite($0.stay.coordinate) }),
                       [leading, trailing].compactMap({ $0 }).allSatisfy({ trustedSite($0.stay.coordinate) == center }),
                       samples.allSatisfy({ $0.mode != .automotive && $0.mode != .cycling &&
                           $0.fix.distance(from: center.coordinate.location) <= SegmentBuilder.stayRadius }),
                       !annotatedKeys.contains(RouteMemoryKey(owner: owner, start: first.timestamp).value),
                       !protected.contains(where: { $0.start < last.timestamp && first.timestamp < $0.end }) {
                        continue
                    }
                    let observed = movements?.group(samples, leading: leading?.point, trailing: trailing?.point)
                        ?? SegmentBuilder.group(sortedPoints: samples, inferModes: true,
                                                leadingStayPoint: leading?.point, trailingStayPoint: trailing?.point)
                    let segments = observed.compactMap {
                        $0.clipped(from: leading?.stay.time ?? $0.movementStartedAt, to: trailing?.stay.time ?? $0.endedAt)
                    }
                    let key = RouteMemoryKey(owner: owner, start: first.timestamp)
                    let excludedEdges = Set(samples.lazy.filter(\.excludesPreviousDistance).map(\.id))
                    let sources = Set(samples.compactMap { owners[$0.id] })
                    for (date, observedPieces) in SegmentBuilder.project(segments, by: calendar) {
                        let moving = observedPieces.contains { $0.distanceMeters > 0 }
                        // Keep the storage key above. A departure begins with its measured edge
                        // when earlier segments on that day consist solely of rejected drift.
                        let pieces = moving ? Array(observedPieces.drop { $0.distanceMeters == 0 && excludedEdges.contains($0.id) }) : observedPieces
                        let departure = leading.flatMap { calendar.isDate($0.stay.time, inSameDayAs: date) ? $0 : nil }
                        let arrival = trailing.flatMap { calendar.isDate($0.stay.time, inSameDayAs: date) ? $0 : nil }
                        var endpoints = Self.endpoints(in: pieces, previousVisit: departure?.stay.coordinate, nextVisit: arrival?.stay.coordinate)
                        if let existing = endpoints {
                            let start = departure.flatMap { $0.reconciled ? $0.stay.coordinate : nil }
                            let end = arrival.flatMap { $0.reconciled ? $0.stay.coordinate : nil }
                            endpoints = .init(start: start ?? existing.start, end: end ?? existing.end)
                        }
                        endpoints?.startVisitID = departure?.visitID
                        endpoints?.endVisitID = arrival?.visitID
                        endpoints?.startName = departure?.name
                        endpoints?.endName = arrival?.name
                        rows[date, default: []].append(.init(journalKey: key.value, memoryKey: moving ? key : nil,
                            sourceRoutes: sources, kind: moving ? .trip : .fragment, followsGap: false, segments: pieces,
                            endpoints: endpoints, stay: nil))
                    }
                    if let result = Self.journey(in: segments, points: samples[...], departure: leading?.confirmed == true ? leading?.stay.coordinate : nil,
                                                arrival: trailing?.confirmed == true ? trailing?.stay : nil, clippedDeparture: leading?.stay.time) {
                        var journey = result.journey
                        let revisedStart = leading.flatMap { $0.reconciled && journey.departureStay != nil ? $0.stay.coordinate : nil }
                        let revisedEnd = trailing.flatMap { $0.reconciled && journey.arrivalStay != nil ? $0.stay.coordinate : nil }
                        journey.endpoints = .init(start: revisedStart ?? journey.endpoints.start, end: revisedEnd ?? journey.endpoints.end)
                        if journey.departureStay != nil {
                            journey.endpoints.startVisitID = leading?.visitID
                            journey.departureStay = leading?.stay
                            journey.endpoints.startName = leading?.name
                        }
                        if journey.arrivalStay != nil {
                            journey.endpoints.endVisitID = trailing?.visitID
                            journey.endpoints.endName = trailing?.name
                        }
                        journeys.append(journey)
                    }
                }
            }
            coverage.merge(TimelineGap.Span.coverageByDay(sessionSpans, calendar: calendar), uniquingKeysWith: +)
            let sessionGaps = TimelineGap.byDay(spans: spans, stays: sites.map(\.interval),
                                                saved: savedGaps.filter { shardIDs.contains($0.key.owner) }, calendar: calendar, locatedStays: sites)
            // A closed system visit may end partway through a quiet period at a trusted site.
            // Hide only the redundant gap card, never add the silence to coverage.
            let quietSiteGaps = outages.compactMap { before, after -> DateInterval? in
                guard !unsupportedGaps.isEmpty,
                      let site = trustedSite(before.coordinate), trustedSite(after.coordinate) == site,
                      SegmentBuilder.supportsSameSiteGap(before, after, center: site.coordinate.location),
                      !sessionVisits.contains(where: {
                          $0.start < after.timestamp && before.timestamp < $0.end && trustedSite($0.coordinate) != site
                      }) else { return nil }
                return DateInterval(start: before.timestamp, end: after.timestamp)
            }
            for gap in sessionGaps.values.joined() where unsupportedGaps.contains(where: { ($0.intersection(with: gap.interval)?.duration ?? 0) > 0 }) {
                if !gap.isSaved, let distance = gap.endpointDistance, distance <= SegmentBuilder.stayRadius,
                   quietSiteGaps.contains(where: { $0.start <= gap.interval.start && gap.interval.end <= $0.end }) { continue }
                distinctVisitGapKeys.insert(gap.key)
            }
            gaps.merge(sessionGaps, uniquingKeysWith: +)
        }
        let manualDays = Dictionary(uniqueKeysWithValues: manual.days.map { ($0.date, $0) })
        let archivedLayout = archiveFallback ?? LegacyJournalTimeline { RouteReview(routes: routes, calendar: calendar).days }
        let visibleGaps = gaps.mapValues { day in
            day.filter { $0.isSaved || distinctVisitGapKeys.contains($0.key) || ($0.endpointDistance ?? 0) > ArrivalMotion.resumptionRadius }
        }.filter { !$0.value.isEmpty }
        let projected = Set(rows.keys).union(visibleGaps.keys).sorted(by: >).map { date in
            let dayGaps = visibleGaps[date] ?? []
            return RouteReviewDay(date: date, entries: rows[date, default: []].sorted { $0.startedAt < $1.startedAt },
                                  gaps: (manualDays[date]?.gaps ?? []) + dayGaps,
                                  archiveFallback: archivedLayout, earlierTimelines: manualDays[date]?.earlierTimelines ?? [:],
                                  retainedKeys: manualDays[date]?.retainedKeys ?? [:], gpsCoverage: coverage[date] ?? [])
        }
        var bound = Self.attachMemories(annotations, to: projected, calendar: calendar, preserving: Set(routes.filter { $0.isAutomatic != true }.map(\.id)),
                                        retainingArchivedKeys: annotatedKeys, archiveDayRanges: archiveDayRanges)
        if deferVisitGrouping {
            stayEvidence = evidence
        } else {
            Self.groupContinuousVisits(in: &bound, visits: &allVisits, journeys: &journeys, places: savedPlaces, evidence: evidence)
        }
        days = RouteReviewDay.indexingPhotos(bound, calendar: calendar)
        places = RoutePlace.group(allVisits, within: SegmentBuilder.stayRadius)
        self.journeys = journeys.sorted { $0.departedAt < $1.departedAt }
        visitDecisions = decisions
    }

    func days(forShard route: RecordedRoute) -> [RouteReviewDay] {
        days(forChunks: [route])
    }

    fileprivate func days(forChunks chunks: [RecordedRoute]) -> [RouteReviewDay] {
        let ids = Set(chunks.map(\.id))
        let times = Set(chunks.flatMap { $0.points.map(\.timestamp) })
        guard let start = times.min(), let end = times.max() else { return [] }
        return days.compactMap { day in
            let rows = (day.recording?.entries ?? day.entries).compactMap { row -> RouteReviewEntry? in
                guard !ids.isDisjoint(with: row.sourceRoutes) || (row.sourceRoutes.isEmpty && row.memoryKey.map { ids.contains($0.owner) } == true),
                      row.endedAt >= start, row.startedAt <= end else { return nil }
                var part = row
                if row.stay != nil {
                    part.stay?.startedAt = max(start, row.startedAt)
                    part.stay?.endedAt = min(end, row.endedAt)
                    if let stay = part.stay {
                        let window = DateInterval(start: stay.startedAt, end: stay.endedAt)
                        part.stay?.inferredSensorSpans = stay.inferredSensorSpans?.compactMap { $0.intersection(with: window) }
                        part.stay?.observedSpans = stay.observedSpans?.compactMap { $0.intersection(with: window) }
                    }
                }
                part.segments = row.segments.compactMap { $0.restricted(to: times) }
                guard part.stay != nil || !part.segments.isEmpty else { return nil }
                if part.stay == nil, !part.isLocationlessMemory, let first = part.segments.first, let last = part.segments.last,
                   part.startedAt != row.startedAt || part.endedAt != row.endedAt {
                    var ends = RouteReviewEntry.Endpoints(start: first.firstCoordinate, end: last.lastCoordinate)
                    ends.startName = part.startedAt == row.startedAt ? row.endpoints?.startName : nil
                    ends.endName = part.endedAt == row.endedAt ? row.endpoints?.endName : nil
                    part.endpoints = ends
                }
                return part
            }
            guard !rows.isEmpty else { return nil }
            let gaps = day.recording?.gaps ?? day.gaps
            return RouteReviewDay(date: day.date, entries: rows, gaps: gaps.filter { ids.contains($0.key.owner) || $0.key.previous.map(ids.contains) == true },
                                  photoContext: day.photoContext)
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
        let observations = points.map(\.locationPoint).sorted { $0.timestamp < $1.timestamp }
        let outliers = route.isAutomatic == true ? [] : SegmentBuilder.geometryOutliers(observations)
        var hidden = outliers
        if let origin = SegmentBuilder.isolatedFirstPoint(observations) { hidden.insert(origin.id) }
        for (index, point) in observations.enumerated() where hidden.contains(point.id) {
            let legacy = [RouteMemoryKey(owner: route.id, start: point.timestamp),
                          RouteMemoryKey(owner: route.id, start: point.timestamp, refined: true),
                          RouteMemoryKey(owner: route.id, pauseAt: point.timestamp),
                          RouteMemoryKey(owner: route.id, pauseAt: point.timestamp, intermediate: true)]
            var keys = Set(annotations.anchored.filter { $0.anchor?.start == point.timestamp && annotations.keys.contains($0.value) })
            keys.formUnion(legacy.filter { annotations.keys.contains($0.value) })
            let run = observations[index...].prefix { hidden.contains($0.id) }
            for key in keys.sorted(by: { $0.value < $1.value }) {
                for (day, entry) in archivedGeometryMemory(run, key: key, sources: [route.id], calendar: calendar) {
                    contribution.entriesByDay[day, default: []].append(entry)
                }
            }
        }
        var runs = SegmentBuilder.build(observations, automatic: route.isAutomatic == true,
                                        namedVisitStarts: Set(edits.keys), savedPauseStarts: usesIntermediateStops ? savedPauseStarts : [], savedIntermediateStarts: savedIntermediate,
                                        preserveIntermediateLegs: usesIntermediateStops,
                                        usesStopgapRules: usesStopgapRules, legacyJournal: legacyJournal, excluding: hidden,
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
        contribution.gpsCoverage = TimelineGap.Span.coverageByDay(contribution.spans, calendar: calendar)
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
                    pauseEdits[best.0] = (choice.confirmsVisit ? "confirmed" : choice.value, choice.name, intermediatePauses.contains(best.0))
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
                decision: choice.map { $0.confirmsVisit ? "confirmed" : $0.value } ?? route.arrivalDecision, name: choice.map(\.name) ?? route.arrivalName)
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
                        isUnannotatedManualMove: route.isAutomatic != true && hasMovement && firstDay == lastDay &&
                            !annotations.keys.contains(key.value) && !annotations.keys.contains(journalKey.value) &&
                            !annotations.anchored.contains { note in
                                guard let anchor = note.anchor else { return false }
                                return anchor.start <= last.timestamp && first.timestamp <= anchor.end
                            },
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

    private static func archivedGeometryMemory(_ points: ArraySlice<LocationPoint<PersistentIdentifier>>, key: RouteMemoryKey,
                                               sources: Set<UUID>, calendar: Calendar) -> [Date: RouteReviewEntry] {
        let fragment = SegmentBuilder.memoryOnly(points)
        let dates = SegmentBuilder.project([fragment], by: calendar)
        return Dictionary(uniqueKeysWithValues: dates.map { day, pieces in
            let bounds = calendar.dateInterval(of: .day, for: day)!
            let source = MemoryAnchor(start: max(bounds.start, fragment.movementStartedAt), end: min(bounds.end, fragment.endedAt),
                                      kind: .stay, coordinate: StoredCoordinate(fragment.startCoordinate), source: key.owner)
            let row = RouteReviewEntry(journalKey: key.value, memoryKey: key, sourceRoutes: sources, sourceAnchors: [source],
                                       kind: .fragment, followsGap: true, segments: pieces, endpoints: nil, stay: nil)
            return (day, row)
        })
    }

    private static func journey(
        in segments: [RouteActivitySegment], points: ArraySlice<LocationPoint<PersistentIdentifier>>,
        departure: CLLocationCoordinate2D?,
        arrival: RouteJourney.StayConnection?, clippedDeparture: Date? = nil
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
        let departureTime = clippedDeparture.map { max($0, first.movementStartedAt) } ?? first.startedAt
        var journey = RouteJourney(
            id: first.id, endpoints: endpoints, departedAt: departureTime, duration: seconds, mode: mode,
            departureStay: departure.map { RouteJourney.StayConnection(coordinate: $0, time: departureTime) },
            arrivalStay: arrival, modeDurations: durations
        )
        func leavesArea(_ center: CLLocationCoordinate2D) -> Bool {
            let origin = center.location
            return points.contains { $0.fix.distance(from: origin) > SegmentBuilder.stayRadius }
        }
        journey.leftDepartureArea = departure.map(leavesArea)
        journey.enteredArrivalArea = arrival.map { leavesArea($0.coordinate) }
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
    enum VisitDecision: Sendable { case ignored, visit(Date) }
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

    private var liveRouteIDs: Set<UUID>?
    private var systemArrival: RouteReviewCache.VisitVersion?
    var isSystemOnly: Bool { systemArrival != nil }

    struct SystemVisits {
        let open: RouteReviewCache.VisitVersion?
        let lastDeparture: Date?

        init(_ visits: [RouteReviewCache.VisitVersion] = [], session: Date? = nil, monitoring: Date? = nil, now: Date = .now) {
            let current = visits.filter { visit in
                guard let session else { return false }
                return visit.recording == session || (visit.recording == nil && visit.period >= session)
            }
            // A recorded departure remains evidence after a permission change ends that listening period.
            let departure = current.compactMap(\.departure).filter { $0 <= now }.max()
            lastDeparture = departure
            let pending = current.filter { visit in
                guard visit.departure == nil, let start = visit.arrival, let session, let monitoring, visit.period == monitoring else { return false }
                return start >= max(session, monitoring) && start <= now && start >= (departure ?? .distantPast)
            }
            open = pending.count == 1 ? pending[0] : nil
        }
    }

    func isCurrent(session active: Date?, visits: SystemVisits) -> Bool {
        guard let active, session == active else { return false }
        if let systemArrival { return systemArrival == visits.open }
        return visits.lastDeparture.map { $0 < lastSeen } ?? true
    }

    func covers(_ entry: RouteReviewEntry) -> Bool {
        !isSystemOnly && startedAt <= entry.startedAt && entry.endedAt <= (end ?? .distantFuture) &&
            (liveRouteIDs.map { !$0.isDisjoint(with: entry.sourceRoutes) } ?? true)
    }

    func continuesVisitGroup(_ group: [RouteReviewEntry]) -> Bool {
        guard end == nil, group.count > 1, let last = group.last,
              let stay = last.stay, stay.isCandidate != true else { return false }
        return covers(last) || (visitID == stay.visitID && lastSeen <= stay.endedAt)
    }

    static func live(in review: RouteReview, routes: [RecordedRoute], now: Date, places: RoutePlaceSnapshot,
                     activeSession: Date?, visits: SystemVisits = .init()) -> [Self] {
        guard let activeSession else { return [] }
        let active = routes.filter { $0.belongsToAutomaticSession(activeSession) }
        let route = active.first
        var gps: Self?
        if let route, let last = route.points.max(by: { $0.timestamp < $1.timestamp })?.locationPoint,
           last.timestamp <= now, visits.lastDeparture.map({ $0 < last.timestamp }) ?? true {
            let tail = review.days.lazy.flatMap(\.entries).first { entry in
                guard let stop = entry.stay, entry.sourceRoutes.contains(route.id) else { return false }
                return stop.startedAt <= last.timestamp && last.timestamp <= stop.endedAt &&
                    stop.coordinate.location.distance(from: last.fix) <= SegmentBuilder.stayRadius
            }?.stay
            let stopped = (route.automaticPauseAt != nil && route.endedAtRest == true) || (tail?.endedAt == last.timestamp && !route.isFinished)
            gps = Self(run: [last][...], places: places, session: activeSession, stopped: stopped, legacyEnd: false)
            gps?.liveRouteIDs = Set(active.map(\.id))
            if let tail {
                gps?.startedAt = tail.fullAnchor?.start ?? tail.startedAt
                gps?.visitID = tail.visitID
            }
        }
        guard let open = visits.open, let arrival = open.arrival else { return gps.map { [$0] } ?? [] }
        let site = CLLocationCoordinate2D(latitude: open.latitude, longitude: open.longitude)
        if let gps, gps.center.location.distance(from: site.location) <= max(SegmentBuilder.stayRadius, open.accuracy) { return [gps] }
        // Include the shard that began before arrival. Current automatic shards are chronological.
        for route in active {
            let away = route.points.contains { point in
                guard (arrival...now).contains(point.timestamp), (0...LocationSampling.accuracyLimit).contains(point.accuracy) else { return false }
                return point.coordinate.location.distance(from: site.location) > max(SegmentBuilder.stayRadius, open.accuracy + point.accuracy)
            }
            if away { return gps.map { [$0] } ?? [] }
            if route.startedAt <= arrival { break }
        }
        return [Self(arrival: arrival, visit: open, site: site, places: places, session: activeSession)]
    }

    private init(arrival: Date, visit: RouteReviewCache.VisitVersion, site: CLLocationCoordinate2D,
                 places: RoutePlaceSnapshot, session: Date) {
        let place = places.savedPlace(near: site)
        self.session = session
        systemArrival = visit
        startedAt = arrival
        lastSeen = arrival
        name = place?.name
        center = place?.center ?? site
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

// Legacy timelines load SwiftData models lazily. Only these immutable fields cross executors.
private struct ArchiveDayValues: Sendable {
    let date: Date
    let entries: [RouteReviewEntry]
    let gaps: [TimelineGap]
    let retained: [EarlierRouteLayout: Set<String>]
    let gpsCoverage: [DateInterval]
    let photoContext: RouteReviewDay.PhotoContext
    let recording: RouteReviewDay.Recording?

    init(_ day: RouteReviewDay) {
        recording = day.recording
        gpsCoverage = day.gpsCoverage
        date = day.date
        entries = day.entries
        gaps = day.gaps
        retained = day.retainedKeys
        photoContext = day.photoContext
    }

    func day(fallback: LegacyJournalTimeline? = nil) -> RouteReviewDay {
        RouteReviewDay(date: date, entries: entries, gaps: gaps, archiveFallback: fallback, retainedKeys: retained, photoContext: photoContext, gpsCoverage: gpsCoverage, recording: recording)
    }
}

private struct ArchiveValues: Sendable {
    let id: UUID
    let days: [ArchiveDayValues]
    let places: [RoutePlace]
    let journeys: [RouteJourney]
    let decisions: [PersistentIdentifier: ResolvedVisitGaps.VisitDecision]
    let routeIDs: [UUID]

    init(_ projection: RouteReview, ids: [UUID]) {
        id = projection.id
        days = projection.days.map(ArchiveDayValues.init)
        places = projection.places
        journeys = projection.journeys
        decisions = projection.visitDecisions
        routeIDs = ids
    }
}

private struct ArchivePeriods {
    private let boundaries: [Date]
    private let monitoring: [Date: Date]

    init(routes: [RecordedRoute], visits: [RecordedVisit], lastObservation: (RecordedRoute) throws -> Date?) rethrows {
        let periods = Set(visits.filter { $0.recordingSessionStart == nil && $0.sessionStart != .distantPast }.map(\.sessionStart))
        var mapped: [Date: Date] = [:]
        for route in routes {
            guard let start = route.automaticSessionStart else { continue }
            let possible = periods.filter { start <= $0 }
            guard !possible.isEmpty, let last = try lastObservation(route) else { continue }
            for period in possible where period <= last {
                mapped[period] = max(mapped[period] ?? start, start)
            }
        }
        for period in periods where mapped[period] == nil { mapped[period] = period }
        monitoring = mapped
        boundaries = Set(routes.compactMap(\.automaticSessionStart) + visits.compactMap(\.recordingSessionStart) + mapped.values).sorted()
    }

    private func session(at date: Date) -> Date { boundaries.last { $0 <= date } ?? .distantPast }
    func session(for route: RecordedRoute) -> Date { route.automaticSessionStart ?? session(at: route.startedAt) }
    func session(for visit: RecordedVisit) -> Date {
        visit.recordingSessionStart ?? monitoring[visit.sessionStart] ?? session(at: visit.arrivalDate ?? visit.receivedAt)
    }
}

// This actor owns its contexts and caches only projections made from value types.
actor AutomaticArchiveReader {
    static let shared = AutomaticArchiveReader()

    enum Scope: Sendable { case all, recent(Date), day(Date), shard(UUID) }
    private enum Group: Hashable { case manual, session(Date) }
    private struct Version: Equatable {
        let routes: [RouteReviewRevision.RouteVersion]
        let visits: [RouteReviewCache.VisitVersion]
    }
    private struct Block {
        let movements: RouteReview.MovementCache
        let version: Version
        let result: RouteReview
    }
    private var container: ModelContainer?
    private var calendar: Calendar?
    private var courtTrainings: [CourtTraining] = []
    private var savedPlacesRevision: UUID?
    private var cache: [Group: Block] = [:]
    private var summary: (UUID, RouteSummary)?
    private var whole: (Version, RouteReview, [UUID])?
    private var recent: (DateInterval, Version, RouteReview, [UUID])?
    private var bounds: [RouteReviewRevision.RouteVersion: DateInterval] = [:]
    private var inputs: [RouteReviewRevision.RouteVersion: RouteReview.ShardInput] = [:]

    @MainActor func load(_ revision: RouteReviewRevision, visits: [RouteReviewCache.VisitVersion],
                         scope: Scope, in store: ModelContainer) async throws -> RouteReview {
        let result = try await values(revision, visits: visits, scope: scope, in: store)
        return RouteReview(result, fallback: Self.fallback(ids: result.routeIDs, store: store, calendar: revision.calendar))
    }

    private func values(_ revision: RouteReviewRevision, visits: [RouteReviewCache.VisitVersion],
                        scope: Scope, in store: ModelContainer) throws -> ArchiveValues {
        let (review, ids) = try project(revision, visits: visits, scope: scope, in: store)
        return ArchiveValues(review, ids: ids)
    }

    private func project(_ revision: RouteReviewRevision, visits expected: [RouteReviewCache.VisitVersion],
                         scope: Scope, in store: ModelContainer) throws -> (RouteReview, [UUID]) {
        try Task.checkCancellation()
        if container !== store || calendar != revision.calendar || savedPlacesRevision != revision.savedPlaces?.revision {
            savedPlacesRevision = revision.savedPlaces?.revision
            cache.removeAll()
            bounds.removeAll()
            inputs.removeAll()
            whole = nil
            recent = nil
            summary = nil
            container = store
            calendar = revision.calendar
        }
        if courtTrainings != revision.courtTrainings {
            courtTrainings = revision.courtTrainings
            whole = nil
            recent = nil
            summary = nil
        }
        let version = Version(routes: revision.routes, visits: expected)
        if let whole, whole.0 == version {
            switch scope {
            case .all, .recent: return (whole.1, whole.2)
            case .shard, .day: break
            }
        }
        if whole?.0 != version { whole = nil; summary = nil }
        let context = ModelContext(store)
        let wanted = Set(revision.routes.map(\.id))
        let routes = try context.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
            .filter { wanted.contains($0.id) }
        let visits = try context.fetch(FetchDescriptor<RecordedVisit>(sortBy: [SortDescriptor(\.receivedAt)]))
        guard Set(routes.map(RouteReviewRevision.RouteVersion.init)) == Set(revision.routes),
              Set(visits.map(RouteReviewCache.VisitVersion.init)) == Set(expected) else { throw CancellationError() }
        let current = Set(revision.routes)
        bounds = bounds.filter { current.contains($0.key) }
        inputs = inputs.filter { current.contains($0.key) }
        func window(_ route: RecordedRoute) throws -> DateInterval {
            let key = RouteReviewRevision.RouteVersion(route)
            if let known = bounds[key] { return known }
            let id = route.id
            var query = FetchDescriptor<RoutePoint>(predicate: #Predicate { $0.route?.id == id }, sortBy: [SortDescriptor(\.timestamp)])
            query.fetchLimit = 1
            let first = try context.fetch(query).first?.timestamp ?? route.startedAt
            query.sortBy = [SortDescriptor(\.timestamp, order: .reverse)]
            let last = try context.fetch(query).first?.timestamp ?? first
            let result = DateInterval(start: first, end: max(first, last))
            bounds[key] = result
            return result
        }
        var resolvedPeriods: ArchivePeriods?
        func periodsForArchive() throws -> ArchivePeriods {
            if let resolvedPeriods { return resolvedPeriods }
            let value = try ArchivePeriods(routes: routes.filter { $0.isAutomatic == true }, visits: visits) { try window($0).end }
            resolvedPeriods = value
            return value
        }

        let range: DateInterval?
        switch scope {
        case .all: range = nil
        case .recent(let date), .day(let date): range = revision.calendar.dateInterval(of: .day, for: date)
        case .shard(let id):
            guard let target = routes.first(where: { $0.id == id }) else { throw CancellationError() }
            let chunks = routes.filter { $0.recordingID == target.recordingID }
            let first = try window(chunks.last ?? target)
            let last = try window(chunks.first ?? target)
            range = DateInterval(start: revision.calendar.startOfDay(for: first.start),
                                 end: revision.calendar.dateInterval(of: .day, for: last.end)!.end)
        }
        let neighboringOwners: Set<UUID>
        if let range {
            let lower = range.start.addingTimeInterval(-ArrivalMotion.maximumResumption)
            let upper = range.end.addingTimeInterval(ArrivalMotion.maximumResumption)
            let fixes = try context.fetch(FetchDescriptor<RoutePoint>(predicate: #Predicate { lower <= $0.timestamp && $0.timestamp <= upper }))
            var owners = Set(fixes.compactMap { $0.route?.id })
            if case .day = scope {
                let periods = try periodsForArchive()
                let sessions = Dictionary(grouping: routes.filter { $0.isAutomatic == true }, by: periods.session(for:))
                let groups = Array(sessions.values) + [routes.filter { $0.isAutomatic != true }]
                for shards in groups where !shards.contains(where: { owners.contains($0.id) }) {
                    var before: UUID?, after: UUID?
                    for shard in shards {
                        let observed = try window(shard)
                        if observed.start < range.start { before = shard.id }
                        if observed.end >= range.end { after = shard.id }
                        if let before, let after {
                            owners.formUnion([before, after])
                            break
                        }
                    }
                }
            }
            let past = Date.distantPast
            let future = Date.distantFuture
            let saved = try context.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate {
                ($0.gapStart ?? future) <= upper && ($0.gapEnd ?? past) > lower
            }))
            for gap in saved {
                if let owner = gap.owner?.id { owners.insert(owner) }
                if let previous = gap.previous?.id { owners.insert(previous) }
            }
            neighboringOwners = owners
        } else { neighboringOwners = [] }
        // The live map needs only nearby observations. Editing and sharing receive the complete
        // projection separately, since their stable keys can originate much earlier in the session.
        if case .recent = scope, let range {
            let lower = range.start.addingTimeInterval(-ArrivalMotion.maximumResumption)
            let upper = range.end.addingTimeInterval(ArrivalMotion.maximumResumption)
            let nearby = routes.filter { neighboringOwners.contains($0.id) || $0.id == routes.first?.id }
            let events = visits.filter { ($0.arrivalDate ?? $0.receivedAt) <= upper && ($0.departureDate ?? .distantFuture) >= lower }
            let local = Version(routes: nearby.map(RouteReviewRevision.RouteVersion.init), visits: events.map(RouteReviewCache.VisitVersion.init))
            let ids = nearby.map(\.id)
            if let recent, recent.0 == range, recent.1 == local { return (recent.2, recent.3) }
            let projection = RouteReview(archive: nearby, visits: events, calendar: revision.calendar,
                                         savedPlaces: revision.savedPlaces, deferVisitGrouping: true)
            let result = RouteReview(combining: [projection], calendar: revision.calendar, revision: revision)
            try Task.checkCancellation()
            recent = (range, local, result, ids)
            return (result, ids)
        }
        let periods = try periodsForArchive()
        let routeGroups = Dictionary(grouping: routes) { route -> Group in
            route.isAutomatic == true ? .session(periods.session(for: route)) : .manual
        }
        let visitGroups = Dictionary(grouping: visits) { Group.session(periods.session(for: $0)) }
        let keys = Set(routeGroups.keys).union(visitGroups.keys)
        cache = cache.filter { keys.contains($0.key) }
        var results: [RouteReview] = []
        var ids: [UUID] = []
        for key in keys {
            try Task.checkCancellation()
            let shards = routeGroups[key] ?? [], events = visitGroups[key] ?? []
            let groupVersion = Version(routes: shards.map(RouteReviewRevision.RouteVersion.init), visits: events.map(RouteReviewCache.VisitVersion.init))
            let movements = cache[key]?.movements ?? RouteReview.MovementCache()
            if let cached = cache[key], cached.version != groupVersion { cache[key] = nil }
            if let range {
                // A cached session may have no rows but still veto a join. Apply the
                // same source window as a cold read before falling back to visible days.
                let padding = ArrivalMotion.maximumResumption
                let windowStart = range.start.addingTimeInterval(-padding), windowEnd = range.end.addingTimeInterval(padding)
                let touches = shards.contains { neighboringOwners.contains($0.id) } || events.contains {
                    ($0.arrivalDate ?? $0.receivedAt) <= windowEnd && ($0.departureDate ?? $0.receivedAt) >= windowStart
                }
                if !touches {
                    guard let cached = cache[key] else { continue }
                    let lower = range.start.addingTimeInterval(-LocationSampling.maximumGap)
                    let upper = range.end.addingTimeInterval(LocationSampling.maximumGap)
                    let previousDay = revision.calendar.startOfDay(for: lower)
                    guard cached.result.days.contains(where: { day in
                        if range.start <= day.date && day.date < range.end { return true }
                        if day.date == previousDay { return day.entries.contains { $0.endedAt >= lower } }
                        if day.date == range.end { return day.entries.contains { $0.startedAt <= upper } }
                        return false
                    }) else { continue }
                }
            }
            if cache[key] == nil {
                let session: Date?
                switch key { case .session(let start): session = start; case .manual: session = nil }
                var prepared: [UUID: RouteReview.ShardInput] = [:]
                for (route, version) in zip(shards, groupVersion.routes) where route.isAutomatic == true {
                    try Task.checkCancellation()
                    let input = inputs[version] ?? RouteReview.ShardInput(route)
                    inputs[version] = input
                    prepared[route.id] = input
                }
                let projection = RouteReview(archive: shards, visits: events, calendar: revision.calendar,
                                             savedPlaces: revision.savedPlaces, knownSession: session, prepared: prepared, movements: movements,
                                             deferVisitGrouping: true)
                // Discard lazy closures capturing models before storing or sending the projection.
                cache[key] = Block(movements: movements, version: groupVersion, result: RouteReview(combining: [projection], calendar: revision.calendar))
            }
            results.append(cache[key]!.result)
            ids += shards.map(\.id)
        }
        try Task.checkCancellation()
        let result = RouteReview(combining: results, calendar: revision.calendar, revision: revision)
        if case .all = scope { whole = (version, result, ids) }
        return (result, ids)
    }

    @MainActor func detailIfRecorded(_ id: UUID, request: ArchiveRequest, in store: ModelContainer)
        async throws -> (days: [RouteReviewDay], archive: RouteReview)? {
        guard request.routes.routes.contains(where: { $0.id == id && $0.pointCount > 0 }) else { return nil }
        return try await detail(id, revision: request.routes, visits: request.visits, in: store)
    }

    @MainActor func detail(_ id: UUID, revision: RouteReviewRevision, visits: [RouteReviewCache.VisitVersion], in store: ModelContainer)
        async throws -> (days: [RouteReviewDay], archive: RouteReview) {
        let (days, archive) = try await shardValues(id, revision: revision, visits: visits, in: store)
        return (days.map { $0.day() }, RouteReview(archive, fallback: Self.fallback(ids: archive.routeIDs, store: store, calendar: revision.calendar)))
    }

    private func shardValues(_ id: UUID, revision: RouteReviewRevision, visits: [RouteReviewCache.VisitVersion], in store: ModelContainer)
        throws -> ([ArchiveDayValues], ArchiveValues) {
        let (review, ids) = try project(revision, visits: visits, scope: .shard(id), in: store)
        let context = ModelContext(store)
        var query = FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })
        query.fetchLimit = 1
        let days: [RouteReviewDay] = try context.fetch(query).first.map { route in
            let chunks = try RecordedRoute.chunks(of: route.recordingID, in: context)
            return review.days(forChunks: chunks)
        } ?? []
        return (days.map(ArchiveDayValues.init), ArchiveValues(review, ids: ids))
    }

    func clear(in store: ModelContainer) {
        guard container === store else { return }
        cache.removeAll()
        bounds.removeAll()
        inputs.removeAll()
        whole = nil
        recent = nil
        summary = nil
    }

    func summary(_ revision: RouteReviewRevision, visits: [RouteReviewCache.VisitVersion], in store: ModelContainer) throws -> RouteSummary {
        let (review, _) = try project(revision, visits: visits, scope: .all, in: store)
        if summary?.0 == review.id, let result = summary?.1 { return result }
        let result = RouteSummary(review: review)
        summary = (review.id, result)
        return result
    }

    @MainActor private static func fallback(ids: [UUID], store: ModelContainer, calendar: Calendar) -> LegacyJournalTimeline {
        LegacyJournalTimeline(loadDay: { date in
            let context = ModelContext(store)
            let selected = Set(ids)
            let routes = (try? context.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))) ?? []
            let legacy = RouteReviewCache().day(routes: routes.filter { selected.contains($0.id) }, containing: date, calendar: calendar)
            guard var day = legacy.days.first(where: { $0.date == date }) else { return RouteReviewDay(date: date, entries: []) }
            day.earlierTimelines = day.earlierTimelines.mapValues { timeline in
                LegacyJournalTimeline(loadDay: { target in withExtendedLifetime(context) { timeline.day(target) } })
            }
            return day
        })
    }
}


enum ArchiveDetailPhase<Value> {
    case loading
    case ready(Value)
    case failed

    @MainActor static func read(_ fetch: () async throws -> Value) async -> Self? {
        do {
            let value = try await fetch()
            return Task.isCancelled ? nil : .ready(value)
        } catch is CancellationError {
            return nil
        } catch {
            return Task.isCancelled ? nil : .failed
        }
    }
}

struct ArchiveRequest: Equatable, Sendable {
    let routes: RouteReviewRevision
    let visits: [RouteReviewCache.VisitVersion]

    func onlyAppendsAutomaticPoints(to next: Self) -> Bool {
        guard routes.calendar == next.routes.calendar, routes.savedPlaces == next.routes.savedPlaces,
              routes.courtTrainings == next.routes.courtTrainings, visits == next.visits,
              routes.routes.count == next.routes.routes.count else { return false }
        var appended = false
        for (old, new) in zip(routes.routes, next.routes.routes) where old != new {
            guard old.isAutomatic == true, !old.isFinished, old.canDisplay(whileAppending: new) else { return false }
            appended = true
        }
        return appended
    }

    func canDisplay(whileAppending next: Self) -> Bool {
        guard routes.calendar == next.routes.calendar, routes.savedPlaces == next.routes.savedPlaces,
              routes.courtTrainings == next.routes.courtTrainings, Set(visits).isSubset(of: Set(next.visits)) else { return false }
        let latest = Dictionary(uniqueKeysWithValues: next.routes.routes.map { ($0.id, $0) })
        return routes.routes.allSatisfy { older in latest[older.id].map { older.canDisplay(whileAppending: $0) } == true }
    }
}

/// Finish the current snapshot and coalesce requests received during it to the newest revision.
@MainActor @Observable final class AutomaticHistoryLoader {
    struct Snapshot {
        let request: ArchiveRequest
        let review: RouteReview
        let summary: RouteSummary
    }
    private(set) var failed = false
    private(set) var snapshot: Snapshot?
    @ObservationIgnored private var latest: ArchiveRequest?
    @ObservationIgnored private var pending: ArchiveRequest?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var delay: Task<Void, Never>?
    @ObservationIgnored private var lastStart: ContinuousClock.Instant?
    private let reader: AutomaticArchiveReader
    private let interval: Duration

    init(reader: AutomaticArchiveReader = .shared, interval: Duration = .seconds(10)) {
        self.reader = reader
        self.interval = interval
    }

    func suspend() {
        delay?.cancel()
        delay = nil
        lastStart = nil
        worker?.cancel()
        worker = nil
        latest = nil
        pending = nil
    }

    func submit(_ request: ArchiveRequest?, in store: ModelContainer) {
        if failed { lastStart = nil }
        failed = false
        guard let request else {
            suspend()
            snapshot = nil
            return
        }
        if snapshot?.request == request {
            suspend()
            return
        }
        latest = request
        pending = request
        if let snapshot, !snapshot.request.canDisplay(whileAppending: request) { self.snapshot = nil }
        if delay != nil, snapshot?.request.onlyAppendsAutomaticPoints(to: request) != true {
            delay?.cancel()
        }
        guard worker == nil else { return }
        worker = Task {
            defer { if !Task.isCancelled { worker = nil } }
            while !Task.isCancelled, let next = pending {
                // A fixed deadline keeps the archive moving even on a continuous
                // stream. Today's independent preview still gets every new point.
                if let lastStart, snapshot?.request.onlyAppendsAutomaticPoints(to: next) == true {
                    let deadline = lastStart.advanced(by: interval)
                    if deadline > .now {
                        let wait = Task<Void, Never> { try? await Task.sleep(until: deadline, clock: .continuous) }
                        delay = wait
                        await wait.value
                        guard !Task.isCancelled else { return }
                        delay = nil
                    }
                }
                guard let request = pending else { break }
                pending = nil
                lastStart = .now
                do {
                    let review = try await reader.load(request.routes, visits: request.visits, scope: .all, in: store)
                    try Task.checkCancellation()
                    let summary = try await reader.summary(request.routes, visits: request.visits, in: store)
                    guard !Task.isCancelled, let latest, request.canDisplay(whileAppending: latest) else { continue }
                    snapshot = Snapshot(request: request, review: review, summary: summary)
                    failed = false
                } catch {
                    if !Task.isCancelled, latest == request { failed = true }
                }
            }
        }
    }
}
