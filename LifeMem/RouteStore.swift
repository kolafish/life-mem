import Foundation
import SwiftData

@MainActor
enum RouteStore {
    static func open(directory: URL) throws -> ModelContainer {
        let schema = Schema([RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self, RecordedVisit.self, RemovedVisitReceipt.self])
        var directory = directory
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        try directory.setResourceValues(resources)
        let configuration = ModelConfiguration(
            schema: schema,
            url: directory.appending(path: "routes.store"),
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        container.mainContext.autosaveEnabled = false
        try MemoryAnchorMigration.run(in: container, directory: directory, calendar: .current)
        return container
    }
}

@MainActor
enum MemoryAnchorMigration {
    static func run(in container: ModelContainer, directory: URL, calendar: Calendar) throws {
        let marker = directory.appending(path: "memory-anchors-v1")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let memories = try context.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.anchorKind == nil }))
        let points = try context.fetch(FetchDescriptor<RoutePoint>(predicate: #Predicate { $0.pauseVisitDecision != nil || $0.visitName != nil }))
        let arrivals = try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.arrivalDecision != nil }))
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("journal-") && $0.pathExtension == "json" }
        if !memories.isEmpty || !points.isEmpty || !arrivals.isEmpty || !files.isEmpty {
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
            let review = RouteReview(routes: routes, calendar: calendar)
            var windows: [String: MemoryAnchor] = [:]
            func collect(_ rows: [RouteReviewEntry]) -> [String: MemoryAnchor] {
                var result: [String: MemoryAnchor] = [:]
                for row in rows.flatMap(\.journalParts) {
                    guard let key = row.memoryKey else { continue }
                    if result[key.value] == nil { result[key.value] = row.semanticAnchor }
                    else { result[key.value]?.include(row.semanticAnchor) }
                }
                return result
            }
            windows = collect(review.days.flatMap(\.entries))
            // Resolve retired observation keys against the frozen layouts that originally emitted them.
            for layout in EarlierRouteLayout.allCases.reversed() where memories.contains(where: { windows[$0.key] == nil && $0.gapStart == nil }) {
                let rows = review.days.flatMap { day in day.earlierTimelines[layout]?.day(day.date).entries ?? [] }
                windows.merge(collect(rows)) { current, _ in current }
            }
            for memory in memories {
                if let start = memory.gapStart, let end = memory.gapEnd, start <= end {
                    memory.anchor = MemoryAnchor(start: start, end: end, kind: .gap)
                } else if let anchor = windows[memory.key] { memory.anchor = anchor }
            }
            // Reveal suppressed rows only inside this private migration context to recover their true extent.
            let ignoredPoints = points.filter { $0.pauseVisitDecision == "ignored" }
            let ignoredArrivals = arrivals.filter { $0.arrivalDecision == "ignored" }
            for point in ignoredPoints { point.pauseVisitDecision = "confirmed" }
            for route in ignoredArrivals { route.arrivalDecision = "confirmed" }
            let revealed = ignoredPoints.isEmpty && ignoredArrivals.isEmpty ? review : RouteReview(routes: routes, calendar: calendar)
            let stays = Dictionary(grouping: revealed.days.flatMap(\.entries).compactMap(\.stay), by: \.visitID)
            for point in ignoredPoints { point.pauseVisitDecision = "ignored" }
            for route in ignoredArrivals { route.arrivalDecision = "ignored" }
            for point in points {
                if let stay = stays[point.persistentModelID]?.first, let owner = point.route {
                    try VisitCorrection.saveDecision(for: stay, owner: owner, previous: nil,
                                                     name: point.pauseVisitName ?? point.visitName,
                                                     decision: point.pauseVisitDecision ?? "confirmed", in: context)
                }
            }
            for route in arrivals {
                if let stay = stays[route.persistentModelID]?.first, let decision = route.arrivalDecision {
                    try VisitCorrection.saveDecision(for: stay, owner: route, previous: route.previousAutomaticRouteID,
                                                     name: route.arrivalName, decision: decision, in: context)
                }
            }
            try context.save()
            let targets = Set(files.map(\.lastPathComponent))
            for day in review.days {
                let file = JournalEditionFile(directory: directory, day: day.date, calendar: calendar)
                guard targets.contains(file.url.lastPathComponent) else { continue }
                // Damaged editions remain recoverable in the journal editor.
                do {
                    let old = try file.read()
                    let updated = old.anchored(in: day)
                    if updated != old { try file.save(updated) }
                } catch is DecodingError { continue }
            }
        }
        try Data().write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
