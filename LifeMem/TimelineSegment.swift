import CoreLocation
import Foundation
import SwiftData

typealias RouteActivitySegment = ActivitySegment<PersistentIdentifier>

struct RouteReviewEntry: Identifiable, Sendable {
    enum Kind: Sendable { case trip, visit, fragment }

    struct Endpoints: Codable, Sendable {
        var startVisitID: PersistentIdentifier?
        var endVisitID: PersistentIdentifier?
        var startName: String?
        var endName: String?
        private let origin: StoredCoordinate
        private let destination: StoredCoordinate
        private var courtStart: StoredCoordinate?
        private var courtEnd: StoredCoordinate?
        var journalOrigin: StoredCoordinate { origin }

        mutating func applyVenues(_ venues: [PersistentIdentifier: StoredCoordinate]) {
            courtStart = startVisitID.flatMap { venues[$0] }
            courtEnd = endVisitID.flatMap { venues[$0] }
        }

        var start: CLLocationCoordinate2D { (courtStart ?? origin).coordinate }
        var end: CLLocationCoordinate2D { (courtEnd ?? destination).coordinate }

        func continuing(to next: Self) -> Self {
            var joined = Self(start: origin.coordinate, end: next.destination.coordinate)
            joined.courtStart = courtStart
            joined.courtEnd = next.courtEnd
            joined.startVisitID = startVisitID
            joined.endVisitID = next.endVisitID
            joined.startName = startName
            joined.endName = next.endName
            return joined
        }

        init(start: CLLocationCoordinate2D, end: CLLocationCoordinate2D) {
            origin = StoredCoordinate(start)
            destination = StoredCoordinate(end)
        }
    }

    enum ID: Hashable, Sendable {
        case visit(PersistentIdentifier)
        case movement(journey: String, segment: PersistentIdentifier)
    }

    // Only the display projection can split one persisted journey into several rows.
    var displayID: ID?
    var originalID: ID?
    var id: ID {
        if let displayID { return displayID }
        if let stay { return .visit(stay.id) }
        return .movement(journey: journalKey, segment: segments[0].id)
    }
    var startedAt: Date { stay?.startedAt ?? segments[0].movementStartedAt }
    var endedAt: Date { stay?.endedAt ?? segments[segments.count - 1].endedAt }

    // Uses original observations, even when the photo owner is shared across drive legs.
    var journalKey: String
    var previousTripKey: String?
    var previousVisitKeys: Set<String> = []
    var visitBoundaryWasCorrected = false
    var journalLegs: [RouteReviewEntry] = []
    var journalParts: [RouteReviewEntry] { journalLegs.isEmpty ? [self] : journalLegs }
    var memoryKey: RouteMemoryKey? = nil
    var sourceRoutes: Set<UUID> = []
    var sourceAnchors: [MemoryAnchor] = []
    var additionalMemoryKeys: [RouteMemoryKey] = []
    var memoryKeys: [RouteMemoryKey] { [memoryKey].compactMap { $0 } + additionalMemoryKeys }
    var isLocationlessMemory: Bool { kind == .fragment && memoryKey != nil && segments.allSatisfy { $0.coordinates.isEmpty } }

    func displaying(_ key: RouteMemoryKey) -> Self {
        var copy = self
        copy.memoryKey = key
        return copy
    }

    var observedVisits: [RouteVisit] = []
    var observedPauseSpans: [DateInterval] = []
    var foldedPauses: Set<PersistentIdentifier> = []
    // Filled after all sessions are ordered. Each observation keeps its own editing identity.
    var previousStayID: PersistentIdentifier?
    var isUnannotatedManualMove = false
    var candidateArrival: UUID?
    var kind: Kind
    var followsGap: Bool
    var segments: [RouteActivitySegment]
    var endpoints: Endpoints?
    var stay: StayEvent?

    var visitCoordinate: CLLocationCoordinate2D? { stay?.coordinate }
    var editableNoteKey: RouteMemoryKey? { stay?.isCandidate == true ? nil : memoryKey }

    // A photo already assigned to the trip keeps its chapter outside the original
    // two-minute arrival layout. Five-minute attribution only applies to unassigned assets.
    func presentsPhotoAtArrival(taken: Date?, coordinate: CLLocationCoordinate2D?, at stay: StayEvent) -> Bool {
        guard let taken, startedAt <= taken, taken <= endedAt, let end = endpoints?.end,
              (0...120).contains(stay.startedAt.timeIntervalSince(endedAt)),
              (0...120).contains(stay.startedAt.timeIntervalSince(taken)),
              end.location.distance(from: stay.coordinate.location) <= RouteReview.placeRadius else { return false }
        return coordinate.map { $0.location.distance(from: stay.coordinate.location) <= RouteReview.placeRadius } ?? true
    }

    struct PhotoMatchingRevision: Equatable {
        private struct Observation: Equatable {
            let coverage: [DateInterval]
            let coordinate: StoredCoordinate

            init(_ visit: RouteVisit) {
                coverage = visit.observedSpans ?? [DateInterval(start: visit.startedAt, end: visit.endedAt)]
                coordinate = StoredCoordinate(visit.coordinate)
            }
        }

        let key: RouteMemoryKey?
        let start: Date
        let end: Date
        let segments: Int
        private let observations: [Observation]
        let staySpans: [DateInterval]?
        let stayCoordinate: StoredCoordinate?
        let isCandidateStay: Bool
        let isInferredStay: Bool
        let startPosition: StoredCoordinate?
        let endPosition: StoredCoordinate?

        init(_ entry: RouteReviewEntry) {
            key = entry.memoryKey
            start = entry.startedAt
            end = entry.endedAt
            segments = entry.segments.count
            observations = entry.observedVisits.map(Observation.init)
            staySpans = entry.stay?.observedSpans
            stayCoordinate = entry.stay.map { StoredCoordinate($0.coordinate) }
            isCandidateStay = entry.stay?.isCandidate == true
            isInferredStay = entry.stay?.isInferred == true
            startPosition = entry.observedPhotoBoundary(atStart: true).map(StoredCoordinate.init)
            endPosition = entry.observedPhotoBoundary(atStart: false).map(StoredCoordinate.init)
        }
    }

    func observedPhotoBoundary(atStart: Bool) -> CLLocationCoordinate2D? {
        if let stay {
            guard stay.isCandidate != true else { return nil }
            let time = atStart ? startedAt : endedAt
            if let visit = observedVisits.first(where: { $0.observed(at: time) }) { return visit.coordinate }
            if stay.isInferred == true {
                return observedPauseSpans.contains { $0.contains(time) } ? stay.coordinate : nil
            }
            return stay.coverage.contains { $0.contains(time) } ? stay.coordinate : nil
        }
        let segment = atStart ? segments.first : segments.last
        guard let segment, !segment.coordinates.isEmpty else { return nil }
        return atStart ? segment.firstCoordinate : segment.lastCoordinate
    }

