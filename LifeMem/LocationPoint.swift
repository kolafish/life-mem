import CoreLocation
import Foundation

struct LocationPoint<ID: Hashable>: Equatable {
    let id: ID
    let timestamp: Date
    let coordinate: CLLocationCoordinate2D
    let accuracy: CLLocationAccuracy
    let mode: TravelMode
    let startsNewSegment: Bool
    let startsRecordingRun: Bool?
    var resumedAfterStationaryPause: Bool? = nil
    var excludesPreviousDistance = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.timestamp == rhs.timestamp &&
            lhs.coordinate.latitude == rhs.coordinate.latitude && lhs.coordinate.longitude == rhs.coordinate.longitude &&
            lhs.accuracy == rhs.accuracy && lhs.mode == rhs.mode && lhs.startsNewSegment == rhs.startsNewSegment &&
            lhs.startsRecordingRun == rhs.startsRecordingRun && lhs.resumedAfterStationaryPause == rhs.resumedAfterStationaryPause &&
            lhs.excludesPreviousDistance == rhs.excludesPreviousDistance
    }

    func continuesObservation(after previous: Self) -> Bool {
        let elapsed = timestamp.timeIntervalSince(previous.timestamp)
        return startsRecordingRun != true && elapsed > 0 && elapsed <= LocationSampling.maximumGap
    }
}

struct StoredCoordinate: Codable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

extension CLLocationCoordinate2D {
    var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
}

enum TravelMode: String, CaseIterable, Codable, Sendable {
    case unknown, walking, automotive, cycling, stationary

    static func estimated(metersPerSecond: CLLocationSpeed) -> Self {
        switch metersPerSecond * 3.6 {
        case 0..<7: .walking
        case 7...25: .cycling
        default: .automotive
        }
    }

    var title: String {
        switch self {
        case .unknown: "识别中"
        case .walking: "步行"
        case .automotive: "乘车"
        case .cycling: "骑行"
        case .stationary: "静止"
        }
    }

    var recordedTitle: String {
        switch self {
        case .unknown: "未分类"
        case .stationary: "停留"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .unknown: "location"
        case .walking: "figure.walk"
        case .automotive: "car"
        case .cycling: "bicycle"
        case .stationary: "pause.circle"
        }
    }
}

struct LocationSampling {
    static let maximumGap: TimeInterval = 90
    static let accuracyLimit: CLLocationAccuracy = 50
    static let speedLimit: CLLocationSpeed = 200 / 3.6
    static let discontinuousSpeedLimit: CLLocationSpeed = 350

    static func maximumPlausibleSpeed(after seconds: TimeInterval) -> CLLocationSpeed {
        seconds > maximumGap ? discontinuousSpeedLimit : speedLimit
    }

    // Keep simulator fixtures usable while excluding Xcode-injected fixes on a physical phone.
    static func acceptsSource(_ fix: CLLocation) -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return fix.sourceInformation?.isSimulatedBySoftware != true
        #endif
    }

    let desiredAccuracy: CLLocationAccuracy
    let distanceFilter: CLLocationDistance
    let maximumAccuracy: CLLocationAccuracy
    let maximumTravelSpeed: CLLocationSpeed

    init(mode: TravelMode) {
        switch mode {
        case .walking:
            desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            distanceFilter = 8
            maximumAccuracy = 35
            maximumTravelSpeed = 12
        case .automotive:
            desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            distanceFilter = 30
            maximumAccuracy = Self.accuracyLimit
            maximumTravelSpeed = Self.speedLimit
        case .cycling:
            desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            distanceFilter = 15
            maximumAccuracy = 40
            maximumTravelSpeed = 30
        case .stationary:
            desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            distanceFilter = kCLDistanceFilterNone
            maximumAccuracy = Self.accuracyLimit
            maximumTravelSpeed = Self.speedLimit
        case .unknown:
            desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            distanceFilter = 10
            maximumAccuracy = 45
            maximumTravelSpeed = Self.speedLimit
        }
    }

    func assess(_ location: CLLocation, after previous: CLLocation?, mode: TravelMode, previousMode: TravelMode? = nil) -> RouteStep? {
        guard Self.acceptsSource(location), CLLocationCoordinate2DIsValid(location.coordinate),
              location.horizontalAccuracy.isFinite,
              (0...maximumAccuracy).contains(location.horizontalAccuracy) else { return nil }
        guard let previous else { return .newSegment }
        let seconds = location.timestamp.timeIntervalSince(previous.timestamp)
        guard seconds > 0 else { return nil }
        let meters = location.distance(from: previous)
        if seconds > Self.maximumGap {
            return meters / seconds <= Self.discontinuousSpeedLimit ? .newSegment : nil
        }
        guard meters / seconds <= maximumTravelSpeed else { return nil }
        if mode == .stationary {
            if previousMode != .stationary { return .newSegment }
            return seconds >= 30 ? .continuation(distance: 0) : nil
        }
        if previousMode == .stationary { return .newSegment }
        let noiseAllowance = (location.horizontalAccuracy + previous.horizontalAccuracy) * 0.35
        if meters >= max(distanceFilter, noiseAllowance) { return .continuation(distance: meters) }
        // Keep observation continuous while waiting or crawling slowly so updates past
        // `maximumGap` do not cut a gap, using the same noise threshold as review distance.
        if seconds >= 30 { return .continuation(distance: meters >= noiseAllowance ? meters : 0) }
        return nil
    }
}

