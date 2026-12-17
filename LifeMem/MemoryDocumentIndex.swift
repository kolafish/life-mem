import Foundation
import SQLite3
import SwiftData

struct MemoryDocumentSeed: Equatable, Sendable {
    let key: String
    var tokens: Set<String>
    var photos: Set<UUID> = []
    var dates: Set<Date> = []

    // Pairs are only a candidate filter. The source predicate decides the final match.
    static func tokens(_ text: String) -> Set<String> {
        let normalized = text.precomposedStringWithCompatibilityMapping
        let ideographs = normalized.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }
        return Set(zip(ideographs, ideographs.dropFirst()).map { String($0) + String($1) })
    }

    static func expression(_ term: String) -> String? {
        guard (2...64).contains(term.unicodeScalars.count),
              term.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }) else { return nil }
        let items = tokens(term)
        return items.isEmpty ? nil : items.sorted().map { "\"\($0)\"" }.joined(separator: " AND ")
    }

    static func load(in context: ModelContext, keys: Set<String>? = nil, calendar: Calendar) throws -> [String: Self] {
        let ids = Array(keys ?? [])
        if let keys, keys.isEmpty { return [:] }
        var notes = FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.siriHiddenAt == nil })
        var images = FetchDescriptor<MemoryPhoto>(predicate: #Predicate { !$0.hidden })
        if keys != nil {
            notes.predicate = #Predicate { $0.siriHiddenAt == nil && ids.contains($0.key) }
            images.predicate = #Predicate { !$0.hidden && ($0.memory.flatMap { ids.contains($0.key) } ?? false) }
        }
        notes.propertiesToFetch = [\.key, \.text, \.gapPlaceName, \.voiceTranscript, \.voiceDuration, \.anchorEnd]
        images.propertiesToFetch = [\.id, \.memory, \.voiceTranscript]
        var result: [String: Self] = [:]
        for note in try context.fetch(notes) {
            try Task.checkCancellation()
            var pairs = tokens(note.text)
            if let name = note.gapPlaceName { pairs.formUnion(tokens(name)) }
            if note.voiceDuration != nil, let words = note.voiceTranscript { pairs.formUnion(tokens(words)) }
            var seed = Self(key: note.key, tokens: pairs)
            if note.isQuickNote, let time = note.anchorEnd { seed.dates.insert(calendar.startOfDay(for: time)) }
            result[note.key] = seed
        }
        for photo in try context.fetch(images) {
            try Task.checkCancellation()
            guard let key = photo.memory?.key, result[key] != nil else { continue }
            result[key]?.photos.insert(photo.id)
            if let words = photo.voiceTranscript { result[key]?.tokens.formUnion(tokens(words)) }
        }
        return result
    }

    static func destinations(in days: [RouteReviewDay]) -> [String: Set<Date>] {
        var dates = [String: Set<Date>]()
        for day in days {
            for row in day.entries {
                for key in row.memoryKeys { dates[key.value, default: []].insert(day.date) }
            }
            for keys in day.retainedKeys.values {
                for key in keys { dates[key, default: []].insert(day.date) }
            }
            for gap in day.gaps { dates[gap.key.value, default: []].insert(day.date) }
        }
        return dates
    }
}

struct MemoryCandidates: Sendable {
    let keys: Set<String>
    let dates: Set<Date>
}

extension MemoryIndexStore {
    static func writeDocuments(_ seeds: [MemoryDocumentSeed], to batch: Batch, in db: MemoryDatabase) throws {
        for seed in seeds {
            try Task.checkCancellation()
            let args = [batch.key, IndexValue.text(seed.key)]
            try db.run("INSERT INTO document(gen,key) VALUES(?,?)", args)
            if db.fullText && !seed.tokens.isEmpty {
                try db.run("INSERT INTO words(rowid,tokens) SELECT id,? FROM document WHERE gen=? AND key=?",
                           [.text(seed.tokens.sorted().joined(separator: " "))] + args)
            }
            for day in seed.dates {
                try db.run("INSERT INTO destination VALUES(?,?,?,'')", args + [.number(day.timeIntervalSinceReferenceDate)])
            }
            for id in seed.photos {
                try db.run("INSERT INTO attachment VALUES(?,?,?)", args + [.text(id.uuidString)])
            }
        }
    }

    func candidates(_ term: String, in batch: Batch) throws -> MemoryCandidates? {
        try requireLive(batch)
        guard database.fullText, let expression = MemoryDocumentSeed.expression(term) else { return nil }
        let sql = """
        SELECT d.key,t.day FROM words JOIN document d ON words.rowid=d.id
        LEFT JOIN destination t ON d.gen=t.gen AND d.key=t.key
        WHERE words MATCH ? AND d.gen=?
        """
        var keys = Set<String>(), dates = Set<Date>()
        _ = try database.rows(sql, [.text(expression), batch.key]) { row in
            try Task.checkCancellation()
            keys.insert(MemoryDatabase.text(row, 0))
            if sqlite3_column_type(row, 1) != SQLITE_NULL {
                dates.insert(Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 1)))
            }
        }
        guard keys.count <= 400 else { return nil }
        return MemoryCandidates(keys: keys, dates: dates)
    }
}
