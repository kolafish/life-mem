import Foundation

struct JournalEdition: Codable, Equatable {
    var title = ""
    // nil follows the whole day, including later recordings. An empty set is a deliberate empty page.
    var selected: Set<String>?

    func project(_ day: RouteReviewDay) -> RouteReviewDay {
        guard let selected else { return day }
        return RouteReviewDay(date: day.date, entries: day.entries.filter { selected.contains($0.journalKey) })
    }

    mutating func toggle(_ entry: RouteReviewEntry, in day: RouteReviewDay) {
        var ids = selected ?? Set(day.entries.map(\.journalKey))
        if !ids.insert(entry.journalKey).inserted { ids.remove(entry.journalKey) }
        selected = ids
    }
}

// Two resumed drive legs can share a note owner but appear as separate rows when a
// different route falls between them. Only publish shared material with a clear owner.
struct JournalMediaPlacement {
    private let groups: [RouteMemoryKey: [RouteReviewEntry]]
    private let picked: Set<String>

    init(day: RouteReviewDay, picked: RouteReviewDay) {
        var groups: [RouteMemoryKey: [RouteReviewEntry]] = [:]
        for entry in day.entries {
            if let key = entry.memoryKey { groups[key, default: []].append(entry) }
        }
        self.groups = groups
        self.picked = Set(picked.entries.map(\.journalKey))
    }

    func includes(_ key: RouteMemoryKey, entry: String, taken: Date? = nil) -> Bool {
        guard let group = groups[key], picked.contains(entry) else { return false }
        if let taken, group.count > 1 {
            let matching = group.filter { $0.startedAt <= taken && taken <= $0.endedAt }
            if matching.count == 1 { return matching[0].journalKey == entry }
        }
        return group.first?.journalKey == entry && group.allSatisfy { picked.contains($0.journalKey) }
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

    func save(_ edition: JournalEdition) throws {
        try JSONEncoder().encode(edition).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
