import Foundation
import SwiftData

enum MemorySearchBenchmark {
    static func check() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let a = UUID(), b = UUID()
        func date(_ minutes: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(minutes * 60)) }
        func interval(_ low: Int, _ high: Int) -> DateInterval { .init(start: date(low), end: date(high)) }
        let rows: [MemoryVisit] = [
            .init(place: a, arrival: date(-20), departure: date(32),
                  observed: [interval(20, 32), interval(-20, 10), interval(5, 15)]),
            .init(place: a, arrival: date(200), departure: date(230), observed: nil),
            .init(place: a, arrival: date(500), departure: date(530), observed: nil),
            .init(place: a, arrival: date(1440), departure: date(1520), observed: nil),
            .init(place: b, arrival: date(300), departure: date(390), observed: nil)
        ]
        let query = MemoryQuery(window: interval(0, 1440), places: [a], limit: 1)
        let stats = VisitStats(visits: rows, query: query, calendar: calendar)
        precondition(stats.count == 2 && stats.days == 1 && stats.latest == date(500) && stats.duration == 87 * 60)
        let generation = UUID()
        let first = MemoryPage.slice(rows, query: query, generation: generation)!
        precondition(first.values == [rows[0]] && first.next != nil)
        let second = MemoryPage.slice(rows, query: query, generation: generation, after: first.next)
        precondition(second?.values == [rows[1]])
        precondition(MemoryPage.slice(rows, query: query, generation: UUID(), after: first.next) == nil)
        precondition(MemoryPage.slice(rows, query: .init(), generation: generation, after: first.next) == nil)
    }

    @MainActor static func run() async throws {
        check()
        for days in [365, 3652] {
            let start = Date(timeIntervalSinceReferenceDate: 0)
            let places = (0..<(days == 365 ? 1200 : 4800)).map { _ in UUID() }
            let visits = (0..<(days * 10)).map { i -> MemoryVisit in
                let date = start.addingTimeInterval(Double(i * 8640))
                return .init(place: places[i % places.count], arrival: date,
                             departure: date.addingTimeInterval(1800), observed: nil)
            }
            let query = MemoryQuery(places: [places[0]])
            let stats = VisitStats(visits: visits, query: query, calendar: .current)
            precondition(stats.count == (visits.count - 1) / places.count + 1)
            let store = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let writer = store.mainContext
            for (i, visit) in visits.enumerated() {
                let note = RouteMemory(key: RouteMemory.siriPrefix + "sample-\(i)", owner: nil, previous: nil)
                writer.insert(note)
                note.anchorEnd = visit.arrival
                note.text = i == 3 ? "靠窗把书看完了" : (i % 2 == 0 ? "合成记录" : "")
                for _ in 0..<3 {
                    let photo = try note.attachment(for: nil, in: writer)
                    photo.taken = visit.arrival
                }
                if i % 500 == 499 { try writer.save() }
            }
            try writer.save()
            var times: [Duration] = []
            for _ in 0..<20 {
                let clock = ContinuousClock.now
                let content = try MemorySearch.read(term: "靠窗", filter: .all, in: ModelContext(store))
                let hits = MemorySearch.results(term: "靠窗", filter: .all, content: content, days: [], calendar: .current)
                times.append(clock.duration(to: .now))
                precondition(hits.map(MemoryHit.init).map(\.snippet) == ["靠窗把书看完了"])
            }
            print("Legacy search", visits.count, "rows", visits.count * 3, "photo references, P95", times.sorted()[18])
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let building = ContinuousClock.now
            let index = try MemoryIndexStore(directory: root)
            let update = try await index.refresh(container: store, calendar: .current, places: [], labels: [],
                                                 destinations: [:], changedKeys: nil, expected: nil)
            let file = root.appending(path: "Recall/memory.sqlite")
            let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            print("First document index", building.duration(to: .now), bytes, "bytes")
            let snapshot = MemoryIndexSnapshot(index: index, batch: update.batch, review: UUID(), places: [:])
            let reader = MemorySearchService()
            times = []
            for _ in 0..<20 {
                let clock = ContinuousClock.now
                let page = try await reader.read(term: "靠窗", filter: .all, snapshot: snapshot, container: store)
                let hits = MemorySearch.results(term: "靠窗", filter: .all, content: page.content, days: [], calendar: .current)
                times.append(clock.duration(to: .now))
                precondition(page.dates != nil && hits.map(MemoryHit.init).map(\.snippet) == ["靠窗把书看完了"])
            }
            print("Indexed search", visits.count, "rows, P95", times.sorted()[18])
        }
    }
}
