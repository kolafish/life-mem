import CoreLocation
import Foundation
import SwiftData

// Replays recorded traces through the same segmentation used by the app and scores the
// resulting timeline against hand-labelled stays.
//
//   trip-replay export <store-dir> <trace.json> [--shift-days N]
//   trip-replay template <trace.json> <truth.json>
//   trip-replay show <trace.json> [yyyy-MM-dd]
//   trip-replay eval [--max-errors N] <trace.json> <truth.json> [...]
//   trip-replay self-test

// MARK: - Trace format

struct ReplayTrace: Codable {
    struct Point: Codable {
        var t: Date
        var lat: Double
        var lon: Double
        var acc: Double
        var mode: String
        var newSegment: Bool
        var run: Bool?
        var resumed: Bool?
        var excludesPreviousDistance: Bool?
    }

    struct Route: Codable {
        var id: UUID
        var startedAt: Date
        var isAutomatic: Bool?
        var automaticPauseAt: Date?
        var automaticSessionStart: Date?
        var previousAutomaticRouteID: UUID?
        var endedAtRest: Bool?
        var isFinished: Bool
        var points: [Point]
    }

    struct Visit: Codable {
        var sessionStart: Date?
        var recordingSessionStart: Date?
        var arrival: Date?
        var departure: Date?
        var lat: Double
        var lon: Double
        var acc: Double
        var receivedAt: Date
    }

    var version = 1
    var timeZone: String
    var routes: [Route]
    var visits: [Visit]? = nil
}

// Truth only lists stays. Trips are the observed intervals between consecutive stays.
// `unknown` windows are excluded from scoring (for example a period you cannot recall).
struct ReplayTruth: Codable {
    struct Window: Codable {
        var start: String
        var end: String
        var label: String?
    }

    var timeZone: String
    var stays: [Window]
    var unknown: [Window]? = nil
}

struct CLIError: LocalizedError {
    let message: String
    let code: Int32

    init(_ message: String, code: Int32 = 1) {
        self.message = message
        self.code = code
    }

    var errorDescription: String? { message }
}

// MARK: - Entry point

@main
struct TripReplay {
    @MainActor
    static func main() {
        do {
            try run(Array(CommandLine.arguments.dropFirst()))
        } catch let error as CLIError {
            FileHandle.standardError.write(Data("error: \(error.message)\n".utf8))
            exit(error.code)
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run(_ args: [String]) throws {
        switch args.first {
        case "export" where args.count == 3 || (args.count == 5 && args[3] == "--shift-days"):
            let shiftDays: Int
            if args.count == 5 {
                guard let parsed = Int(args[4]) else {
                    throw CLIError("invalid --shift-days value '\(args[4])'; expected an integer", code: 2)
                }
                shiftDays = parsed
            } else {
                shiftDays = 0
            }
            try export(store: URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[2]), shiftDays: shiftDays)
        case "template" where args.count == 3:
            try template(trace: URL(fileURLWithPath: args[1]), truth: URL(fileURLWithPath: args[2]))
        case "show" where args.count == 2 || args.count == 3:
            try show(trace: URL(fileURLWithPath: args[1]), day: args.count == 3 ? args[2] : nil)
        case "eval":
            var pairs = Array(args.dropFirst())
            var maxErrors: Int?
            if let first = pairs.first, first == "--max-errors" {
                guard pairs.count >= 2, let limit = Int(pairs[1]), limit >= 0 else {
                    throw CLIError("invalid --max-errors value; expected a non-negative integer", code: 2)
                }
                maxErrors = limit
                pairs = Array(pairs.dropFirst(2))
            }
            guard pairs.count >= 2, pairs.count % 2 == 0 else { printUsageAndExit() }
            var total = Score()
            for index in stride(from: 0, to: pairs.count, by: 2) {
                let score = try evaluate(trace: URL(fileURLWithPath: pairs[index]),
                                         truth: URL(fileURLWithPath: pairs[index + 1]))
                total.add(score)
            }
            if pairs.count > 2 {
                print("\n== total")
                total.printSummary()
            }
            if let maxErrors, total.errors > maxErrors {
                throw CLIError("total ERRORS \(total.errors) exceeds --max-errors \(maxErrors)", code: 1)
            }
        case "self-test" where args.count == 1:
            try runSelfTests()
        default:
            printUsageAndExit()
        }
    }

    private static func printUsageAndExit() -> Never {
        FileHandle.standardError.write(Data("""
        usage:
          trip-replay export <store-dir> <trace.json> [--shift-days N]
          trip-replay template <trace.json> <truth.json>
          trip-replay show <trace.json> [yyyy-MM-dd]
          trip-replay eval [--max-errors N] <trace.json> <truth.json> [<trace.json> <truth.json> ...]
          trip-replay self-test

        """.utf8))
        exit(2)
    }
}

// MARK: - Export

extension TripReplay {
    @MainActor
    static func export(store: URL, to output: URL, shiftDays: Int = 0,
                       temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        let primary = store.appending(path: "routes.store")
        guard FileManager.default.fileExists(atPath: primary.path) else {
            throw CLIError("missing source store at \(primary.path)")
        }
        // Work on a private copy so the pulled database (and its WAL) is never modified.
        let copy = temporaryDirectory.appending(path: "trip-replay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        for name in ["routes.store", "routes.store-wal", "routes.store-shm"] {
            let source = store.appending(path: name)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: copy.appending(path: name))
            }
        }
        let container = try RouteStore.open(directory: copy)
        let visits = try container.mainContext.fetch(FetchDescriptor<RecordedVisit>(sortBy: [SortDescriptor(\.receivedAt)]))
        let routes = try container.mainContext.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt)]))
        let all = routes.flatMap(\.points)
        guard let origin = all.min(by: { $0.timestamp < $1.timestamp })?.coordinate
                ?? visits.first.map({ CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }) else {
            throw CLIError("store at \(primary.path) has no points to export")
        }
        let shift = TimeInterval(shiftDays) * 86_400
        let anonymizer = Anonymizer(origin: origin)
        let trace = ReplayTrace(timeZone: TimeZone.current.identifier, routes: routes.map { route in
            ReplayTrace.Route(
                id: route.id,
                startedAt: route.startedAt.addingTimeInterval(shift),
                isAutomatic: route.isAutomatic,
                automaticPauseAt: route.automaticPauseAt?.addingTimeInterval(shift),
                automaticSessionStart: route.automaticSessionStart?.addingTimeInterval(shift),
                previousAutomaticRouteID: route.previousAutomaticRouteID,
                endedAtRest: route.endedAtRest,
                isFinished: route.isFinished,
                points: route.points.sorted { $0.timestamp < $1.timestamp }.map { point in
                    let moved = anonymizer.map(point.coordinate)
                    return .init(t: point.timestamp.addingTimeInterval(shift), lat: moved.latitude, lon: moved.longitude,
                                 acc: point.accuracy, mode: point.travelMode, newSegment: point.startsNewSegment,
                                 run: point.startsRecordingRun, resumed: point.resumedAfterStationaryPause,
                                 excludesPreviousDistance: point.excludesPreviousDistance)
                }
            )
        }, visits: visits.map { visit in
            let moved = anonymizer.map(.init(latitude: visit.latitude, longitude: visit.longitude))
            return .init(sessionStart: visit.sessionStart.addingTimeInterval(shift), recordingSessionStart: visit.recordingSessionStart?.addingTimeInterval(shift),
                         arrival: visit.arrivalDate?.addingTimeInterval(shift),
                         departure: visit.departureDate?.addingTimeInterval(shift),
                         lat: moved.latitude, lon: moved.longitude, acc: visit.horizontalAccuracy,
                         receivedAt: visit.receivedAt.addingTimeInterval(shift))
        })
        try encoder().encode(trace).write(to: output, options: .atomic)
        print("exported \(routes.count) routes, \(all.count) points -> \(output.path)")
    }

    /// Applies a single SO(3) rotation on the unit sphere, moving `origin` to (0, 0)
    /// with a random compass heading. Great-circle distances and antimeridian crossings
    /// are preserved exactly.
    struct Anonymizer {
        private let r0: (Double, Double, Double)
        private let r1: (Double, Double, Double)
        private let r2: (Double, Double, Double)

        init(origin: CLLocationCoordinate2D, angle: Double = Double.random(in: 0..<(2 * .pi))) {
            let deg = Double.pi / 180
            let lat = origin.latitude * deg
            let lon = origin.longitude * deg
            let sinLat = sin(lat), cosLat = cos(lat)
            let sinLon = sin(lon), cosLon = cos(lon)

            // Basis at origin: u = radial (maps to +x), e = local east, n = local north.
            let u = (cosLat * cosLon, cosLat * sinLon, sinLat)
            let e = (-sinLon, cosLon, 0.0)
            let n = (-sinLat * cosLon, -sinLat * sinLon, cosLat)

            let c = cos(angle), s = sin(angle)
            r0 = u
            r1 = (c * e.0 - s * n.0, c * e.1 - s * n.1, c * e.2 - s * n.2)
            r2 = (s * e.0 + c * n.0, s * e.1 + c * n.1, s * e.2 + c * n.2)
        }

        func map(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
            let deg = Double.pi / 180
            let lat = coordinate.latitude * deg
            let lon = coordinate.longitude * deg
            let p = (cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
            let x = r0.0 * p.0 + r0.1 * p.1 + r0.2 * p.2
            let y = r1.0 * p.0 + r1.1 * p.1 + r1.2 * p.2
            let z = r2.0 * p.0 + r2.1 * p.1 + r2.2 * p.2
            let outLat = asin(min(1, max(-1, z))) / deg
            let outLon = atan2(y, x) / deg
            return CLLocationCoordinate2D(latitude: outLat, longitude: outLon)
        }
    }
}