/// Keep the system stream alive for stationary events and background relaunch.
/// Compare to the most recently saved moving point, never to a discarded fix.
struct AutomaticUpdateFilter {
    private var travel = SteadyTravel()
    var movement: (fix: CLLocation, mode: TravelMode)?
    private var rest = RestSampling()
    private var restingPoint: (fix: CLLocation, motionConfirmed: Bool)?

    var departureDistanceFilter: CLLocationDistance {
        rest.inStandby ? RestSampling.wakeDistance : kCLDistanceFilterNone
    }

    mutating func update(movement: (fix: CLLocation, mode: TravelMode)?,
                         restingPoint: (fix: CLLocation, motionConfirmed: Bool)?) {
        self.movement = movement
        self.restingPoint = restingPoint
        if restingPoint == nil { rest = RestSampling() }
    }

    mutating func shouldForward(_ location: CLLocation?, stationary: Bool, receivedAt: Date) -> Bool {
        guard !stationary, let location else {
            self = Self()
            return true
        }
        if let restingPoint {
            travel = SteadyTravel()
            return rest.shouldForward(location, after: restingPoint.fix,
                                      motionConfirmed: restingPoint.motionConfirmed, receivedAt: receivedAt)
        }
        guard let movement else {
            travel = SteadyTravel()
            return true
        }
        let elapsed = location.timestamp.timeIntervalSince(movement.fix.timestamp)
        guard elapsed > 0, elapsed < SteadyTravel.timeout,
              let distance = travel.observe(location, mode: movement.mode, receivedAt: receivedAt) else {
            if elapsed >= SteadyTravel.timeout { self = Self() }
            return true
        }
        return location.distance(from: movement.fix) >= distance
    }
}

/// Only thin redundant observations of a saved stationary point. A fixed origin
/// prevents a succession of tiny steps up a trail from looking like a rest.
private struct RestSampling {
    static let wakeDistance: CLLocationDistance = 5
    private var origin: CLLocation?
    private var last: Date?
    private(set) var inStandby = false

    private func supportsRest(_ fix: CLLocation, motionConfirmed: Bool) -> Bool {
        if motionConfirmed {
            return fix.speed < 0 || ((0...0.25).contains(fix.speed) && (0...1).contains(fix.speedAccuracy))
        }
        // An automatic-only installation may have no motion authorization.
        // Require positive evidence of near-zero speed on every sample in that case.
        return fix.horizontalAccuracy <= 10 && (0...0.1).contains(fix.speed) && (0...0.5).contains(fix.speedAccuracy)
    }

