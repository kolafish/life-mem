import CoreLocation
import Foundation
import Observation
import SwiftData

/// Turns a stream of live location fixes into ordinary routes in the local archive.
@MainActor
@Observable
final class AutomaticTrips {
    nonisolated static let shortStop: TimeInterval = 8 * 60

    // Bound SwiftData inverse relationship maintenance without delaying a single save.
    nonisolated static let chunkLimit = 100
    private var priorPointCount = 0
    var recordedPointCount: Int { route.map { priorPointCount + $0.pointCount } ?? 0 }

    private static let timestampTolerance: TimeInterval = 5
    private let context: ModelContext
    private(set) var route: RecordedRoute?
    var sessionStart: Date?
    private(set) var motionActivity: (mode: TravelMode, since: Date)?
    var showsMovement: Bool { route?.isFinished == false && waitingSince == nil }
    // Keep the most recent validated observation even when a stationary fix needs no route point.
    @ObservationIgnored private var stationaryObservation: CLLocation?
    var memoryLocation: CLLocation? { stationaryObservation ?? lastTrustedFix }

    var latestMovement: (fix: CLLocation, mode: TravelMode)? {
        guard showsMovement, let lastFix, lastMeasuredMovementAt == lastFix.timestamp else { return nil }
        return (lastFix, lastMode)
    }

    var restingPoint: (fix: CLLocation, motionConfirmed: Bool)? {
        guard showsMovement, lastMode == .stationary, let lastFix else { return nil }
        switch motionActivity?.mode {
        case .walking, .cycling, .automotive: return nil
        case .stationary: return (lastFix, true)
        case .unknown, nil: return (lastFix, false)
        }
    }

    private var expiredPause: RecordedRoute?
    private var waitingSince: Date?
    private var departureProbe: CLLocation?
    private typealias PendingFix = (fix: CLLocation, mode: TravelMode)
    private var waitingFixes: [PendingFix] = []
    private var waitingFix: PendingFix? { waitingFixes.last }
    private var restingFix: CLLocation?
    private var lastFix: CLLocation?
    private var lastTrustedFix: CLLocation?
    private var relocation = RelocationCheck()
    private var lastMode = TravelMode.unknown
    private var lastMeasuredMovementAt: Date?
    private var latestUpdate: Date?
    private var speed = SpeedModeEstimate()
    private var mode = TravelMode.unknown

    private let commit: (ModelContext) throws -> Void

    init(context: ModelContext, commit: @escaping (ModelContext) throws -> Void = { try $0.save() }) {
        self.context = context
        self.commit = commit
    }

    func receiveMotion(_ mode: TravelMode, since time: Date) {
        guard time >= (motionActivity?.since ?? .distantPast) else { return }
        motionActivity = (mode, time)
    }