// MARK: - Replay

struct PredictedTimeline {
    struct Item {
        enum Kind: String { case trip, stay, candidate, gap }
        let kind: Kind
        let interval: DateInterval
        var distance: Double = 0
        var detail = ""
        var sourceKey: String? = nil
    }

    var items: [Item]
    var observed: [DateInterval]
}

extension TripReplay {
    private static func isoFormatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }

    /// Decodes full-precision numeric timestamps (`timeIntervalSinceReferenceDate`)
    /// as well as ISO-8601 strings (with or without fractional seconds) for fixture compatibility.
    static func decoder() -> JSONDecoder {
        let fractional = isoFormatter(fractionalSeconds: true)
        let whole = isoFormatter(fractionalSeconds: false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let referenceSeconds = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: referenceSeconds)
            }
            let raw = try container.decode(String.self)
            if let date = fractional.date(from: raw) ?? whole.date(from: raw) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid timestamp: \(raw)")
        }
        return decoder
    }

    /// Encodes `Date` with full Double precision (`timeIntervalSinceReferenceDate`) so
    /// sub-millisecond gaps near `LocationSampling.maximumGap` never flip during round-trip.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    @MainActor
    static func predict(_ trace: ReplayTrace) throws -> PredictedTimeline {
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        var observed: [DateInterval] = []
        for source in trace.routes {
            let route = RecordedRoute(startedAt: source.startedAt)
            route.id = source.id
            route.isAutomatic = source.isAutomatic
            route.automaticPauseAt = source.automaticPauseAt
            route.automaticSessionStart = source.automaticSessionStart
            route.previousAutomaticRouteID = source.previousAutomaticRouteID
            route.endedAtRest = source.endedAtRest
            route.isFinished = source.isFinished
            context.insert(route)
            var previous: Date?
            var spanStart: Date?
            for item in source.points.sorted(by: { $0.t < $1.t }) {
                let location = CLLocation(coordinate: .init(latitude: item.lat, longitude: item.lon), altitude: 0,
                                          horizontalAccuracy: item.acc, verticalAccuracy: -1, timestamp: item.t)
                let point = RoutePoint(location: location, mode: TravelMode(rawValue: item.mode) ?? .unknown,
                                       startsNewSegment: item.newSegment, startsRecordingRun: item.run, route: route)
                point.resumedAfterStationaryPause = item.resumed
                point.excludesPreviousDistance = item.excludesPreviousDistance
                context.insert(point)
                route.pointCount += 1
                if let last = previous, item.run == true || item.t.timeIntervalSince(last) > LocationSampling.maximumGap {
                    if let start = spanStart { observed.append(DateInterval(start: start, end: last)) }
                    spanStart = item.t
                } else if spanStart == nil { spanStart = item.t }
                previous = item.t
            }
            if let start = spanStart, let last = previous { observed.append(DateInterval(start: start, end: last)) }
        }
        try context.save()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: trace.timeZone) ?? .current
        let routes = try context.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt)]))
        for item in trace.visits ?? [] {
            try RecordedVisit.receive(arrival: item.arrival ?? .distantPast, departure: item.departure ?? .distantFuture,
                coordinate: .init(latitude: item.lat, longitude: item.lon), accuracy: item.acc, receivedAt: item.receivedAt,
                sessionStart: item.sessionStart ?? .distantPast, recordingSessionStart: item.recordingSessionStart, in: context)
        }
        let visits = try context.fetch(FetchDescriptor<RecordedVisit>())
        let review = RouteReview(archive: routes, visits: visits, calendar: calendar)

        var items: [PredictedTimeline.Item] = []
        var gapKeys = Set<String>()
        for day in review.days {
            for entry in day.entries {
                let interval = DateInterval(start: entry.startedAt, end: max(entry.startedAt, entry.endedAt))
                let sourceKey = entry.memoryKey?.value ?? entry.journalKey
                if let stay = entry.stay {
                    let candidate = stay.isCandidate == true || (stay.isInferred == true && stay.visitName == nil) ||
                        entry.memoryKey?.value.contains("pause") == true
                    items.append(.init(kind: candidate ? .candidate : .stay, interval: interval,
                                       detail: stay.isIntermediatePause == true ? "intermediate" : "",
                                       sourceKey: sourceKey))
                } else if entry.kind == .trip {
                    let distance = entry.segments.reduce(0) { $0 + $1.distanceMeters }
                    let modes = Set(entry.moves.map(\.mode.rawValue)).sorted().joined(separator: "+")
                    items.append(.init(kind: .trip, interval: interval, distance: distance, detail: modes,
                                       sourceKey: sourceKey))
                }
            }
            for gap in day.gaps where gapKeys.insert(gap.key.value).inserted {
                items.append(.init(kind: .gap, interval: gap.interval, distance: gap.endpointDistance ?? 0,
                                   sourceKey: gap.key.value))
            }
        }
        // A trip or stay crossing midnight appears once per day. Join only matching source entries.
        items.sort {
            if $0.interval.start != $1.interval.start { return $0.interval.start < $1.interval.start }
            if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
            return ($0.sourceKey ?? "") < ($1.sourceKey ?? "")
        }
        var joined: [PredictedTimeline.Item] = []
        for item in items {
            let midnight = calendar.startOfDay(for: item.interval.start)
            if item.kind != .gap, item.interval.start == midnight, let key = item.sourceKey,
               let index = joined.lastIndex(where: { $0.kind == item.kind && $0.sourceKey == key && $0.interval.end == midnight }) {
                let mergedModes = Set((joined[index].detail + "+" + item.detail)
                    .split(separator: "+").map(String.init)).sorted().joined(separator: "+")
                joined[index] = .init(kind: item.kind,
                                      interval: DateInterval(start: joined[index].interval.start, end: item.interval.end),
                                      distance: joined[index].distance + item.distance,
                                      detail: item.kind == .trip ? mergedModes : joined[index].detail,
                                      sourceKey: key)
                continue
            }
            joined.append(item)
        }
        return PredictedTimeline(items: joined, observed: IntervalMath.merge(observed))
    }
}