    mutating func shouldForward(_ fix: CLLocation, after saved: CLLocation,
                                motionConfirmed: Bool, receivedAt: Date) -> Bool {
        let time = fix.timestamp
        let elapsed = time.timeIntervalSince(saved.timestamp)
        guard elapsed > 0, (0...5).contains(receivedAt.timeIntervalSince(time)),
              CLLocationCoordinate2DIsValid(fix.coordinate),
              (0...15).contains(fix.horizontalAccuracy), saved.horizontalAccuracy <= 15,
              supportsRest(fix, motionConfirmed: motionConfirmed),
              fix.distance(from: saved) < Self.wakeDistance else {
            self = Self()
            return true
        }
        defer { last = time }
        guard let origin, let last, time > last, time.timeIntervalSince(last) <= 30,
              fix.distance(from: origin) < Self.wakeDistance else {
            self.origin = fix
            inStandby = false
            return true
        }
        let duration = time.timeIntervalSince(origin.timestamp)
        inStandby = duration >= AutomaticTrips.shortStop
        // Keep the heartbeat plus one delivery interval inside the 90 s continuity limit.
        return duration < 120 || elapsed >= 60
    }
}

/// Distance filtering is only worthwhile on a sustained, well-observed straight stretch.
/// Compare against the start of the stretch so a gradual bend or slowdown also ends it.
struct SteadyTravel {
    static let timeout: TimeInterval = 12

    private var start: CLLocation?
    private var last: Date?
    private var mode: TravelMode?

    mutating func observe(_ fix: CLLocation, mode: TravelMode?, receivedAt: Date) -> CLLocationDistance? {
        guard let mode, let minimum = Self.minimumSpeed(for: mode),
              CLLocationCoordinate2DIsValid(fix.coordinate),
              (0...5).contains(receivedAt.timeIntervalSince(fix.timestamp)),
              (0...15).contains(fix.horizontalAccuracy),
              (0..<360).contains(fix.course), (0...20).contains(fix.courseAccuracy),
              (minimum...LocationSampling(mode: mode).maximumTravelSpeed).contains(fix.speed),
              (0...min(2, fix.speed * 0.5)).contains(fix.speedAccuracy),
              SpeedModeEstimate.observation(for: fix, currentMode: mode)?.mode == mode else {
            self = Self()
            return nil
        }
        defer { last = fix.timestamp }
        guard let start, let last, self.mode == mode,
              fix.timestamp > last, fix.timestamp.timeIntervalSince(last) < Self.timeout,
              abs(fix.speed - start.speed) <= start.speed * 0.2,
              Self.courseDifference(fix.course, start.course) <= 15 else {
            self.start = fix
            self.mode = mode
            return nil
        }
        let elapsed = fix.timestamp.timeIntervalSince(start.timestamp)
        guard elapsed >= 30 else { return nil }
        guard fix.distance(from: start) >= start.speed * elapsed * 0.7 else {
            self = Self()
            return nil
        }
        let distance = LocationSampling(mode: mode).distanceFilter
        return mode == .automotive ? min(60, max(distance, 4 * start.speed)) : distance
    }

    private static func minimumSpeed(for mode: TravelMode) -> Double? {
        switch mode {
        case .walking: 1
        case .cycling: 3
        case .automotive: 8
        case .stationary, .unknown: nil
        }
    }

    private static func courseDifference(_ a: Double, _ b: Double) -> Double {
        let difference = abs(a - b)
        return min(difference, 360 - difference)
    }
}

struct SpeedModeEstimate {
    static let maximumObservationInterval: TimeInterval = 15
    static let minimumCyclingDuration: TimeInterval = 30
    private var candidate: TravelMode?
    private var firstObservation = Date.distantPast
    private var lastObservation = Date.distantPast

    // The filter must forward changes and interruptions in a sequence of speed observations.
    fileprivate static func observation(for location: CLLocation, currentMode: TravelMode)
        -> (mode: TravelMode, minimumDuration: TimeInterval)? {
        guard location.speed.isFinite, location.speed >= 0,
              (0...3).contains(location.speedAccuracy),
              (0...35).contains(location.horizontalAccuracy) else { return nil }

        switch location.speed {
        case 7.5...: return (.automotive, 0)
        case 0.7...2.8 where currentMode != .automotive: return (.walking, 0)
        case 2.8..<7.5 where currentMode != .automotive && location.speedAccuracy <= 1.5:
            return (.cycling, minimumCyclingDuration)
        case 0..<0.7 where location.speedAccuracy <= 1: return (.stationary, 12)
        default: return nil
        }
    }