    var timeline: [TimelineSegment] {
        if let stay { return [.stay(stay)] }
        return moves.map(TimelineSegment.move)
    }
    var continuousStepWindow: DateInterval? {
        guard startedAt < endedAt else { return nil }
        var spans: [DateInterval]
        if let stay {
            guard stay.isCandidate != true, endedAt.timeIntervalSince(startedAt) >= 900 else { return nil }
            spans = stay.sensorCoverage
            if stay.explicitlyConfirmedTime == true, let confirmed = stay.confirmedInterval {
                spans.append(confirmed)
            }
        } else {
            let walking = moves
            guard !walking.isEmpty, walking.allSatisfy({ $0.mode == .walking && $0.startedAt < $0.endedAt }) else { return nil }
            spans = walking.map { DateInterval(start: $0.startedAt, end: $0.endedAt) }
        }
        var cursor = startedAt
        for span in spans.sorted(by: { $0.start < $1.start }) {
            guard span.start <= cursor else { return nil }
            cursor = max(cursor, span.end)
            if cursor >= endedAt { return DateInterval(start: startedAt, end: endedAt) }
        }
        return nil
    }

    var moves: [MoveEvent] {
        guard stay == nil else { return [] }
        return segments.filter { $0.distanceMeters > 0 }.map(MoveEvent.init)
    }

}

/// Original keys can span several training slices. A timestamp on a shared
/// boundary belongs to the slice that starts there. Never duplicate the source.
struct TimelineSourceLink {
    let card: Int
    let entry: RouteReviewEntry

    static func owner(in sources: [Self], at time: Date?) -> Self? {
        guard sources.count > 1, let time else { return sources.first }
        return sources.filter { source in
            source.entry.segments.contains { $0.movementStartedAt <= time && time <= $0.endedAt }
        }.max { $0.entry.startedAt < $1.entry.startedAt }
    }

    /// A gallery may be swiped to a different photo before opening the map.
    /// Keep the editing ID intact and resolve the displayed slice only at that point.
    static func photoTarget(original: RouteReviewEntry.ID, taken: Date?,
                            displayed: [RouteReviewEntry]) -> RouteReviewEntry.ID? {
        let matches = displayed.filter { ($0.originalID ?? $0.id) == original }
        let links = matches.enumerated().map { Self(card: $0.offset, entry: $0.element) }
        return (owner(in: links, at: taken) ?? links.first)?.entry.id
    }
}

/// Kept separate from presentation rows so regrouping a trip does not change its gaps.
struct TimelineGap: Identifiable, Sendable {
    /// Brief signal drops shorter than a visit belong inside the surrounding trip or stay,
    /// not as standalone "轨迹空档" cards. Previously saved user accounts are still retained.
    static let minimumDuration = AutomaticTrips.shortStop

    let key: RouteMemoryKey
    let interval: DateInterval
    let endpointDistance: CLLocationDistance?
    var isSaved = false
    var id: RouteMemoryKey { key }

    struct Span {
        let route: UUID
        let first: LocationPoint<PersistentIdentifier>
        let last: LocationPoint<PersistentIdentifier>

        static func coverageByDay(_ spans: [Self], calendar: Calendar) -> [Date: [DateInterval]] {
            var days: [Date: [DateInterval]] = [:]
            for span in spans {
                var start = span.first.timestamp
                while start < span.last.timestamp, let day = calendar.dateInterval(of: .day, for: start) {
                    let end = min(day.end, span.last.timestamp)
                    days[day.start, default: []].append(DateInterval(start: start, end: end))
                    start = end
                }
            }
            return days
        }

        static func continuous(_ points: ArraySlice<LocationPoint<PersistentIdentifier>>, route: UUID) -> [Self] {
            guard var first = points.first, let last = points.last else { return [] }
            var result: [Self] = []
            for (a, b) in zip(points, points.dropFirst()) where !b.continuesObservation(after: a) {
                result.append(Self(route: route, first: first, last: a))
                first = b
            }
            result.append(Self(route: route, first: first, last: last))
            return result
        }
    }

    struct LocatedStay {
        let interval: DateInterval
        let coordinate: CLLocationCoordinate2D
    }

    static func byDay(spans: [Span], stays: [DateInterval], saved: [Self], calendar: Calendar,
                      locatedStays: [LocatedStay] = []) -> [Date: [Self]] {
        let ordered = spans.sorted {
            if $0.first.timestamp != $1.first.timestamp { return $0.first.timestamp < $1.first.timestamp }
            return $0.route.uuidString < $1.route.uuidString
        }
        var visits: [DateInterval] = []
        for stay in stays.sorted(by: { $0.start < $1.start }) {
            if let last = visits.last, stay.start <= last.end {
                visits[visits.count - 1] = DateInterval(start: last.start, end: max(last.end, stay.end))
            } else { visits.append(stay) }
        }
        var gaps: [RouteMemoryKey: Self] = [:]
        let sites = locatedStays.sorted { $0.interval.start < $1.interval.start }
        var siteIndex = 0
        var covered: Span?
        var visitIndex = 0
        for next in ordered {
            if let previous = covered {
                let start = previous.last.timestamp, end = next.first.timestamp
                if end.timeIntervalSince(start) >= Self.minimumDuration {
                    while visitIndex < visits.count, visits[visitIndex].end <= start { visitIndex += 1 }
                    if visitIndex == visits.count || visits[visitIndex].start > start || visits[visitIndex].end < end {
                        var cursor = start
                        var position = previous.last.fix
                        func append(until boundary: Date, at destination: CLLocation) {
                            guard boundary.timeIntervalSince(cursor) >= Self.minimumDuration else { return }
                            let key = RouteMemoryKey(gapFrom: previous.route, to: next.route, resumingAt: boundary)
                            gaps[key] = Self(key: key, interval: DateInterval(start: cursor, end: boundary),
                                             endpointDistance: position.distance(from: destination))
                        }
                        while siteIndex < sites.count, sites[siteIndex].interval.end <= start { siteIndex += 1 }
                        var index = siteIndex
                        while index < sites.count, sites[index].interval.start < end {
                            let site = sites[index]
                            if site.interval.end > cursor {
                                append(until: site.interval.start, at: site.coordinate.location)
                                cursor = min(end, site.interval.end)
                                position = site.coordinate.location
                            }
                            index += 1
                        }
                        append(until: end, at: next.first.fix)
                    }
                }
                if next.last.timestamp <= previous.last.timestamp { continue }
            }
            covered = next
        }
        // Keep the original time range of an account even if later observations cover the gap.
        for gap in saved { gaps[gap.key] = gap }
        var days: [Date: [Self]] = [:]
        for gap in gaps.values.sorted(by: {
            $0.interval.start == $1.interval.start ? $0.key.value < $1.key.value : $0.interval.start < $1.interval.start
        }) {
            var day = calendar.startOfDay(for: gap.interval.start)
            while day < gap.interval.end {
                days[day, default: []].append(gap)
                guard let next = calendar.dateInterval(of: .day, for: day)?.end, next > day else { break }
                day = next
            }
        }
        return days
    }
}

struct RouteReviewDay: Identifiable {
    var id: Date { date }

    let date: Date
    var entries: [RouteReviewEntry]
    var gaps: [TimelineGap] = []
    var archiveFallback: LegacyJournalTimeline?
    var earlierTimelines: [EarlierRouteLayout: LegacyJournalTimeline] = [:]
    var retainedKeys: [EarlierRouteLayout: Set<String>] = [:]
    var journalLayout: EarlierRouteLayout?
    struct PhotoEdge: Equatable, Sendable {
        let time: Date
        let position: StoredCoordinate?
        let observation: PersistentIdentifier?
        let key: RouteMemoryKey?
        let isStay: Bool
        let isStart: Bool