    private func newestAutomaticRoute(in session: Date?) throws -> RecordedRoute? {
        let predicate = #Predicate<RecordedRoute> { route in
            route.isAutomatic == true && route.automaticSessionStart == session
        }
        var query = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\RecordedRoute.startedAt, order: .reverse)])
        query.fetchLimit = 1
        return try context.fetch(query).first
    }

    func restore(now: Date) throws {
        lastMeasuredMovementAt = nil
        var candidate = try newestAutomaticRoute(in: sessionStart)
        if let sessionStart, let legacy = try newestAutomaticRoute(in: nil),
           legacy.belongsToAutomaticSession(sessionStart), candidate.map({ legacy.startedAt > $0.startedAt }) ?? true {
            candidate = legacy
        }
        guard let saved = candidate else { return }
        if saved.isFinished {
            guard let pause = saved.automaticPauseAt, now.timeIntervalSince(pause) >= -Self.timestampTolerance else { return }
            if now.timeIntervalSince(pause) > ArrivalMotion.maximumResumption { expiredPause = saved }
        }
        if let root = saved.continuationOf {
            priorPointCount = try RecordedRoute.chunks(of: root, in: context)
                .filter { $0.id != saved.id }.reduce(0) { $0 + $1.pointCount }
        }
        route = expiredPause == nil ? saved : nil
        let last = saved.points.max { $0.timestamp < $1.timestamp }
        lastTrustedFix = last?.locationPoint.fix
        waitingSince = saved.pendingDepartureSince ?? saved.automaticPauseAt
        latestUpdate = max(waitingSince ?? .distantPast, last?.timestamp ?? .distantPast)
        func fix(at date: Date?) throws -> CLLocation? {
            guard let date else { return nil }
            let query = FetchDescriptor<RoutePoint>(predicate: #Predicate { $0.timestamp == date })
            return try context.fetch(query).first { point in
                guard let owner = point.route, owner.isAutomatic == true else { return false }
                return owner.automaticSessionStart == sessionStart ||
                    (owner.automaticSessionStart == nil && owner.startedAt >= (sessionStart ?? .distantFuture))
            }?.locationPoint.fix
        }
        restingFix = try fix(at: saved.departureRestFixAt)
        departureProbe = expiredPause == nil ? try fix(at: saved.departureProbeAt) : nil
        // Pauses written by previous versions carry the original fix on the paused shard.
        if restingFix == nil, saved.endedAtRest == true, let last, let pause = saved.automaticPauseAt,
           (0...LocationSampling.maximumGap).contains(pause.timeIntervalSince(last.timestamp)) {
            restingFix = last.locationPoint.fix
        }
        if !saved.isFinished, let last {
            lastFix = last.locationPoint.fix
            mode = last.mode
            lastMode = mode
            let cutoff = last.timestamp.addingTimeInterval(-LocationSampling.maximumGap)
            let from = cutoff.addingTimeInterval(-LocationSampling.maximumGap)
            let samples = (try? recordingPoints(from: from, through: last.timestamp)) ?? saved.points.map(\.locationPoint)
            let preceding = samples.filter { $0.timestamp < last.timestamp }.sorted { $0.timestamp > $1.timestamp }
            var next = last.locationPoint
            for previous in preceding {
                guard next.timestamp >= cutoff, next.continuesObservation(after: previous) else { break }
                if !next.excludesPreviousDistance, [.walking, .cycling, .automotive].contains(next.mode),
                   let step = LocationSampling(mode: next.mode).assess(next.fix, after: previous.fix, mode: next.mode, previousMode: previous.mode),
                   step.distance > 0 {
                    lastMeasuredMovementAt = next.timestamp
                    break
                }
                next = previous
            }
            if waitingSince == nil, last.startsRecordingRun == true, last.resumedAfterStationaryPause != nil,
               last.mode == .unknown || last.mode == .stationary {
                waitingSince = last.timestamp
                departureProbe = lastFix
            }
        }
    }

    private func storeDeparture(on route: RecordedRoute) {
        route.pendingDepartureSince = waitingSince
        route.departureRestFixAt = restingFix?.timestamp
        route.departureProbeAt = departureProbe?.timestamp
    }

    func ownsRecordingState(for id: UUID) -> Bool {
        route?.recordingID == id || expiredPause?.recordingID == id
    }

    func acceptsUpdate(at time: Date, receivedAt: Date) -> Bool {
        time >= (sessionStart ?? .distantPast) && time <= receivedAt.addingTimeInterval(Self.timestampTolerance) &&
            time >= (latestUpdate ?? .distantPast)
    }

    func contradictsVisit(arrival: Date, departure: Date, coordinate: CLLocationCoordinate2D, accuracy: Double) -> Bool {
        guard sessionStart != nil else { return false }
        return [arrival, departure].contains { time in
            guard time != .distantPast, time != .distantFuture else { return false }
            // Keep the surrounding route before evaluating the short arrival window.
            // Otherwise an out-and-back jump can masquerade as two trusted fixes.
            let lower = time.addingTimeInterval(-ArrivalMotion.maximumResumption)
            let upper = time.addingTimeInterval(ArrivalMotion.maximumResumption)
            guard let points = try? recordingPoints(from: lower, through: upper) else { return false }
            let outliers = SegmentBuilder.geometryOutliers(points)
            let reliable = SegmentBuilder.automaticPoints(points.filter { !outliers.contains($0.id) })
            return SegmentBuilder.contradictsVisit(at: time, site: coordinate, accuracy: accuracy, points: reliable)
        }
    }

    private func recordingPoints(from lower: Date, through upper: Date) throws -> [LocationPoint<PersistentIdentifier>] {
        guard let sessionStart else {
            return (route?.points ?? []).filter { lower <= $0.timestamp && $0.timestamp <= upper }
                .sorted { $0.timestamp < $1.timestamp }.map(\.locationPoint)
        }
        let query = FetchDescriptor<RoutePoint>(predicate: #Predicate { lower <= $0.timestamp && $0.timestamp <= upper },
                                                sortBy: [SortDescriptor(\RoutePoint.timestamp)])
        return try context.fetch(query).filter { $0.route?.belongsToAutomaticSession(sessionStart) == true }.map(\.locationPoint)
    }

    func receive(_ incoming: CLLocation?, stationary: Bool, receivedAt: Date) throws {
        let time = incoming?.timestamp ?? receivedAt
        guard acceptsUpdate(at: time, receivedAt: receivedAt) else { return }
        if let incoming, !LocationSampling.acceptsSource(incoming) { return }
        let afterGap = (waitingFix?.fix ?? lastFix).map { time.timeIntervalSince($0.timestamp) > LocationSampling.maximumGap } == true
        let reportedMode = motionActivity.flatMap { $0.since <= time && $0.mode != .unknown ? $0.mode : nil }
        let accuracy = LocationSampling(mode: stationary ? .stationary : reportedMode ?? (afterGap ? .unknown : mode)).maximumAccuracy
        var location: CLLocation?
        var trustChanged = false
        var rejectedRelocation = false
        if let incoming, CLLocationCoordinate2DIsValid(incoming.coordinate),
           (0...accuracy).contains(incoming.horizontalAccuracy) {
            let repeatsStationaryFix = stationary && lastTrustedFix.map {
                incoming.timestamp == $0.timestamp && incoming.distance(from: $0) <= max(4, incoming.horizontalAccuracy + $0.horizontalAccuracy)
            } == true
            if let relocated = repeatsStationaryFix ? false : relocation.resumes(at: incoming, after: lastTrustedFix) {
                location = incoming
                trustChanged = relocated
                if relocated {
                    lastFix = nil
                    lastMeasuredMovementAt = nil
                    mode = .unknown
                    speed = SpeedModeEstimate()
                }
            } else {
                rejectedRelocation = true
            }
        }
        if let location { stationaryObservation = stationary ? location : nil }
        if stationary {
            if waitingSince != nil, let origin = restingFix ?? departureProbe,
               !trustChanged, location.map({ $0.distance(from: origin) < 40 }) != false {
                // A repeated stationary notification does not start a new pause.
                if let location, location.timestamp > (departureProbe?.timestamp ?? origin.timestamp) {
                    waitingFixes = [(location, .stationary)]
                }
                if let route, !route.isFinished {
                    route.isFinished = true
                    route.automaticPauseAt = time
                    route.endedAtRest = true
                    // Keep references to persisted fixes across a restart.
                    // A more precise fix may still exist only in memory.
                    try save()
                    lastFix = nil
                }
                latestUpdate = time
                return
            }
            waitingFixes.removeAll()
            if rejectedRelocation, !afterGap, route?.isFinished == false,
               let lastMeasuredMovementAt, (0...LocationSampling.maximumGap).contains(time.timeIntervalSince(lastMeasuredMovementAt)),
               let reportedMode, [.walking, .cycling, .automotive].contains(reportedMode) {
                // The rejected fix conflicts with fresh movement evidence. A standalone
                // stationary update can still stop the route when the system sends one.
                return
            }
            let alreadyPaused = route?.isFinished != false
            if var route, !route.isFinished {
                if let location, let step = LocationSampling(mode: .stationary).assess(location, after: lastFix, mode: .stationary, previousMode: lastMode) {
                    route = shard(at: time)
                    append(location, mode: .stationary, to: route, step: step, excludesPreviousDistance: trustChanged)
                }
                route.automaticPauseAt = time
                route.endedAtRest = lastFix.map { (0...LocationSampling.maximumGap).contains(time.timeIntervalSince($0.timestamp)) } == true
                route.isFinished = true
            }
            waitingSince = time
            if let lastFix, time.timeIntervalSince(lastFix.timestamp) <= LocationSampling.maximumGap { restingFix = lastFix }
            departureProbe = nil
            if let saved = route ?? expiredPause, !alreadyPaused || saved.pendingDepartureSince != time {
                storeDeparture(on: saved)
                try save()
            }
            lastFix = nil
            lastMeasuredMovementAt = nil
            relocation = RelocationCheck()
            speed = SpeedModeEstimate()
            mode = .unknown
            latestUpdate = time
            return
        }
        guard let location, CLLocationCoordinate2DIsValid(location.coordinate),
              (0...LocationSampling.accuracyLimit).contains(location.horizontalAccuracy),
              time > (latestUpdate ?? .distantPast) else { return }
        if afterGap {
            mode = .unknown
            speed = SpeedModeEstimate()
            if waitingSince == nil { departureProbe = nil }
        }
        let sampleMode = travelMode(for: location)
        let sampling = LocationSampling(mode: sampleMode)
        guard var step = sampling.assess(location, after: waitingFix?.fix ?? lastFix, mode: sampleMode,
                                         previousMode: waitingFix?.mode ?? lastMode) else { return }
        if let since = waitingSince {
            if departureProbe == nil, sampleMode == .stationary, let restingFix,
               location.horizontalAccuracy * 2 <= restingFix.horizontalAccuracy,
               location.distance(from: restingFix) <= restingFix.horizontalAccuracy {
                self.restingFix = location
            }
            if supportsDeparture(location, since: since) {
                if trustChanged { step = .newSegment }
                else { appendDepartureApproach(towards: location) }
                waitingSince = nil
                waitingFixes.removeAll()
                restingFix = nil
                departureProbe = nil
            } else if departureProbe != nil {
                waitingFixes = Array(waitingFixes.suffix(7))
                waitingFixes.append((location, sampleMode))
                latestUpdate = time
                lastTrustedFix = location
                return
            } else {
                // The persisted probe supersedes any earlier stationary heartbeat.
                waitingFixes.removeAll()
                departureProbe = location
            }
        }
        let gap = lastFix.map { time.timeIntervalSince($0.timestamp) >= Self.shortStop } ?? false
        let resumed = route?.automaticPauseAt != nil ? route?.endedAtRest : (gap ? false : nil)
        let current = shard(at: time)
        storeDeparture(on: current)
        // Keep the first probe across a restart, without counting it as travel.
        let waitingForDeparture = waitingSince != nil
        append(location, mode: sampleMode, to: current, step: waitingForDeparture ? .newSegment : step, resumedAfterRest: resumed,
               excludesPreviousDistance: waitingForDeparture || trustChanged)
        current.isFinished = false
        current.endedAtRest = nil
        current.automaticPauseAt = nil
        latestUpdate = time
        try save()
    }

    // Retain the recent, straight part of a confirmed departure so we
    // can still distinguish a walk back to the car from a traffic stop.
    private func appendDepartureApproach(towards destination: CLLocation) {
        guard let edge = waitingFix, edge.fix.timestamp > (departureProbe?.timestamp ?? .distantPast) else { return }
        var approach = [edge]
        var distance = destination.distance(from: edge.fix)
        for sample in waitingFixes.dropLast().reversed() {
            let next = approach.last!.fix
            distance += sample.fix.distance(from: next)
            guard destination.timestamp.timeIntervalSince(sample.fix.timestamp) <= LocationSampling.maximumGap,
                  sample.mode == edge.mode, sample.fix.distance(from: destination) >= 0.9 * distance else { break }
            approach.append(sample)
        }
        let savedThrough = max(lastFix?.timestamp ?? .distantPast, departureProbe?.timestamp ?? .distantPast)
        for sample in approach.reversed() where sample.fix.timestamp > savedThrough {
            let measured = sample.fix.timestamp != approach.last?.fix.timestamp
            let step = measured ? LocationSampling(mode: sample.mode).assess(sample.fix, after: lastFix,
                                                                             mode: sample.mode, previousMode: lastMode) : nil
            let resumed = route?.automaticPauseAt != nil ? route?.endedAtRest : nil
            let current = shard(at: sample.fix.timestamp)
            append(sample.fix, mode: sample.mode, to: current, step: step ?? .newSegment,
                   resumedAfterRest: resumed, excludesPreviousDistance: step == nil)
            current.automaticPauseAt = nil
        }
    }

    private func supportsDeparture(_ fix: CLLocation, since pause: Date) -> Bool {
        guard let origin = restingFix ?? departureProbe else { return false }
        let distance = fix.distance(from: origin)
        guard distance > origin.horizontalAccuracy + fix.horizontalAccuracy else { return false }
        let recentMotion = motionActivity.map {
            $0.since > pause && $0.since <= fix.timestamp && [.walking, .cycling, .automotive].contains($0.mode)
        } == true
        if distance >= 40 && (recentMotion || departureProbe != nil) { return true }
        // Two successive steps away from rest can establish a shorter walk.
        guard let previous = waitingFix?.fix ?? departureProbe,
              (0...LocationSampling.maximumGap).contains(fix.timestamp.timeIntervalSince(previous.timestamp)),
              distance >= 25 else { return false }
        let prior = previous.distance(from: origin)
        let step = fix.distance(from: previous)
        return prior >= max(8, 0.5 * (origin.horizontalAccuracy + previous.horizontalAccuracy)) &&
            step >= max(8, 0.5 * (previous.horizontalAccuracy + fix.horizontalAccuracy)) && distance >= 0.9 * (prior + step)
    }

    private func shard(at time: Date) -> RecordedRoute {
        var root: UUID?
        if let route, Calendar.current.isDate(route.startedAt, inSameDayAs: time) {
            guard sessionStart != nil, route.pointCount >= Self.chunkLimit else { return route }
            root = route.recordingID
            priorPointCount += route.pointCount
        } else {
            priorPointCount = 0
        }
        route?.isFinished = true
        route?.automaticPauseAt = nil
        expiredPause = nil
        let current = RecordedRoute(startedAt: time)
        current.continuationOf = root
        current.isAutomatic = true
        current.automaticSessionStart = sessionStart
        context.insert(current)
        route = current
        return current
    }

    func end() throws {
        if let route, !route.isFinished || route.automaticPauseAt != nil {
            route.isFinished = true
            route.automaticPauseAt = nil
            try save()
        }
        forget()
    }

    func forget(deletedAt: Date? = nil) {
        if let deletedAt {
            // Core Motion reports transitions. Its last activity still applies while this stream is running.
            sessionStart = deletedAt
        } else {
            motionActivity = nil
        }
        route = nil
        priorPointCount = 0
        expiredPause = nil
        waitingSince = nil
        restingFix = nil
        departureProbe = nil
        waitingFixes.removeAll()
        lastFix = nil
        lastTrustedFix = nil
        stationaryObservation = nil
        lastMeasuredMovementAt = nil
        relocation = RelocationCheck()
        latestUpdate = nil
        speed = SpeedModeEstimate()
        mode = .unknown
    }

    private func travelMode(for fix: CLLocation) -> TravelMode {
        if let estimate = speed.observe(fix, currentMode: mode) { mode = estimate }
        guard let activity = motionActivity, activity.since <= fix.timestamp else { return mode }
        switch activity.mode {
        case .automotive: return .automotive
        case .walking, .cycling:
            if mode == .stationary, (0..<0.7).contains(fix.speed) { return .stationary }
            return activity.mode
        case .stationary:
            return fix.speed < 0.7 ? .stationary : mode
        case .unknown: return mode
        }
    }

    private func append(_ fix: CLLocation, mode: TravelMode, to route: RecordedRoute, step: RouteStep,
                        resumedAfterRest: Bool? = nil, excludesPreviousDistance: Bool = false) {
        let point = RoutePoint(location: fix, mode: mode, startsNewSegment: step.startsNewSegment,
                               startsRecordingRun: lastFix == nil)
        point.resumedAfterStationaryPause = resumedAfterRest
        point.excludesPreviousDistance = excludesPreviousDistance ? true : nil
        context.insert(point)
        point.route = route
        route.pointCount += 1
        route.distanceMeters += step.distance
        if !excludesPreviousDistance, step.distance > 0, [.walking, .cycling, .automotive].contains(mode) {
            lastMeasuredMovementAt = fix.timestamp
        }
        lastFix = fix
        lastTrustedFix = fix
        lastMode = mode
    }

    private func save() throws {
        do { try commit(context) }
        catch {
            context.rollback()
            forget()
            throw error
        }
    }
}
