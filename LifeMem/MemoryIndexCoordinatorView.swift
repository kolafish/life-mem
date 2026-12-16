import SwiftData
import SwiftUI

extension EnvironmentValues {
    @Entry var memoryIndexSnapshot: MemoryIndexSnapshot?
}

/// Keep work off the recorder path and invalidate readers before rebuilding.
struct MemoryIndexCoordinatorView: ViewModifier {
    let review: RouteReview?
    let active: Bool
    @Environment(\.modelContext) private var context
    @Environment(\.journalDirectory) private var directory
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scene
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @AppStorage("memoryIndexEnabled") private var enabled = false
    @State private var index: MemoryIndexStore?
    @State private var revision = UUID()
    @State private var pending: Set<String>?
    @State private var last: Published?
    @State private var destinations: [String: Set<Date>] = [:]

    private struct Request: Equatable {
        let review: UUID
        let revision: UUID
        let calendar: Calendar
        let names: UUID
        let labels: UUID
    }

    private struct Published {
        let request: Request
        let snapshot: MemoryIndexSnapshot
    }

    func body(content: Content) -> some View {
        let request = active && enabled && scene == .active ? review.map {
            Request(review: $0.id, revision: revision, calendar: calendar, names: names.snapshot.revision, labels: resolver.labelRevision)
        } : nil
        content
            .environment(\.memoryIndexSnapshot, request != nil && last?.request == request ? last?.snapshot : nil)
            .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { note in
                if let change = RouteMemoryChange.scope(of: note), !change.keys.isEmpty {
                    pending?.formUnion(change.keys)
                } else {
                    pending = nil
                }
                revision = UUID()
            }
            .onChange(of: request) { _, next in
                if next == nil {
                    last = nil
                    pending = nil
                    destinations = [:]
                }
            }
            .task(id: request) {
                guard let request, let review else { return }
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    let store: MemoryIndexStore
                    if let index { store = index }
                    else {
                        let root = directory
                        store = try await Task.detached(priority: .utility) { try MemoryIndexStore(directory: root) }.value
                        try Task.checkCancellation()
                        index = store
                    }
                    let full = last == nil || pending == nil || last?.request.calendar != calendar
                    let project = full || last?.request.review != review.id || last?.request.names != request.names || last?.request.labels != request.labels
                    let dates = project ? MemoryDocumentSeed.destinations(in: review.days) : destinations
                    var scope: Set<String>? = full ? nil : pending
                    if project, scope != nil {
                        for key in Set(destinations.keys).union(dates.keys) where destinations[key] != dates[key] {
                            scope?.insert(key)
                        }
                    }
                    var labels: [[String]] = []
                    if project {
                        for (i, place) in review.places.enumerated() {
                            if i.isMultiple(of: 32) {
                                await Task.yield()
                                try Task.checkCancellation()
                            }
                            let aliases = [place.visitName, names.name(for: place.coordinate),
                                           resolver.label(near: place.coordinate, names: names)]
                            labels.append(aliases.compactMap { $0 }.filter { !$0.isEmpty })
                        }
                    }
                    let update = try await store.refresh(container: context.container, calendar: calendar,
                        places: project ? review.places : nil, labels: labels, destinations: dates,
                        changedKeys: scope, expected: last?.snapshot.batch)
                    let mapping: [RouteVisit.ID: UUID]
                    if project {
                        mapping = try await store.mapping(review.places, in: update.batch)
                    } else {
                        mapping = last?.snapshot.places ?? [:]
                    }
                    try Task.checkCancellation()
                    guard revision == request.revision else { return }
                    destinations = dates
                    pending = []
                    last = Published(request: request, snapshot: .init(index: store, batch: update.batch, review: review.id, places: mapping))
                } catch MemoryIndexError.stale where last != nil {
                    if !Task.isCancelled && revision == request.revision {
                        // A cancelled writer may have committed just before the main actor published it.
                        last = nil
                        pending = nil
                        revision = UUID()
                    }
                } catch {
                    if !Task.isCancelled {
                        last = nil
                        pending = nil
                        index = nil
                    }
                }
            }
    }
}