        init(_ row: RouteReviewEntry, start: Bool) {
            time = start ? row.startedAt : row.endedAt
            observation = row.stay?.id ?? (start ? row.segments.first?.id : row.segments.last?.id)
            position = row.observedPhotoBoundary(atStart: start).map(StoredCoordinate.init)
            key = row.memoryKey
            isStay = row.stay != nil
            isStart = start
        }
    }

    struct PhotoContext: Sendable {
        var dates: [RouteMemoryKey: [Date]] = [:]
        var adjacentEdges: [PhotoEdge] = []
    }
    var photoContext = PhotoContext()
    var gpsCoverage: [DateInterval] = []
    /// The original-recording inspector needs the rows before visit grouping.
    struct Recording: Sendable {
        let entries: [RouteReviewEntry]
        let gaps: [TimelineGap]
    }
    var recording: Recording?

    /// Bucket alongside the next chronological card, with an extra bucket after the last card.
    var gapRows: [Int: [TimelineGap]] {
        var result: [Int: [TimelineGap]] = [:]
        var index = 0
        for gap in gaps {
            if gap.isSaved {
                let anchor = MemoryAnchor(start: gap.interval.start, end: gap.interval.end, kind: .stay)
                let matches = entries.indices.compactMap { position in
                    anchor.overlap(with: entries[position].semanticAnchor).map { (position, $0) }
                }
                if let best = matches.max(by: { $0.1 < $1.1 }) {
                    result[best.0, default: []].append(gap)
                    continue
                }
            }
            while index < entries.count, entries[index].startedAt <= gap.interval.start { index += 1 }
            result[index, default: []].append(gap)
        }
        return result
    }

    func retainedContent(for layout: EarlierRouteLayout) -> (day: RouteReviewDay, fullDay: RouteReviewDay)? {
        guard let keys = retainedKeys[layout], !keys.isEmpty else { return nil }
        let former = archiveFallback?.day(date)
        let fullDay = layout == .archive ? former : (earlierTimelines[layout]?.day(date) ?? former?.earlierTimelines[layout]?.day(date) ?? former)
        guard var fullDay else { return nil }
        fullDay.photoContext.dates.merge(photoContext.dates) { _, accessible in accessible }
        let entries = fullDay.entries.flatMap { row -> [RouteReviewEntry] in
            let matches = row.journalParts.filter { !$0.memoryKeys.map(\.value).allSatisfy { !keys.contains($0) } }
            return matches.count == row.journalParts.count ? [row] : matches
        }
        return entries.isEmpty ? nil : (RouteReviewDay(date: date, entries: entries, photoContext: fullDay.photoContext), fullDay)
    }

    enum PhotoPlacement: Equatable {
        case record(RouteMemoryKey), pending, outsideDetail
    }

    func placement(forPhotoAt time: Date, coordinate: CLLocationCoordinate2D?, in detail: RouteReviewDay?) -> PhotoPlacement {
        func unmatched() -> PhotoPlacement {
            if let detail, !detail.entries.contains(where: { $0.startedAt <= time && time <= $0.endedAt }) { return .outsideDetail }
            return .pending
        }

        let timed = entries.filter { $0.startedAt <= time && time <= $0.endedAt }
        if timed.isEmpty {
            guard let coordinate, CLLocationCoordinate2DIsValid(coordinate),
                  let stay = borderingStay(forPhotoAt: time, coordinate: coordinate), let key = stay.memoryKey else {
                return unmatched()
            }
            // The other side of the gap may belong to a different shard. The visible
            // stay must still contain the same arrival or departure edge as the full day.
            if let detail, !detail.entries.contains(where: { row in
                row.memoryKey == key && row.stay != nil &&
                    (time < stay.startedAt ? row.startedAt == stay.startedAt : row.endedAt == stay.endedAt)
            }) { return .outsideDetail }
            return .record(key)
        }
        if timed.count == 1, let trip = timed.first, trip.kind == .trip,
           let coordinate, CLLocationCoordinate2DIsValid(coordinate),
           let endpoint = trip.endpoints?.end,
           let arrival = entries.lazy.map(\.startedAt).filter({ $0 > time }).min(),
           (0...LocationSampling.maximumGap).contains(arrival.timeIntervalSince(trip.endedAt)),
           (0...300).contains(arrival.timeIntervalSince(time)),
           trip.segments.contains(where: { $0.coordinate(at: time).map { $0.location.distance(from: coordinate.location) <= SegmentBuilder.stayRadius } == true }) {
            let destinations = Set(entries.compactMap { row -> RouteMemoryKey? in
                guard row.startedAt == arrival, let stay = row.stay, stay.isCandidate != true,
                      endpoint.location.distance(from: stay.coordinate.location) <= SegmentBuilder.stayRadius,
                      coordinate.location.distance(from: stay.coordinate.location) <= SegmentBuilder.stayRadius else { return nil }
                return row.memoryKey
            })
            if destinations.count > 1 { return unmatched() }
            if let key = destinations.first {
                if let detail, !detail.entries.contains(where: { $0.memoryKey == key && $0.stay != nil && $0.startedAt == arrival }) { return .outsideDetail }
                return .record(key)
            }
        }
        guard let canonical = observedPhotoKey(at: time, coordinate: coordinate, entries: timed) else { return unmatched() }
        guard let detail else { return .record(canonical) }
        // A raw stop can be folded into a longer confirmed visit in the full day.
        guard let visible = detail.memoryKey(forPhotoAt: time, coordinate: coordinate) else { return .outsideDetail }
        if visible == canonical { return .record(visible) }
        guard let rawID = detail.entries.first(where: { $0.memoryKey == visible })?.stay?.visitID,
              entries.contains(where: { entry in
                  entry.memoryKey == canonical && (entry.foldedPauses.contains(rawID) || entry.observedVisits.contains { $0.id == rawID })
              }) else { return .outsideDetail }
        return .record(visible)
    }

    func memoryKey(forPhotoAt time: Date, coordinate: CLLocationCoordinate2D?) -> RouteMemoryKey? {
        guard case let .record(key) = placement(forPhotoAt: time, coordinate: coordinate, in: nil) else { return nil }
        return key
    }

    private static let photoRadius: CLLocationDistance = 150