    mutating func observe(_ location: CLLocation, currentMode: TravelMode) -> TravelMode? {
        guard let (next, minimumDuration) = Self.observation(for: location, currentMode: currentMode) else {
            candidate = nil
            return nil
        }

        let interval = location.timestamp.timeIntervalSince(lastObservation)
        lastObservation = location.timestamp
        guard candidate == next, interval > 0, interval <= Self.maximumObservationInterval else {
            candidate = next
            firstObservation = location.timestamp
            return nil
        }
        return location.timestamp.timeIntervalSince(firstObservation) >= minimumDuration ? next : nil
    }
}

struct RelocationCheck {
    private var pending: CLLocation?

    /// True begins a fresh run at a second corroborating fix; nil rejects an isolated jump.
    mutating func resumes(at fix: CLLocation, after previous: CLLocation?) -> Bool? {
        guard let previous else { pending = nil; return false }
        let elapsed = fix.timestamp.timeIntervalSince(previous.timestamp)
        guard elapsed > 0 else { return nil }
        let limit = LocationSampling.maximumPlausibleSpeed(after: elapsed)
        if fix.distance(from: previous) / elapsed <= limit {
            pending = nil
            return false
        }
        guard let probe = pending else { pending = fix; return nil }
        let interval = fix.timestamp.timeIntervalSince(probe.timestamp)
        guard (1...LocationSampling.maximumGap).contains(interval),
              fix.distance(from: probe) / interval <= LocationSampling.speedLimit else {
            pending = fix
            return nil
        }
        pending = nil
        return true
    }
}

enum RouteStep {
    case newSegment
    case continuation(distance: CLLocationDistance)

    var distance: CLLocationDistance {
        switch self {
        case .newSegment: 0
        case let .continuation(distance): distance
        }
    }

    var startsNewSegment: Bool {
        if case .newSegment = self { return true }
        return false
    }
}

/// The last supported way of travelling into a stop. Short bursts at walking
/// speed are common in a queue, so require displacement beyond the GPS error.
struct ArrivalMotion {
    static let maximumResumption: TimeInterval = 24 * 3600
    static let resumptionRadius: CLLocationDistance = 100

    private(set) var mode: TravelMode = .unknown
    private(set) var includesDriving = false
    private(set) var walkOrigin: CLLocation?
    private(set) var walkEnd: CLLocation?
    private var walkStart: CLLocation?
    private var lastWalk: Date?

    mutating func observe(_ mode: TravelMode, at fix: CLLocation) {
        switch mode {
        case .walking, .cycling:
            if let start = walkStart, let lastWalk,
               abs(fix.timestamp.timeIntervalSince(lastWalk)) <= LocationSampling.maximumGap {
                if abs(fix.timestamp.timeIntervalSince(start.timestamp)) >= 15,
                   fix.distance(from: start) >= max(25, fix.horizontalAccuracy + start.horizontalAccuracy) {
                    self.mode = mode
                    walkOrigin = start
                    walkEnd = fix
                }
            } else {
                walkStart = fix
            }
            lastWalk = fix.timestamp
        case .unknown, .stationary, .automotive:
            walkStart = nil
            lastWalk = nil
            if mode == .automotive {
                self.mode = mode
                includesDriving = true
                walkOrigin = nil
                walkEnd = nil
            }
        }
    }

    var supportsVisit: Bool { mode == .walking || mode == .cycling }

    /// With only GPS, slowing to walking speed can still be driving. A walk
    /// back towards the parked vehicle gives independent evidence of a visit.
    static func returnsTowards(_ parking: CLLocation?, from stop: CLLocation, to departure: CLLocation) -> Bool {
        guard let parking else { return false }
        return stop.distance(from: parking) - departure.distance(from: parking) >= max(8, parking.horizontalAccuracy + departure.horizontalAccuracy)
    }

