import CoreLocation
import Foundation
import HHTCore

private struct TrackSample: Sendable {
    let timestamp: Date
    let coordinate: CLLocationCoordinate2D
    let distanceFromPrevious: CLLocationDistance
    var interpolatedBetween: DateInterval?

    func withDistance(_ distance: CLLocationDistance) -> Self {
        Self(timestamp: timestamp, coordinate: coordinate, distanceFromPrevious: distance, interpolatedBetween: interpolatedBetween)
    }
}

struct ActivitySegment<ID: Hashable>: Identifiable {
    let id: ID
    var mode: TravelMode
    let startedAt: Date
    let startCoordinate: CLLocationCoordinate2D
    var distanceMeters: CLLocationDistance
    fileprivate var samples: [TrackSample]
    fileprivate var isMemoryOnly = false

    var movementStartedAt: Date { samples[0].timestamp }
    var endedAt: Date { samples[samples.count - 1].timestamp }
    var firstCoordinate: CLLocationCoordinate2D { samples[0].coordinate }
    var lastCoordinate: CLLocationCoordinate2D { samples[samples.count - 1].coordinate }
    var coordinates: [CLLocationCoordinate2D] {
        if isMemoryOnly { return [] }
        return mode == .stationary ? [startCoordinate] : samples.map(\.coordinate)
    }

    var sensorIntervals: [DateInterval] {
        guard !isMemoryOnly else { return [] }
        return zip(samples, samples.dropFirst()).compactMap { previous, next in
            let elapsed = next.timestamp.timeIntervalSince(previous.timestamp)
            guard elapsed > 0, elapsed <= LocationSampling.maximumGap else { return nil }
            return DateInterval(start: previous.timestamp, end: next.timestamp)
        }
    }

    func coordinate(at time: Date) -> CLLocationCoordinate2D? {
        guard !isMemoryOnly, movementStartedAt <= time, time <= endedAt else { return nil }
        var low = 0, high = samples.count - 1
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].timestamp < time { low = mid + 1 } else { high = mid }
        }
        let end = samples[low]
        if low == 0 || end.timestamp == time { return end.coordinate }
        let start = samples[low - 1]
        let duration = end.timestamp.timeIntervalSince(start.timestamp)
        guard duration > 0, duration <= LocationSampling.maximumGap else { return nil }
        let t = time.timeIntervalSince(start.timestamp) / duration
        let delta = (end.coordinate.longitude - start.coordinate.longitude + 540).truncatingRemainder(dividingBy: 360) - 180
        let longitude = (start.coordinate.longitude + delta * t + 540).truncatingRemainder(dividingBy: 360) - 180
        return .init(latitude: start.coordinate.latitude + t * (end.coordinate.latitude - start.coordinate.latitude), longitude: longitude)
    }

    /// Clip real observed edges and apportion each edge's recorded distance.
    func clipped(from start: Date, to end: Date) -> Self? {
        guard movementStartedAt <= end, start <= endedAt else { return nil }
        if start == end, let point = coordinate(at: start) {
            return projected([.init(timestamp: start, coordinate: point, distanceFromPrevious: 0)])
        }
        if start <= movementStartedAt && endedAt <= end { return self }
        var kept: [TrackSample] = []
        for (a, b) in zip(samples, samples.dropFirst()) {
            let left = max(a.timestamp, start), right = min(b.timestamp, end)
            guard left < right else { continue }
            let duration = b.timestamp.timeIntervalSince(a.timestamp)
            let source = DateInterval(start: a.interpolatedBetween?.start ?? a.timestamp, end: b.interpolatedBetween?.end ?? b.timestamp)
            guard let first = coordinate(at: left), let last = coordinate(at: right) else { continue }
            if kept.isEmpty { kept.append(.init(timestamp: left, coordinate: first, distanceFromPrevious: 0,
                                                  interpolatedBetween: left == a.timestamp ? a.interpolatedBetween : source)) }
            let share = right.timeIntervalSince(left) / duration
            kept.append(.init(timestamp: right, coordinate: last, distanceFromPrevious: b.distanceFromPrevious * share,
                              interpolatedBetween: right == b.timestamp ? b.interpolatedBetween : source))
        }
        guard !kept.isEmpty else { return nil }
        return projected(kept)
    }

    func restricted(to times: Set<Date>) -> Self? {
        var retained: [TrackSample] = []
        var previousIncluded = false
        for sample in samples {
            let included = times.contains(sample.timestamp) || sample.interpolatedBetween.map { times.contains($0.start) && times.contains($0.end) } == true
            if included { retained.append(previousIncluded ? sample : sample.withDistance(0)) }
            previousIncluded = included
        }
        guard !retained.isEmpty else { return nil }
        return projected(retained)
    }

    fileprivate func projected(_ samples: [TrackSample]) -> Self {
        let first = samples[0]
        let last = samples[samples.count - 1]
        let containsStart = first.timestamp <= startedAt && startedAt <= last.timestamp
        return Self(id: id, mode: mode, startedAt: containsStart ? startedAt : first.timestamp,
                    startCoordinate: containsStart ? startCoordinate : first.coordinate,
                    distanceMeters: samples.reduce(0) { $0 + $1.distanceFromPrevious }, samples: samples, isMemoryOnly: isMemoryOnly)
    }
}

extension ActivitySegment: Sendable where ID: Sendable {}

enum SegmentBuilder {
    private static let minimumVisitDuration = AutomaticTrips.shortStop
    static let minimumPausedVisitDuration: TimeInterval = 30 * 60
    static let maximumOpenObservationGap: TimeInterval = 20 * 60
    static let stayRadius: CLLocationDistance = 60
    private static let indoorRadius: CLLocationDistance = 45
    private static let indoorSampleGap: TimeInterval = 120

    enum Slice<ID: Hashable> {
        case stay(ArraySlice<LocationPoint<ID>>, center: CLLocationCoordinate2D)
        case pausedStay(ArraySlice<LocationPoint<ID>>)
        case move(ArraySlice<LocationPoint<ID>>)

        var points: ArraySlice<LocationPoint<ID>> {
            switch self {
            case let .stay(points, _), let .pausedStay(points), let .move(points): points
            }
        }

        var visitCoordinate: CLLocationCoordinate2D? {
            switch self {
            case let .stay(_, center): center
            case let .pausedStay(points): points.first?.coordinate
            case .move: nil
            }
        }
    }

    static func build<ID: Hashable>(
        _ points: [LocationPoint<ID>], automatic: Bool = false, namedVisitStarts: Set<ID> = [],
        savedPauseStarts: Set<ID> = [], savedIntermediateStarts: Set<ID> = [], preserveIntermediateLegs: Bool = false,
        usesStopgapRules: Bool = true, legacyJournal: Bool = false, excluding: Set<ID> = [], observeRun: ([LocationPoint<ID>]) -> Void = { _ in },
        didCoalesceStays: () -> Void = {},
        refinedObservation: (ID) -> Void = { _ in },
        keepLegacyEntry: (Slice<ID>) -> Void = { _ in },
        protects: (Slice<ID>, Bool) -> Bool = { _, _ in false }
    ) -> [[Slice<ID>]] {
        let stopgap = usesStopgapRules && !legacyJournal
        return cleanRuns(points.sorted { $0.timestamp < $1.timestamp }, automatic: automatic, excluding: excluding).map {
            observeRun($0)
            let slices = timelineSlices($0, automatic: automatic, namedVisitStarts: namedVisitStarts,
                                        usesStopgapRules: stopgap,
                                        didCoalesceStays: didCoalesceStays, protects: protects)
            guard automatic else { return slices }
            return slices.enumerated().flatMap { outerIndex, slice -> [Slice<ID>] in
                guard case let .move(points) = slice else { return [slice] }
                let original = splitAtPausedStays(points)
                if legacyJournal { return original }
                let indoor = repeatedPauses(in: points, savedStarts: savedPauseStarts, savedIntermediate: savedIntermediateStarts,
                                            preserveIntermediateLegs: preserveIntermediateLegs, usesStopgapRules: stopgap).flatMap { part -> [Slice<ID>] in
                    guard case let .move(rest) = part else { return [part] }
                    return indoorStays(in: rest, usesStopgapRules: stopgap)
                }
                let expanded = indoor.enumerated().flatMap { index, part -> [Slice<ID>] in
                    guard case let .move(rest) = part else { return [part] }
                    let following = index + 1 < indoor.count ? indoor[index + 1] :
                        (outerIndex + 1 < slices.count ? slices[outerIndex + 1] : nil)
                    let destination = following?.visitCoordinate
                    return splitAtPausedStays(rest, approaching: destination)
                }
                // An older trip's note and manual photos describe the original journey.
                // Give a newly shortened or reclassified observation a separate memory key.
                let byAnchor = Dictionary(uniqueKeysWithValues: expanded.map { ($0.points.first!.id, $0) })
                var changedObservations = Set<ID>()
                var legacyOwners: [Slice<ID>] = []
                var unchanged = Set<ID>()
                for old in original {
                    let id = old.points.first!.id
                    let replacement = byAnchor[id]
                    if let replacement, old.points.count == replacement.points.count,
                       (old.visitCoordinate == nil) == (replacement.visitCoordinate == nil) {
                        unchanged.insert(id)
                        continue
                    }
                    if protects(old, false) { legacyOwners.append(old) }
                    if case .move = old, let replacement, case .pausedStay = replacement { continue }
                    if case .move = old, replacement != nil { changedObservations.insert(id) }
                }
                if !legacyOwners.isEmpty {
                    let hasNewOwner = expanded.contains { part in
                        let id = part.points.first!.id
                        if unchanged.contains(id) { return false }
                        if case .pausedStay = part, legacyOwners.contains(where: { old in
                            if case .pausedStay = old { return old.points.first?.id == id }
                            return false
                        }) { return false }
                        return protects(part, changedObservations.contains(id))
                    }
                    guard hasNewOwner else { return original }
                    legacyOwners.forEach(keepLegacyEntry)
                }
                changedObservations.forEach(refinedObservation)
                return expanded
            }
        }
    }

