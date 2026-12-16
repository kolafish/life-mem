import Foundation
import SQLite3

enum MemoryIndexError: Error {
    case database(Int32)
    case stale
    case corrupt
}

enum IndexValue {
    case text(String)
    case number(Double)
    case integer(Int64)
    case null
}

/// Used only on the owning index actor. Statements never escape a call.
final class MemoryDatabase {
    private let handle: OpaquePointer
    private(set) var fullText = false
    private(set) var spatial = false

    init(url: URL) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw MemoryIndexError.database(rc)
        }
        handle = db
        sqlite3_busy_timeout(handle, 200)
        try run("PRAGMA temp_store=MEMORY")
        try run("PRAGMA secure_delete=ON")
        try run("PRAGMA foreign_keys=ON")
        try run("PRAGMA journal_mode=DELETE")
        let version = try rows("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first
        guard version == 0 || version == 2 else { throw MemoryIndexError.corrupt }
        try transaction {
            for sql in MemoryIndexSchema.tables { try run(sql) }
            try run("PRAGMA user_version=2")
        }
        fullText = try module("fts5", create: MemoryIndexSchema.fts)
        spatial = try module("rtree", create: MemoryIndexSchema.bounds)
        guard try rows("PRAGMA quick_check(1)", map: { Self.text($0, 0) }).first == "ok" else {
            throw MemoryIndexError.corrupt
        }
    }

    deinit { sqlite3_close_v2(handle) }

    private func module(_ name: String, create: String) throws -> Bool {
        let names = try rows("PRAGMA module_list") { Self.text($0, 0) }
        guard names.contains(name) else { return false }
        try run(create)
        return true
    }

    static func text(_ row: OpaquePointer, _ i: Int32) -> String {
        guard let pointer = sqlite3_column_text(row, i) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(row, i))), as: UTF8.self)
    }

    func rows<T>(_ sql: String, _ args: [IndexValue] = [], map: (OpaquePointer) throws -> T) throws -> [T] {
        var raw: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &raw, nil)
        guard rc == SQLITE_OK, let statement = raw else { throw MemoryIndexError.database(rc) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_parameter_count(statement) == args.count else { throw MemoryIndexError.corrupt }
        for (offset, value) in args.enumerated() {
            let i = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let string):
                result = sqlite3_bind_text(statement, i, string, Int32(string.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .number(let n): result = sqlite3_bind_double(statement, i, n)
            case .integer(let n): result = sqlite3_bind_int64(statement, i, n)
            case .null: result = sqlite3_bind_null(statement, i)
            }
            guard result == SQLITE_OK else { throw MemoryIndexError.database(result) }
        }
        var result: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return result }
            guard code == SQLITE_ROW else { throw MemoryIndexError.database(code) }
            result.append(try map(statement))
        }
    }

    func run(_ sql: String, _ args: [IndexValue] = []) throws {
        _ = try rows(sql, args) { _ in () }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try Task.checkCancellation()
            try run("COMMIT")
            return value
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
}

private enum MemoryIndexSchema {
    static let tables = [
        "CREATE TABLE IF NOT EXISTS signature(gen TEXT, kind TEXT, item TEXT, digest TEXT, PRIMARY KEY(gen,kind,item))",
        "CREATE TABLE IF NOT EXISTS state(kind TEXT PRIMARY KEY, generation TEXT UNIQUE NOT NULL, source TEXT NOT NULL, progress INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS place(id INTEGER PRIMARY KEY, gen TEXT NOT NULL, key TEXT NOT NULL, label TEXT NOT NULL, x REAL, y REAL, UNIQUE(gen,key))",
        "CREATE TABLE IF NOT EXISTS alias(gen TEXT, name TEXT, place TEXT, PRIMARY KEY(gen,name,place))",
        "CREATE TABLE IF NOT EXISTS occurrence(gen TEXT, member TEXT, place TEXT, arrival REAL, departure REAL, spans BLOB, PRIMARY KEY(gen,member))",
        "CREATE INDEX IF NOT EXISTS byPlace ON occurrence(gen,place,arrival DESC)",
        "CREATE INDEX IF NOT EXISTS byAliasPlace ON alias(gen,place)",
        "CREATE INDEX IF NOT EXISTS byDate ON occurrence(gen,arrival DESC)",
        "CREATE TABLE IF NOT EXISTS document(id INTEGER PRIMARY KEY, gen TEXT, key TEXT, UNIQUE(gen,key))",
        "CREATE TABLE IF NOT EXISTS destination(gen TEXT, key TEXT, day REAL, place TEXT, PRIMARY KEY(gen,key,day,place))",
        "CREATE TABLE IF NOT EXISTS attachment(gen TEXT, key TEXT, photo TEXT, PRIMARY KEY(gen,key,photo))"
    ]
    static let fts = "CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(tokens, tokenize='unicode61', detail=none)"
    static let bounds = "CREATE VIRTUAL TABLE IF NOT EXISTS bounds USING rtree(id,x0,x1,y0,y1)"
}

