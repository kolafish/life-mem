import Foundation
import SwiftData
import SQLite3

enum MemoryIndexChecks {
    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try await reconcile(root)
        try await synchronization(root)
        try await documents(root)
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

    @MainActor private static func documents(_ directory: URL) async throws {
        let container = try RouteStore.open(directory: directory.appending(path: "content"))
        let writer = container.mainContext
        let now = MemoryVisitFixture.date(8)
        let key = try SiriMemory.save("靠窗把书看完了", at: now, source: .init(), in: container)
        let other = try SiriMemory.save("草稿里没有这句话", at: now, source: .init(), in: container)
        try SiriMemory.setHidden(true, key: other, in: container)
        let note = RouteMemory(key: "photo-sample", owner: nil, previous: nil)
        writer.insert(note)
        note.text = "雨天漫步"
        note.draft = "私人草稿"
        note.setVoice(audio: Data([2]), duration: 1, transcript: "傍晚微风")
        let photo = try note.attachment(for: nil, in: writer)
        photo.setVoice(audio: Data([1]), duration: 1, transcript: "蓝色雨伞，很安静，靠窗把书看完了。")
        try writer.save()
        let store = try MemoryIndexStore(directory: directory.appending(path: "fulltext"))
        let seeds = try MemoryDocumentSeed.load(in: ModelContext(container), calendar: .current)
        let pending = try await store.begin(source: "source")
        let batch = try await store.append(pending, through: seeds.count) { db in
            try MemoryIndexStore.writeDocuments(Array(seeds.values), to: pending, in: db)
        }
        try await store.publish(batch, expected: seeds.count)
        precondition(seeds[key] != nil && seeds[other] == nil)
        for term in ["靠窗", "雨天", "傍晚微风", "蓝色雨伞", "草稿", "不存在"] {
            guard let matches = try await store.candidates(term, in: batch) else { preconditionFailure() }
            if term == "草稿" { precondition(matches.keys.isEmpty) }
            for filter in MemorySearchFilter.allCases {
                let old = try MemorySearch.read(term: term, filter: filter, in: ModelContext(container))
                let fresh = try MemorySearch.readCandidates(matches.keys, term: term, filter: filter, in: ModelContext(container))
                precondition(old.notes == fresh.notes && old.recordings == fresh.recordings && old.spokenTimes == fresh.spokenTimes)
                precondition(old.photos.map(\.transcript) == fresh.photos.map(\.transcript))
                if term == "靠窗", filter == .all {
                    precondition(fresh.photos.map(\.transcript) == ["蓝色雨伞，很安静，靠窗把书看完了。"])
                }
            }
        }
        let fallback = try await store.candidates("窗", in: batch)
        precondition(fallback == nil)
        try SiriMemory.setHidden(true, key: key, in: container)
        let current = try MemorySearch.readCandidates([key], term: "靠窗", filter: .all, in: ModelContext(container))
        precondition(current.notes.isEmpty)
    }

    @MainActor private static func reconcile(_ root: URL) async throws {
        let directory = root.appending(path: "persist")
        let container = try RouteStore.open(directory: directory)
        let day = MemoryVisitFixture.date(8)
        let first = try SiriMemory.save("听见鸟鸣", at: day, source: .init(), in: container)
        do {
            let index = try MemoryIndexStore(directory: directory)
            let initial = try await index.refresh(container: container, calendar: .current, places: [], labels: [],
                                                  destinations: [:], changedKeys: nil, expected: nil)
            let result = try await index.candidates("鸟鸣", in: initial.batch)
            precondition(result?.keys == [first])
            try SiriMemory.setHidden(true, key: first, in: container)
            let hidden = try await index.refresh(container: container, calendar: .current, places: nil, labels: [],
                                                 destinations: [:], changedKeys: [first], expected: initial.batch)
            let empty = try await index.candidates("鸟鸣", in: hidden.batch)
            precondition(empty?.keys.isEmpty == true)
        }
        // No index listener was alive for these two writes.
        try SiriMemory.setHidden(false, key: first, in: container)
        let second = try SiriMemory.save("草坪鸟鸣", at: day.addingTimeInterval(2), source: .init(), in: container)
        let reopened = try MemoryIndexStore(directory: directory)
        let refreshed = try await reopened.refresh(container: container, calendar: .current, places: [], labels: [],
                                                  destinations: [:], changedKeys: nil, expected: nil)
        let all = try await reopened.candidates("鸟鸣", in: refreshed.batch)
        precondition(all?.keys == [first, second] && all?.dates == [Calendar.current.startOfDay(for: day)])
    }