    // Repeated stationary suspensions inside one compact footprint indicate a single
    // possible visit. Keep the unsampled intervals inferred and leave from the last
    // stationary fix (or its nearby restart) when outward movement begins.
    private static func repeatedPauses<ID>(in points: ArraySlice<LocationPoint<ID>>, savedStarts: Set<ID>, savedIntermediate: Set<ID>,
                                           preserveIntermediateLegs: Bool, usesStopgapRules: Bool) -> [Slice<ID>] {
        var slices: [Slice<ID>] = []
        var start = points.startIndex
        var i = start + 1
        func restarts(_ index: Int, minimumGap: TimeInterval = minimumVisitDuration) -> Bool {
            let before = points[index - 1], after = points[index]
            let gap = after.timestamp.timeIntervalSince(before.timestamp)
            return (after.resumedAfterStationaryPause ?? (before.mode == .stationary)) && after.startsRecordingRun == true &&
                (minimumGap...ArrivalMotion.maximumResumption).contains(gap) &&
                before.fix.distance(from: after.fix) <= indoorRadius
        }
        while i < points.endIndex {
            guard restarts(i) else { i += 1; continue }
            let center = points[i - 1].fix
            func local(_ index: Int) -> Bool {
                points[index].mode != .automotive && points[index].fix.distance(from: center) <= indoorRadius
            }
            func connected(_ index: Int) -> Bool {
                restarts(index, minimumGap: 0) || (points[index].startsRecordingRun != true &&
                    points[index].timestamp.timeIntervalSince(points[index - 1].timestamp) <= indoorSampleGap)
            }
            var end = i + 1
            var pauses = 1
            var lastRest = i
            while end < points.endIndex, local(end), connected(end) {
                if restarts(end) { pauses += 1 }
                if points[end].mode == .stationary || points[end].startsRecordingRun == true { lastRest = end }
                end += 1
            }
            guard pauses >= 2 else { i = end; continue }
            var first = i - 1
            while first > start, local(first - 1), connected(first) { first -= 1 }
            while first < i - 1, points[first].mode != .stationary, points[first].startsRecordingRun != true { first += 1 }
            let owners = savedStarts.isEmpty ? [] : points[first...lastRest].indices.filter { savedStarts.contains(points[$0].id) }
            // Once a real departure separates two pauses, the intervening trip is
            // independently selectable. A later restart at a shifted spot must not absorb
            // those rows, whereas repeated pauses at the same spot (< 25 m) belong to one stay.
            let hasSavedIntermediate = savedIntermediate.contains(points[i - 1].id)
            let shiftedLaterRestart = !usesStopgapRules || points[(i + 1)..<end].contains {
                $0.startsRecordingRun == true && $0.fix.distance(from: center) >= 25
            }
            if preserveIntermediateLegs, owners.allSatisfy({ $0 == i - 1 && savedIntermediate.contains(points[$0].id) }),
               (hasSavedIntermediate || shiftedLaterRestart),
               isIntermediateStop(in: points, start: start, resume: i, retained: hasSavedIntermediate, usesStopgapRules: usesStopgapRules) {
                i = end
                continue
            }
            if owners.count > 1 { i = end; continue }
            if let owner = owners.first { first = owner }
            if start < first { slices.append(.move(points[start..<first])) }
            slices.append(.pausedStay(points[first...lastRest]))
            start = lastRest + 1
            i = end
        }
        if start < points.endIndex { slices.append(.move(points[start...])) }
        return slices
    }

    // A pedestrian can move around inside one venue. Require repeated stationary
    // fixes in a compact cluster, enough sampled time and evidence of an approach
    // or departure. Walking alone, a drifting centre or a silent interval cannot qualify.
    private static func indoorStays<ID>(in points: ArraySlice<LocationPoint<ID>>, usesStopgapRules: Bool) -> [Slice<ID>] {
        var slices: [Slice<ID>] = []
        var start = points.startIndex
        var next = start
        while next < points.endIndex {
            let blockStart = next
            next += 1
            guard points[blockStart].mode != .automotive, points[blockStart].mode != .cycling else { continue }
            while next < points.endIndex, points[next].mode != .automotive, points[next].mode != .cycling,
                  points[next].startsRecordingRun != true,
                  points[next].timestamp.timeIntervalSince(points[next - 1].timestamp) <= indoorSampleGap {
                next += 1
            }
            let block = points[blockStart..<next]
            guard points[next - 1].timestamp.timeIntervalSince(points[blockStart].timestamp) >= minimumVisitDuration,
                  block.contains(where: { $0.mode == .walking }), block.contains(where: { $0.mode == .stationary })
            else { continue }
            for (range, center) in observedStays(in: block, preserveNamedStart: false, radius: indoorRadius) {
                let cluster = points[range]
                let first: Int
                let last: Int
                if usesStopgapRules {
                    guard cluster.filter({ $0.mode == .stationary }).count >= 2,
                          let quietStart = cluster.firstIndex(where: canBeAtPlace),
                          let quietEnd = cluster.lastIndex(where: canBeAtPlace), quietStart < quietEnd else { continue }
                    first = quietStart
                    last = points[quietEnd].timestamp.timeIntervalSince(points[quietStart].timestamp) >= minimumVisitDuration
                        ? quietEnd : (cluster.endIndex - 1)
                } else {
                    guard let stationaryStart = cluster.firstIndex(where: { $0.mode == .stationary }),
                          let stationaryEnd = cluster.lastIndex(where: { $0.mode == .stationary }),
                          stationaryStart < stationaryEnd else { continue }
                    first = stationaryStart
                    last = stationaryEnd
                }
                guard first < last else { continue }
                // Do not swallow a sustained indoor walking session (e.g. 30 min pacing within 45 m).
                if usesStopgapRules, hasSustainedWalking(in: points[first...last]) { continue }
                var covered: TimeInterval = 0, quiet: TimeInterval = 0
                for i in (first + 1)...last where points[i].continuesObservation(after: points[i - 1]) {
                    let gap = points[i].timestamp.timeIntervalSince(points[i - 1].timestamp)
                    covered += gap
                    if canBeAtPlace(points[i]) && canBeAtPlace(points[i - 1]) { quiet += gap }
                }
                guard covered >= minimumVisitDuration, quiet >= minimumVisitDuration / 2,
                      points[first...last].contains(where: { $0.mode == .walking }) else { continue }
                let arriving = ArrivalMotion.adjacent(in: points[start..<first].reversed(), from: points[first], acrossResumption: true)
                let leaving = ArrivalMotion.adjacent(in: points[(last + 1)...], from: points[last], acrossResumption: true)
                let longStay = usesStopgapRules &&
                    points[last].timestamp.timeIntervalSince(points[first].timestamp) >= minimumPausedVisitDuration
                let reversed = usesStopgapRules &&
                    ArrivalMotion.reversesTravel(arriving: points[start..<first], arrivalEdge: points[first],
                                                 leaving: points[(last + 1)...], departureEdge: points[last],
                                                 at: points[first].fix)
                guard longStay || reversed || ArrivalMotion.supportsVisit(arriving: arriving, leaving: leaving, at: points[first].fix) else { continue }
                if start < first { slices.append(.move(points[start..<first])) }
                slices.append(.stay(points[first...last], center: center))
                start = last + 1
            }
        }
        if start < points.endIndex { slices.append(.move(points[start...])) }
        return slices
    }

    private static func hasSustainedWalking<ID>(in points: ArraySlice<LocationPoint<ID>>) -> Bool {
        let maximumWalkDistance: CLLocationDistance = stayRadius * 2
        var walkStart: Date?
        var walkDistance: CLLocationDistance = 0
        var previous: LocationPoint<ID>?
        for point in points {
            if point.mode == .walking {
                if let prev = previous, prev.mode == .walking, point.continuesObservation(after: prev) {
                    walkDistance += measuredDistance(from: prev, to: point)
                    if let start = walkStart,
                       point.timestamp.timeIntervalSince(start) >= minimumVisitDuration || walkDistance > maximumWalkDistance {
                        return true
                    }
                } else {
                    walkStart = point.timestamp
                    walkDistance = 0
                }
            } else {
                walkStart = nil
                walkDistance = 0
            }
            previous = point
        }
        return false
    }

    /// Split a completed, shorter system pause inside an otherwise continuous trip.
    /// A restart near the stationary fix is evidence for a candidate, even when indoor
    /// walking went unsampled. Continuous driving on both sides still describes one trip.
    static func intermediateStops<ID>(in points: ArraySlice<LocationPoint<ID>>,
                                      usesStopgapRules: Bool = true,
                                      keeps: (LocationPoint<ID>) -> Bool) -> [Slice<ID>] {
        var slices: [Slice<ID>] = []
        var start = points.startIndex
        for resume in points.indices.dropFirst() {
            let anchor = points[resume - 1]
            guard isIntermediateStop(in: points, start: start, resume: resume, retained: keeps(anchor),
                                     usesStopgapRules: usesStopgapRules) else { continue }
            slices.append(.move(points[start..<(resume - 1)]))
            slices.append(.pausedStay(points[(resume - 1)...resume]))
            start = resume + 1
        }
        slices.append(.move(points[start...]))
        return slices
    }

