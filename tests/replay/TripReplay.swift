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

    var version = 1
    var timeZone: String
    var routes: [Route]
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

// MARK: - Entry point

@main
struct TripReplay {
    @MainActor
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        switch args.first {
        case "export" where args.count == 3 || (args.count == 5 && args[3] == "--shift-days"):
            let shiftDays = args.count == 5 ? (Int(args[4]) ?? 0) : 0
            try export(store: URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[2]), shiftDays: shiftDays)
        case "template" where args.count == 3:
            try template(trace: URL(fileURLWithPath: args[1]), truth: URL(fileURLWithPath: args[2]))
        case "show" where args.count == 2 || args.count == 3:
            try show(trace: URL(fileURLWithPath: args[1]), day: args.count == 3 ? args[2] : nil)
        case "eval":
            var pairs = Array(args.dropFirst())
            var maxErrors: Int?
            if pairs.count >= 2, pairs[0] == "--max-errors", let limit = Int(pairs[1]) {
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
                FileHandle.standardError.write(Data("error: total ERRORS \(total.errors) exceeds --max-errors \(maxErrors)\n".utf8))
                exit(1)
            }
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

        """.utf8))
        exit(2)
    }
}

// MARK: - Export

extension TripReplay {
    @MainActor
    static func export(store: URL, to output: URL, shiftDays: Int = 0) throws {
        // Work on a private copy so the pulled database (and its WAL) is never modified.
        let copy = FileManager.default.temporaryDirectory.appending(path: "trip-replay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        for name in ["routes.store", "routes.store-wal", "routes.store-shm"] {
            let source = store.appending(path: name)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: copy.appending(path: name))
            }
        }
        let schema = Schema([RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self])
        let container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, url: copy.appending(path: "routes.store"), cloudKitDatabase: .none)
        ])
        let routes = try container.mainContext.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt)]))
        let all = routes.flatMap(\.points)
        guard let origin = all.min(by: { $0.timestamp < $1.timestamp }) else {
            print("store has no points"); return
        }
        let shift = TimeInterval(shiftDays) * 86_400
        let anonymizer = Anonymizer(origin: origin.coordinate)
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
                                 run: point.startsRecordingRun, resumed: point.resumedAfterStationaryPause)
                }
            )
        })
        try encoder().encode(trace).write(to: output)
        print("exported \(routes.count) routes, \(all.count) points -> \(output.path)")
    }

    /// Moves the trace to the equator with a random rotation. Distances between
    /// nearby points are preserved, so the segmentation sees the same geometry.
    struct Anonymizer {
        let origin: CLLocationCoordinate2D
        let angle = Double.random(in: 0..<(2 * .pi))
        private let radius = 6_371_000.0

        func map(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
            let radians = Double.pi / 180
            let east = (coordinate.longitude - origin.longitude) * radians * cos(origin.latitude * radians) * radius
            let north = (coordinate.latitude - origin.latitude) * radians * radius
            let x = east * cos(angle) - north * sin(angle)
            let y = east * sin(angle) + north * cos(angle)
            return CLLocationCoordinate2D(latitude: y / radius / radians, longitude: x / radius / radians)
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
    }

    var items: [Item]
    var observed: [DateInterval]
}

extension TripReplay {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    @MainActor
    static func predict(_ trace: ReplayTrace) throws -> PredictedTimeline {
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self,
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
            for item in source.points {
                let location = CLLocation(coordinate: .init(latitude: item.lat, longitude: item.lon), altitude: 0,
                                          horizontalAccuracy: item.acc, verticalAccuracy: -1, timestamp: item.t)
                let point = RoutePoint(location: location, mode: TravelMode(rawValue: item.mode) ?? .unknown,
                                       startsNewSegment: item.newSegment, startsRecordingRun: item.run, route: route)
                point.resumedAfterStationaryPause = item.resumed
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
        let review = RouteReview(routes: routes, calendar: calendar)

        var items: [PredictedTimeline.Item] = []
        var gapKeys = Set<String>()
        for day in review.days {
            for entry in day.entries {
                let interval = DateInterval(start: entry.startedAt, end: max(entry.startedAt, entry.endedAt))
                if let stay = entry.stay {
                    let candidate = stay.isCandidate == true || (stay.isInferred == true && stay.visitName == nil) ||
                        entry.memoryKey?.value.contains("pause") == true
                    items.append(.init(kind: candidate ? .candidate : .stay, interval: interval,
                                       detail: stay.isIntermediatePause == true ? "intermediate" : ""))
                } else if entry.kind == .trip {
                    let distance = entry.segments.reduce(0) { $0 + $1.distanceMeters }
                    let modes = Set(entry.moves.map(\.mode.rawValue)).sorted().joined(separator: "+")
                    items.append(.init(kind: .trip, interval: interval, distance: distance, detail: modes))
                }
            }
            for gap in day.gaps where gapKeys.insert(gap.key.value).inserted {
                items.append(.init(kind: .gap, interval: gap.interval, distance: gap.endpointDistance ?? 0))
            }
        }
        // A trip or stay crossing midnight appears once per day. Join touching pieces of the same kind.
        items.sort { $0.interval.start == $1.interval.start ? $0.kind.rawValue < $1.kind.rawValue : $0.interval.start < $1.interval.start }
        var joined: [PredictedTimeline.Item] = []
        for item in items {
            if let index = joined.lastIndex(where: { $0.kind == item.kind }), item.kind != .gap,
               let midnight = Optional(calendar.startOfDay(for: item.interval.start)),
               joined[index].interval.end == midnight, item.interval.start == midnight {
                joined[index] = .init(kind: item.kind, interval: DateInterval(start: joined[index].interval.start, end: item.interval.end),
                                      distance: joined[index].distance + item.distance, detail: joined[index].detail)
                continue
            }
            joined.append(item)
        }
        return PredictedTimeline(items: joined, observed: observed.sorted { $0.start < $1.start })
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
        let stamp = formatter(zone, "MM-dd HH:mm:ss")
        let dayFormat = formatter(zone, "yyyy-MM-dd")
        var currentDay = ""
        var counts: [PredictedTimeline.Item.Kind: Int] = [:]
        for item in timeline.items where day == nil || dayFormat.string(from: item.interval.start) == day {
            let itemDay = dayFormat.string(from: item.interval.start)
            if itemDay != currentDay {
                if !currentDay.isEmpty { print("") }
                print("== \(itemDay)")
                currentDay = itemDay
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
            print("\(output.path) already exists; refusing to overwrite labels"); exit(1)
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
        try encoder.encode(truth).write(to: output)
        print("wrote \(seeded.count) candidate stays to \(output.path). Edit them to match what really happened.")
    }

    @MainActor
    static func evaluate(trace traceURL: URL, truth truthURL: URL) throws -> Score {
        let trace = try decoder().decode(ReplayTrace.self, from: Data(contentsOf: traceURL))
        let truth = try JSONDecoder().decode(ReplayTruth.self, from: Data(contentsOf: truthURL))
        let timeline = try predict(trace)
        let zone = TimeZone(identifier: truth.timeZone) ?? .current
        let score = try Score(timeline: timeline, truth: truth, zone: zone)
        print("== \(traceURL.lastPathComponent)")
        score.printSummary()
        return score
    }
}

// MARK: - Scoring

struct Score {
    var truthStays = 0, truthTrips = 0
    var predictedTrips = 0, predictedStays = 0, predictedCandidates = 0
    var splitTrips = 0, mergedTrips = 0, missedTrips = 0, falseTrips = 0
    var splitStays = 0, mergedStays = 0, missedStays = 0, falseStays = 0
    var gapRows = 0, spuriousGaps = 0, gapMinutes = 0.0, gapRowsInStay = 0, gapRowsInTrip = 0
    var startErrors: [Double] = [], endErrors: [Double] = []
    var notes: [String] = []

    init() {}

    init(timeline: PredictedTimeline, truth: ReplayTruth, zone: TimeZone) throws {
        let format = TripReplay.formatter(zone)
        func window(_ item: ReplayTruth.Window) throws -> DateInterval {
            guard let start = format.date(from: item.start), let end = format.date(from: item.end), start < end else {
                throw NSError(domain: "TripReplay", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad window \(item.start) – \(item.end)"])
            }
            return DateInterval(start: start, end: end)
        }
        let stays = try truth.stays.map(window).sorted { $0.start < $1.start }
        for (a, b) in zip(stays, stays.dropFirst()) where a.end > b.start {
            throw NSError(domain: "TripReplay", code: 2, userInfo: [NSLocalizedDescriptionKey: "overlapping truth stays at \(format.string(from: b.start))"])
        }
        let unknown = try (truth.unknown ?? []).map(window)
        let stamp = TripReplay.formatter(zone, "MM-dd HH:mm")
        func describe(_ interval: DateInterval) -> String { "\(stamp.string(from: interval.start))–\(stamp.string(from: interval.end))" }
        func overlap(_ a: DateInterval, _ b: DateInterval) -> TimeInterval { a.intersection(with: b)?.duration ?? 0 }
        func observed(_ interval: DateInterval) -> TimeInterval { timeline.observed.reduce(0) { $0 + overlap($1, interval) } }
        func excluded(_ interval: DateInterval) -> Bool { unknown.contains { overlap($0, interval) >= interval.duration / 2 } }

        guard let first = timeline.observed.first?.start, let last = timeline.observed.last?.end else { return }
        // Truth trips: intervals between consecutive stays. Split into observed vs unrecorded.
        var bounds = [first] + stays.flatMap { [$0.start, $0.end] } + [last]
        bounds = bounds.map { min(max($0, first), last) }
        var trips: [DateInterval] = []
        var unrecordedTrips: [DateInterval] = []
        for index in stride(from: 0, to: bounds.count - 1, by: 2) where bounds[index] < bounds[index + 1] {
            let trip = DateInterval(start: bounds[index], end: bounds[index + 1])
            guard !excluded(trip) else { continue }
            if observed(trip) >= 60 { trips.append(trip) }
            else if trip.duration >= 60 { unrecordedTrips.append(trip) }
        }
        let activeStays = stays.filter { !excluded($0) }
        let predictedTrips = timeline.items.filter { $0.kind == .trip && !excluded($0.interval) }
        let predictedStays = timeline.items.filter { ($0.kind == .stay || $0.kind == .candidate) && !excluded($0.interval) }
        let gaps = timeline.items.filter { $0.kind == .gap && !excluded($0.interval) }
        truthTrips = trips.count
        truthStays = activeStays.count
        self.predictedTrips = predictedTrips.count
        self.predictedStays = predictedStays.filter { $0.kind == .stay }.count
        predictedCandidates = predictedStays.filter { $0.kind == .candidate }.count

        func significantTripOverlap(_ a: DateInterval, _ b: DateInterval) -> Bool {
            let shared = overlap(a, b)
            return shared >= 60 && shared >= 0.2 * min(a.duration, b.duration)
        }
        for trip in trips {
            let parts = predictedTrips.filter { significantTripOverlap($0.interval, trip) }
            if parts.isEmpty { missedTrips += 1; notes.append("missed trip \(describe(trip))") }
            if parts.count > 1 { splitTrips += parts.count - 1; notes.append("trip \(describe(trip)) split into \(parts.count)") }
        }
        for predicted in predictedTrips {
            let covered = trips.filter { significantTripOverlap(predicted.interval, $0) }
            if covered.isEmpty {
                falseTrips += 1
                notes.append(String(format: "false trip %@ (%.0fm %@)", describe(predicted.interval), predicted.distance, predicted.detail))
            } else if covered.count > 1 {
                mergedTrips += covered.count - 1
                notes.append("predicted trip \(describe(predicted.interval)) joins \(covered.count) trips")
            }
        }
        for stay in activeStays {
            let matches = predictedStays.filter { overlap($0.interval, stay) >= min(60, stay.duration * 0.1) }
            let covered = matches.reduce(0) { $0 + overlap($1.interval, stay) }
            if stay.duration > 0, covered >= 0.5 * stay.duration, let firstMatch = matches.first, let lastMatch = matches.last {
                if matches.count > 1 {
                    splitStays += matches.count - 1
                    notes.append("stay \(describe(stay)) split into \(matches.count)")
                }
                startErrors.append(abs(firstMatch.interval.start.timeIntervalSince(stay.start)))
                endErrors.append(abs(lastMatch.interval.end.timeIntervalSince(stay.end)))
            } else {
                missedStays += 1
                notes.append("missed stay \(describe(stay)) (covered \(Int(covered / 60))min)")
            }
        }
        for predicted in predictedStays {
            let matchedStays = activeStays.filter { overlap($0, predicted.interval) >= min(60, $0.duration * 0.2) }
            let shared = activeStays.reduce(0) { $0 + overlap($1, predicted.interval) }
            if shared < 0.5 * predicted.interval.duration {
                falseStays += 1
                notes.append("false \(predicted.kind.rawValue) \(describe(predicted.interval))")
            } else if matchedStays.count > 1 {
                mergedStays += matchedStays.count - 1
                notes.append("predicted \(predicted.kind.rawValue) \(describe(predicted.interval)) merges \(matchedStays.count) stays")
            }
        }
        gapRows = gaps.count
        for gap in gaps {
            gapMinutes += gap.interval.duration / 60
            let middle = gap.interval.start.addingTimeInterval(gap.interval.duration / 2)
            let coversUnrecorded = unrecordedTrips.contains { overlap($0, gap.interval) >= 0.5 * min($0.duration, gap.interval.duration) }
            if stays.contains(where: { $0.contains(middle) }) {
                gapRowsInStay += 1
                spuriousGaps += 1
            } else if trips.contains(where: { $0.contains(middle) }) {
                gapRowsInTrip += 1
                spuriousGaps += 1
            } else if !coversUnrecorded {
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
