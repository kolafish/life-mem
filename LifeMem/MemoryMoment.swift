import Foundation

/// One set of visible owners for both the full timeline and the read-only home cards.
struct DayTimelineProjection {
    let date: Date
    let day: RouteReviewDay?
    let stays: [TodayPlaceStay]
    let walks: [ReviewWalk]
    let siriTimeline: SiriTimeline?

    static func hasContent(_ entry: RouteReviewEntry) -> Bool {
        entry.kind != .fragment || !entry.memoryKeys.isEmpty || !entry.moves.isEmpty
    }

    enum Row: Identifiable {
        case note(SiriTimeline.Note)
        case walk(ReviewWalk)
        case workout(DayWorkout)
        case entry(RouteReviewEntry)
        case stay(TodayPlaceStay, [RouteReviewEntry])
        case stayGroup(RouteReviewEntry, [RouteReviewEntry], TodayPlaceStay?)

        var id: AnyHashable {
            switch self {
            case let .note(note): AnyHashable(note.id)
            case let .walk(walk): AnyHashable(walk.id)
            case let .workout(item): AnyHashable(item.id)
            case let .entry(entry): AnyHashable(entry.id)
            case let .stay(stay, _): AnyHashable(stay.id)
            case let .stayGroup(first, _, _): AnyHashable(first.id)
            }
        }

        var start: Date {
            switch self {
            case let .note(note): note.time
            case let .walk(walk): walk.interval.start
            case let .workout(item): item.interval.start
            case let .entry(entry): entry.startedAt
            case let .stay(stay, _): stay.startedAt
            case let .stayGroup(first, _, _): first.startedAt
            }
        }

        var card: SiriTimeline.Card {
            switch self {
            case let .entry(entry): .init(entries: [entry])
            case let .stay(stay, entries): .init(entries: entries, live: stay)
            case let .stayGroup(_, entries, live): .init(entries: entries, live: live)
            case let .walk(walk): .init(entries: walk.entries)
            case .note, .workout: .init(entries: [])
            }
        }
    }

    func rows(_ placements: DayWorkoutPlacements?, gaps: [RouteReviewEntry.ID: [TimelineGap]]) -> (rows: [Row], attached: [AnyHashable: [SiriTimeline.Note]]) {
        let rows = timeline(placements).filter { row in
            guard case let .entry(entry) = row else { return true }
            return Self.hasContent(entry) || !(gaps[entry.id] ?? []).isEmpty || !(placements?.attached[entry.id] ?? []).isEmpty
        }
        guard let siriTimeline, siriTimeline.days[date] != nil else { return (rows, [:]) }
        let placement = siriTimeline.place(on: date, cards: rows.map(\.card))
        let attached = Dictionary(uniqueKeysWithValues: placement.attached.map { (rows[$0.key].id, $0.value) })
        let all = rows + placement.separate.map(Row.note)
        return (all.sorted { $0.start < $1.start }, attached)
    }

    private func timeline(_ placements: DayWorkoutPlacements?) -> [Row] {
        let groups = day?.timelineGroups(outside: walks) ?? []
        var entries = groups.filter { $0.count == 1 }.compactMap(\.first)
        var rows = (placements?.standalone ?? []).filter { $0.nearbyStay == nil || stays.isEmpty }.map(Row.workout)
        var remainingStays = stays
        for group in groups where group.count > 1 {
            let live = remainingStays.firstIndex { $0.continuesVisitGroup(group) }.map { remainingStays.remove(at: $0) }
            rows.append(.stayGroup(group[0], group, live))
        }
        entries += walks.flatMap(\.outside)
        rows += walks.map(Row.walk)
        for stay in remainingStays {
            let covered = entries.filter(stay.covers)
            let ids = Set(covered.map(\.id))
            entries.removeAll { ids.contains($0.id) }
            if covered.isEmpty, walks.contains(where: { $0.entries.contains(where: stay.covers) }) { continue }
            rows.append(.stay(stay, covered))
        }
        return (rows + entries.map(Row.entry)).sorted { $0.start < $1.start }
    }
}

/// Ephemeral grouping only. Keep the original owners for editing, playback and navigation.
struct MemoryMoment: Identifiable {
    struct Attachment: Identifiable {
        let entry: RouteReviewEntry
        let key: RouteMemoryKey
        var id: String { key.value }
    }

