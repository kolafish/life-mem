import CoreLocation
import Foundation
import SwiftData

/// Exercises the same independent preview and coalesced history loader used by Today.
@MainActor
enum ArchiveBenchmark {
    static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RouteStore.open(directory: directory)
        let calendar = Calendar.current
        let session = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))
        func append(to route: RecordedRoute, index: Int, longitude: Double, in writer: ModelContext) {
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: longitude), altitude: 0, horizontalAccuracy: 5,
                                 verticalAccuracy: 5, timestamp: route.startedAt.addingTimeInterval(Double(index * 15)))
            writer.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: index == 0, route: route))
            route.pointCount += 1
        }
        var savedKeys = Set<String>()
        for day in 0..<90 {
            let writer = ModelContext(store)
            writer.autosaveEnabled = false
            let date = calendar.date(byAdding: .day, value: day, to: session)!.addingTimeInterval(day == 45 ? 23 * 3600 + 60 : 3600)
            let route = RecordedRoute(startedAt: date)
            route.isAutomatic = true
            route.automaticSessionStart = session
            route.isFinished = day < 89
            writer.insert(route)
            for index in 0..<240 {
                append(to: route, index: index, longitude: Double(min(index, 239 - index)) * 0.0001, in: writer)
            }
            var key = RouteMemoryKey(owner: route.id, start: date)
            key.anchor = .init(start: date, end: date.addingTimeInterval(239 * 15), kind: .trip)
            let note = RouteMemory(key: key.value, owner: route, previous: nil)
            savedKeys.insert(key.value)
            note.anchor = key.anchor
            note.text = "合成日记"
            writer.insert(note)
            let photo = try note.attachment(for: "synthetic-\(day)", in: writer)
            photo.setVoice(audio: Data([1]), duration: 1, transcript: "合成语音")
            try writer.save()
        }
        let writer = ModelContext(store)
        let routes = try writer.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
        let target = routes[0]
        let preview = AutomaticArchiveReader()
        let loader = AutomaticHistoryLoader(reader: AutomaticArchiveReader())
        func request() -> ArchiveRequest { .init(routes: .init(calendar: calendar, routes: routes), visits: []) }

        let coldStart = ContinuousClock.now
        let first = try await preview.load(request().routes, visits: [], scope: .recent(target.startedAt), in: store)
        let included = Set(first.days.flatMap(\.entries).flatMap(\.sourceRoutes))
        print("Cold preview", coldStart.duration(to: .now), "represented shards", included.count, "of", routes.count)
        precondition(included.count == 2)

        loader.submit(request(), in: store)
        let started = ContinuousClock.now
        var delays: [Duration] = []
        var editable = false
        for index in 240..<360 {
            try await Task.sleep(for: .milliseconds(160))
            append(to: target, index: index, longitude: Double(index % 3) * 0.0001, in: writer)
            try writer.save()
            let latest = request()
            loader.submit(latest, in: store)
            let tick = ContinuousClock.now
            _ = try await preview.load(latest.routes, visits: [], scope: .recent(target.startedAt), in: store)
            delays.append(tick.duration(to: .now))
            if let snapshot = loader.snapshot {
                if !editable { print("First editable archive after", delays.count, "saves,", started.duration(to: .now)) }
                editable = true
                precondition(snapshot.request.canDisplay(whileAppending: latest))
                if delays.count >= 25 { break }
            } else { precondition(!editable, "Appending points must keep the last complete archive available") }
        }
        precondition(editable)
        let final = request()
        for _ in 0..<400 {
            if loader.snapshot?.request == final { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(loader.snapshot?.request == final && loader.snapshot?.review.days.count == 90)
        let days = loader.snapshot!.review.days
        let visible = days.flatMap(\.entries).flatMap(\.journalParts).flatMap(\.memoryKeys).map(\.value)
        let retained = days.flatMap { $0.retainedKeys.values.flatMap { $0 } }
        precondition(savedKeys.isSubset(of: Set(visible + retained)), "All 90 annotated observations must remain reachable")
        print("Preview during", delays.count, "saves: median", delays.sorted()[delays.count / 2], "maximum", delays.max()!)
    }
}
