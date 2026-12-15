import CoreLocation
import Foundation
import SwiftData

/// A short, write-only operation. The recording session supplies observations, never a new GPS request.
enum SiriMemory {
    struct Source {
        var routeID: UUID?
        var fix: CLLocation?
        var stationary = false
        var session: Date?
        var monitoring: Date?

        func recentFix(at now: Date) -> CLLocation? {
            guard let fix, (0...LocationSampling.maximumGap).contains(now.timeIntervalSince(fix.timestamp)),
                  (0...LocationSampling.accuracyLimit).contains(fix.horizontalAccuracy),
                  CLLocationCoordinate2DIsValid(fix.coordinate), fix.timestamp >= (session ?? .distantPast) else { return nil }
            return fix
        }
    }

    enum Failure: Error { case empty }

    @MainActor @discardableResult
    static func save(_ words: String, at now: Date, source: Source, in container: ModelContainer) throws -> String {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.empty }

        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let memory = RouteMemory(key: RouteMemory.siriPrefix + UUID().uuidString, owner: nil, previous: nil)
        writer.insert(memory)
        memory.text = text
        memory.anchor = MemoryAnchor(start: now, end: now, kind: .trip)

        let fix = source.recentFix(at: now)
        if fix == nil || source.stationary, let visit = try openVisit(for: source, at: now, in: writer) {
            let site = fix?.coordinate ?? CLLocationCoordinate2D(latitude: visit.latitude, longitude: visit.longitude)
            memory.systemVisit = visit
            memory.anchor = MemoryAnchor(start: now, end: now, kind: .stay, coordinate: StoredCoordinate(site))
            visit.editRevision = UUID()
        } else if let fix {
            memory.anchor = MemoryAnchor(start: fix.timestamp, end: now, kind: source.stationary ? .stay : .trip,
                                         coordinate: StoredCoordinate(fix.coordinate))
            if let id = source.routeID {
                let route = try writer.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })).first
                if let route, source.session.map({ route.belongsToAutomaticSession($0) }) ?? (route.isAutomatic != true && !route.isFinished) {
                    memory.owner = route
                    route.visitRevision = UUID()
                }
            }
        }
        try RouteMemoryChange.save(writer, including: [memory.key])
        return memory.key
    }

    static var list: FetchDescriptor<RouteMemory> {
        let prefix = RouteMemory.siriPrefix
        return FetchDescriptor(predicate: #Predicate { $0.key.starts(with: prefix) },
                               sortBy: [SortDescriptor(\.anchorEnd, order: .reverse)])
    }

    @MainActor static func update(_ key: String, in container: ModelContainer, edit: (RouteMemory) -> Void) throws {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        guard let note = try writer.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == key })).first,
              note.isSiri else { throw VisitCorrection.Failure.sourceUnavailable }
        edit(note)
        if !note.isAnnotated {
            note.owner?.visitRevision = UUID()
            note.systemVisit?.editRevision = UUID()
            writer.delete(note)
        }
        try RouteMemoryChange.save(writer, including: [key])
    }

    private static func openVisit(for source: Source, at now: Date, in context: ModelContext) throws -> RecordedVisit? {
        guard let session = source.session, let period = source.monitoring else { return nil }
        let visits = try context.fetch(FetchDescriptor<RecordedVisit>(predicate: #Predicate { $0.sessionStart == period }))
        let current = TodayPlaceStay.SystemVisits(visits.map(RouteReviewCache.VisitVersion.init),
                                                 session: session, monitoring: period, now: now)
        guard let open = current.open, let arrival = open.arrival else { return nil }
        if let fix = source.fix, fix.timestamp >= arrival,
           fix.distance(from: CLLocation(latitude: open.latitude, longitude: open.longitude)) >
            max(SegmentBuilder.stayRadius, open.accuracy + fix.horizontalAccuracy) { return nil }
        return visits.first { $0.id == open.id }
    }
}