    private func borderingStay(forPhotoAt time: Date, coordinate: CLLocationCoordinate2D) -> RouteReviewEntry? {
        let window = LocationSampling.maximumGap
        let previous = entries.filter { $0.endedAt < time && time.timeIntervalSince($0.endedAt) <= window }
        let following = entries.filter { $0.startedAt > time && $0.startedAt.timeIntervalSince(time) <= window }
        let before = previous.map { PhotoEdge($0, start: false) } + photoContext.adjacentEdges.filter {
            !$0.isStart && $0.time < time && time.timeIntervalSince($0.time) <= window
        }
        let after = following.map { PhotoEdge($0, start: true) } + photoContext.adjacentEdges.filter {
            $0.isStart && $0.time > time && $0.time.timeIntervalSince(time) <= window
        }
        guard let left = before.max(by: { $0.time < $1.time }), let right = after.min(by: { $0.time < $1.time }),
              !before.contains(where: { $0.time == left.time && $0.observation != left.observation }),
              !after.contains(where: { $0.time == right.time && $0.observation != right.observation }),
              left.isStay != right.isStay, let from = left.position?.coordinate.location, let to = right.position?.coordinate.location,
              from.distance(from: to) <= Self.photoRadius,
              from.distance(from: coordinate.location) <= Self.photoRadius,
              to.distance(from: coordinate.location) <= Self.photoRadius else { return nil }
        // Only the day containing this side of the stay can own the photo.
        let edge = left.isStay ? left : right
        return (edge.isStart ? following : previous).first {
            $0.stay != nil && $0.memoryKey == edge.key && (edge.isStart ? $0.startedAt : $0.endedAt) == edge.time
        }
    }

    private func observedPhotoKey(at time: Date, coordinate: CLLocationCoordinate2D?, entries timed: [RouteReviewEntry]) -> RouteMemoryKey? {
        if let coordinate, !CLLocationCoordinate2DIsValid(coordinate) { return nil }

        var stops = Set<RouteMemoryKey>()
        var needsLocation = false
        for entry in timed {
            guard let stay = entry.stay, let key = entry.memoryKey else { continue }
            let observed = entry.observedVisits.first { $0.observed(at: time) }
            if let coordinate {
                let position = observed?.coordinate ?? stay.coordinate
                if coordinate.location.distance(from: position.location) <= Self.photoRadius { stops.insert(key) }
            } else if (stay.isInferred == true && observed == nil) || stay.observedSpans?.contains(where: { $0.contains(time) }) == false {
                needsLocation = true
            } else {
                stops.insert(key)
            }
        }
        if needsLocation { return nil }
        if !stops.isEmpty { return stops.count == 1 ? stops.first : nil }

        var candidate: (key: RouteMemoryKey, position: CLLocationCoordinate2D)?
        for entry in timed where entry.stay == nil {
            guard let key = entry.memoryKey else { continue }
            let position = entry.segments.lazy.compactMap { $0.coordinate(at: time) }.first
            guard let position else { continue }
            if let candidate, candidate.key != key { return nil }
            candidate = (key, position)
        }
        guard let candidate else { return nil }
        if let coordinate {
            guard coordinate.location.distance(from: candidate.position.location) <= Self.photoRadius else { return nil }
        }
        return candidate.key
    }

    func photoDestinations(at time: Date?) -> [RouteReviewEntry] {
        func priority(_ entry: RouteReviewEntry) -> Int {
            let sameTime = time.map { entry.startedAt <= $0 && $0 <= entry.endedAt } ?? false
            return (sameTime ? 0 : 2) + (entry.stay == nil ? 1 : 0)
        }
        return entries.filter { $0.memoryKey != nil }.sorted { priority($0) < priority($1) }
    }

    func title(for entry: RouteReviewEntry, named: (CLLocationCoordinate2D) -> String?) -> String {
        if let stay = entry.stay {
            let name = stay.visitName ?? named(stay.coordinate)
            if stay.isCandidate == true { return (name ?? "附近地点") + " · 可能停留" }
            return name ?? "未命名停留"
        }
        if let ends = entry.endpoints {
            let from = ends.startName ?? named(ends.start), to = ends.endName ?? named(ends.end)
            if from != nil || to != nil { return "\(from ?? "起点") → \(to ?? "终点")" }
        }
        let modes = Set(entry.moves.map(\.mode))
        if modes.count == 1, let mode = modes.first { return mode.recordedTitle }
        return modes.isEmpty ? "记录片段" : "混合行程"
    }

    func placeNameCoordinates(recordingSince: Date? = nil) -> [StoredCoordinate] {
        var result: [StoredCoordinate] = []
        for (index, entry) in entries.enumerated() {
            if let stay = entry.stay, stay.visitName == nil {
                result.append(StoredCoordinate(stay.coordinate))
            } else if let ends = entry.endpoints {
                if ends.startName == nil { result.append(StoredCoordinate(ends.start)) }
                // The last position of a moving recorder is not yet a destination.
                let movingEnd = index == entries.count - 1 && recordingSince.map { entry.endedAt >= $0 } == true
                if ends.endName == nil && !movingEnd { result.append(StoredCoordinate(ends.end)) }
            }
        }
        return result
    }