    struct Picture: Identifiable {
        let source: Attachment
        let photo: GalleryPhoto
        var id: String { photo.id }
        var hasImage: Bool { photo.asset != nil || photo.saved?.thumbnail != nil || photo.saved?.image != nil }
    }

    let id: AnyHashable
    let start: Date
    let entry: RouteReviewEntry?
    let stay: TodayPlaceStay?
    let notes: [SiriTimeline.Note]
    var attachments: [Attachment] = []
    var pictures: [Picture] = []
    var workouts: [DayWorkout] = []
    var gap: TimelineGap?

    var latest: Date {
        let photo = pictures.compactMap(\.photo.taken).max() ?? start
        let workout = workouts.map(\.interval.end).max() ?? start
        return max(photo, workout, notes.last?.time ?? start)
    }

    @MainActor var cover: Picture? {
        let images = pictures.filter(\.hasImage)
        guard images.count > 1 else { return images.first }
        let candidates = images.map { $0.photo.candidate(id: $0.id, event: "moment") }
        let best = ReviewPhotoCandidate.shortlist(candidates, limit: 1).first?.id
        return images.first { $0.id == best } ?? images.first
    }

    @MainActor
    static func assemble(day: RouteReviewDay, projection: DayTimelineProjection, placements: DayWorkoutPlacements,
                         memories: DayMemories, library: DayLibraryContext, calendar: Calendar) -> [Self] {
        let gaps = day.gapRows
        let byEntry = Dictionary(uniqueKeysWithValues: day.entries.enumerated().map { ($0.element.id, gaps[$0.offset] ?? []) })
        let timeline = projection.rows(placements, gaps: byEntry)
        var moments: [Self] = []
        var sources: [String: [TimelineSourceLink]] = [:]
        var originals: [String: Attachment] = [:]
        var seenWorkouts = Set<UUID>()
        let entries = Dictionary(uniqueKeysWithValues: day.entries.map { ($0.id, $0) })

        for (index, row) in timeline.rows.enumerated() {
            let card = row.card
            var notes = timeline.attached[row.id] ?? []
            var workouts = card.entries.flatMap { placements.attached[$0.id] ?? [] }
            switch row {
            case let .note(note): notes.append(note)
            case let .workout(item): workouts.append(item)
            case let .walk(walk):
                if let item = placements.onWalk[walk.id] { workouts.append(item) }
            default: break
            }
            if let stay = card.live {
                workouts += placements.standalone.filter { $0.nearbyStay?.id == stay.id }
            }
            let unique = workouts.filter { seenWorkouts.insert($0.id).inserted }
            moments.append(Self(id: row.id, start: row.start, entry: card.entries.first, stay: card.live,
                                notes: notes.filter { !$0.text.isEmpty },
                                workouts: unique.sorted { $0.interval.start < $1.interval.start }))
            for entry in card.entries {
                let owner = entry.originalID.flatMap { entries[$0] } ?? entry
                for key in owner.memoryKeys where !key.isQuickNote {
                    originals[key.value] = Attachment(entry: owner.displaying(key), key: key)
                    sources[key.value, default: []].append(.init(card: index, entry: entry))
                }
            }
        }

        var seenPhotos = Set<String>()
        let dates = day.photoContext.dates
        for source in originals.values.sorted(by: { ($0.entry.startedAt, $0.id) < ($1.entry.startedAt, $1.id) }) {
            guard let links = sources[source.id], let first = links.first else { continue }
            if let memory = memories.notes[source.id], !memory.text.isEmpty || memory.voiceDuration != nil {
                moments[first.card].attachments.append(source)
            }
            let photos = GalleryPhoto.visible(attachments: memories.photos[source.id] ?? [], key: source.key,
                                              libraryContext: library, on: day, calendar: calendar, ownerDays: dates[source.key])
            for photo in photos where seenPhotos.insert(photo.id).inserted {
                let owner = TimelineSourceLink.owner(in: links, at: photo.taken) ?? first
                moments[owner.card].pictures.append(Picture(source: source, photo: photo))
            }
        }
        for gap in day.gaps where !GapAccount(memories.notes[gap.key.value]).isEmpty {
            moments.append(Self(id: gap.id, start: max(gap.interval.start, day.date), entry: nil,
                                stay: nil, notes: [], gap: gap))
        }
        return moments.filter {
            !$0.notes.isEmpty || !$0.attachments.isEmpty || !$0.pictures.isEmpty || !$0.workouts.isEmpty || $0.gap != nil
        }.sorted { $0.latest > $1.latest }
    }
}