    private static func isIntermediateStop<ID>(
        in points: ArraySlice<LocationPoint<ID>>, start: Int, resume: Int, retained: @autoclosure () -> Bool,
        usesStopgapRules: Bool = true
    ) -> Bool {
        let anchor = points[resume - 1], next = points[resume]
        let gap = next.timestamp.timeIntervalSince(anchor.timestamp)
        guard resume - 1 > start, resume + 1 < points.endIndex,
              (minimumVisitDuration..<minimumPausedVisitDuration).contains(gap),
              isNearbyStationaryRestart(from: anchor, to: next) else { return false }
        if retained() { return true }
        // A brief indoor outage can separate an observed approach from the final
        // stationary fix. Inspect both observed runs, preserving the break in coverage.
        func localGap(_ earlier: LocationPoint<ID>, _ later: LocationPoint<ID>, near center: CLLocation) -> Bool {
            let seconds = later.timestamp.timeIntervalSince(earlier.timestamp)
            return later.startsRecordingRun != true && seconds > LocationSampling.maximumGap && seconds <= indoorSampleGap &&
                earlier.fix.distance(from: center) <= stayRadius && later.fix.distance(from: center) <= stayRadius &&
                later.fix.distance(from: earlier.fix) <= max(25, earlier.accuracy + later.accuracy)
        }
        let arrivalCenter = anchor.fix, departureCenter = next.fix
        var first = resume - 1, end = resume + 1
        while first > start, points[first].continuesObservation(after: points[first - 1]) ||
            localGap(points[first - 1], points[first], near: arrivalCenter) { first -= 1 }
        while end < points.endIndex, points[end].continuesObservation(after: points[end - 1]) ||
            localGap(points[end - 1], points[end], near: departureCenter) { end += 1 }
        let incoming = points[first..<(resume - 1)]
        let arriving = ArrivalMotion.adjacent(in: incoming.reversed(), from: anchor) { localGap($0, $1, near: arrivalCenter) }
        let leaving = ArrivalMotion.adjacent(in: points[resume..<end], from: next) { localGap($0, $1, near: departureCenter) }
        if arriving.includesDriving && leaving.includesDriving,
           !(usesStopgapRules && ArrivalMotion.reversesTravel(arriving: points[first..<(resume - 1)], arrivalEdge: anchor,
                                                              leaving: points[(resume + 1)..<end], departureEdge: next, at: anchor.fix)) {
            guard let entry = arriving.walkOrigin, let exit = leaving.walkOrigin, let departure = leaving.walkEnd else { return false }
            // Only the measured departure can show a walk back to the parking place.
            let towardParking = ArrivalMotion.returnsTowards(arriving.walkEnd, from: exit, to: departure) &&
                ArrivalMotion.returnsTowards(arriving.walkEnd, from: anchor.fix, to: departure)
            let differentEntrance = next.fix.distance(from: anchor.fix) >= max(25, next.accuracy + anchor.accuracy)
            if differentEntrance {
                guard ArrivalMotion.retracesApproach(arriving: arriving, leaving: leaving),
                      towardParking || settledBeforePause(in: points[first..<resume], after: entry.timestamp) else { return false }
            } else if !towardParking { return false }
        }
        // Displacement and a moving leg must come from the same uninterrupted run.
        // At the actual stay edge, count distance exactly as the timeline trip does.
        func hasObservedLeg(_ samples: ArraySlice<LocationPoint<ID>>, arriving: Bool) -> Bool {
            var start = samples.startIndex
            while start < samples.endIndex {
                var end = start + 1
                while end < samples.endIndex, samples[end].continuesObservation(after: samples[end - 1]) { end += 1 }
                let run = samples[start..<end]
                let edge = arriving ? run[end - 1] : run[start]
                if run.contains(where: { $0.fix.distance(from: edge.fix) >= max(25, $0.accuracy + edge.accuracy) }) {
                    let atArrival = arriving && end == samples.endIndex
                    let atDeparture = !arriving && start == samples.startIndex
                    let movement = run[(atDeparture ? start + 1 : start)..<(atArrival ? end - 1 : end)]
                    let segments = group(sortedPoints: Array(movement), inferModes: true,
                                         leadingStayPoint: atDeparture ? edge : nil, trailingStayPoint: atArrival ? edge : nil)
                    if segments.contains(where: { $0.distanceMeters > 0 }) { return true }
                }
                start = end
            }
            return false
        }
        return hasObservedLeg(points[first..<resume], arriving: true) && hasObservedLeg(points[resume..<end], arriving: false)
    }

    private static func settledBeforePause<ID>(in points: ArraySlice<LocationPoint<ID>>, after walk: Date) -> Bool {
        guard let anchor = points.last else { return false }
        let center = anchor.fix
        var quiet: TimeInterval = 0
        var stationaryFixes = 0
        var previous = anchor
        for point in points.reversed() {
            guard point.timestamp >= walk, point.fix.distance(from: center) <= indoorRadius,
                  point.mode != .automotive, point.mode != .cycling else { break }
            if point.mode == .stationary { stationaryFixes += 1 }
            if canBeAtPlace(point), canBeAtPlace(previous), previous.continuesObservation(after: point),
               previous.fix.distance(from: point.fix) <= max(25, previous.accuracy + point.accuracy) {
                quiet += previous.timestamp.timeIntervalSince(point.timestamp)
            }
            if stationaryFixes >= 2, quiet >= minimumVisitDuration / 2 { return true }
            previous = point
        }
        return false
    }

    // An explicit stationary suspension and a nearby restart support a possible stop,
    // even without the walking evidence needed to establish an observed visit.
    private static func splitAtPausedStays<ID>(
        _ points: ArraySlice<LocationPoint<ID>>, approaching destination: CLLocationCoordinate2D? = nil
    ) -> [Slice<ID>] {
        var slices: [Slice<ID>] = []
        var start = points.startIndex
        var resume = start + 1
        while resume < points.endIndex {
            let anchor = points[resume - 1]
            let next = points[resume]
            guard isPausedVisit(from: anchor, to: next) else {
                resume += 1
                continue
            }
            if start < resume - 1 { slices.append(.move(points[start..<(resume - 1)])) }
            var end = resume + 1
            while end < points.endIndex, points[end].fix.distance(from: anchor.fix) <= ArrivalMotion.resumptionRadius,
                  points[end].continuesObservation(after: points[end - 1]) || isPausedVisit(from: points[end - 1], to: points[end]) {
                end += 1
            }
            if end == points.endIndex, let destination, anchor.fix.distance(from: destination.location) > indoorRadius {
                // A second established venue inside the wider restart radius proves a departure.
                // Keep the walk from the last nearby rest or restart to the next venue.
                end = (points[resume..<end].lastIndex {
                    ($0.mode == .stationary || $0.startsRecordingRun == true) && $0.fix.distance(from: anchor.fix) <= indoorRadius
                } ?? resume) + 1
            }
            slices.append(.pausedStay(points[(resume - 1)..<end]))
            start = end
            resume = end + 1
        }
        if start < points.endIndex { slices.append(.move(points[start...])) }
        return slices
    }

    private static func isPausedVisit<ID>(from anchor: LocationPoint<ID>, to next: LocationPoint<ID>) -> Bool {
        let gap = next.timestamp.timeIntervalSince(anchor.timestamp)
        return (minimumPausedVisitDuration...ArrivalMotion.maximumResumption).contains(gap) &&
            isNearbyStationaryRestart(from: anchor, to: next)
    }

    private static func isNearbyStationaryRestart<ID>(from anchor: LocationPoint<ID>, to next: LocationPoint<ID>) -> Bool {
        next.startsRecordingRun == true && (next.resumedAfterStationaryPause ?? (anchor.mode == .stationary)) &&
            next.fix.distance(from: anchor.fix) <= ArrivalMotion.resumptionRadius
    }

    static func group<ID: Hashable>(
        sortedPoints: [LocationPoint<ID>],
        inferModes: Bool = false,
        leadingStayPoint: LocationPoint<ID>? = nil,
        trailingStayPoint: LocationPoint<ID>? = nil
    ) -> [ActivitySegment<ID>] {
        var segments: [ActivitySegment<ID>] = []
        var previousPoint = leadingStayPoint
        var inferredCyclingStart: Date?
        var previousMode: TravelMode?
        for index in 0..<(sortedPoints.count + (trailingStayPoint == nil ? 0 : 1)) {
            let point: LocationPoint<ID>
            let recordedMode: TravelMode
            let isArrival = index == sortedPoints.count
            if isArrival {
                guard let arrival = trailingStayPoint, let previousPoint, let previousMode, previousMode != .stationary,
                      arrival.continuesObservation(after: previousPoint), measuredDistance(from: previousPoint, to: arrival) > 0 else { break }
                point = arrival
                recordedMode = previousPoint.mode
            } else {
                point = sortedPoints[index]
                recordedMode = point.mode
            }
            let seconds = previousPoint.map { point.timestamp.timeIntervalSince($0.timestamp) }
            if let seconds, !seconds.isFinite || seconds <= 0 { continue }
            let distance = previousPoint.map { measuredDistance(from: $0, to: point) } ?? 0
            let observationGap = seconds.map { $0 > LocationSampling.maximumGap } ?? false
            let startsDrawingSegment = observationGap || point.startsRecordingRun == true || point.excludesPreviousDistance ||
                (!isArrival && point.startsNewSegment && (leadingStayPoint == nil || !segments.isEmpty))
            let mode: TravelMode
            if inferModes, recordedMode == .unknown, distance > 0, let seconds, !startsDrawingSegment {
                let estimated = TravelMode.estimated(metersPerSecond: distance / seconds)
                if estimated == .cycling, let previousPoint {
                    if seconds <= SpeedModeEstimate.maximumObservationInterval {
                        let start = inferredCyclingStart ?? previousPoint.timestamp
                        inferredCyclingStart = start
                        mode = point.timestamp.timeIntervalSince(start) >= SpeedModeEstimate.minimumCyclingDuration ? .cycling : .unknown
                    } else {
                        inferredCyclingStart = nil
                        mode = .unknown
                    }
                } else {
                    inferredCyclingStart = nil
                    mode = estimated
                }
            } else {
                inferredCyclingStart = nil
                mode = recordedMode
            }
            let bridgesPrevious = !startsDrawingSegment && mode != .stationary && previousMode != .stationary &&
                (!segments.isEmpty || distance > 0)
            if previousMode == mode, !startsDrawingSegment {
                let index = segments.count - 1
                let step = mode == .stationary ? 0 : distance
                segments[index].samples.append(TrackSample(timestamp: point.timestamp, coordinate: point.coordinate, distanceFromPrevious: step))
                segments[index].distanceMeters += step
            } else {
                // Keep the map line continuous across a change in travel mode.
                var samples: [TrackSample] = []
                if let previousPoint, bridgesPrevious {
                    samples.append(TrackSample(timestamp: previousPoint.timestamp, coordinate: previousPoint.coordinate, distanceFromPrevious: 0))
                }
                let step = bridgesPrevious ? distance : 0
                samples.append(TrackSample(timestamp: point.timestamp, coordinate: point.coordinate, distanceFromPrevious: step))
                segments.append(ActivitySegment(
                    id: point.id,
                    mode: mode,
                    startedAt: point.timestamp,
                    startCoordinate: point.coordinate,
                    distanceMeters: step,
                    samples: samples
                ))
            }
            previousPoint = point
            previousMode = mode
        }
        return segments
    }