// MARK: - Interval utilities

enum IntervalMath {
    static func merge(_ intervals: [DateInterval]) -> [DateInterval] {
        var result: [DateInterval] = []
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if let last = result.last, interval.start <= last.end {
                result[result.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                result.append(interval)
            }
        }
        return result
    }

    static func overlap(_ a: DateInterval, _ b: DateInterval) -> TimeInterval {
        a.intersection(with: b)?.duration ?? 0
    }

    static func overlap(_ a: [DateInterval], _ b: [DateInterval]) -> TimeInterval {
        var total: TimeInterval = 0
        for lhs in a {
            for rhs in b { total += overlap(lhs, rhs) }
        }
        return total
    }

    static func subtract(_ excluded: [DateInterval], from interval: DateInterval) -> [DateInterval] {
        guard !excluded.isEmpty else { return [interval] }
        var pieces = [interval]
        for cut in excluded {
            var next: [DateInterval] = []
            for piece in pieces {
                if cut.end <= piece.start || cut.start >= piece.end {
                    next.append(piece)
                    continue
                }
                if piece.start < cut.start { next.append(DateInterval(start: piece.start, end: cut.start)) }
                if cut.end < piece.end { next.append(DateInterval(start: cut.end, end: piece.end)) }
            }
            pieces = next
        }
        return pieces
    }
}

// MARK: - Commands

