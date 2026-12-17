import CoreLocation
import Foundation
import SwiftData

/// A display-only projection. A note never contributes points, boundaries or visit evidence.
struct SiriTimeline: Sendable {
    struct Note: Identifiable, Sendable {
        let id: String
        let source: QuickNoteSource
        let time: Date
        let site: StoredCoordinate?
        let owner: UUID?
        let text: String
        let draft: String?

        init?(_ memory: RouteMemory) {
            guard let source = QuickNoteSource(key: memory.key), let time = memory.anchorEnd,
                  !memory.text.isEmpty || memory.draft != nil else { return nil }
            id = memory.key
            self.source = source
            self.time = time
            site = memory.anchor?.coordinate
            owner = memory.owner?.id ?? memory.systemVisit?.id
            text = memory.text
            draft = memory.draft
        }
    }

    let days: [Date: [Note]]
    let hiddenDates: Set<Date>

    init(records: [RouteMemory], calendar: Calendar) {
        hiddenDates = Set(records.compactMap { memory in
            guard memory.isQuickNote, memory.siriHiddenAt != nil, let time = memory.anchorEnd else { return nil }
            return calendar.startOfDay(for: time)
        })
        let notes = records.lazy.filter { $0.siriHiddenAt == nil }.compactMap(Note.init).sorted {
            $0.time == $1.time ? $0.id < $1.id : $0.time < $1.time
        }
        days = Dictionary(grouping: notes) { calendar.startOfDay(for: $0.time) }
    }

    /// Match the cards people actually see, including a folded day at home and a live stay.
    struct Card {
        let entries: [RouteReviewEntry]
        var live: TodayPlaceStay?

        func covers(_ note: Note) -> Bool {
            func nearby(_ coordinate: CLLocationCoordinate2D) -> Bool {
                guard let site = note.site else { return true }
                return site.coordinate.location.distance(from: coordinate.location) <= SegmentBuilder.stayRadius
            }
            if let live, live.startedAt <= note.time, note.time <= (live.end ?? .distantFuture),
               nearby(live.center) { return true }
            func belongsToRecording(_ entry: RouteReviewEntry) -> Bool {
                guard let owner = note.owner else { return true }
                return entry.memoryKey?.owner == owner || entry.sourceRoutes.contains(owner)
            }
            if let first = entries.first, let stay = first.stay, stay.isCandidate != true,
               first.startedAt <= note.time, let last = entries.last, note.time <= last.endedAt,
               entries.allSatisfy({ $0.stay?.visitID == stay.visitID }),
               entries.contains(where: belongsToRecording) {
                // The displayed visit can span several indoor sampling windows.
                return nearby(stay.coordinate)
            }
            return entries.contains { entry in
                guard belongsToRecording(entry), entry.startedAt <= note.time, note.time <= entry.endedAt else { return false }
                if let stay = entry.stay { return stay.isCandidate != true && nearby(stay.coordinate) }
                return entry.kind == .trip && entry.segments.contains { segment in
                    segment.coordinate(at: note.time).map(nearby) == true
                }
            }
        }
    }

    /// Original keys can span several training slices. A timestamp on a shared
    /// boundary belongs to the slice that starts there. Never duplicate the source.
    struct Link {
        let card: Int
        let entry: RouteReviewEntry

        static func owner(in sources: [Self], at time: Date?) -> Self? {
            guard sources.count > 1, let time else { return sources.first }
            return sources.filter { source in
                source.entry.segments.contains { $0.movementStartedAt <= time && time <= $0.endedAt }
            }.max { $0.entry.startedAt < $1.entry.startedAt }
        }
    }

    struct Placement {
        var attached: [Int: [Note]] = [:]
        var separate: [Note] = []
    }

    func place(on date: Date, cards: [Card]) -> Placement {
        guard let notes = days[date] else { return Placement() }
        var linked: [String: [Link]] = [:]
        for (index, card) in cards.enumerated() {
            for entry in card.entries {
                for key in entry.memoryKeys where key.isQuickNote {
                    linked[key.value, default: []].append(Link(card: index, entry: entry))
                }
            }
        }
        var result = Placement()
        for note in notes {
            let index: Int?
            if let sources = linked[note.id] {
                index = Link.owner(in: sources, at: note.time)?.card
            } else {
                let matches = cards.indices.filter { cards[$0].covers(note) }
                index = matches.count == 1 ? matches[0] : nil
            }
            if let index { result.attached[index, default: []].append(note) }
            else { result.separate.append(note) }
        }
        return result
    }
}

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

        func matches(_ route: RecordedRoute, at fix: CLLocation) -> Bool {
            // Manual recording may have resumed an unfinished automatic continuation.
            guard let session else { return !route.isFinished && (route.isAutomatic != true || route.continuationOf != nil) }
            guard route.belongsToAutomaticSession(session) else { return false }
            if !route.isFinished && !stationary { return true }
            // A paused route may still be cached after a move to another place.
            guard let last = route.points.max(by: { $0.timestamp < $1.timestamp }),
                  (0...LocationSampling.maximumGap).contains(fix.timestamp.timeIntervalSince(last.timestamp)) else { return false }
            return fix.distance(from: last.locationPoint.fix) <= SegmentBuilder.stayRadius
        }
    }

    enum Failure: Error { case empty, pendingChanges }

    @MainActor @discardableResult
    static func save(_ words: String, at now: Date, source: Source, origin: QuickNoteSource = .siri,
                     in container: ModelContainer) throws -> String {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.empty }

        // The recorder must see the inverse relationship before it next saves a point or pause.
        // Only start on a clean context so a failure cannot roll back an unrelated edit.
        let writer = container.mainContext
        guard !writer.hasChanges else { throw Failure.pendingChanges }
        var committed = false
        defer { if !committed { writer.rollback() } }
        let memory = RouteMemory(key: origin.rawValue + UUID().uuidString, owner: nil, previous: nil)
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
                if let route, source.matches(route, at: fix) {
                    memory.owner = route
                    route.visitRevision = UUID()
                }
            }
        }
        try RouteMemoryChange.save(writer, including: [memory.key])
        committed = true
        return memory.key
    }

    static var list: FetchDescriptor<RouteMemory> {
        let siri = QuickNoteSource.siri.rawValue
        let dictation = QuickNoteSource.dictation.rawValue
        let keyboard = QuickNoteSource.keyboard.rawValue
        return FetchDescriptor(predicate: #Predicate {
            $0.key.starts(with: siri) || $0.key.starts(with: dictation) || $0.key.starts(with: keyboard)
        }, sortBy: [SortDescriptor(\.anchorEnd, order: .reverse)])
    }

    @MainActor static func setHidden(_ hidden: Bool, key: String, in container: ModelContainer) throws {
        try update(key, in: container) { $0.siriHiddenAt = hidden ? .now : nil }
    }

    @MainActor static func delete(_ key: String, in container: ModelContainer) throws {
        try update(key, in: container) { note in
            note.text = ""
            note.draft = nil
        }
    }

    @MainActor static func update(_ key: String, in container: ModelContainer, edit: (RouteMemory) -> Void) throws {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        guard let note = try writer.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == key })).first,
              note.isQuickNote else { throw VisitCorrection.Failure.sourceUnavailable }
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