actor MemoryIndexStore {
    struct Batch: Sendable, Equatable {
        let generation: UUID
        let source: String
        let progress: Int
        var key: IndexValue { .text(generation.uuidString) }
    }

    let database: MemoryDatabase

    init(directory: URL) throws {
        let folder = directory.appending(path: "Recall", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var protected = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protected.setResourceValues(values)
        let file = folder.appending(path: "memory.sqlite")
        do {
            database = try MemoryDatabase(url: file)
        } catch {
            switch error {
            case MemoryIndexError.corrupt, MemoryIndexError.database(SQLITE_CORRUPT), MemoryIndexError.database(SQLITE_NOTADB):
                // Only the derived store is disposable. Never delete the parent directory.
                for suffix in ["-wal", "-shm", "-journal", ""] {
                    let item = URL(fileURLWithPath: file.path + suffix)
                    if FileManager.default.fileExists(atPath: item.path) { try FileManager.default.removeItem(at: item) }
                }
                database = try MemoryDatabase(url: file)
            default: throw error
            }
        }
    }

    private func state(_ kind: String) throws -> Batch? {
        try database.rows("SELECT generation,source,progress FROM state WHERE kind=?", [.text(kind)]) { row in
            guard let id = UUID(uuidString: MemoryDatabase.text(row, 0)) else { throw MemoryIndexError.corrupt }
            return Batch(generation: id, source: MemoryDatabase.text(row, 1), progress: Int(sqlite3_column_int64(row, 2)))
        }.first
    }

    func live() throws -> Batch? { try state("live") }

    func current(source: String) throws -> Batch? {
        guard let live = try state("live"), live.source == source else { return nil }
        return live
    }

    private func discard(_ batch: Batch) throws {
        if database.fullText {
            try database.run("DELETE FROM words WHERE rowid IN (SELECT id FROM document WHERE gen=?)", [batch.key])
        }
        if database.spatial {
            try database.run("DELETE FROM bounds WHERE id IN (SELECT id FROM place WHERE gen=?)", [batch.key])
        }
        for table in ["destination", "attachment", "document", "occurrence", "alias", "place", "signature"] {
            try database.run("DELETE FROM \(table) WHERE gen=?", [batch.key])
        }
        try database.run("DELETE FROM state WHERE generation=?", [batch.key])
    }

    func begin(source: String) throws -> Batch {
        try database.transaction {
            if let pending = try state("pending") {
                if pending.source == source { return pending }
                try discard(pending)
            }
            let batch = Batch(generation: UUID(), source: source, progress: 0)
            try database.run("INSERT INTO state VALUES('pending',?,?,0)", [batch.key, .text(source)])
            return batch
        }
    }

    func append(_ batch: Batch, through end: Int, write: (MemoryDatabase) throws -> Void) throws -> Batch {
        try database.transaction {
            guard end > batch.progress, try state("pending") == batch else { throw MemoryIndexError.stale }
            try write(database)
            try database.run("UPDATE state SET progress=? WHERE kind='pending'", [.integer(Int64(end))])
            return Batch(generation: batch.generation, source: batch.source, progress: end)
        }
    }

    func publish(_ batch: Batch, expected: Int) throws {
        try database.transaction {
            guard batch.progress == expected, try state("pending") == batch else { throw MemoryIndexError.stale }
            if let old = try state("live") { try discard(old) }
            try database.run("UPDATE state SET kind='live' WHERE kind='pending'")
        }
    }
}