extension TripReplay {
    static func formatter(_ timeZone: TimeZone, _ format: String = "yyyy-MM-dd HH:mm") -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }

    @MainActor
    static func show(trace url: URL, day: String?) throws {
        let trace = try decoder().decode(ReplayTrace.self, from: Data(contentsOf: url))
        let timeline = try predict(trace)
        let zone = TimeZone(identifier: trace.timeZone) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let stamp = formatter(zone, "MM-dd HH:mm:ss")
        let dayFormat = formatter(zone, "yyyy-MM-dd")
        var dayWindow: DateInterval?
        if let day {
            guard let start = dayFormat.date(from: day),
                  let window = calendar.dateInterval(of: .day, for: start) else {
                throw CLIError("invalid day '\(day)'; expected yyyy-MM-dd", code: 2)
            }
            dayWindow = window
        }
        var currentDay = ""
        var counts: [PredictedTimeline.Item.Kind: Int] = [:]
        for item in timeline.items {
            if let window = dayWindow {
                let overlaps = item.interval.duration > 0
                    ? (item.interval.start < window.end && item.interval.end > window.start)
                    : (window.start <= item.interval.start && item.interval.start < window.end)
                guard overlaps else { continue }
            }
            let heading = day ?? dayFormat.string(from: item.interval.start)
            if heading != currentDay {
                if !currentDay.isEmpty { print("") }
                print("== \(heading)")
                currentDay = heading
            }
            counts[item.kind, default: 0] += 1
            let minutes = Int((item.interval.duration / 60).rounded())
            let distance = item.distance > 0 ? String(format: " %.0fm", item.distance) : ""
            print("  \(item.kind.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(stamp.string(from: item.interval.start)) – \(stamp.string(from: item.interval.end)) \(minutes)min\(distance) \(item.detail)")
        }
        print("\nsummary: \(counts[.stay, default: 0]) stays, \(counts[.candidate, default: 0]) candidates, \(counts[.trip, default: 0]) trips, \(counts[.gap, default: 0]) gaps")
    }

    @MainActor
    static func template(trace url: URL, truth output: URL) throws {
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw CLIError("\(output.path) already exists; refusing to overwrite labels")
        }
        let trace = try decoder().decode(ReplayTrace.self, from: Data(contentsOf: url))
        let timeline = try predict(trace)
        let zone = TimeZone(identifier: trace.timeZone) ?? .current
        let format = formatter(zone)
        // Seed from predicted stays and long low-displacement gaps so labeling starts close to reality.
        var seeded: [(Date, ReplayTruth.Window)] = []
        for item in timeline.items {
            switch item.kind {
            case .stay, .candidate:
                seeded.append((item.interval.start, ReplayTruth.Window(
                    start: format.string(from: item.interval.start),
                    end: format.string(from: item.interval.end),
                    label: "CHECK: predicted \(item.kind.rawValue)"
                )))
            case .gap where item.interval.duration >= AutomaticTrips.shortStop && item.distance <= 250:
                seeded.append((item.interval.start, ReplayTruth.Window(
                    start: format.string(from: item.interval.start),
                    end: format.string(from: item.interval.end),
                    label: String(format: "CHECK: gap %.0fmin %.0fm (stay?)", item.interval.duration / 60, item.distance)
                )))
            default:
                break
            }
        }
        seeded.sort { $0.0 < $1.0 }
        let truth = ReplayTruth(timeZone: trace.timeZone, stays: seeded.map(\.1), unknown: [])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(truth).write(to: output, options: .atomic)
        print("wrote \(seeded.count) candidate stays to \(output.path). Edit them to match what really happened.")
    }

    @MainActor
    static func evaluate(trace traceURL: URL, truth truthURL: URL) throws -> Score {
        let trace = try decoder().decode(ReplayTrace.self, from: Data(contentsOf: traceURL))
        guard trace.routes.contains(where: { !$0.points.isEmpty }) else {
            throw CLIError("trace \(traceURL.lastPathComponent) contains no points")
        }
        let truth = try JSONDecoder().decode(ReplayTruth.self, from: Data(contentsOf: truthURL))
        let timeline = try predict(trace)
        let zone = TimeZone(identifier: truth.timeZone) ?? .current
        let score = try Score(timeline: timeline, truth: truth, zone: zone, sourceName: traceURL.lastPathComponent)
        print("== \(traceURL.lastPathComponent)")
        score.printSummary()
        return score
    }
}

// MARK: - Scoring

struct Score {
    static let minimumTripDuration: TimeInterval = 30

    private struct MaskedEvent {
        let original: DateInterval
        let pieces: [DateInterval]
        var group: Int = 0
        var kind: PredictedTimeline.Item.Kind? = nil
        var distance: Double = 0
        var detail: String = ""

        var duration: TimeInterval { pieces.reduce(0) { $0 + $1.duration } }
        var start: Date { pieces[0].start }
        var end: Date { pieces[pieces.count - 1].end }

        func overlap(with other: MaskedEvent) -> TimeInterval {
            IntervalMath.overlap(pieces, other.pieces)
        }

        func overlap(with intervals: [DateInterval]) -> TimeInterval {
            IntervalMath.overlap(pieces, intervals)
        }
    }

    var truthStays = 0, truthTrips = 0
    var predictedTrips = 0, predictedStays = 0, predictedCandidates = 0
    var splitTrips = 0, mergedTrips = 0, missedTrips = 0, falseTrips = 0
    var splitStays = 0, mergedStays = 0, missedStays = 0, falseStays = 0
    var gapRows = 0, spuriousGaps = 0, gapMinutes = 0.0, gapRowsInStay = 0, gapRowsInTrip = 0
    var startErrors: [Double] = [], endErrors: [Double] = []
    var notes: [String] = []

    init() {}

