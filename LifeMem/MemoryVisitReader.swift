import CoreLocation
import Foundation
import SQLite3

struct MemoryPlaceSeed: Sendable, Encodable {
    struct Stop: Sendable, Encodable {
        let member: String
        let arrival: Date
        let departure: Date
        var spans: [DateInterval]?
    }
    let names: [String]
    let latitude: Double
    let longitude: Double
    let stops: [Stop]

    static func project(_ places: [RoutePlace], labels: [[String]]) throws -> [Self] {
        guard places.count == labels.count else { throw MemoryIndexError.stale }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try zip(places, labels).map { place, names in
            try Task.checkCancellation()
            let stops = try place.visits.map { visit in
                Stop(member: try encoder.encode(visit.id).base64EncodedString(), arrival: visit.startedAt,
                     departure: visit.endedAt, spans: visit.observedSpans)
            }
            return Self(names: names, latitude: place.coordinate.latitude, longitude: place.coordinate.longitude, stops: stops)
        }
    }

    /// Preserve identity only for unambiguous one-to-one changes in membership.
    static func identities(_ places: [Self], previous: [String: UUID]) -> [UUID] {
        let candidates = places.map { Set($0.stops.compactMap { previous[$0.member] }) }
        var uses: [UUID: Int] = [:]
        for group in candidates {
            for id in group { uses[id, default: 0] += 1 }
        }
        return candidates.map { ids in
            if ids.count == 1, let id = ids.first, uses[id] == 1 { return id }
            return UUID()
        }
    }
}

struct IndexedMemoryPlace: Identifiable, Sendable {
    let id: UUID
    let name: String
    let latitude: Double
    let longitude: Double
}

struct IndexedVisit: Sendable {
    let member: String
    let visit: MemoryVisit
}

extension MemoryIndexStore {
    func mapping(_ places: [RoutePlace], in batch: Batch) throws -> [RouteVisit.ID: UUID] {
        try requireLive(batch)
        let lookup = try members(batch.generation)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var mapping = [RouteVisit.ID: UUID]()
        for place in places {
            let member = try encoder.encode(place.id).base64EncodedString()
            guard let id = lookup[member] else { throw MemoryIndexError.stale }
            mapping[place.id] = id
        }
        return mapping
    }

