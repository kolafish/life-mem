import Foundation

struct JournalEdition: Codable, Equatable {
    var title = ""
    // nil follows the whole day, including later recordings. An empty set is a deliberate empty page.
    var selected: Set<String>?

    func project(_ day: RouteReviewDay) -> RouteReviewDay {
        guard let selected else { return day }
        let entries = day.entries.flatMap { entry in
            let parts = entry.journalParts
            let included = parts.filter { selected.contains($0.journalKey) }
            return included.count == parts.count ? [entry] : included
        }
        return RouteReviewDay(date: day.date, entries: entries)
    }

    mutating func toggle(_ entry: RouteReviewEntry, in day: RouteReviewDay) {
        var keys = selected ?? day.journalKeys
        let parts = entry.journalParts.map(\.journalKey)
        if parts.allSatisfy(keys.contains) { keys.subtract(parts) } else { keys.formUnion(parts) }
        selected = keys
    }
}

extension RouteReviewDay {
    var journalKeys: Set<String> { Set(entries.flatMap(\.journalParts).map(\.journalKey)) }
}

// Two resumed drive legs can share a note owner but appear as separate rows when a
// different route falls between them. Only publish shared material with a clear owner.
struct JournalMediaPlacement {
    private let groups: [RouteMemoryKey: [RouteReviewEntry]]
    private let picked: Set<String>

    init(day: RouteReviewDay, picked: RouteReviewDay) {
        var groups: [RouteMemoryKey: [RouteReviewEntry]] = [:]
        for entry in day.entries.flatMap(\.journalParts) {
            if let key = entry.memoryKey { groups[key, default: []].append(entry) }
        }
        self.groups = groups
        self.picked = picked.journalKeys
    }

    func includes(_ key: RouteMemoryKey, entry: RouteReviewEntry, taken: Date? = nil) -> Bool {
        guard let group = groups[key], let first = group.first else { return false }
        let parts = entry.journalParts
        func shows(_ row: RouteReviewEntry) -> Bool {
            picked.contains(row.journalKey) && parts.contains { $0.journalKey == row.journalKey }
        }
        if let taken, group.count > 1 {
            let matching = group.filter { $0.startedAt <= taken && taken <= $0.endedAt }
            if matching.count == 1 { return shows(matching[0]) }
        }
        return shows(first) && group.allSatisfy { picked.contains($0.journalKey) }
    }
}

struct JournalEditionFile {
    let url: URL

    init(directory: URL, day: Date, calendar: Calendar) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let date = gregorian.dateComponents([.year, .month, .day], from: day)
        url = directory.appending(path: "journal-\(date.year!)-\(date.month!)-\(date.day!).json")
    }

    func read() throws -> JournalEdition {
        do { return try JSONDecoder().decode(JournalEdition.self, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return JournalEdition() }
    }

    func recover(with edition: JournalEdition) throws {
        do {
            _ = try read()
            throw CocoaError(.fileWriteFileExists)
        } catch is DecodingError {
            let backup = url.deletingPathExtension().appendingPathExtension(UUID().uuidString + ".damaged")
            try FileManager.default.copyItem(at: url, to: backup)
            do { try save(edition) }
            catch { try? FileManager.default.removeItem(at: backup); throw error }
        }
    }

    func save(_ edition: JournalEdition) throws {
        try JSONEncoder().encode(edition).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