    init(timeline: PredictedTimeline, truth: ReplayTruth, zone: TimeZone, sourceName: String = "trace") throws {
        let formatMinute = TripReplay.formatter(zone, "yyyy-MM-dd HH:mm")
        let formatSecond = TripReplay.formatter(zone, "yyyy-MM-dd HH:mm:ss")
        func parse(_ text: String) -> Date? { formatSecond.date(from: text) ?? formatMinute.date(from: text) }
        func window(_ item: ReplayTruth.Window) throws -> DateInterval {
            guard let start = parse(item.start), let end = parse(item.end), start < end else {
                throw CLIError("bad window \(item.start) – \(item.end)")
            }
            return DateInterval(start: start, end: end)
        }
        let rawStays = try truth.stays.map(window).sorted { $0.start < $1.start }
        for (a, b) in zip(rawStays, rawStays.dropFirst()) where a.end > b.start {
            throw CLIError("overlapping truth stays at \(formatMinute.string(from: b.start))")
        }
        let unknown = IntervalMath.merge(try (truth.unknown ?? []).map(window))
        let mergedObserved = IntervalMath.merge(timeline.observed)
        guard let first = mergedObserved.first?.start, let last = mergedObserved.last?.end else {
            throw CLIError("\(sourceName) has no observed intervals")
        }

        let stamp = TripReplay.formatter(zone, "MM-dd HH:mm")
        func describe(_ event: MaskedEvent) -> String { "\(stamp.string(from: event.start))–\(stamp.string(from: event.end))" }

        // Keep each original truth or predicted event as a single identity with its non-`unknown` pieces
        // so an `unknown` hole in the middle of one event never double-counts errors.
        let activeObserved = mergedObserved.flatMap { IntervalMath.subtract(unknown, from: $0) }.filter { $0.duration > 0 }
        func observed(_ event: MaskedEvent) -> TimeInterval { event.overlap(with: activeObserved) }
        func mask(_ interval: DateInterval, item: PredictedTimeline.Item? = nil) -> MaskedEvent? {
            let pieces = IntervalMath.subtract(unknown, from: interval).filter { $0.duration > 0 }
            guard !pieces.isEmpty else { return nil }
            let total = interval.duration
            let kept = pieces.reduce(0) { $0 + $1.duration }
            let ratio = total > 0 ? kept / total : 1
            return MaskedEvent(original: interval, pieces: pieces, kind: item?.kind,
                               distance: (item?.distance ?? 0) * ratio, detail: item?.detail ?? "")
        }

        let activeStays = rawStays.compactMap { mask($0) }
        // Truth trips: derive boundaries only from stays that remain partially known so
        // stays fully hidden inside `unknown` cannot alter trip grouping or scores.
        // Apply the 30s observed-duration threshold per contiguous known piece on both sides.
        var bounds = [first] + activeStays.flatMap { [$0.start, $0.end] } + [last]
        bounds = bounds.map { min(max($0, first), last) }
        var trips: [MaskedEvent] = []
        var unrecordedTrips: [MaskedEvent] = []
        var tripGroup = 0
        for index in stride(from: 0, to: bounds.count - 1, by: 2) where bounds[index] < bounds[index + 1] {
            let rawInterval = DateInterval(start: bounds[index], end: bounds[index + 1])
            let pieces = IntervalMath.subtract(unknown, from: rawInterval).filter { $0.duration > 0 }
            for piece in pieces {
                let event = MaskedEvent(original: piece, pieces: [piece], group: tripGroup)
                if observed(event) >= Self.minimumTripDuration {
                    trips.append(event)
                } else if event.duration >= Self.minimumTripDuration {
                    unrecordedTrips.append(event)
                }
            }
            tripGroup += 1
        }

        let maskedItems = timeline.items.compactMap { mask($0.interval, item: $0) }
        let predictedTrips: [MaskedEvent] = maskedItems.compactMap { event in
            guard event.kind == .trip else { return nil }
            let qualifying = event.pieces.filter { IntervalMath.overlap([$0], activeObserved) >= Self.minimumTripDuration }
            guard !qualifying.isEmpty else { return nil }
            let total = event.original.duration
            let kept = qualifying.reduce(0) { $0 + $1.duration }
            let ratio = total > 0 ? kept / total : 1
            return MaskedEvent(original: event.original, pieces: qualifying, kind: .trip,
                               distance: event.distance * (event.duration > 0 ? kept / event.duration : ratio),
                               detail: event.detail)
        }
        let predictedStays = maskedItems.filter { $0.kind == .stay || $0.kind == .candidate }
        let gaps = maskedItems.filter { $0.kind == .gap }

        truthTrips = trips.count
        truthStays = activeStays.count
        self.predictedTrips = predictedTrips.count
        self.predictedStays = predictedStays.filter { $0.kind == .stay }.count
        predictedCandidates = predictedStays.filter { $0.kind == .candidate }.count

        func significantTripOverlap(_ a: MaskedEvent, _ b: MaskedEvent) -> Bool {
            let shared = a.overlap(with: b)
            let shorter = min(a.duration, b.duration)
            let floor = min(60, 0.5 * shorter)
            return shared >= floor && shared >= 0.2 * shorter
        }
        for trip in trips {
            let parts = predictedTrips.filter { significantTripOverlap($0, trip) }
            if parts.isEmpty { missedTrips += 1; notes.append("missed trip \(describe(trip))") }
            if parts.count > 1 { splitTrips += parts.count - 1; notes.append("trip \(describe(trip)) split into \(parts.count)") }
        }
        for predicted in predictedTrips {
            let covered = trips.filter { significantTripOverlap(predicted, $0) }
            let distinctGroups = Set(covered.map(\.group)).count
            if covered.isEmpty {
                falseTrips += 1
                notes.append(String(format: "false trip %@ (%.0fm %@)", describe(predicted), predicted.distance, predicted.detail))
            } else if distinctGroups > 1 {
                mergedTrips += distinctGroups - 1
                notes.append("predicted trip \(describe(predicted)) joins \(distinctGroups) trips")
            }
        }
        for stay in activeStays {
            let matches = predictedStays.filter { $0.overlap(with: stay) >= min(60, stay.duration * 0.1) }
            let covered = matches.reduce(0) { $0 + $1.overlap(with: stay) }
            if stay.duration > 0, covered >= 0.5 * stay.duration, let firstMatch = matches.first, let lastMatch = matches.last {
                if matches.count > 1 {
                    splitStays += matches.count - 1
                    notes.append("stay \(describe(stay)) split into \(matches.count)")
                }
                startErrors.append(abs(firstMatch.start.timeIntervalSince(stay.start)))
                endErrors.append(abs(lastMatch.end.timeIntervalSince(stay.end)))
            } else {
                missedStays += 1
                notes.append("missed stay \(describe(stay)) (covered \(Int(covered / 60))min)")
            }
        }
        for predicted in predictedStays {
            let matchedStays = activeStays.filter { $0.overlap(with: predicted) >= min(60, $0.duration * 0.2) }
            let shared = activeStays.reduce(0) { $0 + $1.overlap(with: predicted) }
            if shared < 0.5 * predicted.duration {
                falseStays += 1
                notes.append("false \(predicted.kind?.rawValue ?? "stay") \(describe(predicted))")
            } else if matchedStays.count > 1 {
                mergedStays += matchedStays.count - 1
                notes.append("predicted \(predicted.kind?.rawValue ?? "stay") \(describe(predicted)) merges \(matchedStays.count) stays")
            }
        }
        gapRows = gaps.count
        for gap in gaps {
            gapMinutes += gap.duration / 60
            let inStay = activeStays.reduce(0) { $0 + gap.overlap(with: $1) }
            let inTrip = trips.reduce(0) { $0 + gap.overlap(with: $1) }
            let inUnrecorded = unrecordedTrips.reduce(0) { $0 + gap.overlap(with: $1) }
            let coversUnrecorded = gap.duration > 0 && inUnrecorded >= 0.5 * gap.duration
            if coversUnrecorded {
                continue
            } else if inStay > 0 && inStay >= inTrip {
                gapRowsInStay += 1
                spuriousGaps += 1
            } else if inTrip > 0 {
                gapRowsInTrip += 1
                spuriousGaps += 1
            } else {
                spuriousGaps += 1
            }
        }
    }