    func members(_ generation: UUID) throws -> [String: UUID] {
        let rows = try database.rows("SELECT member,place FROM occurrence WHERE gen=?", [.text(generation.uuidString)]) { row in
            guard let id = UUID(uuidString: MemoryDatabase.text(row, 1)) else { throw MemoryIndexError.corrupt }
            return (MemoryDatabase.text(row, 0), id)
        }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    static func addPlace(_ place: MemoryPlaceSeed, id: UUID, batch: Batch, in db: MemoryDatabase) throws {
        let key = IndexValue.text(id.uuidString)
        try db.run("INSERT INTO place(gen,key,label,x,y) VALUES(?,?,?,?,?)",
                   [batch.key, key, .text(place.names.first ?? "停留地点"), .number(place.longitude), .number(place.latitude)])
        if db.spatial {
            try db.run("INSERT INTO bounds SELECT id,x,x,y,y FROM place WHERE gen=? AND key=?", [batch.key, key])
        }
        for name in Set(place.names) where !name.isEmpty {
            try db.run("INSERT INTO alias VALUES(?,?,?)", [batch.key, .text(name), key])
        }
        for stop in place.stops {
            try Task.checkCancellation()
            let spans = try stop.spans.map { IndexValue.text(try JSONEncoder().encode($0).base64EncodedString()) } ?? .null
            try db.run("INSERT INTO occurrence VALUES(?,?,?,?,?,?)",
                       [batch.key, .text(stop.member), key, .number(stop.arrival.timeIntervalSinceReferenceDate),
                        .number(stop.departure.timeIntervalSinceReferenceDate), spans])
        }
    }

    func buildVisits(_ seeds: [MemoryPlaceSeed], source: String) throws -> Batch {
        let previous = try live().map { try members($0.generation) } ?? [:]
        let ids = MemoryPlaceSeed.identities(seeds, previous: previous)
        var batch = try begin(source: source)
        while batch.progress < seeds.count {
            let end = min(seeds.count, batch.progress + 64)
            batch = try append(batch, through: end) { db in
                for i in batch.progress..<end { try Self.addPlace(seeds[i], id: ids[i], batch: batch, in: db) }
            }
        }
        try publish(batch, expected: seeds.count)
        return batch
    }

    func requireLive(_ batch: Batch) throws {
        guard try current(source: batch.source) == batch else { throw MemoryIndexError.stale }
    }

    private static func place(_ row: OpaquePointer) throws -> IndexedMemoryPlace {
        guard let id = UUID(uuidString: MemoryDatabase.text(row, 0)) else { throw MemoryIndexError.corrupt }
        return .init(id: id, name: MemoryDatabase.text(row, 1),
                     latitude: sqlite3_column_double(row, 3), longitude: sqlite3_column_double(row, 2))
    }

    func findPlaces(_ term: String, in batch: Batch) throws -> [IndexedMemoryPlace] {
        try requireLive(batch)
        let list = try database.rows("SELECT key,label,x,y FROM place WHERE gen=? ORDER BY id", [batch.key], map: Self.place)
        guard !term.isEmpty else { return list }
        let keys = try database.rows("SELECT name,place FROM alias WHERE gen=?", [batch.key]) { row in
            MemoryDatabase.text(row, 0).localizedStandardContains(term) ? MemoryDatabase.text(row, 1) : ""
        }
        let matches = Set(keys)
        return list.filter { matches.contains($0.id.uuidString) }
    }

    func nearbyPlaces(latitude: Double, longitude: Double, radius: Double, in batch: Batch) throws -> [IndexedMemoryPlace] {
        try requireLive(batch)
        let center = CLLocation(latitude: latitude, longitude: longitude)
        guard CLLocationCoordinate2DIsValid(center.coordinate), radius.isFinite, radius >= 0 else { return [] }
        let dy = radius / 110_000
        let extreme = min(90, abs(latitude) + dy)
        let dx = extreme >= 90 ? 360 : dy / cos(extreme * .pi / 180)
        var sql = "SELECT p.key,p.label,p.x,p.y FROM place p"
        if database.spatial { sql += " JOIN bounds b ON p.id=b.id" }
        sql += " WHERE p.gen=?"
        var args = [batch.key]
        if database.spatial {
            sql += " AND b.y0<=? AND b.y1>=?"
            args += [.number(latitude + dy), .number(latitude - dy)]
            if abs(longitude) + dx < 180 {
                sql += " AND b.x0<=? AND b.x1>=?"
                args += [.number(longitude + dx), .number(longitude - dx)]
            }
        }
        let list = try database.rows(sql, args, map: Self.place)
        func distance(_ p: IndexedMemoryPlace) -> Double {
            center.distance(from: CLLocation(latitude: p.latitude, longitude: p.longitude))
        }
        return list.filter { distance($0) <= radius }.sorted { distance($0) < distance($1) }
    }

    func visits(_ query: MemoryQuery, in batch: Batch) throws -> [IndexedVisit] {
        try requireLive(batch)
        var sql = "SELECT member,place,arrival,departure,spans FROM occurrence WHERE gen=?"
        var args = [batch.key]
        if !query.places.isEmpty && query.places.count <= 500 {
            sql += " AND place IN (" + Array(repeating: "?", count: query.places.count).joined(separator: ",") + ")"
            args += query.places.map { .text($0.uuidString) }
        }
        if let window = query.window {
            sql += " AND arrival<? AND (departure>? OR arrival>=?)"
            args += [.number(window.end.timeIntervalSinceReferenceDate), .number(window.start.timeIntervalSinceReferenceDate),
                     .number(window.start.timeIntervalSinceReferenceDate)]
        }
        sql += " ORDER BY arrival DESC,member"
        let values: [IndexedVisit] = try database.rows(sql, args) { row in
            try Task.checkCancellation()
            guard let id = UUID(uuidString: MemoryDatabase.text(row, 1)) else { throw MemoryIndexError.corrupt }
            var spans: [DateInterval]?
            if sqlite3_column_type(row, 4) != SQLITE_NULL {
                guard let data = Data(base64Encoded: MemoryDatabase.text(row, 4)) else { throw MemoryIndexError.corrupt }
                spans = try JSONDecoder().decode([DateInterval].self, from: data)
            }
            return .init(member: MemoryDatabase.text(row, 0),
                         visit: .init(place: id, arrival: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 2)),
                                      departure: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 3)), observed: spans))
        }
        return values.filter { query.includes(place: $0.visit.place) }
    }
}

#if DEBUG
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
#endif