    // Keep a short chronological excerpt, choosing the stops before taking
    // the prefix. The full itinerary remains available in the day detail.
    func storyStops(firstVisits: Set<RouteVisit.ID>, places: RoutePlaceSnapshot,
                    named: (CLLocationCoordinate2D) -> String?) -> String? {
        struct Stop {
            let index: Int
            let title: String
            let home: Bool
            let rank: Int
            let duration: TimeInterval
        }
        let confirmed = stays
        var options: [Stop] = []
        for (index, stay) in confirmed.enumerated() {
            let saved = places.savedPlace(near: stay.coordinate)?.name
            let label = stay.visitName ?? saved ?? named(stay.coordinate)
            let home = places.isJournalHome(near: stay.coordinate, visitName: stay.visitName)
            let first = label != nil && firstVisits.contains(stay.visitID) && !stay.continuesFromPreviousDay(date)
            let priority = (first ? 4 : 0) + (stay.visitName != nil || saved != nil ? 2 : 0) + (label != nil ? 1 : 0)
            let title = label ?? (stay.duration > 0 ? "停留 " + Duration.seconds(stay.duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)) : "停留")
            options.append(Stop(index: index, title: title, home: home, rank: priority, duration: stay.duration))
        }
        guard !options.isEmpty else { return nil }
        let away = options.filter { !$0.home }
        if away.isEmpty { return options.first?.title }
        let chosen = away.sorted {
            if $0.rank != $1.rank { return $0.rank > $1.rank }
            if $0.duration != $1.duration { return $0.duration > $1.duration }
            return $0.index < $1.index
        }.prefix(3).sorted { $0.index < $1.index }
        var parts: [String] = []
        var last = -1
        for stop in chosen {
            if options[(last + 1)..<stop.index].contains(where: { !$0.home }) { parts.append("…") }
            parts.append(stop.title)
            last = stop.index
        }
        if options.dropFirst(last + 1).contains(where: { !$0.home }) { parts.append("…") }
        return parts.joined(separator: " › ")
    }

    func placeSequence(limit: Int = .max, named: (CLLocationCoordinate2D) -> String?) -> String? {
        guard limit > 0 else { return nil }
        var result: [String] = []
        func append(_ name: String?) {
            if let name, name != result.last { result.append(name) }
        }
        for entry in entries {
            if result.count == limit { break }
            if let stay = entry.stay {
                append(stay.visitName ?? named(stay.coordinate))
            } else if let ends = entry.endpoints {
                append(ends.startName ?? named(ends.start))
                if result.count < limit { append(ends.endName ?? named(ends.end)) }
            }
        }
        return result.isEmpty ? nil : result.joined(separator: " → ")
    }

    var photoKeys: Set<RouteMemoryKey> {
        Set(entries.flatMap(\.memoryKeys)).union(entries.flatMap(\.journalParts).flatMap(\.memoryKeys))
            .union(photoContext.dates.keys)
    }

    // Build the index before a day is opened by itself or narrowed to one route shard.
    static func indexingPhotos(_ days: [Self], calendar: Calendar, resolveRetained: Bool = true) -> [Self] {
        var indexed = days
        let ordered = days.indices.sorted { days[$0].date < days[$1].date }
        var dates: [RouteMemoryKey: Set<Date>] = [:]
        let keysByDay = days.map { day in
            var keys = day.photoKeys
            if resolveRetained {
                for layout in day.retainedKeys.keys {
                    if let retained = day.retainedContent(for: layout) {
                        keys.formUnion(retained.day.entries.flatMap(\.memoryKeys))
                    }
                }
            }
            return keys
        }
        for index in ordered {
            let day = days[index]
            for key in keysByDay[index] {
                dates[key, default: []].insert(day.date)
                if let known = day.photoContext.dates[key] { dates[key, default: []].formUnion(known) }
            }
        }
        let sortedDates = dates.mapValues { $0.sorted() }
        for index in ordered {
            indexed[index].photoContext.dates = Dictionary(uniqueKeysWithValues: keysByDay[index].map { ($0, sortedDates[$0]!) })
            indexed[index].photoContext.adjacentEdges = []
        }
        for (left, right) in zip(ordered, ordered.dropFirst()) {
            let midnight = days[right].date
            guard calendar.dateInterval(of: .day, for: days[left].date)?.end == midnight else { continue }
            let window = LocationSampling.maximumGap
            let ends = days[left].entries.filter { midnight.timeIntervalSince($0.endedAt) <= window }
            let starts = days[right].entries.filter { $0.startedAt.timeIntervalSince(midnight) <= window }
            // The opposite edge must be close to midnight. The local edge only needs
            // to be close to the photo, which can be farther into the local day.
            indexed[left].photoContext.adjacentEdges += starts.map { PhotoEdge($0, start: true) }
            indexed[right].photoContext.adjacentEdges += ends.map { PhotoEdge($0, start: false) }
        }
        return indexed
    }

    func journalAttachmentDays(in days: [Self]) -> [RouteMemoryKey: [Date]] {
        let keys = Set(entries.flatMap(\.memoryKeys))
        var result: [RouteMemoryKey: Set<Date>] = [:]
        for day in days {
            for key in Set(day.entries.flatMap(\.memoryKeys)) where keys.contains(key) {
                result[key, default: []].formUnion(day.photoContext.dates[key] ?? [day.date])
            }
        }
        return result.mapValues { $0.sorted() }
    }

    static func journalDay(for taken: Date?, on dates: [Date], calendar: Calendar) -> Date? {
        guard let taken else { return dates.first }
        let day = calendar.startOfDay(for: taken)
        return dates.last(where: { $0 <= day }) ?? dates.first
    }

    var timeline: [TimelineSegment] { entries.flatMap(\.timeline) }
    /// Raw observations keep their own time, edits, and attachment keys.
    var stopCount: Int { Set(stays.map(\.visitID)).count }

    /// Only fold the visible rows. Each expanded card still owns its actions.
    var timelineGroups: [[RouteReviewEntry]] {
        var result: [[RouteReviewEntry]] = []
        var index = 0
        while index < entries.count {
            let first = entries[index]
            if let stay = first.stay, stay.isCandidate != true {
                let group = entries[index...].prefix { $0.stay?.visitID == stay.visitID }
                result.append(Array(group))
                index += group.count
                continue
            }
            guard let arrival = first.candidateArrival, let site = first.stay?.coordinate.location else {
                result.append([first])
                index += 1
                continue
            }
            var last = index
            for next in entries.indices.dropFirst(index + 1) {
                let row = entries[next]
                if row.candidateArrival == arrival, let other = row.stay?.coordinate.location,
                   site.distance(from: other) <= SegmentBuilder.stayRadius,
                   row.startedAt.timeIntervalSince(entries[last].endedAt) <= 3600 {
                    last = next
                } else if row.kind != .fragment || !row.memoryKeys.isEmpty || !row.moves.isEmpty ||
                    row.segments.contains(where: { segment in
                        segment.coordinates.contains { site.distance(from: $0.location) > SegmentBuilder.stayRadius }
                    }) {
                    break
                }
            }
            result.append(Array(entries[index...last]))
            index = last + 1
        }
        return result
    }

    /// Walk cards already render their stops, edits and attached workouts.
    func timelineGroups(outside walks: [ReviewWalk]) -> [[RouteReviewEntry]] {
        guard !walks.isEmpty else { return timelineGroups }
        let occupied = Set(walks.flatMap { $0.entries.map(\.id) })
        return timelineGroups.compactMap { group in
            let remaining = group.filter { !occupied.contains($0.id) }
            return remaining.isEmpty ? nil : remaining
        }
    }

    var candidateEntries: [RouteReviewEntry] {
        timelineGroups.compactMap { $0.first }.filter { $0.stay?.isCandidate == true }
    }

    func candidateOutages(in group: [RouteReviewEntry]) -> [DateInterval] {
        guard let first = group.first, let last = group.last else { return [] }
        let interval = DateInterval(start: first.startedAt, end: last.endedAt)
        let represented = gaps.map(\.interval) + group.flatMap { $0.stay?.sensorCoverage ?? [] }
        let recorded = (gpsCoverage + represented).compactMap { $0.intersection(with: interval) }
            .sorted { $0.start < $1.start }
        var missing: [DateInterval] = []
        var end = interval.start
        for span in recorded {
            if span.start.timeIntervalSince(end) >= TimelineGap.minimumDuration {
                missing.append(DateInterval(start: end, end: span.start))
            }
            end = max(end, span.end)
        }
        if interval.end.timeIntervalSince(end) >= TimelineGap.minimumDuration {
            missing.append(DateInterval(start: end, end: interval.end))
        }
        return missing
    }

    var hasOnlyGaps: Bool { entries.isEmpty && !gaps.isEmpty }
    var needsGapAccount: Bool { hasOnlyGaps && !gaps.contains(where: \.isSaved) }

    var stationarySummary: String? {
        if hasOnlyGaps { return needsGapAccount ? "仅有空档" : "手动补记" }
        guard moves.isEmpty else { return nil }
        if !stays.isEmpty { return "仅停留 · " + stopCountLabel }
        return candidateEntries.isEmpty ? "没有移动轨迹" : stopCountLabel
    }

    func stopDetails(places: RoutePlaceSnapshot) -> String {
        let confirmed = stays
        let count = journalPlaceCount(for: confirmed)
        var parts = [stopCountLabel, "\(count) 个不同地点"]
        if places.hasCategory(.home) {
            let away = confirmed.filter { !places.isJournalHome(near: $0.coordinate, visitName: $0.visitName) }
            parts.append("\(journalPlaceCount(for: away)) 个外出地点")
        }
        return parts.joined(separator: " · ")
    }

    var stopCountLabel: String {
        let pending = candidateEntries.count
        if pending == 0 { return "\(stopCount) 次停留" }
        return stays.isEmpty ? "\(pending) 段待确认" : "\(stopCount) 次已确认 · \(pending) 段待确认"
    }

    var stays: [StayEvent] { entries.compactMap(\.stay).filter { $0.isCandidate != true } }
    var moves: [MoveEvent] { entries.flatMap(\.moves) }
    var movingDistanceMeters: CLLocationDistance { moves.reduce(0) { $0 + $1.distanceMeters } }
    var movingDuration: TimeInterval { moves.reduce(0) { $0 + $1.duration } }
    var movementIntervals: [DateInterval] {
        moves.map { DateInterval(start: $0.startedAt, end: $0.endedAt) }
    }
}