    var errors: Int {
        splitTrips + mergedTrips + missedTrips + falseTrips +
            splitStays + mergedStays + missedStays + falseStays +
            spuriousGaps
    }

    mutating func add(_ other: Score) {
        truthStays += other.truthStays; truthTrips += other.truthTrips
        predictedTrips += other.predictedTrips; predictedStays += other.predictedStays
        predictedCandidates += other.predictedCandidates
        splitTrips += other.splitTrips; mergedTrips += other.mergedTrips
        missedTrips += other.missedTrips; falseTrips += other.falseTrips
        splitStays += other.splitStays; mergedStays += other.mergedStays
        missedStays += other.missedStays; falseStays += other.falseStays
        gapRows += other.gapRows; spuriousGaps += other.spuriousGaps; gapMinutes += other.gapMinutes
        gapRowsInStay += other.gapRowsInStay; gapRowsInTrip += other.gapRowsInTrip
        startErrors += other.startErrors; endErrors += other.endErrors
    }

    private func median(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "-" }
        let sorted = values.sorted()
        return String(format: "%.1fmin", (sorted[sorted.count / 2] + sorted[(sorted.count - 1) / 2]) / 2 / 60)
    }

    func printSummary() {
        print("truth: \(truthStays) stays, \(truthTrips) trips | predicted: \(predictedStays) stays + \(predictedCandidates) possible, \(predictedTrips) trips")
        print("trips: split \(splitTrips) | merged \(mergedTrips) | missed \(missedTrips) | false \(falseTrips)")
        print("stays: split \(splitStays) | merged \(mergedStays) | missed \(missedStays) | false \(falseStays) | edge err median start \(median(startErrors)) end \(median(endErrors))")
        print(String(format: "gaps:  total %d | spurious %d (%.0fmin; %d inside stays, %d inside trips)", gapRows, spuriousGaps, gapMinutes, gapRowsInStay, gapRowsInTrip))
        print("ERRORS \(errors)")
        for note in notes { print("  - \(note)") }
    }
}

// MARK: - Self-tests

extension TripReplay {
    @MainActor
    static func runSelfTests() throws {
        let zone = TimeZone(identifier: "Asia/Shanghai")!
        let fmt = formatter(zone, "yyyy-MM-dd HH:mm:ss")
        func date(_ s: String) -> Date { fmt.date(from: s)! }

        // 1a. Prefix `unknown` window subtracts only the unknown slice.
        do {
            let timeline = PredictedTimeline(
                items: [.init(kind: .trip, interval: DateInterval(start: date("2026-01-10 11:00:00"), end: date("2026-01-10 12:00:00")), distance: 5000)],
                observed: [DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 12:00:00"))]
            )
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [],
                                    unknown: [.init(start: "2026-01-10 09:00", end: "2026-01-10 11:00")])
            let score = try Score(timeline: timeline, truth: truth, zone: zone)
            precondition(score.truthTrips == 1 && score.falseTrips == 0 && score.errors == 0)
        }

        // 1b. Interior `unknown` hole inside one stay and one gap counts each original event once.
        do {
            let span = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 12:00:00"))
            let timeline = PredictedTimeline(
                items: [.init(kind: .gap, interval: span, distance: 5)],
                observed: [DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 09:01:00")),
                           DateInterval(start: date("2026-01-10 11:59:00"), end: date("2026-01-10 12:00:00"))]
            )
            let truth = ReplayTruth(timeZone: zone.identifier,
                                    stays: [.init(start: "2026-01-10 09:00", end: "2026-01-10 12:00")],
                                    unknown: [.init(start: "2026-01-10 10:00", end: "2026-01-10 11:00")])
            let score = try Score(timeline: timeline, truth: truth, zone: zone)
            precondition(score.truthStays == 1 && score.missedStays == 1 && score.gapRows == 1 && score.spuriousGaps == 1 && score.gapRowsInStay == 1 && score.errors == 2)
        }

        // 1c. Separate predictions on either side of an `unknown` gap are not penalized as a split trip,
        // and a single prediction spanning an `unknown` hole is not penalized as a merged trip.
        do {
            let firstTrip = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 10:00:00"))
            let secondTrip = DateInterval(start: date("2026-01-10 11:00:00"), end: date("2026-01-10 12:00:00"))
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [],
                                    unknown: [.init(start: "2026-01-10 10:00", end: "2026-01-10 11:00")])
            let twoTrips = PredictedTimeline(
                items: [.init(kind: .trip, interval: firstTrip, distance: 3000),
                        .init(kind: .trip, interval: secondTrip, distance: 3000)],
                observed: [firstTrip, secondTrip]
            )
            let splitScore = try Score(timeline: twoTrips, truth: truth, zone: zone)
            precondition(splitScore.splitTrips == 0 && splitScore.mergedTrips == 0 && splitScore.errors == 0)

            let oneTrip = PredictedTimeline(
                items: [.init(kind: .trip, interval: DateInterval(start: firstTrip.start, end: secondTrip.end), distance: 6000)],
                observed: [firstTrip, secondTrip]
            )
            let mergeScore = try Score(timeline: oneTrip, truth: truth, zone: zone)
            precondition(mergeScore.splitTrips == 0 && mergeScore.mergedTrips == 0 && mergeScore.errors == 0)

            // Adding a stay completely hidden inside the `unknown` window must not change the score.
            let hiddenStayTruth = ReplayTruth(timeZone: zone.identifier,
                                              stays: [.init(start: "2026-01-10 10:15", end: "2026-01-10 10:45")],
                                              unknown: truth.unknown)
            let hiddenStayScore = try Score(timeline: oneTrip, truth: hiddenStayTruth, zone: zone)
            precondition(hiddenStayScore.splitTrips == mergeScore.splitTrips &&
                         hiddenStayScore.mergedTrips == mergeScore.mergedTrips &&
                         hiddenStayScore.errors == mergeScore.errors)

            // Two 20s known halves on either side of a 1-minute `unknown` window must be filtered
            // consistently per contiguous known piece on both truth and predicted sides.
            let left20s = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 09:00:20"))
            let right20s = DateInterval(start: date("2026-01-10 09:01:20"), end: date("2026-01-10 09:01:40"))
            let shortSplitTimeline = PredictedTimeline(
                items: [.init(kind: .trip, interval: DateInterval(start: left20s.start, end: right20s.end), distance: 120)],
                observed: [left20s, right20s]
            )
            let shortSplitTruth = ReplayTruth(timeZone: zone.identifier, stays: [],
                                              unknown: [.init(start: "2026-01-10 09:00:20", end: "2026-01-10 09:01:20")])
            let shortSplitScore = try Score(timeline: shortSplitTimeline, truth: shortSplitTruth, zone: zone)
            precondition(shortSplitScore.truthTrips == 0 && shortSplitScore.predictedTrips == 0 &&
                         shortSplitScore.falseTrips == 0 && shortSplitScore.errors == 0)
        }