    static func project<ID: Hashable>(_ segments: [ActivitySegment<ID>], by calendar: Calendar) -> [Date: [ActivitySegment<ID>]] {
        var days: [Date: [ActivitySegment<ID>]] = [:]
        for segment in segments {
            var day = calendar.startOfDay(for: segment.movementStartedAt)
            if calendar.isDate(segment.endedAt, inSameDayAs: day) {
                days[day, default: []].append(segment)
                continue
            }

            var samples = [segment.samples[0]]
            for (from, to) in zip(segment.samples, segment.samples.dropFirst()) {
                let nextDay = calendar.startOfDay(for: to.timestamp)
                if nextDay == day {
                    samples.append(to)
                    continue
                }

                if to.distanceFromPrevious > 0 {
                    let boundary = midnightSample(from: from, to: to, at: nextDay)
                    samples.append(boundary)
                    days[day, default: []].append(segment.projected(samples))
                    samples = [boundary.withDistance(0)]
                    if to.timestamp > nextDay {
                        samples.append(to.withDistance(to.distanceFromPrevious - boundary.distanceFromPrevious))
                    }
                } else {
                    days[day, default: []].append(segment.projected(samples))
                    samples = [to]
                }
                day = nextDay
            }
            days[day, default: []].append(segment.projected(samples))
        }
        return days
    }

    private static func midnightSample(from: TrackSample, to: TrackSample, at midnight: Date) -> TrackSample {
        if midnight == to.timestamp { return to }
        let share = midnight.timeIntervalSince(from.timestamp) / to.timestamp.timeIntervalSince(from.timestamp)
        let delta = (to.coordinate.longitude - from.coordinate.longitude + 540).truncatingRemainder(dividingBy: 360) - 180
        let longitude = (from.coordinate.longitude + delta * share + 540).truncatingRemainder(dividingBy: 360) - 180
        let latitude = from.coordinate.latitude + (to.coordinate.latitude - from.coordinate.latitude) * share
        return TrackSample(timestamp: midnight, coordinate: .init(latitude: latitude, longitude: longitude),
                           distanceFromPrevious: to.distanceFromPrevious * share,
                           interpolatedBetween: DateInterval(start: from.interpolatedBetween?.start ?? from.timestamp, end: to.interpolatedBetween?.end ?? to.timestamp))
    }

    private static func measuredDistance<ID: Hashable>(from first: LocationPoint<ID>, to second: LocationPoint<ID>) -> CLLocationDistance {
        guard !second.excludesPreviousDistance else { return 0 }
        let meters = first.coordinate.location.distance(from: second.coordinate.location)
        let noise = (first.accuracy + second.accuracy) * 0.35
        return meters >= noise ? meters : 0
    }

    private static func impossibleTransition<ID>(_ a: LocationPoint<ID>, _ b: LocationPoint<ID>) -> Bool {
        let time = b.timestamp.timeIntervalSince(a.timestamp)
        return time > 0 && a.fix.distance(from: b.fix) / time > LocationSampling.discontinuousSpeedLimit
    }

    static func isolatedFirstPoint<ID>(_ points: [LocationPoint<ID>], excluding: Set<ID> = []) -> LocationPoint<ID>? {
        let pair = Array(points.lazy.filter { !excluding.contains($0.id) && validGeometryFix($0) }.prefix(2))
        guard pair.count == 2, pair[1].startsRecordingRun == true, pair[1].excludesPreviousDistance else { return nil }
        let first = pair[0], restart = pair[1]
        let seconds = restart.timestamp.timeIntervalSince(first.timestamp)
        guard seconds > 0, restart.fix.distance(from: first.fix) / seconds > LocationSampling.maximumPlausibleSpeed(after: seconds) else {
            return nil
        }
        return first
    }

    static func geometryOutliers<ID>(_ points: [LocationPoint<ID>]) -> Set<ID> {
        let fixes = points.filter(validGeometryFix)
        let isolated = isolatedFirstPoint(fixes)
        var excluded = Set(isolated.map { [$0.id] } ?? [])
        var originIndex = isolated == nil ? 0 : 1
        while originIndex + 1 < fixes.count {
            let start = originIndex + 1
            let origin = fixes[originIndex]
            let detached = fixes[start]
            guard impossibleTransition(origin, detached) else { originIndex = start; continue }
            let jumpDistance = origin.fix.distance(from: detached.fix)
            let horizon = max(3_600, min(10_800, jumpDistance / LocationSampling.discontinuousSpeedLimit))
            let supportedOrigin = fixes[..<originIndex].last { !excluded.contains($0.id) }.map { previous in
                origin.continuesObservation(after: previous) &&
                    origin.fix.distance(from: previous.fix) / origin.timestamp.timeIntervalSince(previous.timestamp) <= LocationSampling.speedLimit
            } == true
            let returned = fixes.indices.dropFirst(start + 1).prefix {
                fixes[$0].timestamp.timeIntervalSince(origin.timestamp) <= horizon
            }.first { index in
                let point = fixes[index]
                let seconds = point.timestamp.timeIntervalSince(origin.timestamp)
                let displacement = point.fix.distance(from: origin.fix)
                guard seconds > 0, displacement / seconds <= LocationSampling.speedLimit,
                      displacement < point.fix.distance(from: detached.fix) else { return false }
                let previous = fixes[index - 1]
                if impossibleTransition(previous, point) { return true }
                // A sparse return edge may fit the outage speed limit even though the
                // next fix confirms that the local trajectory resumed before another jump.
                let gap = point.timestamp.timeIntervalSince(previous.timestamp)
                guard gap > LocationSampling.maximumGap, index + 1 < fixes.count,
                      previous.fix.distance(from: detached.fix) < previous.fix.distance(from: origin.fix) else { return false }
                let next = fixes[index + 1]
                let interval = next.timestamp.timeIntervalSince(point.timestamp)
                return interval > 0 && interval <= maximumOpenObservationGap &&
                    next.fix.distance(from: point.fix) / interval <= LocationSampling.speedLimit &&
                    origin.fix.distance(from: next.fix) < detached.fix.distance(from: next.fix)
            }
            if let returned {
                let restoring = fixes[returned]
                let impossibleReturn = impossibleTransition(fixes[returned - 1], restoring)
                let stayedDetached = fixes[start..<returned].allSatisfy {
                    detached.fix.distance(from: $0.fix) <= stayRadius + detached.accuracy + $0.accuracy
                }
                let resumesAtOrigin = restoring.fix.distance(from: origin.fix) <= stayRadius + origin.accuracy + restoring.accuracy
                // Only skip over observations we've excluded. A retained run may
                // itself contain another jump that needs to be examined.
                if impossibleReturn || (stayedDetached && (supportedOrigin || resumesAtOrigin || returned == start + 1)) {
                    excluded.formUnion(fixes[start..<returned].map(\.id))
                    originIndex = returned
                    continue
                }
            }
            originIndex = start
        }
        return excluded
    }

    private static func validGeometryFix<ID>(_ point: LocationPoint<ID>) -> Bool {
        CLLocationCoordinate2DIsValid(point.coordinate) && (0...LocationSampling.accuracyLimit).contains(point.accuracy)
    }

    static func memoryOnly<ID>(_ points: ArraySlice<LocationPoint<ID>>) -> ActivitySegment<ID> {
        let first = points[points.startIndex]
        return .init(id: first.id, mode: .unknown, startedAt: first.timestamp, startCoordinate: first.coordinate,
                     distanceMeters: 0, samples: points.map { .init(timestamp: $0.timestamp, coordinate: $0.coordinate, distanceFromPrevious: 0) },
                     isMemoryOnly: true)
    }

    private static func cleanRuns<ID: Hashable>(_ points: [LocationPoint<ID>], automatic: Bool, excluding: Set<ID> = []) -> [[LocationPoint<ID>]] {
        let isolatedSeed = isolatedFirstPoint(points, excluding: excluding)?.id
        var runs: [[LocationPoint<ID>]] = []
        var run: [LocationPoint<ID>] = []
        var previousObserved: LocationPoint<ID>?
        for (index, point) in points.enumerated() {
            if isolatedSeed == point.id { continue }
            if let previousObserved {
                let changesStationary = (point.mode == .stationary) != (previousObserved.mode == .stationary)
                // Early versions also used the drawing flag for changes to and from stationary.
                let legacyPause = point.startsNewSegment && !changesStationary &&
                    point.timestamp.timeIntervalSince(previousObserved.timestamp) <= LocationSampling.maximumGap
                let boundary = !automatic && (point.startsRecordingRun ?? legacyPause)
                if boundary, !run.isEmpty {
                    runs.append(run)
                    run = []
                }
            }
            previousObserved = point
            if excluding.contains(point.id) {
                // Older routes could infer this boundary from the transition into and
                // out of a coherent bad run. An isolated bad fix never formed a run.
                if !automatic, !run.isEmpty,
                   let next = points.dropFirst(index + 1).first(where: validGeometryFix), excluding.contains(next.id),
                   next.continuesObservation(after: point),
                   next.fix.distance(from: point.fix) / next.timestamp.timeIntervalSince(point.timestamp) <= LocationSampling.speedLimit {
                    runs.append(run)
                    run = []
                }
                continue
            }
            guard validGeometryFix(point) else { continue }
            var accepted = point
            if let previous = run.last ?? runs.last?.last {
                let seconds = point.timestamp.timeIntervalSince(previous.timestamp)
                guard seconds > 0 else { continue }
                let maximumSpeed = LocationSampling.maximumPlausibleSpeed(after: seconds)
                if (!run.isEmpty || seconds > LocationSampling.maximumGap),
                   point.fix.distance(from: previous.fix) / seconds > maximumSpeed {
                    // Retain a coherent historic run and its attachments, even when the
                    // transfer to its first point is uncertain. It begins without an edge.
                    let next = points.dropFirst(index + 1).first { !excluding.contains($0.id) && validGeometryFix($0) }
                    let corroborated = next.map { candidate in
                        let interval = candidate.timestamp.timeIntervalSince(point.timestamp)
                        let distance = candidate.fix.distance(from: point.fix)
                        guard interval > 0, distance / interval <= LocationSampling.maximumPlausibleSpeed(after: interval) else { return false }
                        return candidate.continuesObservation(after: point) ||
                            (interval <= maximumOpenObservationGap && distance <= stayRadius)
                    } == true
                    let savedRestart = point.startsRecordingRun == true && point.excludesPreviousDistance
                    guard corroborated || savedRestart else { continue }
                    if run.count == 1, runs.isEmpty { run.removeAll() }
                    if !automatic, !run.isEmpty {
                        runs.append(run)
                        run = []
                    }
                    accepted = LocationPoint(id: point.id, timestamp: point.timestamp, coordinate: point.coordinate,
                                             accuracy: point.accuracy, mode: point.mode, startsNewSegment: true,
                                             startsRecordingRun: true, resumedAfterStationaryPause: point.resumedAfterStationaryPause,
                                             excludesPreviousDistance: point.excludesPreviousDistance)
                }
            }
            run.append(accepted)
        }
        if !run.isEmpty { runs.append(run) }
        return runs
    }