enum TimelineSegment: Identifiable {
    case stay(StayEvent)
    case move(MoveEvent)

    var id: PersistentIdentifier {
        switch self {
        case let .stay(event): event.id
        case let .move(event): event.id
        }
    }
}

struct StayEvent: Identifiable, Codable, Sendable {
    let id: PersistentIdentifier
    var isInferred: Bool? = nil
    var isIntermediatePause: Bool? = nil
    var sourceArrivalID: UUID? = nil
    var visitName: String? = nil
    var isCandidate: Bool? = nil
    // id identifies the editable interval. visitID identifies the visit in Places.
    var visitID: PersistentIdentifier
    // A manual stay can have a different first point on each daily slice.
    var originalVisitID: PersistentIdentifier?
    var decisionAnchor: MemoryAnchor?
    var explicitlyConfirmedTime: Bool?
    var automaticallyConfirmed: Bool?
    var venueObservation: StoredCoordinate?
    var venueAccuracy: Double?
    var courtCenter: StoredCoordinate?
    var confirmedInterval: DateInterval? {
        guard isCandidate != true, automaticallyConfirmed != true else { return nil }
        if let anchor = decisionAnchor, explicitlyConfirmedTime == true || isInferred == true {
            let start = max(anchor.start, startedAt), end = min(anchor.end, endedAt)
            return start < end ? DateInterval(start: start, end: end) : nil
        }
        return isInferred == true ? DateInterval(start: startedAt, end: endedAt) : nil
    }
    func continuesFromPreviousDay(_ day: Date) -> Bool { fullAnchor.map { $0.start < day } == true }
    var semanticOwner: UUID?
    var attachedMemoryValues: [String]?
    var fullAnchor: MemoryAnchor?
    private let position: StoredCoordinate
    var startedAt: Date
    var endedAt: Date

    var journalPosition: StoredCoordinate { position }
    var coordinate: CLLocationCoordinate2D { courtCenter?.coordinate ?? position.coordinate }
    var inferredSensorSpans: [DateInterval]?
    var sensorCoverage: [DateInterval] { isInferred == true ? inferredSensorSpans ?? observedSpans ?? [] : coverage }
    var observedSpans: [DateInterval]?
    var coverage: [DateInterval] { observedSpans ?? [DateInterval(start: startedAt, end: endedAt)] }
    var accountedCoverage: [DateInterval] {
        var spans = coverage
        if explicitlyConfirmedTime == true, let confirmedInterval {
            spans.append(confirmedInterval)
        }
        return spans
    }
    var duration: TimeInterval {
        guard let observedSpans else { return endedAt.timeIntervalSince(startedAt) }
        let observed = observedSpans.reduce(0) { $0 + $1.duration }
        guard explicitlyConfirmedTime == true, let confirmedInterval else { return observed }
        let overlap = observedSpans.reduce(0) { $0 + ($1.intersection(with: confirmedInterval)?.duration ?? 0) }
        return observed + max(0, confirmedInterval.duration - overlap)
    }