    private static func synchronization(_ root: URL) async throws {
        let index = try MemoryIndexStore(directory: root.appending(path: "sync"))
        let places = MemoryVisitFixture.places
        let one = MemoryDocumentSeed(key: "a", tokens: ["白鹭"])
        let two = MemoryDocumentSeed(key: "b", tokens: ["湖边"])
        let all = ["a": one, "b": two]
        let first = try await index.synchronize(places: places, documents: all)
        precondition(first.changedPlaces == 4 && first.changedDocuments == 2)
        let unchanged = try await index.synchronize(places: places, documents: all)
        precondition(unchanged.changedDocuments == 0 && unchanged.changedPlaces == 0 && unchanged.batch == first.batch)
        let hidden = try await index.synchronize(places: nil, documents: [:], changedKeys: ["a"], expected: first.batch)
        precondition(hidden.changedDocuments == 1 && hidden.changedPlaces == 0)
        let missing = try await index.candidates("白鹭", in: hidden.batch)
        precondition(missing?.keys.isEmpty == true)
        do {
            _ = try await index.synchronize(places: nil, documents: all, changedKeys: ["a"], expected: first.batch)
            preconditionFailure()
        } catch MemoryIndexError.stale {}
        let edited = MemoryDocumentSeed(key: "b", tokens: ["读书"])
        let new = try await index.synchronize(places: Array(places.dropFirst()), documents: ["b": edited])
        let old = try await index.candidates("湖边", in: new.batch)
        let hit = try await index.candidates("读书", in: new.batch)
        let deleted = try await index.findPlaces("青禾咖啡东湖店", in: new.batch)
        precondition(old?.keys.isEmpty == true && hit?.keys == ["b"] && deleted.isEmpty)
        let clean = try MemoryIndexStore(directory: root.appending(path: "clean"))
        let rebuilt = try await clean.synchronize(places: Array(places.dropFirst()), documents: ["b": edited])
        let cleanHit = try await clean.candidates("读书", in: rebuilt.batch)
        let cleanVisits = try await clean.visits(.init(), in: rebuilt.batch)
        let updatedVisits = try await index.visits(.init(), in: new.batch)
        precondition(cleanHit?.keys == hit?.keys && cleanVisits.map(\.member) == updatedVisits.map(\.member))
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
        let calendar = MemoryVisitFixture.calendar
        let start = calendar.startOfDay(for: MemoryVisitFixture.date(16))
        let lateNovember = DateInterval(start: start, end: calendar.dateInterval(of: .month, for: start)!.end)
        let lateQuery = MemoryQuery(window: lateNovember, places: [brand[0].id])
        let lateRecords = try await index.visits(lateQuery, in: batch)
        let lateStats = VisitStats(visits: lateRecords.map(\.visit), query: lateQuery, calendar: calendar)
        precondition(lateStats.count == 1 && lateStats.duration == 85 * 60)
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

enum MemoryVisitFixture {
    static var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    static func date(_ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: 12))!
    }

    static var places: [MemoryPlaceSeed] {
        func seed(_ name: String, _ x: Double, _ visits: [(Int, Int)]) -> MemoryPlaceSeed {
            let names = name.hasPrefix("青禾咖啡") ? [name, "青禾咖啡"] : [name]
            return MemoryPlaceSeed(names: names, latitude: 0, longitude: x, stops: visits.map { day, minutes in
                let start = date(day)
                return .init(member: "stop-\(day)", arrival: start, departure: start.addingTimeInterval(Double(minutes * 60)))
            })
        }
        return [seed("青禾咖啡东湖店", 0, [(8, 96), (22, 85)]), seed("青禾咖啡车站店", 0.02, [(18, 12), (28, 9)]),
                seed("青禾咖啡东湖路店", 0.01, [(14, 54)]), seed("青禾书屋东湖店", 0.0001, [(10, 63)])]
    }
}