    static func supportsVisit(arriving: Self, leaving: Self, at stop: CLLocation) -> Bool {
        if arriving.includesDriving && leaving.includesDriving {
            guard arriving.supportsVisit, leaving.supportsVisit, let departure = leaving.walkEnd else { return false }
            return returnsTowards(arriving.walkEnd, from: stop, to: departure)
        }
        return arriving.supportsVisit || leaving.supportsVisit
    }

    /// True when the departure leg drives back along the approach direction (> 120° reversal)
    /// over at least 200 m on both sides within the adjacent continuous observations starting
    /// from the stop's own arrival and departure boundary samples.
    static func reversesTravel<ID>(
        arriving: ArraySlice<LocationPoint<ID>>, arrivalEdge: LocationPoint<ID>,
        leaving: ArraySlice<LocationPoint<ID>>, departureEdge: LocationPoint<ID>,
        at stop: CLLocation
    ) -> Bool {
        let minimumTravel: CLLocationDistance = 200
        let localGapLimit: TimeInterval = 120
        func outwardPoint<S: Sequence>(in sequence: S, from boundary: LocationPoint<ID>) -> LocationPoint<ID>? where S.Element == LocationPoint<ID> {
            var previous = boundary
            for point in sequence {
                let earlier = point.timestamp < previous.timestamp ? point : previous
                let later = point.timestamp < previous.timestamp ? previous : point
                let gap = later.timestamp.timeIntervalSince(earlier.timestamp)
                let continues = later.continuesObservation(after: earlier) ||
                    (later.startsRecordingRun != true && gap > 0 && gap <= localGapLimit &&
                     later.fix.distance(from: earlier.fix) <= max(25, earlier.accuracy + later.accuracy))
                guard continues else { break }
                if point.fix.distance(from: stop) >= minimumTravel { return point }
                previous = point
            }
            return nil
        }
        guard let approach = outwardPoint(in: arriving.reversed(), from: arrivalEdge),
              let departure = outwardPoint(in: leaving, from: departureEdge)
        else { return false }
        let radians = Double.pi / 180
        func bearing(from start: CLLocation, to end: CLLocation) -> Double {
            let a = start.coordinate.latitude * radians, b = end.coordinate.latitude * radians
            let delta = (end.coordinate.longitude - start.coordinate.longitude) * radians
            return atan2(sin(delta) * cos(b), cos(a) * sin(b) - sin(a) * cos(b) * cos(delta))
        }
        // Outward vectors from the stop point in the same direction (cos > 0.5, < 60° apart)
        // when arrival came from X and departure heads back toward X.
        let outwardApproach = bearing(from: stop, to: approach.fix)
        let outwardDeparture = bearing(from: stop, to: departure.fix)
        return cos(outwardApproach - outwardDeparture) > 0.5
    }

    /// Compare the measured walks on either side of a pause. Both observations
    /// are stored facing out from the venue, even when their origins are different.
    static func retracesApproach(arriving: Self, leaving: Self) -> Bool {
        guard let entry = arriving.walkOrigin, let approach = arriving.walkEnd,
              let exit = leaving.walkOrigin, let departure = leaving.walkEnd else { return false }
        func bearing(from start: CLLocation, to end: CLLocation) -> Double {
            let radians = Double.pi / 180
            let a = start.coordinate.latitude * radians, b = end.coordinate.latitude * radians
            let delta = (end.coordinate.longitude - start.coordinate.longitude) * radians
            return atan2(sin(delta) * cos(b), cos(a) * sin(b) - sin(a) * cos(b) * cos(delta))
        }
        let alignment = cos(bearing(from: entry, to: approach) - bearing(from: exit, to: departure))
        // Each walk must retrace the other's direction by more than its own uncertainty.
        return alignment * entry.distance(from: approach) >= max(8, entry.horizontalAccuracy + approach.horizontalAccuracy) &&
            alignment * exit.distance(from: departure) >= max(8, exit.horizontalAccuracy + departure.horizontalAccuracy)
    }