    private static func timelineSlices<ID: Hashable>(
        _ run: [LocationPoint<ID>], automatic: Bool, namedVisitStarts: Set<ID>,
        usesStopgapRules: Bool, didCoalesceStays: () -> Void, protects: (Slice<ID>, Bool) -> Bool
    ) -> [Slice<ID>] {
        var candidates: [(Range<Int>, CLLocationCoordinate2D)] = []
        var next = run.startIndex
        while next < run.endIndex {
            let start = next
            next += 1
            guard canBeAtPlace(run[start]) else { continue }
            // Only uninterrupted observations establish dwell time. A saved visit edit owns its first sample.
            while next < run.endIndex, canBeAtPlace(run[next]), !namedVisitStarts.contains(run[next].id),
                  run[next].continuesObservation(after: run[next - 1]) {
                next += 1
            }
            let window = run[start..<next]
            guard run[next - 1].timestamp.timeIntervalSince(run[start].timestamp) >= minimumVisitDuration else { continue }
            candidates += observedStays(in: window, preserveNamedStart: namedVisitStarts.contains(run[start].id))
        }

        var slices: [Slice<ID>] = []
        var movementStart = run.startIndex
        for (i, candidate) in candidates.enumerated() {
            let (range, center) = candidate
            if automatic, range != run.indices, !namedVisitStarts.contains(run[range.lowerBound].id) {
                // Inspect only the travel immediately adjacent to this stop. Evidence
                // from another possible visit must not be borrowed across its dwell.
                let before = i == 0 ? run.startIndex : candidates[i - 1].0.upperBound
                let after = i + 1 == candidates.count ? run.endIndex : candidates[i + 1].0.lowerBound
                let duration = run[range.upperBound - 1].timestamp.timeIntervalSince(run[range.lowerBound].timestamp)
                let arriving = ArrivalMotion.adjacent(in: run[before..<range.lowerBound].reversed(), from: run[range.lowerBound], acrossResumption: true)
                let leaving = ArrivalMotion.adjacent(in: run[range.upperBound..<after], from: run[range.upperBound - 1], acrossResumption: true)
                let longStay = usesStopgapRules && duration >= minimumPausedVisitDuration
                let reversed = usesStopgapRules &&
                    ArrivalMotion.reversesTravel(arriving: run[before..<range.lowerBound], arrivalEdge: run[range.lowerBound],
                                                 leaving: run[range.upperBound..<after], departureEdge: run[range.upperBound - 1],
                                                 at: run[range.lowerBound].fix)
                guard longStay || reversed ||
                        ArrivalMotion.supportsVisit(arriving: arriving, leaving: leaving, at: run[range.lowerBound].fix)
                else { continue }
            }
            if movementStart < range.lowerBound { slices.append(.move(run[movementStart..<range.lowerBound])) }
            slices.append(.stay(run[range], center: center))
            movementStart = range.upperBound
        }
        if movementStart < run.endIndex { slices.append(.move(run[movementStart...])) }
        guard usesStopgapRules else { return slices }
        return coalesceSamePlaceStays(slices, in: run, namedVisitStarts: namedVisitStarts,
                                      didCoalesce: didCoalesceStays, protects: protects)
    }

    /// Merge adjacent observed stays at the same place when only brief signal drops (< 8 min)
    /// or short indoor movement (< 8 min and <= 120 m within `stayRadius`) separates them.
    private static func coalesceSamePlaceStays<ID: Hashable>(
        _ slices: [Slice<ID>], in run: [LocationPoint<ID>], namedVisitStarts: Set<ID>,
        didCoalesce: () -> Void, protects: (Slice<ID>, Bool) -> Bool
    ) -> [Slice<ID>] {
        let maximumBridgeDistance: CLLocationDistance = stayRadius * 2
        var result: [Slice<ID>] = []
        var mergedAny = false
        var index = 0
        while index < slices.count {
            guard case let .stay(firstPoints, firstCenter) = slices[index] else {
                result.append(slices[index])
                index += 1
                continue
            }
            var end = firstPoints.endIndex
            let centerFix = firstCenter.location
            var next = index + 1
            while next < slices.count {
                let candidateIndex: Int
                let bridge: ArraySlice<LocationPoint<ID>>?
                switch slices[next] {
                case .stay:
                    candidateIndex = next
                    bridge = nil
                case let .move(mid) where next + 1 < slices.count:
                    if case .stay = slices[next + 1] {
                        candidateIndex = next + 1
                        bridge = mid
                    } else {
                        candidateIndex = -1
                        bridge = nil
                    }
                default:
                    candidateIndex = -1
                    bridge = nil
                }
                guard candidateIndex >= 0, case let .stay(secondPoints, secondCenter) = slices[candidateIndex],
                      let secondFirst = secondPoints.first, !namedVisitStarts.contains(secondFirst.id),
                      !protects(slices[candidateIndex], false),
                      centerFix.distance(from: secondCenter.location) <= stayRadius
                else { break }
                if let bridge {
                    // Never absorb an annotated walking entry or sustained indoor laps.
                    guard !protects(slices[next], false),
                          bridge.allSatisfy({
                              $0.mode != .automotive && $0.mode != .cycling && $0.fix.distance(from: centerFix) <= stayRadius
                          })
                    else { break }
                    let bridgeSpan = run[(end - 1)...secondPoints.startIndex]
                    let bridgeDistance = zip(bridgeSpan, bridgeSpan.dropFirst()).reduce(0.0) { total, pair in
                        guard pair.1.continuesObservation(after: pair.0) else { return total }
                        return total + measuredDistance(from: pair.0, to: pair.1)
                    }
                    guard bridgeDistance <= maximumBridgeDistance else { break }
                }
                let span = run[(end - 1)...secondPoints.startIndex]
                let spanDuration = secondFirst.timestamp.timeIntervalSince(run[end - 1].timestamp)
                let continuousEnough = spanDuration < minimumVisitDuration &&
                    zip(span, span.dropFirst()).allSatisfy { earlier, later in
                        later.startsRecordingRun != true && later.timestamp.timeIntervalSince(earlier.timestamp) < minimumVisitDuration
                    }
                guard continuousEnough else { break }
                end = secondPoints.endIndex
                next = candidateIndex + 1
                mergedAny = true
            }
            result.append(.stay(run[firstPoints.startIndex..<end], center: firstCenter))
            index = next
        }
        if mergedAny { didCoalesce() }
        return result
    }

    private static func canBeAtPlace<ID>(_ point: LocationPoint<ID>) -> Bool {
        point.mode == .stationary || point.mode == .unknown
    }

    private static func observedStays<ID>(
        in points: ArraySlice<LocationPoint<ID>>, preserveNamedStart: Bool, radius: CLLocationDistance = stayRadius
    ) -> [(Range<Int>, CLLocationCoordinate2D)] {
        let first = points[points.startIndex]
        let last = points[points.endIndex - 1]
        let meridian = first.coordinate.longitude
        // HHTCore uses a local arithmetic centroid. Centre the longitude axis so a stay can span ±180°.
        func wrapped(_ longitude: Double) -> Double {
            if (-180...180).contains(longitude) { return longitude }
            return (longitude + 540).truncatingRemainder(dividingBy: 360) - 180
        }
        let fixes = points.map { point in
            RawPoint(timestamp: point.timestamp,
                     coordinate: Coordinate(point.coordinate.latitude, wrapped(point.coordinate.longitude - meridian)),
                     horizontalAccuracy: point.accuracy, timeZone: nil)
        }
        var config = InferenceConfig.default
        config.stayRadius = radius
        config.minStayDuration = minimumVisitDuration
        config.maxHorizontalAccuracy = LocationSampling.accuracyLimit
        let detector = StayDetector(config: config)
        var stays = detector.detect(fixes, now: last.timestamp)
        var cursor = points.startIndex
        var result: [(Range<Int>, CLLocationCoordinate2D)] = []
        if preserveNamedStart, stays.first?.start != first.timestamp,
           let end = legacyNamedEnd(in: points) {
            // Older edits belong to a specific first fix. Preserve that observed visit even when
            // the newer moving centroid would trim the owner or divide its cluster.
            let count = end - cursor
            let members = fixes.prefix(count).filter { Geo.distance($0.coordinate, fixes[0].coordinate) <= stayRadius }
            let center = Geo.centroid(members.map(\.coordinate), weights: members.map { 1 / max($0.horizontalAccuracy ?? 5, 5) })
                ?? fixes[0].coordinate
            result.append((cursor..<end, CLLocationCoordinate2D(latitude: center.latitude,
                                                                longitude: wrapped(center.longitude + meridian))))
            cursor = end
            stays = detector.detect(Array(fixes.dropFirst(count)), now: last.timestamp)
        }
        for stay in stays {
            while cursor < points.endIndex, points[cursor].timestamp < stay.start { cursor += 1 }
            let start = cursor
            let end = stay.end ?? last.timestamp
            while cursor < points.endIndex, points[cursor].timestamp <= end { cursor += 1 }
            guard start < cursor,
                  points[cursor - 1].timestamp.timeIntervalSince(points[start].timestamp) >= minimumVisitDuration else { continue }
            let center = CLLocationCoordinate2D(latitude: stay.centroid.latitude,
                                                longitude: wrapped(stay.centroid.longitude + meridian))
            result.append((start..<cursor, center))
        }
        return result
    }

    /// Compatibility for a user-named visit written by the original fixed-anchor detector.
    private static func legacyNamedEnd<ID>(in points: ArraySlice<LocationPoint<ID>>) -> Int? {
        let start = points.startIndex
        let anchor = points[start].coordinate.location
        var end = start + 1
        while end < points.endIndex {
            let distance = points[end].coordinate.location.distance(from: anchor)
            if distance > stayRadius {
                let next = end + 1
                guard distance <= stayRadius + points[end].accuracy, next < points.endIndex,
                      points[next].coordinate.location.distance(from: anchor) <= stayRadius else { break }
            }
            end += 1
        }
        return points[end - 1].timestamp.timeIntervalSince(points[start].timestamp) >= minimumVisitDuration ? end : nil
    }
}

