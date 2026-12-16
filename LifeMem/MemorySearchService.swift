import Foundation
import SwiftData

struct MemoryIndexSnapshot: Sendable {
    let index: MemoryIndexStore
    let batch: MemoryIndexStore.Batch
    let review: UUID
    let places: [RouteVisit.ID: UUID]
}

actor MemorySearchService {
    struct Page: Sendable {
        let content: MemorySearchContent
        let dates: Set<Date>?
    }

    func read(term: String, filter: MemorySearchFilter, snapshot: MemoryIndexSnapshot?,
              container: ModelContainer) async throws -> Page {
        if let snapshot {
            do {
                if let candidates = try await snapshot.index.candidates(term, in: snapshot.batch) {
                    try Task.checkCancellation()
                    let content = try MemorySearch.readCandidates(candidates.keys, term: term, filter: filter,
                                                                  in: ModelContext(container))
                    try await snapshot.index.requireLive(snapshot.batch)
                    return Page(content: content, dates: candidates.dates)
                }
            } catch {
                try Task.checkCancellation()
            }
        }
        let content = try MemorySearch.read(term: term, filter: filter, in: ModelContext(container))
        return Page(content: content, dates: nil)
    }
}
