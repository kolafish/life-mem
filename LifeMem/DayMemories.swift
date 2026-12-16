import Foundation
import SwiftData

/// Contents belonging to the visible rows, including parts of a curated journal entry.
struct DayMemories {
    private let reader: ModelContext?
    let notes: [String: RouteMemory]
    let photos: [String: [MemoryPhoto]]

    init(notes: [RouteMemory] = [], photos: [MemoryPhoto] = [], reader: ModelContext? = nil) {
        self.reader = reader
        self.notes = Dictionary(uniqueKeysWithValues: notes.filter { $0.siriHiddenAt == nil }.map { ($0.key, $0) })
        self.photos = Dictionary(grouping: photos, by: { $0.memory?.key ?? "" })
    }

    static func load(keys: [String], in container: ModelContainer) throws -> Self {
        let reader = ModelContext(container)
        return try Self(notes: reader.fetch(notes(for: keys)), photos: reader.fetch(photos(for: keys)), reader: reader)
    }

    static func keys(for day: RouteReviewDay) -> [String] {
        let entryKeys = day.entries.flatMap { entry in
            ([entry] + entry.journalParts).flatMap { $0.memoryKeys.map(\.value) }
        }
        return Set(entryKeys + day.gaps.map { $0.key.value }).sorted()
    }

    static func notes(for keys: [String]) -> FetchDescriptor<RouteMemory> {
        FetchDescriptor(predicate: #Predicate { $0.siriHiddenAt == nil && keys.contains($0.key) })
    }

    static func photos(for keys: [String]) -> FetchDescriptor<MemoryPhoto> {
        FetchDescriptor(predicate: #Predicate { !$0.hidden && ($0.memory.flatMap { keys.contains($0.key) } ?? false) })
    }

    static func decisions(for assetIDs: [String]) -> FetchDescriptor<MemoryPhoto> {
        FetchDescriptor(predicate: #Predicate { $0.assetID.flatMap { assetIDs.contains($0) } ?? false })
    }
}