extension SegmentBuilder {
    struct StayEvidence<ID: Hashable> {
        let id: ID
        var start: Date
        var end: Date
        var coordinate: CLLocationCoordinate2D
        var accuracy: Double = 0
        var pointIDs: Set<ID> = []
        var inferred = true
        var systemIDs: Set<ID> = []
        var openArrival: ID?
    }

    struct ResumeEvent<ID: Hashable> {
        let point: ID
        let stationary: Bool
    }

    enum Episode<ID: Hashable> {
        case stay(StayEvidence<ID>, [LocationPoint<ID>])
        case move([LocationPoint<ID>])
    }

    /// Storage containers carry ownership only. All evidence uses one ordered time axis.
    static func automaticPoints<ID>(_ raw: [LocationPoint<ID>]) -> [LocationPoint<ID>] {
        cleanRuns(raw.sorted { $0.timestamp < $1.timestamp }, automatic: true).first ?? []
    }

    static func contradictsVisit<ID>(at time: Date, site: CLLocationCoordinate2D, accuracy: Double,
                                     points: [LocationPoint<ID>]) -> Bool {
        guard CLLocationCoordinate2DIsValid(site), (0...200).contains(accuracy) else { return false }
        let tolerance = LocationSampling.maximumGap
        let coordinate = site.location
        let nearby = points.drop(while: { $0.timestamp < time.addingTimeInterval(-tolerance) })
            .prefix(while: { $0.timestamp <= time.addingTimeInterval(tolerance) })
        func cannotReachSite(_ fix: LocationPoint<ID>) -> Bool {
            let transferTime = abs(fix.timestamp.timeIntervalSince(time)) + 5
            let reach = LocationSampling.discontinuousSpeedLimit * transferTime + accuracy + fix.accuracy
            return fix.fix.distance(from: coordinate) > reach
        }
        return zip(nearby, nearby.dropFirst()).contains { a, b in
            b.continuesObservation(after: a) && cannotReachSite(a) && cannotReachSite(b)
        }
    }

    /// Precise arrivals can span sparse observations at the same site. A single
    /// silence longer than a day or a demonstrated departure ends that chain.
    static func ongoingStays<ID>(_ points: [LocationPoint<ID>], arrival: Date, until next: Date?, includesEnd: Bool = false,
                                 site: CLLocationCoordinate2D, accuracy: Double,
                                 protectedIntervals: [DateInterval] = []) -> [(id: ID, start: Date, end: Date, coordinate: CLLocationCoordinate2D)] {
        guard (0...200).contains(accuracy) else { return [] }
        let center = site.location
        let precise = accuracy <= stayRadius
        var missedSite = false
        var spans: [(id: ID, start: Date, end: Date, coordinate: CLLocationCoordinate2D)] = []
        var first: LocationPoint<ID>?
        var last: LocationPoint<ID>?
        var stationaryEvidence = false
        var stationaryFixes = 0
        var quietDuration: TimeInterval = 0
        var quietStart: LocationPoint<ID>?
        var quietEnd: LocationPoint<ID>?
        var restStart: LocationPoint<ID>?
        var restEnd: LocationPoint<ID>?
        var restObserved: TimeInterval = 0
        var restFixes = 0
        var supportedRest: [(first: LocationPoint<ID>, last: LocationPoint<ID>)] = []
        var movingEdges = 0
        var best: LocationPoint<ID>?
        func finishQuiet() {
            if accuracy > stayRadius, let quietStart, let quietEnd,
               quietEnd.timestamp.timeIntervalSince(quietStart.timestamp) >= minimumVisitDuration {
                supportedRest.append((quietStart, quietEnd))
            }
            quietStart = nil
            quietEnd = nil
        }
        func finishRest() {
            if let restStart, let restEnd, restFixes >= 3, restObserved >= 120,
               restEnd.timestamp.timeIntervalSince(restStart.timestamp) >= minimumVisitDuration {
                supportedRest.append((restStart, restEnd))
            }
            restStart = nil
            restEnd = nil
            restObserved = 0
            restFixes = 0
        }
        func finish() {
            finishQuiet()
            finishRest()
            if let start = first, let end = last, end.timestamp.timeIntervalSince(start.timestamp) >= minimumVisitDuration {
                let matchingEndpoints = stationaryFixes > 0 && movingEdges == 0 &&
                    end.fix.distance(from: start.fix) <= max(4, 0.5 * (start.accuracy + end.accuracy))
                let atSite = accuracy <= stayRadius ? stationaryEvidence : quietDuration >= 60 || matchingEndpoints || !supportedRest.isEmpty
                if atSite {
                    if accuracy > stayRadius, movingEdges > 0 || !supportedRest.isEmpty {
                        let ordered = supportedRest.sorted { $0.first.timestamp < $1.first.timestamp }
                        let windows = ordered.reduce(into: [(first: LocationPoint<ID>, last: LocationPoint<ID>)]()) { windows, next in
                            if let prior = windows.last, next.first.timestamp <= prior.last.timestamp {
                                if next.last.timestamp > prior.last.timestamp { windows[windows.count - 1].last = next.last }
                            } else { windows.append(next) }
                        }
                        spans += windows.map { ($0.first.id, $0.first.timestamp, $0.last.timestamp, $0.first.coordinate) }
                    } else {
                        let coordinate = accuracy > stayRadius ? best?.coordinate ?? start.coordinate : site
                        spans.append((start.id, start.timestamp, end.timestamp, coordinate))
                    }
                }
            }
            first = nil
            last = nil
            best = nil
            stationaryEvidence = false
            stationaryFixes = 0
            quietDuration = 0
            supportedRest.removeAll(keepingCapacity: true)
            movingEdges = 0
        }
        for point in points where point.timestamp >= arrival {
            if let next, point.timestamp > next || (point.timestamp == next && !includesEnd) { break }
            let delay = point.timestamp.timeIntervalSince(arrival)
            let silence = point.timestamp.timeIntervalSince(last?.timestamp ?? arrival)
            if silence > ArrivalMotion.maximumResumption || (!precise && delay > ArrivalMotion.maximumResumption) { break }
            if first == nil && spans.isEmpty && delay > minimumVisitDuration && (!precise || missedSite) { break }
            if let last, silence > maximumOpenObservationGap {
                // Preserve the boundaries of previously separate cards before
                // the GPS gap inference can absorb an edited or ignored stay.
                let separatesEdits = protectedIntervals.contains {
                    (last.timestamp <= $0.end && $0.end < point.timestamp) ||
                        (last.timestamp < $0.start && $0.start <= point.timestamp)
                }
                if separatesEdits || !precise || !supportsSameSiteGap(last, point, center: center) { finish() }
            }
            let near = point.fix.distance(from: center) <= max(stayRadius, accuracy) + point.accuracy
            let clustered = accuracy <= stayRadius || first.map {
                point.fix.distance(from: $0.fix) <= stayRadius + $0.accuracy + point.accuracy
            } != false
            let highSpeedTravel = last.map {
                point.continuesObservation(after: $0) &&
                    [.automotive, .cycling].contains(point.mode) &&
                    measuredDistance(from: $0, to: point) > max(20, $0.accuracy + point.accuracy)
            } ?? false
            if !near || !clustered || highSpeedTravel {
                finish()
                if !spans.isEmpty || delay > minimumVisitDuration { break }
                missedSite = true
                if !near || highSpeedTravel { continue }
            }
            if first == nil { first = point }
            if point.mode != .automotive && point.mode != .cycling { stationaryEvidence = true }
            if point.mode == .stationary {
                stationaryFixes += 1
                if point.accuracy < (best?.accuracy ?? .infinity) { best = point }
            }
            if accuracy > stayRadius {
                if let origin = restStart, point.fix.distance(from: origin.fix) > max(4, 0.5 * (origin.accuracy + point.accuracy)) {
                    finishRest()
                }
                if point.mode == .stationary {
                    if restFixes == 0 { restStart = point }
                    if let restEnd, restEnd.id == last?.id, point.continuesObservation(after: restEnd), !point.excludesPreviousDistance {
                        restObserved += point.timestamp.timeIntervalSince(restEnd.timestamp)
                    }
                    restEnd = point
                    restFixes += 1
                }
            }
            if let last, point.continuesObservation(after: last), !point.excludesPreviousDistance {
                let reference = quietStart ?? last
                if point.fix.distance(from: reference.fix) <= max(4, point.accuracy + reference.accuracy) {
                    quietStart = reference
                    quietEnd = point
                    quietDuration = max(quietDuration, point.timestamp.timeIntervalSince(reference.timestamp))
                } else {
                    movingEdges += 1
                    finishQuiet()
                    quietStart = point
                }
            } else {
                finishQuiet()
                quietStart = point
            }
            last = point
        }
        finish()
        return spans
    }

    static func supportsSameSiteGap<ID>(_ a: LocationPoint<ID>, _ b: LocationPoint<ID>, center: CLLocation) -> Bool {
        b.timestamp.timeIntervalSince(a.timestamp) <= ArrivalMotion.maximumResumption &&
            a.fix.distance(from: center) <= stayRadius && b.fix.distance(from: center) <= stayRadius &&
            a.fix.distance(from: b.fix) <= stayRadius &&
            ![a.mode, b.mode].contains { $0 == .automotive || $0 == .cycling }
    }