        // 1d. A 1-minute unrecorded interval between two stays must not mask a 2-hour gap overlapping stays.
        do {
            let full = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 11:00:00"))
            let timeline = PredictedTimeline(
                items: [.init(kind: .gap, interval: full, distance: 10)],
                observed: [DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 09:01:00")),
                           DateInterval(start: date("2026-01-10 10:59:00"), end: date("2026-01-10 11:00:00"))]
            )
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [
                .init(start: "2026-01-10 09:00", end: "2026-01-10 10:45"),
                .init(start: "2026-01-10 10:46", end: "2026-01-10 11:00")
            ])
            let score = try Score(timeline: timeline, truth: truth, zone: zone)
            precondition(score.gapRows == 1 && score.spuriousGaps == 1 && score.gapRowsInStay == 1)
        }

        // 2a. Short 45s continuous trip matches consistently on both sides.
        do {
            let span = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 09:00:45"))
            let timeline = PredictedTimeline(
                items: [.init(kind: .trip, interval: span, distance: 60)],
                observed: [span]
            )
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [])
            let score = try Score(timeline: timeline, truth: truth, zone: zone)
            precondition(score.truthTrips == 1 && score.predictedTrips == 1 && score.falseTrips == 0 && score.errors == 0)
        }

        // 2b. Gapped manual trip with only 20s total observed motion is filtered consistently on both sides.
        do {
            let first10s = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 09:00:10"))
            let last10s = DateInterval(start: date("2026-01-10 09:02:10"), end: date("2026-01-10 09:02:20"))
            let fullSpan = DateInterval(start: first10s.start, end: last10s.end)
            let timeline = PredictedTimeline(
                items: [.init(kind: .trip, interval: fullSpan, distance: 40)],
                observed: [first10s, last10s]
            )
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [])
            let score = try Score(timeline: timeline, truth: truth, zone: zone)
            precondition(score.truthTrips == 0 && score.predictedTrips == 0 && score.falseTrips == 0 && score.errors == 0)
        }

        // 3. Overlapping observed intervals merge cleanly so a stay and second trip after a nested interval both score.
        do {
            let full = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 12:00:00"))
            let nested = DateInterval(start: date("2026-01-10 09:10:00"), end: date("2026-01-10 09:15:00"))
            precondition(IntervalMath.merge([full, nested]) == [full])
            let trip1 = DateInterval(start: date("2026-01-10 09:00:00"), end: date("2026-01-10 10:00:00"))
            let stay = DateInterval(start: date("2026-01-10 10:00:00"), end: date("2026-01-10 11:00:00"))
            let trip2 = DateInterval(start: date("2026-01-10 11:00:00"), end: date("2026-01-10 12:00:00"))
            let timeline = PredictedTimeline(
                items: [
                    .init(kind: .trip, interval: trip1, distance: 5000),
                    .init(kind: .stay, interval: stay),
                    .init(kind: .trip, interval: trip2, distance: 5000)
                ],
                observed: [full, nested]
            )
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [.init(start: "2026-01-10 10:00", end: "2026-01-10 11:00")])
            let score = try Score(timeline: timeline, truth: truth, zone: zone)
            precondition(score.truthTrips == 2 && score.predictedTrips == 2 && score.falseTrips == 0 && score.errors == 0)
        }

        // 4. Empty observed timeline throws an error instead of returning zero errors.
        do {
            let timeline = PredictedTimeline(items: [], observed: [])
            let truth = ReplayTruth(timeZone: zone.identifier, stays: [.init(start: "2026-01-10 09:00", end: "2026-01-10 10:00")])
            var threw = false
            do { _ = try Score(timeline: timeline, truth: truth, zone: zone) } catch { threw = true }
            precondition(threw)
        }

        // 5. Spherical anonymizer preserves great-circle distances across the ±180° antimeridian and high latitudes.
        do {
            let a = CLLocationCoordinate2D(latitude: 60.0, longitude: 179.999)
            let b = CLLocationCoordinate2D(latitude: 60.0, longitude: -179.999)
            let c = CLLocationCoordinate2D(latitude: 10.0, longitude: -175.0)
            let anonymizer = Anonymizer(origin: a, angle: 1.23)
            let ma = anonymizer.map(a), mb = anonymizer.map(b), mc = anonymizer.map(c)
            precondition(CLLocationCoordinate2DIsValid(ma) && CLLocationCoordinate2DIsValid(mb) && CLLocationCoordinate2DIsValid(mc))
            let origAB = CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
            let rotAB = CLLocation(latitude: ma.latitude, longitude: ma.longitude).distance(from: CLLocation(latitude: mb.latitude, longitude: mb.longitude))
            precondition(abs(origAB - rotAB) < 1.0)
            let origAC = CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            let rotAC = CLLocation(latitude: ma.latitude, longitude: ma.longitude).distance(from: CLLocation(latitude: mc.latitude, longitude: mc.longitude))
            precondition(abs(origAC - rotAC) / origAC < 0.005)
        }

        // 6. Full-precision timestamp round-trip preserves sub-millisecond `maximumGap` boundary decisions,
        // while decoding still accepts ISO-8601 strings (whole and fractional seconds).
        do {
            let t0 = Date(timeIntervalSince1970: 1_768_000_000.0)
            let tOver = Date(timeIntervalSince1970: 1_768_000_090.0002)
            let tExact = Date(timeIntervalSince1970: 1_768_000_090.0)
            func makePoint(_ id: Int, _ t: Date) -> LocationPoint<Int> {
                LocationPoint(id: id, timestamp: t, coordinate: .init(latitude: 0, longitude: 0),
                              accuracy: 5, mode: .walking, startsNewSegment: false,
                              startsRecordingRun: false, resumedAfterStationaryPause: nil)
            }
            precondition(!makePoint(1, tOver).continuesObservation(after: makePoint(0, t0)))
            precondition(makePoint(2, tExact).continuesObservation(after: makePoint(0, t0)))
            let sample = ReplayTrace(timeZone: zone.identifier, routes: [
                .init(id: UUID(), startedAt: t0, isAutomatic: true, isFinished: true, points: [
                    .init(t: t0, lat: 0, lon: 0, acc: 5, mode: "walking", newSegment: true),
                    .init(t: tOver, lat: 0, lon: 0.001, acc: 5, mode: "walking", newSegment: false),
                    .init(t: tExact, lat: 0, lon: 0.001, acc: 5, mode: "walking", newSegment: false)
                ])
            ])
            let data = try encoder().encode(sample)
            let roundTripped = try decoder().decode(ReplayTrace.self, from: data)
            let p0 = makePoint(0, roundTripped.routes[0].points[0].t)
            let pOver = makePoint(1, roundTripped.routes[0].points[1].t)
            let pExact = makePoint(2, roundTripped.routes[0].points[2].t)
            precondition(!pOver.continuesObservation(after: p0))
            precondition(pExact.continuesObservation(after: p0))
            let wholeJSON = Data("{\"version\":1,\"timeZone\":\"UTC\",\"routes\":[{\"id\":\"\(UUID().uuidString)\",\"startedAt\":\"2026-01-10T00:00:00Z\",\"isFinished\":true,\"points\":[]}]}".utf8)
            _ = try decoder().decode(ReplayTrace.self, from: wholeJSON)
            let fracJSON = Data("{\"version\":1,\"timeZone\":\"UTC\",\"routes\":[{\"id\":\"\(UUID().uuidString)\",\"startedAt\":\"2026-01-10T00:00:00.250Z\",\"isFinished\":true,\"points\":[]}]}".utf8)
            _ = try decoder().decode(ReplayTrace.self, from: fracJSON)
        }

        // 7. Two independent routes crossing midnight simultaneously stay distinct and join their own halves.
        do {
            let r1 = UUID(), r2 = UUID()
            let tA0 = date("2026-01-10 23:50:00"), tA1 = date("2026-01-11 00:10:00")
            let tB0 = date("2026-01-10 23:55:00"), tB1 = date("2026-01-11 00:15:00")
            func walk(_ start: Date, _ end: Date, lat: Double) -> [ReplayTrace.Point] {
                var pts: [ReplayTrace.Point] = []
                var cur = start
                var step = 0
                while cur <= end {
                    pts.append(.init(t: cur, lat: lat, lon: Double(step) * 0.0005, acc: 5, mode: "walking",
                                     newSegment: step == 0, run: step == 0))
                    cur = cur.addingTimeInterval(60)
                    step += 1
                }
                return pts
            }
            let trace = ReplayTrace(timeZone: zone.identifier, routes: [
                .init(id: r1, startedAt: tA0, isAutomatic: false, isFinished: true, points: walk(tA0, tA1, lat: 0)),
                .init(id: r2, startedAt: tB0, isAutomatic: false, isFinished: true, points: walk(tB0, tB1, lat: 0.05))
            ])
            let timeline = try predict(trace)
            let trips = timeline.items.filter { $0.kind == .trip }
            precondition(trips.count == 2)
            precondition(trips[0].interval.start == tA0 && trips[0].interval.end == tA1)
            precondition(trips[1].interval.start == tB0 && trips[1].interval.end == tB1)
        }

        // 8. Empty store export throws and cleans up its temporary copy in an isolated parent directory.
        do {
            let dir = FileManager.default.temporaryDirectory.appending(path: "trip-replay-empty-\(UUID().uuidString)")
            let scratch = dir.appending(path: "scratch")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            _ = try RouteStore.open(directory: dir)
            var threw = false
            do {
                try export(store: dir, to: dir.appending(path: "out.json"), temporaryDirectory: scratch)
            } catch {
                threw = true
            }
            precondition(threw)
            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
            precondition(remaining.isEmpty)

            let store = try RouteStore.open(directory: dir)
            let arrival = date("2026-01-10 09:00:00")
            let received = arrival.addingTimeInterval(300)
            try RecordedVisit.receive(arrival: arrival, departure: .distantFuture,
                                      coordinate: .init(latitude: 1, longitude: 2), accuracy: 25,
                                      receivedAt: received, sessionStart: arrival, in: store.mainContext)
            let output = dir.appending(path: "visits.json")
            try export(store: dir, to: output, shiftDays: 1, temporaryDirectory: scratch)
            let trace = try decoder().decode(ReplayTrace.self, from: Data(contentsOf: output))
            let visit = trace.visits!.first!
            precondition(trace.routes.isEmpty && abs(visit.lat) < 1e-8 && abs(visit.lon) < 1e-8)
            precondition(visit.arrival == arrival.addingTimeInterval(86_400) && visit.departure == nil)
            precondition(visit.receivedAt == received.addingTimeInterval(86_400))
            var closed = visit
            closed.departure = visit.arrival!.addingTimeInterval(3600)
            closed.receivedAt = closed.departure!
            var callbacks = trace
            callbacks.visits = [visit, closed, closed]
            let predicted = try predict(callbacks)
            precondition(predicted.items.filter { $0.kind == .stay }.count == 1)

        }

        print("Passed TripReplay self-tests.")
    }
}
