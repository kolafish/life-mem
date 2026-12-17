import Foundation
import SwiftData

/// A full projection has no dependency on the selected tab or a running index builder.
@MainActor
struct MemoryQuestionContextProvider {
    let container: ModelContainer
    let calendar: Calendar
    let names: RoutePlaceSnapshot
    var trainings: [CourtTraining] = []

    func revision() throws -> ArchiveRequest {
        let context = ModelContext(container)
        let routes = try context.fetch(FetchDescriptor<RecordedRoute>(
            predicate: #Predicate { $0.pointCount > 0 }, sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
        let visits = try context.fetch(FetchDescriptor<RecordedVisit>(sortBy: [SortDescriptor(\.receivedAt)]))
        return ArchiveRequest(routes: .init(calendar: calendar, routes: routes, savedPlaces: names, courtTrainings: trainings),
                              visits: visits.map(RouteReviewCache.VisitVersion.init))
    }

    func load(_ request: ArchiveRequest) async throws -> RouteReview {
        try Task.checkCancellation()
        let review: RouteReview
        if request.visits.isEmpty && !request.routes.routes.contains(where: { $0.isAutomatic == true }) {
            let context = ModelContext(container)
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>(
                predicate: #Predicate { $0.pointCount > 0 }, sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
            review = RouteReview(routes: routes, calendar: calendar)
        } else {
            review = try await AutomaticArchiveReader.shared.load(request.routes, visits: request.visits,
                                                                  scope: .all, in: container)
        }
        try Task.checkCancellation()
        guard try revision() == request else { throw CancellationError() }
        return review
    }
}

struct MemoryQuestionContext {
    let review: RouteReview
    let coverage: MemoryCoverage
    let container: ModelContainer
    var snapshot: MemoryIndexSnapshot?

    var usableIndex: MemoryIndexSnapshot? {
        snapshot?.review == review.id ? snapshot : nil
    }
}

extension MemorySearchService.Page {
    func assetIDs(for lookup: MemoryQuestionPlan.Lookup) -> Set<String> {
        if lookup.notesOnly { return [] }
        return Set(content.photos.compactMap { photo in
            if lookup.photoVoiceOnly && !photo.hasVoice { return nil }
            return photo.requiresLibraryAsset || photo.taken == nil ? photo.assetID : nil
        })
    }

    func matches(_ lookup: MemoryQuestionPlan.Lookup, days: [RouteReviewDay], daysByDate: [Date: RouteReviewDay],
                 window: DateInterval?, visits: Set<RouteVisit.ID>?, calendar: Calendar,
                 assets: [String: MemorySearchContent.LibraryAsset], individualPhotos: Bool = false) -> [MemorySearchResult] {
        let matchedDays = dates.map { dates in dates.compactMap { daysByDate[$0] } } ?? days
        let selected: MemorySearchContent
        if lookup.photoVoiceOnly {
            selected = .init(notes: [:], photos: content.photos.filter(\.hasVoice))
        } else if lookup.notesOnly {
            selected = .init(notes: content.notes, photos: [], spokenTimes: content.spokenTimes)
        } else {
            selected = content
        }
        let results = MemorySearch.results(term: lookup.term, filter: lookup.filter, content: selected,
                                           days: matchedDays, calendar: calendar, libraryAssets: assets,
                                           individualPhotos: individualPhotos || lookup.photoVoiceOnly)
        return results.filter { result in
            if let window, result.day.date < window.start || result.day.date >= window.end { return false }
            guard let visits else { return true }
            guard let stay = result.entry?.stay else { return false }
            return visits.contains(stay.visitID)
        }
    }
}

@MainActor
struct MemoryQuestionService {
    let reader = MemorySearchService()

    func answer(_ question: MemoryQuestion, plan: MemoryQuestionPlan, in context: MemoryQuestionContext,
                assets: (Set<String>) async -> [String: MemorySearchContent.LibraryAsset],
                current: () -> Bool) async throws -> MemoryQuestionOutcome {
        try Task.checkCancellation()
        guard current() else { return .blocked }
        guard context.coverage == .complete else { return .needsForeground }
        let review = context.review
        let places = plan.scope.selected(in: review)
        guard plan.accepts(places) else { return .needsForeground }
        let visits = places.flatMap(\.visits)
        let report = places.isEmpty ? nil : MemoryVisitReport(visits: visits, window: plan.scope.window,
                                                              calendar: question.calendar)
        var records = [MemorySearchResult]()
        if let lookup = plan.lookup {
            var ids: Set<RouteVisit.ID>? = places.isEmpty ? nil : Set(visits.map(\.id))
            if lookup.lastVisitOnly {
                guard let last = report?.arrivals.first else { return .noMatch }
                ids = [last.id]
            }
            let page = try await reader.read(term: lookup.term, filter: lookup.filter, snapshot: context.usableIndex,
                                             container: context.container)
            try Task.checkCancellation()
            guard current() else { return .blocked }
            let references = page.assetIDs(for: lookup)
            if question.channel == .siri && !references.isEmpty { return .needsForeground }
            let library = references.isEmpty ? [:] : await assets(references)
            try Task.checkCancellation()
            guard current() else { return .blocked }
            records = page.matches(lookup, days: review.days, daysByDate: Dictionary(uniqueKeysWithValues:
                review.days.map { ($0.date, $0) }), window: plan.scope.window, visits: ids, calendar: question.calendar,
                assets: library, individualPhotos: lookup.filter != .all)
            if plan.metrics.isEmpty && records.isEmpty { return .noMatch }
        }
        return .answer(.init(requestID: question.id, reviewID: review.id, plan: plan, visits: report, records: records))
    }
}