    init(id: PersistentIdentifier, visitID: PersistentIdentifier, coordinate: CLLocationCoordinate2D, startedAt: Date, endedAt: Date) {
        self.id = id
        self.visitID = visitID
        position = StoredCoordinate(coordinate)
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

struct MoveEvent: Identifiable {
    let activity: RouteActivitySegment

    var id: PersistentIdentifier { activity.id }
    var startedAt: Date { activity.movementStartedAt }
    var endedAt: Date { activity.endedAt }
    var duration: TimeInterval { endedAt.timeIntervalSince(startedAt) }
    var distanceMeters: CLLocationDistance { activity.distanceMeters }
    var averageKilometersPerHour: Double { duration > 0 ? distanceMeters / duration * 3.6 : 0 }
    var mode: TravelMode { activity.mode }
    var coordinates: [CLLocationCoordinate2D] { activity.coordinates }
}

struct RouteJourney: Identifiable, Codable, Sendable {
    struct StayConnection: Codable, Sendable {
        private let position: StoredCoordinate
        let time: Date

        var coordinate: CLLocationCoordinate2D { position.coordinate }

        init(coordinate: CLLocationCoordinate2D, time: Date) {
            position = StoredCoordinate(coordinate)
            self.time = time
        }
    }

    let id: PersistentIdentifier
    var endpoints: RouteReviewEntry.Endpoints
    let departedAt: Date
    let duration: TimeInterval
    let mode: TravelMode
    var departureStay: StayConnection?
    var arrivalStay: StayConnection?
    var modeDurations: [TravelMode: TimeInterval] = [:]

    var leftDepartureArea: Bool?
    var enteredArrivalArea: Bool?

    func crossedBoundary(departing: Bool) -> Bool {
        if let measured = departing ? leftDepartureArea : enteredArrivalArea { return measured }
        let start = departureStay?.coordinate ?? endpoints.start
        let end = arrivalStay?.coordinate ?? endpoints.end
        return start.location.distance(from: end.location) > SegmentBuilder.stayRadius
    }

    static func dominantMode(in durations: [TravelMode: TimeInterval]) -> TravelMode {
        TravelMode.allCases.max { durations[$0, default: 0] < durations[$1, default: 0] } ?? .unknown
    }
}

struct RouteVisit: Identifiable, Codable, Sendable {
    var visitName: String? = nil
    var sourceArrivalID: UUID? = nil
    var sourceDepartureID: UUID?
    var lastDepartureID: UUID?
    var departurePosition: StoredCoordinate?
    var observedSpans: [DateInterval]?

    func observed(at time: Date) -> Bool {
        observedSpans?.contains { $0.contains(time) } ?? (startedAt <= time && time <= endedAt)
    }
    var isConfirmed = false
    var hasMemory: Bool?
    var accuracy: Double?
    var savedCenter: StoredCoordinate?
    let id: PersistentIdentifier
    let date: Date
    let startedAt: Date
    var endedAt: Date
    private let position: StoredCoordinate

    var coordinate: CLLocationCoordinate2D { savedCenter?.coordinate ?? position.coordinate }

    init(id: PersistentIdentifier, date: Date, startedAt: Date, endedAt: Date, coordinate: CLLocationCoordinate2D) {
        self.id = id
        self.date = date
        self.startedAt = startedAt
        self.endedAt = endedAt
        position = StoredCoordinate(coordinate)
    }
}

struct RoutePlace: Identifiable, Sendable {
    var id: RouteVisit.ID { visits[0].id }
    var coordinate: CLLocationCoordinate2D { center.coordinate }
    private var center: StoredCoordinate
    private var weight = 0.0
    private var uncertainty = 0.0
    var visitName: String? { visits[0].visitName }
    var mostRecentVisit: RouteVisit { visits[visits.count - 1] }

    private(set) var visits: [RouteVisit]

    init(visits: [RouteVisit]) {
        center = StoredCoordinate(visits[0].coordinate)
        self.visits = []
        for visit in visits { append(visit) }
    }

    private mutating func append(_ visit: RouteVisit) {
        let seconds = min(4 * 3600, max(1, visit.endedAt.timeIntervalSince(visit.startedAt)))
        let accuracy = min(200, max(5, visit.accuracy ?? 10))
        let contribution = seconds.squareRoot() / accuracy
        weight += contribution
        let fraction = contribution / weight
        let point = visit.coordinate
        var longitude = coordinate.longitude
        var delta = point.longitude - longitude
        if abs(delta) > 180 { delta += delta > 0 ? -360 : 360 }
        longitude += fraction * delta
        if abs(longitude) > 180 { longitude += longitude > 0 ? -360 : 360 }
        center = StoredCoordinate(.init(latitude: coordinate.latitude + fraction * (point.latitude - coordinate.latitude),
                                        longitude: longitude))
        uncertainty += fraction * ((visit.accuracy ?? 0) - uncertainty)
        visits.append(visit)
    }

    static func group(_ visits: [RouteVisit], within radius: CLLocationDistance) -> [RoutePlace] {
        var places: [RoutePlace] = []
        for visit in visits.sorted(by: { $0.startedAt < $1.startedAt }) {
            let location = visit.coordinate.location
            let nearby = places.indices.compactMap { index -> (index: Int, distance: Double)? in
                let place = places[index]
                guard place.visitName == visit.visitName, place.visits[0].savedCenter == visit.savedCenter else { return nil }
                let distance = place.coordinate.location.distance(from: location)
                let margin = min(radius, max(visit.accuracy ?? 0, place.uncertainty))
                return distance <= radius + margin ? (index, distance) : nil
            }
            if let nearest = nearby.min(by: { $0.distance < $1.distance }), nearest.distance <= radius || nearby.count == 1 {
                places[nearest.index].append(visit)
            } else {
                places.append(RoutePlace(visits: [visit]))
            }
        }
        return places.sorted { $0.mostRecentVisit.startedAt > $1.mostRecentVisit.startedAt }
    }
}

extension RoutePlace {
    var repeatsAcrossDays: Bool { visits.first?.date != mostRecentVisit.date }

    // Only the default browse list may fold a visit. A missing memory lookup
    // never counts as evidence that a visit is empty.
    func foldsDuringTraining(stops: [RouteVisit.ID: Set<String>], emptyKeys: Set<String>, saved: Bool) -> Bool {
        let visit = mostRecentVisit
        guard !saved, visits.count == 1, visitName == nil, visit.hasMemory != true,
              (0...1200).contains(visit.endedAt.timeIntervalSince(visit.startedAt)),
              let keys = stops[visit.id], !keys.isEmpty else { return false }
        return keys.isSubset(of: emptyKeys)
    }

    static func trainingStops(in walks: [ReviewWalk], visits: [RouteVisit.ID: RouteVisit]) -> [RouteVisit.ID: Set<String>] {
        var result: [RouteVisit.ID: Set<String>] = [:]
        for walk in walks where walk.trainingID != nil {
            for entry in walk.entries {
                // Automatic GPS visits are also "confirmed". Protect actual
                // corrections and inferred visits separately from that flag.
                guard let stay = entry.stay, stay.visitName == nil, stay.isInferred != true,
                      stay.decisionAnchor == nil, stay.explicitlyConfirmedTime != true,
                      let visit = visits[stay.visitID],
                      visit.startedAt >= walk.interval.start, visit.endedAt <= walk.interval.end,
                      stay.startedAt <= visit.startedAt, stay.endedAt >= visit.endedAt,
                      !entry.memoryKeys.isEmpty else { continue }
                let keys = entry.memoryKeys.map(\.value) + (stay.attachedMemoryValues ?? [])
                result[visit.id, default: []].formUnion(keys)
            }
        }
        return result
    }
}

struct VisitRecallIndex: Sendable {
    struct Memory: Sendable {
        let visit: RouteVisit
        let previous: RouteVisit?
    }

    private let byVisit: [RouteVisit.ID: Memory]

    init(places: [RoutePlace] = []) {
        var indexed: [RouteVisit.ID: Memory] = [:]
        for place in places {
            var previous: RouteVisit?
            for visit in place.visits {
                indexed[visit.id] = Memory(visit: visit, previous: previous)
                previous = visit
            }
        }
        byVisit = indexed
    }

    subscript(id: RouteVisit.ID) -> Memory? { byVisit[id] }
}

/// Presentation only. Entries retain their original memory, journal and map identities.
struct ReviewWalk: Identifiable {
    let entries: [RouteReviewEntry]
    var trainingID: UUID?
    var outside: [RouteReviewEntry] = []
    let meters: Double
    let interval: DateInterval
    var id: RouteReviewEntry.ID { entries[0].id }
    var breaks: [StayEvent] { entries.compactMap(\.stay) }
    var breakDurations: [TimeInterval] {
        Dictionary(grouping: breaks, by: \.visitID).values.map { parts in
            parts.reduce(0) { $0 + $1.duration }
        }
    }
    var returnsNearStart: Bool {
        guard let start = entries.first?.endpoints?.start, let end = entries.last?.endpoints?.end else { return false }
        return start.location.distance(from: end.location) <= 150
    }

    struct Training {
        let id: UUID
        let timing: WorkoutTiming
        let eligible: Bool
        var originalTarget: RouteReviewEntry.ID?
    }

    // A training window owns only observed walking. Keep its time separate from
    // both HealthKit's active duration and the distance measured by the phone.
    private init?(training: Training, rows: [RouteReviewEntry]) {
        let window = DateInterval(start: training.timing.start, end: training.timing.end)
        var legs: [RouteReviewEntry] = []
        var remaining: [RouteReviewEntry] = []
        for row in rows where row.kind == .trip && row.startedAt < window.end && row.endedAt > window.start {
            var inside: [RouteActivitySegment] = []
            var outsideRuns: [[RouteActivitySegment]] = [[]]
            for segment in row.segments {
                let start = segment.movementStartedAt, end = segment.endedAt
                guard segment.mode == .walking, segment.distanceMeters > 0,
                      max(start, window.start) < min(end, window.end) else {
                    outsideRuns[outsideRuns.count - 1].append(segment)
                    continue
                }
                guard let part = segment.clipped(from: window.start, to: window.end),
                      part.distanceMeters > 0 else { return nil }
                let prefix = start < window.start ? segment.clipped(from: start, to: window.start) : nil
                let suffix = end > window.end ? segment.clipped(from: window.end, to: end) : nil
                let total = part.distanceMeters + (prefix?.distanceMeters ?? 0) + (suffix?.distanceMeters ?? 0)
                guard abs(total - segment.distanceMeters) < 0.01 else { return nil }
                if let prefix { outsideRuns[outsideRuns.count - 1].append(prefix) }
                // A very short cycling classification between two walks stays
                // inspectable as its original mode, never as walking distance.
                if !inside.isEmpty, let pending = outsideRuns.last,
                   pending.contains(where: { $0.mode == .cycling && $0.distanceMeters > 0 }) {
                    let moves = pending.filter { $0.distanceMeters > 0 }
                    guard moves.allSatisfy({ $0.mode == .cycling }),
                          moves.reduce(0.0, { $0 + $1.distanceMeters }) <= 10,
                          (0...45).contains(part.movementStartedAt.timeIntervalSince(inside.last!.endedAt)) else { return nil }
                    inside.append(contentsOf: moves)
                    outsideRuns[outsideRuns.count - 1] = []
                }
                if !outsideRuns.last!.isEmpty { outsideRuns.append([]) }
                inside.append(part)
                if let suffix { outsideRuns[outsideRuns.count - 1].append(suffix) }
            }
            guard !inside.isEmpty else { continue }
            func slice(_ segments: [RouteActivitySegment], id: RouteReviewEntry.ID) -> RouteReviewEntry {
                var copy = row
                copy.originalID = row.id
                copy.displayID = id
                copy.segments = segments
                var endpoints = RouteReviewEntry.Endpoints(start: segments.first!.firstCoordinate, end: segments.last!.lastCoordinate)
                if copy.startedAt == row.startedAt { endpoints.startName = row.endpoints?.startName }
                if copy.endedAt == row.endedAt { endpoints.endName = row.endpoints?.endName }
                copy.endpoints = endpoints
                return copy
            }
            legs.append(slice(inside, id: row.id))
            for (position, parts) in outsideRuns.enumerated() where parts.contains(where: { $0.distanceMeters > 0 }) {
                let id = RouteReviewEntry.ID.movement(journey: "\(row.journalKey)/outside/\(position)", segment: row.segments[0].id)
                remaining.append(slice(parts, id: id))
            }
        }
        // RouteReview has already joined consecutive automatic recordings.
        // Only competing observations, not the number of storage owners, conflict.
        guard let first = legs.first, let last = legs.last,
              !zip(legs, legs.dropFirst()).contains(where: { $0.endedAt > $1.startedAt }) else { return nil }
        let stops = rows.filter {
            guard let stay = $0.stay, stay.isCandidate != true else { return false }
            return zip(legs, legs.dropFirst()).contains { $0.endedAt <= stay.startedAt && stay.endedAt <= $1.startedAt }
        }
        let folded = Set(legs.flatMap(\.moves).filter { $0.mode == .cycling }.map(\.id))
        guard !rows.contains(where: { row in
            row.moves.contains { ($0.mode == .automotive || ($0.mode == .cycling && !folded.contains($0.id))) &&
                $0.startedAt < last.endedAt && $0.endedAt > first.startedAt }
        }) else { return nil }
        trainingID = training.id
        entries = (legs + stops).sorted { $0.startedAt < $1.startedAt }
        outside = remaining
        meters = legs.flatMap(\.moves).filter { $0.mode == .walking }.reduce(0) { $0 + $1.distanceMeters }
        interval = window
    }

    static func groups(in day: RouteReviewDay, trainings: [Training], bounds: DateInterval) -> [Self] {
        let candidates = trainings.compactMap { item -> Self? in
            let timing = item.timing
            guard item.eligible, timing.duration > 0, timing.start < timing.end,
                  timing.start >= bounds.start, timing.end <= bounds.end,
                  !trainings.contains(where: { $0.id != item.id && $0.timing.start < timing.end && timing.start < $0.timing.end })
            else { return nil }
            guard let walk = Self(training: item, rows: day.entries) else { return nil }
            // A ride or manually linked session can own the same source row
            // even when the two workouts have disjoint time windows.
            let occupied = Set(trainings.filter { $0.id != item.id }.compactMap(\.originalTarget))
            return walk.entries.contains { occupied.contains($0.id) } ? nil : walk
        }
        let counts = Dictionary(grouping: candidates.flatMap { $0.entries.map(\.id) }, by: { $0 })
        let accepted = candidates.filter { $0.entries.allSatisfy { counts[$0.id]?.count == 1 } }
        let used = Set(accepted.flatMap { $0.entries.map(\.id) })
        return accepted + groups(in: day).filter { $0.entries.allSatisfy { !used.contains($0.id) } }
    }

    static func displayedEntries(in day: RouteReviewDay, walks: [Self]) -> [RouteReviewEntry] {
        let training = walks.filter { $0.trainingID != nil }
        guard !training.isEmpty else { return day.entries }
        let replaced = Set(training.flatMap { $0.entries.map(\.id) })
        return (day.entries.filter { !replaced.contains($0.id) } + training.flatMap { $0.entries + $0.outside })
            .sorted { $0.startedAt < $1.startedAt }
    }

    private init?(_ slice: ArraySlice<RouteReviewEntry>) {
        guard let first = slice.first, let last = slice.last,
              last.endedAt.timeIntervalSince(first.startedAt) >= 45 * 60 else { return nil }
        let moves = slice.flatMap(\.moves)
        let walking = moves.filter { $0.mode == .walking }
        let meters = walking.reduce(0.0) { $0 + $1.distanceMeters }
        guard meters >= 3000, walking.reduce(0.0, { $0 + $1.duration }) >= 30 * 60,
              moves.filter({ $0.mode != .walking }).reduce(0.0, { $0 + $1.distanceMeters }) <= 80 else { return nil }
        self.meters = meters
        entries = Array(slice)
        interval = DateInterval(start: first.startedAt, end: last.endedAt)
    }

    static func groups(in day: RouteReviewDay) -> [Self] {
        let rows = day.entries
        var walks: [Self] = []
        var start: Int?
        var lastLeg: Int?
        func finish() {
            if let start, let lastLeg, let walk = Self(rows[start...lastLeg]),
               !day.gaps.contains(where: { $0.interval.start < walk.interval.end && walk.interval.start < $0.interval.end }) {
                walks.append(walk)
            }
            start = nil
            lastLeg = nil
        }
        for (i, row) in rows.enumerated() {
            if start != nil, row.followsGap || !(0...LocationSampling.maximumGap).contains(row.startedAt.timeIntervalSince(rows[i - 1].endedAt)) {
                finish()
            }
            if let stay = row.stay {
                if stay.isCandidate == true || stay.isInferred == true || row.endedAt.timeIntervalSince(row.startedAt) > 20 * 60 ||
                    (i > 0 && rows[i - 1].stay != nil) { finish() }
                continue
            }
            let moves = row.moves
            guard row.kind == .trip, moves.contains(where: { $0.mode == .walking }),
                  !moves.contains(where: { $0.mode == .automotive || ($0.mode == .cycling && $0.duration > 30) }),
                  !zip(row.segments, row.segments.dropFirst()).contains(where: {
                      $1.movementStartedAt.timeIntervalSince($0.endedAt) > LocationSampling.maximumGap
                  }) else { finish(); continue }
            if let lastLeg, row.sourceRoutes.isDisjoint(with: rows[lastLeg].sourceRoutes) { finish() }
            if start == nil { start = i }
            lastLeg = i
        }
        finish()
        return walks
    }
}
