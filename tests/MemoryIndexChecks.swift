import Foundation
import SQLite3

enum MemoryIndexChecks {
    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try await visits(root)
        try await checkpoint(root)
        try await resume(root)
        let sentinel = Data("sample".utf8)
        try sentinel.write(to: root.appending(path: "routes.store"))
        try Data(repeating: 0xA5, count: 512).write(to: root.appending(path: "Recall/memory.sqlite"))
        let recovered = try MemoryIndexStore(directory: root)
        let rebuilt = try await recovered.current(source: "B")
        let retained = try Data(contentsOf: root.appending(path: "routes.store"))
        precondition(rebuilt == nil && retained == sentinel)
    }

    private static func visits(_ root: URL) async throws {
        let index = try MemoryIndexStore(directory: root.appending(path: "visits"))
        var places = MemoryVisitFixture.places
        let batch = try await index.buildVisits(places, source: "initial")
        let candidates = try await index.findPlaces("东湖店", in: batch)
        let brand = try await index.findPlaces("青禾咖啡", in: batch)
        precondition(candidates.count == 2 && brand.count == 3)
        let nearby = try await index.nearbyPlaces(latitude: 0, longitude: 0, radius: 80, in: batch)
        precondition(nearby.map(\.id) == candidates.map(\.id))
        for (ids, count, minutes) in [([brand[0].id], 2, 181), (brand.map(\.id), 5, 256)] {
            let query = MemoryQuery(places: Set(ids), limit: 1)
            let records = try await index.visits(query, in: batch)
            let stats = VisitStats(visits: records.map(\.visit), query: query, calendar: MemoryVisitFixture.calendar)
            precondition(stats.count == count && stats.duration == Double(minutes * 60))
            precondition(stats.latest == records.first?.visit.arrival)
        }
        let amended = MemoryPlaceSeed(names: ["新名称"], latitude: 0, longitude: 0, stops: Array(places[0].stops.dropFirst()))
        places[0] = amended
        let next = try await index.buildVisits(places, source: "updated")
        let renamed = try await index.findPlaces("新名称", in: next)
        precondition(renamed.first?.id == brand[0].id)
        let rows = try await index.visits(MemoryQuery(places: [brand[0].id]), in: next)
        precondition(rows.count == 1 && rows[0].visit.duration(in: nil) == 85 * 60)
        do {
            _ = try await index.visits(.init(), in: batch)
            preconditionFailure()
        } catch MemoryIndexError.stale {}
        let shared = UUID()
        let split = MemoryPlaceSeed.identities(places, previous: ["stop-22": shared, "stop-18": shared])
        precondition(!split.contains(shared) && Set(split).count == places.count)
    }

    private static func checkpoint(_ root: URL) async throws {
        let index = try MemoryIndexStore(directory: root)
        let a = try await index.begin(source: "A")
        let first = try await index.append(a, through: 1) { db in
            try db.run("INSERT INTO document(gen,key) VALUES(?,?)", [a.key, .text("合成'记录")])
        }
        do {
            _ = try await index.append(first, through: 2) { db in
                try db.run("INSERT INTO document(gen,key) VALUES(?,?)", [a.key, .text("失败")])
                throw MemoryIndexError.database(SQLITE_FULL)
            }
            preconditionFailure()
        } catch MemoryIndexError.database(SQLITE_FULL) {}
        let unavailable = try await index.current(source: "A")
        precondition(unavailable == nil)
    }

    private static func resume(_ root: URL) async throws {
        let index = try MemoryIndexStore(directory: root)
        let restored = try await index.begin(source: "A")
        precondition(restored.progress == 1)
        let second = try await index.append(restored, through: 2) { db in
            let keys = try db.rows("SELECT key FROM document") { MemoryDatabase.text($0, 0) }
            precondition(keys == ["合成'记录"])
        }
        do {
            try await index.publish(second, expected: 3)
            preconditionFailure()
        } catch MemoryIndexError.stale {}
        try await index.publish(second, expected: 2)
        let obsolete = try await index.begin(source: "obsolete")
        let b = try await index.begin(source: "B")
        do {
            try await index.publish(obsolete, expected: 0)
            preconditionFailure()
        } catch MemoryIndexError.stale {}
        let before = try await index.current(source: "A")
        precondition(before == second)
        try await index.publish(b, expected: 0)
        let after = try await index.current(source: "B")
        let stale = try await index.current(source: "A")
        precondition(after == b && stale == nil)
    }
}