    /// Scan observed movement outward from a stop. A permitted gap may connect
    /// two searches, but the missing interval cannot establish walking distance or time.
    static func adjacent<S: Sequence, ID>(
        in points: S, from edge: LocationPoint<ID>, acrossResumption: Bool = false,
        acrossLocalGap: (LocationPoint<ID>, LocationPoint<ID>) -> Bool = { _, _ in false }
    ) -> Self
    where S.Element == LocationPoint<ID> {
        var evidence = Self()
        var closest: Self?
        var previous = edge
        for point in points {
            let later = point.timestamp > previous.timestamp ? point : previous
            let earlier = point.timestamp > previous.timestamp ? previous : point
            if point.timestamp != previous.timestamp, !later.continuesObservation(after: earlier) {
                if acrossLocalGap(earlier, later) {
                    evidence = Self()
                } else {
                    // Inspect a resumed run only if it returns to the same area. A
                    // late fix can rule out a visit but cannot establish a walk.
                    let gap = later.timestamp.timeIntervalSince(earlier.timestamp)
                    let distance = later.fix.distance(from: earlier.fix)
                    guard acrossResumption, later.startsRecordingRun == true, gap <= Self.maximumResumption,
                          distance <= Self.resumptionRadius else { break }
                    evidence = Self()
                    let samePosition = distance <= max(25, later.accuracy, earlier.accuracy)
                    if closest == nil, gap > LocationSampling.maximumGap || !samePosition { closest = evidence }
                }
            }
            if closest == nil {
                evidence.observe(point.mode, at: point.fix)
                if evidence.mode != .unknown { closest = evidence }
            }
            if point.mode == .automotive {
                closest?.includesDriving = true
                break
            }
            previous = point
        }
        return closest ?? evidence
    }
}

extension LocationPoint {
    var fix: CLLocation {
        CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: -1, timestamp: timestamp)
    }

    static func recordedRunDuration(in points: [LocationPoint<ID>]) -> TimeInterval {
        let ordered = points.sorted { $0.timestamp < $1.timestamp }
        guard let first = ordered.first else { return 0 }
        var total: TimeInterval = 0
        var runStart = first.timestamp
        var runEnd = first.timestamp
        for point in ordered.dropFirst() {
            let startsRun = point.startsRecordingRun
                ?? (point.startsNewSegment && point.timestamp.timeIntervalSince(runEnd) > LocationSampling.maximumGap)
            if startsRun {
                total += max(0, runEnd.timeIntervalSince(runStart))
                runStart = point.timestamp
            }
            runEnd = point.timestamp
        }
        total += max(0, runEnd.timeIntervalSince(runStart))
        return total
    }
}

struct ManualRecordingClock: Equatable, Sendable {
    private(set) var accumulated: TimeInterval = 0
    private(set) var activeRunStart: Date? = nil

    mutating func begin(at now: Date) {
        activeRunStart = now
    }

    mutating func pause(at now: Date) {
        if let start = activeRunStart {
            accumulated += max(0, now.timeIntervalSince(start))
            activeRunStart = nil
        }
    }

    mutating func reset() {
        accumulated = 0
        activeRunStart = nil
    }

    func elapsed(at now: Date) -> TimeInterval {
        let currentRun = activeRunStart.map { max(0, now.timeIntervalSince($0)) } ?? 0
        return accumulated + currentRun
    }

    static func recover<ID>(
        routeID: UUID,
        storedRouteID: UUID?,
        storedAccumulated: TimeInterval,
        storedRunStart: Date?,
        points: [LocationPoint<ID>]
    ) -> ManualRecordingClock {
        let pointDuration = LocationPoint.recordedRunDuration(in: points)
        guard storedRouteID == routeID else {
            return ManualRecordingClock(accumulated: pointDuration, activeRunStart: nil)
        }
        var restored = max(0, storedAccumulated)
        if let runStart = storedRunStart,
           let lastInRun = points.map(\.timestamp).filter({ $0 >= runStart }).max() {
            restored += max(0, lastInRun.timeIntervalSince(runStart))
        }
        return ManualRecordingClock(accumulated: max(restored, pointDuration), activeRunStart: nil)
    }
}