    static func reconciledVisit<ID>(_ visit: StayEvidence<ID>, points: [LocationPoint<ID>]) -> StayEvidence<ID> {
        let window = LocationSampling.maximumGap * 2
        let center = visit.coordinate.location
        let nearRadius = max(stayRadius * 2, visit.accuracy)
        func boundary(at time: Date, arrival: Bool) -> Date? {
            let nearby = points.filter { abs($0.timestamp.timeIntervalSince(time)) <= window }
            let outward = arrival ? Array(nearby.reversed()) : nearby
            func continuous(_ a: LocationPoint<ID>, _ b: LocationPoint<ID>) -> Bool {
                let (before, after) = arrival ? (b, a) : (a, b)
                return after.continuesObservation(after: before) && !after.excludesPreviousDistance
            }
            var crossings: [(time: Date, close: Bool)] = []
            for (index, near) in outward.dropLast(2).enumerated() {
                let timeInVisit = arrival ? near.timestamp > time && near.timestamp < visit.end
                                          : near.timestamp < time && near.timestamp > visit.start
                guard timeInVisit else { continue }
                let first = outward[index + 1]
                let originDistance = near.fix.distance(from: center)
                let initialSpeed = near.fix.distance(from: first.fix) / abs(first.timestamp.timeIntervalSince(near.timestamp))
                guard originDistance <= nearRadius + near.accuracy, initialSpeed >= 0.7 else { continue }
                var previous = near
                var previousDistance = originDistance
                for (offset, point) in outward[(index + 1)...].enumerated() {
                    let distance = point.fix.distance(from: center)
                    let toleratedBacktrack = max(5, point.accuracy + previous.accuracy)
                    guard continuous(previous, point), distance >= previousDistance - toleratedBacktrack,
                          abs(point.timestamp.timeIntervalSince(near.timestamp)) <= LocationSampling.maximumGap else { break }
                    if offset > 0, distance > nearRadius + point.accuracy,
                       distance - originDistance > max(24, near.accuracy + point.accuracy) {
                        let close = originDistance <= stayRadius + max(visit.accuracy, near.accuracy)
                        let tail = outward.dropFirst(index + offset + 1)
                        let afterCrossing = zip(tail, tail.dropFirst()).prefix { continuous($0, $1) }.map(\.1)
                        let returned = afterCrossing.contains { sample in
                            // The crossing has already established that the route left the site.
                            // Check for a return to the site itself without counting its outer edge.
                            let inner = stayRadius + max(visit.accuracy, sample.accuracy)
                            let radius = min(inner, nearRadius + sample.accuracy)
                            return sample.fix.distance(from: center) <= radius
                        }
                        if !returned { crossings.append((near.timestamp, close)) }
                        break
                    }
                    previous = point
                    previousDistance = distance
                }
            }
            return crossings.min {
                if $0.close != $1.close { return $0.close }
                return arrival ? $0.time > $1.time : $0.time < $1.time
            }?.time
        }
        let start = boundary(at: visit.start, arrival: true) ?? visit.start
        let end = boundary(at: visit.end, arrival: false) ?? visit.end
        guard end > start else { return visit }
        var adjusted = visit
        adjusted.start = start
        adjusted.end = end
        return adjusted
    }

    // Use the reported window, before the boundary adjustment removes the approach and exit.
    private static func walksThrough<ID>(_ visit: StayEvidence<ID>, points: [LocationPoint<ID>]) -> Bool {
        let samples = points.filter { visit.start <= $0.timestamp && $0.timestamp <= visit.end }
        guard samples.count >= 8, let first = samples.first, let last = samples.last,
              first.timestamp.timeIntervalSince(visit.start) <= LocationSampling.maximumGap,
              visit.end.timeIntervalSince(last.timestamp) <= LocationSampling.maximumGap,
              first.fix.distance(from: last.fix) > 2 * stayRadius,
              samples.filter({ $0.mode == .walking }).count * 2 > samples.count,
              !samples.contains(where: { $0.mode == .automotive }) else { return false }

        let accuracy = LocationSampling(mode: .walking).maximumAccuracy
        var walked = 0.0
        for (a, b) in zip(samples, samples.dropFirst()) {
            guard b.continuesObservation(after: a), !b.excludesPreviousDistance else { return false }
            guard a.mode == .walking, b.mode == .walking, a.accuracy <= accuracy, b.accuracy <= accuracy else { continue }
            let meters = measuredDistance(from: a, to: b)
            if meters <= 3 * b.timestamp.timeIntervalSince(a.timestamp) { walked += meters }
        }
        guard walked > 2 * stayRadius, first.accuracy <= accuracy, last.accuracy <= accuracy else { return false }

        // A real break anywhere along the path still wins, even with walking motion labels.
        for (index, anchor) in samples.enumerated() {
            guard last.timestamp.timeIntervalSince(anchor.timestamp) >= minimumVisitDuration else { break }
            let site = anchor.fix
            for point in samples[(index + 1)...] {
                if point.fix.distance(from: site) > stayRadius { break }
                if point.timestamp.timeIntervalSince(anchor.timestamp) >= minimumVisitDuration { return false }
            }
        }
        return true
    }

