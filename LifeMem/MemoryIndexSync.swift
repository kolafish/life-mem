import CryptoKit
import Foundation
import SwiftData

extension MemoryIndexStore {
    struct Update: Sendable {
        let batch: Batch
        let changedPlaces: Int
        let changedDocuments: Int
    }

    private static func digest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(value))).base64EncodedString()
    }

    private func fingerprints(_ batch: Batch, kind: String, keys: Set<String>? = nil) throws -> [String: String] {
        var query = "SELECT item,digest FROM signature WHERE gen=? AND kind=?"
        var args = [batch.key, IndexValue.text(kind)]
        if let keys, keys.count <= 400 {
            if keys.isEmpty { return [:] }
            query += " AND item IN (" + Array(repeating: "?", count: keys.count).joined(separator: ",") + ")"
            args += keys.map { .text($0) }
        }
        let values = try database.rows(query, args) { row in
            (MemoryDatabase.text(row, 0), MemoryDatabase.text(row, 1))
        }
        return Dictionary(uniqueKeysWithValues: values)
    }

    private func forget(_ item: String, kind: String, in batch: Batch) throws {
        try Task.checkCancellation()
        let args = [batch.key, IndexValue.text(item)]
        if kind == "place" {
            if database.spatial {
                try database.run("DELETE FROM bounds WHERE id IN (SELECT id FROM place WHERE gen=? AND key=?)", args)
            }
            try database.run("DELETE FROM occurrence WHERE gen=? AND place=?", args)
            try database.run("DELETE FROM alias WHERE gen=? AND place=?", args)
            try database.run("DELETE FROM place WHERE gen=? AND key=?", args)
        } else {
            if database.fullText {
                try database.run("DELETE FROM words WHERE rowid IN (SELECT id FROM document WHERE gen=? AND key=?)", args)
            }
            for table in ["destination", "attachment", "document"] {
                try database.run("DELETE FROM \(table) WHERE gen=? AND key=?", args)
            }
        }
        try database.run("DELETE FROM signature WHERE gen=? AND item=? AND kind=?", args + [.text(kind)])
    }

    private func remember(_ item: String, digest: String, kind: String, in batch: Batch) throws {
        try database.run("INSERT INTO signature VALUES(?,?,?,?)", [batch.key, .text(kind), .text(item), .text(digest)])
    }

    /// A nil scope means a complete reconciliation, including deletions missed while the process was suspended.
    func synchronize(places: [MemoryPlaceSeed]?, documents: [String: MemoryDocumentSeed],
                     changedKeys: Set<String>? = nil, expected: Batch? = nil) throws -> Update {
        let active = try live()
        if let expected, active != expected { throw MemoryIndexError.stale }
        if changedKeys != nil && (active == nil || expected == nil) { throw MemoryIndexError.stale }
        if active == nil && places == nil { throw MemoryIndexError.stale }
        let known = try active.map { try fingerprints($0, kind: "document", keys: changedKeys) } ?? [:]
        let keys = changedKeys ?? Set(known.keys).union(documents.keys)
        var next = [String: String]()
        var edited = [String]()
        for key in keys {
            try Task.checkCancellation()
            if let document = documents[key] {
                next[key] = try Self.digest([document.tokens.sorted(), document.photos.map(\.uuidString).sorted(),
                                            document.dates.map { String($0.timeIntervalSinceReferenceDate) }.sorted()])
            }
            if known[key] != next[key] { edited.append(key) }
        }

        var ids = [UUID]()
        var planned = [String: String]()
        var removed = [String]()
        var replacements = [Int]()
        if let places {
            let members = try active.map { try self.members($0.generation) } ?? [:]
            ids = MemoryPlaceSeed.identities(places, previous: members)
            let old = try active.map { try fingerprints($0, kind: "place") } ?? [:]
            for i in places.indices {
                try Task.checkCancellation()
                let key = ids[i].uuidString
                planned[key] = try Self.digest(places[i])
                if old[key] != planned[key] { replacements.append(i) }
            }
            removed = old.keys.filter { planned[$0] != old[$0] }
        }

        func write(_ i: Int, _ batch: Batch) throws {
            try Task.checkCancellation()
            if i < replacements.count, let places {
                let index = replacements[i]
                let id = ids[index]
                try Self.addPlace(places[index], id: id, batch: batch, in: database)
                try remember(id.uuidString, digest: planned[id.uuidString]!, kind: "place", in: batch)
            } else {
                let key = edited[i - replacements.count]
                if let document = documents[key], let digest = next[key] {
                    try Self.writeDocuments([document], to: batch, in: database)
                    try remember(key, digest: digest, kind: "document", in: batch)
                }
            }
        }

        let total = replacements.count + edited.count
        let batch: Batch
        if let active {
            if total == 0 && removed.isEmpty { return Update(batch: active, changedPlaces: 0, changedDocuments: 0) }
            let revision = UUID().uuidString
            try database.transaction {
                try requireLive(active)
                for key in removed { try forget(key, kind: "place", in: active) }
                for key in edited where known[key] != nil { try forget(key, kind: "document", in: active) }
                for i in 0..<total { try write(i, active) }
                try database.run("UPDATE state SET source=?,progress=0 WHERE kind='live'", [.text(revision)])
            }
            batch = Batch(generation: active.generation, source: revision, progress: 0)
        } else {
            edited.sort()
            let source = try Self.digest([try Self.digest(places), try Self.digest(next)])
            var pending = try begin(source: source)
            while pending.progress < total {
                let end = min(pending.progress + 128, total)
                pending = try append(pending, through: end) { _ in
                    for i in pending.progress..<end { try write(i, pending) }
                }
            }
            try publish(pending, expected: total)
            batch = pending
        }
        let changed = Set(removed).union(replacements.map { ids[$0].uuidString })
        return Update(batch: batch, changedPlaces: changed.count, changedDocuments: edited.count)
    }
}

extension MemoryIndexStore {
    /// Scope source documents to committed writes when the caller has continuous coverage.
    /// On first open and after suspension the caller supplies nil to reconcile every key.
    func refresh(container: ModelContainer, calendar: Calendar, places: [RoutePlace]?, labels: [[String]],
                 destinations: [String: Set<Date>], changedKeys: Set<String>?, expected: Batch?) throws -> Update {
        try Task.checkCancellation()
        let projected = try places.map { try MemoryPlaceSeed.project($0, labels: labels) }
        let keys = (changedKeys?.count ?? 0) > 400 ? nil : changedKeys
        var documents = try MemoryDocumentSeed.load(in: ModelContext(container), keys: keys, calendar: calendar)
        for key in documents.keys {
            if let days = destinations[key] { documents[key]?.dates.formUnion(days) }
        }
        return try synchronize(places: projected, documents: documents, changedKeys: keys, expected: expected)
    }
}