    static func segment<ID>(cleaned points: [LocationPoint<ID>], visits: [StayEvidence<ID>],
                            events: [ResumeEvent<ID>], keepsShortStay: (StayEvidence<ID>) -> Bool,
                            recordedVisits: [ID: StayEvidence<ID>] = [:],
                            unsupportedVisitGaps: [DateInterval] = [],
                            confirmedTimeSources: (StayEvidence<ID>) -> Set<ID>? = { _ in nil },
                            savedOverlap: (ID, DateInterval) -> TimeInterval = { _, _ in 0 },
                            protectedIntervals: [DateInterval] = [],
                            trustedSite: (CLLocationCoordinate2D) -> StoredCoordinate? = { _ in nil },
                            ignore: (StayEvidence<ID>, [LocationPoint<ID>]) -> Bool) -> [Episode<ID>] {
        let resumed = Dictionary(events.map { ($0.point, $0.stationary) }, uniquingKeysWith: { _, latest in latest })
        var candidates: [StayEvidence<ID>] = []
        let clusters = timelineSlices(points, automatic: true, namedVisitStarts: [], usesStopgapRules: true,
                                      didCoalesceStays: {}, protects: { _, _ in false })
        for cluster in clusters {
            let slices: [Slice<ID>]
            if case .move(let remaining) = cluster {
                slices = indoorStays(in: remaining, usesStopgapRules: true).flatMap { slice in
                    if case .move(let part) = slice {
                        return intermediateStops(in: part, usesStopgapRules: true, keeps: { _ in false })
                    }
                    return [slice]
                }
            } else { slices = [cluster] }
            for slice in slices {
                guard let site = slice.visitCoordinate, let a = slice.points.first, let b = slice.points.last else { continue }
                let inferred: Bool
                if case .pausedStay = slice { inferred = true } else { inferred = false }
                candidates.append(.init(id: a.id, start: a.timestamp, end: b.timestamp, coordinate: site, pointIDs: [a.id, b.id], inferred: inferred))
            }
        }

        for i in points.indices.dropFirst() {
            let left = points[i - 1], right = points[i]
            let seconds = right.timestamp.timeIntervalSince(left.timestamp)
            guard seconds >= minimumVisitDuration && seconds <= ArrivalMotion.maximumResumption else { continue }
            let driving = seconds >= 3600 && (
                ArrivalMotion.adjacent(in: points[..<i].reversed(), from: left).mode == .automotive ||
                ArrivalMotion.adjacent(in: points[i...], from: right).mode == .automotive)
            let radius: Double = driving ? 220
                : seconds >= 10800 ? 160 : ArrivalMotion.resumptionRadius
            guard left.fix.distance(from: right.fix) <= radius else { continue }
            let arriving = ArrivalMotion.adjacent(in: points[..<i].reversed(), from: left)
            let leaving = ArrivalMotion.adjacent(in: points[i...], from: right)
            let returned = ArrivalMotion.reversesTravel(arriving: points[..<(i - 1)], arrivalEdge: left,
                                                       leaving: points[(i + 1)...], departureEdge: right, at: left.fix)
            let pedestrianEdge = (left.mode == .stationary || left.mode == .walking || right.mode == .walking) &&
                !(arriving.includesDriving && leaving.includesDriving)
            let supported = ArrivalMotion.supportsVisit(arriving: arriving, leaving: leaving, at: left.fix)
            let bilateral = arriving.supportsVisit && leaving.supportsVisit && supported
            let observedStop = returned || bilateral || (resumed[right.id] != false && (pedestrianEdge || supported))
            guard observedStop || seconds >= minimumPausedVisitDuration else { continue }
            candidates.append(.init(id: left.id, start: left.timestamp, end: right.timestamp, coordinate: left.coordinate, pointIDs: [left.id, right.id]))
        }
        // Independent same-site windows must not be joined by a generic GPS-gap inference.
        let openWindows = Dictionary(grouping: visits.filter { $0.openArrival != nil }, by: \.openArrival)
        let unsupported = unsupportedVisitGaps + openWindows.values.flatMap { windows in
            let sorted = windows.sorted { $0.start < $1.start }
            return zip(sorted, sorted.dropFirst()).compactMap { before, after -> DateInterval? in
                guard before.end < after.start else { return nil }
                return DateInterval(start: before.end, end: after.start)
            }
        }
        let gps = candidates.compactMap { stop -> StayEvidence<ID>? in
            guard stop.inferred, unsupported.contains(where: { stop.start < $0.end && $0.start < stop.end }) else { return stop }
            guard let sources = confirmedTimeSources(stop) else { return nil }
            var confirmed = stop
            confirmed.systemIDs.formUnion(sources)
            return confirmed
        }
        // Resolve uncertain system coordinates only when sustained GPS evidence identifies one site.
        let systems = visits.compactMap { visit -> StayEvidence<ID>? in
            guard !visit.inferred else { return nil }
            var system = visit
            system.systemIDs.insert(visit.id)
            let matches = gps.filter { stop in
                let overlap = min(stop.end, visit.end).timeIntervalSince(max(stop.start, visit.start))
                let shorter = min(stop.end.timeIntervalSince(stop.start), visit.end.timeIntervalSince(visit.start))
                guard overlap > 0, overlap >= shorter / 2,
                      stop.coordinate.location.distance(from: visit.coordinate.location) <= max(stayRadius, visit.accuracy) else { return false }
                let observed = points.filter {
                    max(stop.start, visit.start) <= $0.timestamp && $0.timestamp <= min(stop.end, visit.end) &&
                        $0.fix.distance(from: stop.coordinate.location) <= stayRadius
                }
                guard let first = observed.first, let last = observed.last else { return false }
                return last.timestamp.timeIntervalSince(first.timestamp) >= min(60, overlap / 2)
            }
            var original = recordedVisits[visit.id] ?? visit
            original.systemIDs = system.systemIDs
            if matches.isEmpty, original.end.timeIntervalSince(original.start) >= minimumVisitDuration,
               walksThrough(original, points: points), !keepsShortStay(original) { return nil }
            if original.end.timeIntervalSince(original.start) < minimumVisitDuration, !keepsShortStay(original) { return nil }
            if let best = matches.max(by: { $0.end.timeIntervalSince($0.start) < $1.end.timeIntervalSince($1.start) }),
               matches.allSatisfy({ $0.coordinate.location.distance(from: best.coordinate.location) <= stayRadius }) {
                system.coordinate = best.coordinate
                system.pointIDs.formUnion(matches.flatMap(\.pointIDs))
            }
            return system
        }
        func keepsFragment(_ fragment: StayEvidence<ID>) -> Bool {
            !fragment.systemIDs.isEmpty || fragment.end.timeIntervalSince(fragment.start) >= minimumVisitDuration || keepsShortStay(fragment)
        }
        // Explicit system intervals take precedence only inside their observed window.
        candidates = gps.flatMap { stop -> [StayEvidence<ID>] in
            var pieces = [stop]
            for system in systems where system.coordinate.location.distance(from: stop.coordinate.location) > stayRadius &&
                system.start < stop.end && stop.start < system.end {
                pieces = pieces.flatMap { part -> [StayEvidence<ID>] in
                    guard system.start < part.end && part.start < system.end else { return [part] }
                    var result: [StayEvidence<ID>] = []
                    if part.start < system.start {
                        var before = part
                        before.end = system.start
                        result.append(before)
                    }
                    if system.end < part.end,
                       let sample = points.first(where: { $0.timestamp >= system.end && $0.timestamp <= part.end }) {
                        result.append(.init(id: sample.id, start: system.end, end: part.end, coordinate: part.coordinate,
                                            pointIDs: part.pointIDs, inferred: part.inferred))
                    }
                    return result
                }
            }
            return pieces.filter { ($0.start == stop.start && $0.end == stop.end) || keepsFragment($0) }
        } + systems
        candidates.sort { $0.start == $1.start ? $0.end > $1.end : $0.start < $1.start }
        var stays: [StayEvidence<ID>] = []
        var probe = 0
        for candidate in candidates where candidate.end > candidate.start {
            if let last = stays.last {
                while probe < points.count && points[probe].timestamp <= last.end { probe += 1 }
                let samePlace = last.coordinate.location.distance(from: candidate.coordinate.location) <= stayRadius
                var nearby = samePlace
                var index = probe
                while nearby, index < points.count, points[index].timestamp < candidate.start {
                    let point = points[index]
                    nearby = point.mode != .automotive &&
                        last.coordinate.location.distance(from: point.fix) <= stayRadius
                    index += 1
                }
                let interval = candidate.start.timeIntervalSince(last.end)
                let interruptedAtSite = last.inferred && candidate.inferred && interval < minimumPausedVisitDuration
                let crossesUnsupportedGap = interval > 0 && unsupported.contains { last.end < $0.end && $0.start < candidate.start }
                if nearby, !crossesUnsupportedGap, interval < minimumVisitDuration || interruptedAtSite {
                    stays[stays.count - 1] = .init(id: last.id, start: last.start, end: max(last.end, candidate.end),
                                                  coordinate: last.coordinate, pointIDs: last.pointIDs.union(candidate.pointIDs),
                                                  inferred: last.inferred && candidate.inferred,
                                                  systemIDs: last.systemIDs.union(candidate.systemIDs))
                    continue
                }
                if candidate.start < last.end {
                    guard candidate.end > last.end else { continue }
                    var tail = candidate
                    tail.start = last.end
                    if keepsFragment(tail) { stays.append(tail) }
                    continue
                }
            }
            stays.append(candidate)
        }
        // An unclosed arrival can explain nearby activity outside an established stop.
        // Give observed stops their original intervals; the remaining pieces stay provisional.
        for visit in visits where visit.inferred {
            let overlapping = stays.indices.filter { stays[$0].start < visit.end && visit.start < stays[$0].end }
            var eligible = overlapping.filter {
                stays[$0].coordinate.location.distance(from: visit.coordinate.location) <= stayRadius + visit.accuracy
            }
            var cursor = visit.start
            var includeStart = true
            func addRemainder(from start: Date, to end: Date, includeEnd: Bool) {
                guard end.timeIntervalSince(start) >= minimumVisitDuration else { return }
                let samples = points.filter { point in
                    (point.timestamp > start || includeStart && point.timestamp == start) &&
                        (point.timestamp < end || includeEnd && point.timestamp == end) &&
                        point.fix.distance(from: visit.coordinate.location) <= stayRadius + point.accuracy
                }
                guard let first = samples.first, let last = samples.last,
                      last.timestamp.timeIntervalSince(first.timestamp) >= minimumVisitDuration else { return }
                // A boundary observation can support both intervals. Use a fix owned by
                // this remainder for its identity so it cannot reuse an adjacent stop's ID.
                guard let owned = samples.first(where: { (start == visit.start || $0.timestamp > start) &&
                    (end == visit.end || $0.timestamp < end) }) else { return }
                let id = overlapping.isEmpty ? visit.id : owned.id
                eligible.append(stays.count)
                stays.append(.init(id: id, start: first.timestamp, end: last.timestamp,
                                   coordinate: visit.coordinate, pointIDs: [first.id, last.id]))
            }
            for index in overlapping {
                let next = stays[index]
                let sameSite = next.coordinate.location.distance(from: visit.coordinate.location) <= stayRadius + visit.accuracy
                addRemainder(from: cursor, to: next.start, includeEnd: sameSite)
                cursor = max(cursor, next.end)
                includeStart = sameSite
            }
            addRemainder(from: cursor, to: visit.end, includeEnd: true)
            // Keep the arrival on the previously edited interval. With no edit, the first
            // observed site remains the owner even when a later site gathers more samples.
            let primary = eligible.sorted { a, b in
                let left = stays[a], right = stays[b]
                let leftScore = savedOverlap(visit.id, DateInterval(start: left.start, end: left.end))
                let rightScore = savedOverlap(visit.id, DateInterval(start: right.start, end: right.end))
                if leftScore != rightScore { return leftScore > rightScore }
                if left.inferred != right.inferred { return !left.inferred }
                return left.start < right.start
            }.first
            if let primary { stays[primary].systemIDs.insert(visit.id) }
            stays.sort { $0.start < $1.start }
        }
        // A long period of indoor movement can separate two fragments even
        // when no fix ever left the site. Do not absorb separate edited cards.
        var joined: [StayEvidence<ID>] = []
        var cursor = 0
        for stay in stays {
            guard let prior = joined.last else { joined.append(stay); continue }
            while cursor < points.count && points[cursor].timestamp <= prior.end { cursor += 1 }
            let middle = points[cursor...].prefix { $0.timestamp < stay.start }
            let center = trustedSite(prior.coordinate)
            let sameSavedSite = center != nil && center == trustedSite(stay.coordinate)
            let origin = center?.coordinate.location ?? prior.coordinate.location
            let gap = stay.start.timeIntervalSince(prior.end)
            let sharedWindow = visits.contains { window in
                window.openArrival != nil && window.accuracy <= stayRadius &&
                    window.start <= prior.end && stay.start <= window.end &&
                    window.coordinate.location.distance(from: origin) <= stayRadius
            }
            let nearby = stay.coordinate.location.distance(from: origin) <= stayRadius
            let localMovement = !middle.isEmpty && gap <= minimumPausedVisitDuration &&
                middle.first!.timestamp.timeIntervalSince(prior.end) <= LocationSampling.maximumGap &&
                stay.start.timeIntervalSince(middle.last!.timestamp) <= LocationSampling.maximumGap &&
                zip(middle, middle.dropFirst()).allSatisfy { $1.continuesObservation(after: $0) }
            if nearby, gap >= 0, gap <= ArrivalMotion.maximumResumption,
               sharedWindow || localMovement || (sameSavedSite && !middle.isEmpty),
               sameSavedSite || prior.inferred == stay.inferred,
               !unsupported.contains(where: { prior.end < $0.end && $0.start < stay.start }),
               !protectedIntervals.contains(where: { prior.start < $0.end && $0.start < stay.end }),
               middle.allSatisfy({ $0.mode != .automotive && $0.mode != .cycling && $0.fix.distance(from: origin) <= stayRadius }) {
                let i = joined.count - 1
                joined[i].end = stay.end
                joined[i].inferred = prior.inferred || stay.inferred
                joined[i].systemIDs.formUnion(stay.systemIDs)
                joined[i].pointIDs.formUnion(stay.pointIDs)
            } else { joined.append(stay) }
        }
        stays = joined
        var episodes: [Episode<ID>] = []
        var movementStart = 0
        var index = 0
        var lastStayEnd: Date?
        for (position, stay) in stays.enumerated() {
            while index < points.count && points[index].timestamp < stay.start { index += 1 }
            let first = index
            // A shared boundary fix belongs to the observed stop for its coverage calculation.
            let next = position + 1
            let sharesMeasuredStart = stay.inferred && next < stays.count && !stays[next].inferred && stays[next].start == stay.end
            while index < points.count && points[index].timestamp <= stay.end {
                if sharesMeasuredStart && points[index].timestamp == stay.end { break }
                index += 1
            }
            let samples = Array(points[first..<index])
            guard !ignore(stay, samples) else { continue }
            if movementStart < first {
                episodes.append(.move(Array(points[movementStart..<first])))
            } else if first > 0, first < points.count, let lastStayEnd,
                      points[first - 1].timestamp == lastStayEnd && points[first].timestamp == stay.start &&
                      points[first].continuesObservation(after: points[first - 1]) &&
                      measuredDistance(from: points[first - 1], to: points[first]) > 0 {
                // Both measured endpoints belong to stops. Their connecting edge is also a trip.
                let a = points[first - 1], b = points[first]
                let mode = b.mode == .stationary ? TravelMode.unknown : b.mode
                let left = LocationPoint(id: a.id, timestamp: a.timestamp, coordinate: a.coordinate, accuracy: a.accuracy,
                                         mode: mode, startsNewSegment: true, startsRecordingRun: a.startsRecordingRun)
                let right = LocationPoint(id: b.id, timestamp: b.timestamp, coordinate: b.coordinate, accuracy: b.accuracy,
                                          mode: mode, startsNewSegment: false, startsRecordingRun: false)
                episodes.append(.move([left, right]))
            }
            episodes.append(.stay(stay, samples))
            movementStart = index
            lastStayEnd = stay.end
        }
        if movementStart < points.count { episodes.append(.move(Array(points[movementStart...]))) }
        return episodes
    }
}
