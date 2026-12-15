import CoreLocation
import Foundation

struct JournalPhoto: Identifiable {
    let sectionID: String
    let key: RouteMemoryKey
    let photo: GalleryPhoto
    var id: String { photo.saved?.id.uuidString ?? photo.id }
    var order: (Date, String) { (photo.taken ?? photo.saved?.added ?? .distantPast, id) }
    var transcript: String? {
        guard let text = photo.saved?.voiceTranscript?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    var voiced: Bool { photo.saved?.voiceDuration != nil }

    func matches(_ other: JournalPhoto?) -> Bool { id == other?.id && key == other?.key }
}

struct JournalRecording: Identifiable {
    let key: RouteMemoryKey
    let duration: Double
    let transcript: String?
    let readAudio: @MainActor () -> Data?
    var id: String { key.value }
}

struct JournalPhotoRow: Identifiable {
    let first: JournalPhoto
    let second: JournalPhoto?
    var id: String { first.id }
}

struct JournalSection: Identifiable {
    enum Weight { case chapter, stop, passage }

    let entry: RouteReviewEntry
    let title: String
    let home: Bool
    let time: String
    var homeBoundary: (title: String, time: String)?

    func passageTitle() -> String { homeBoundary?.title ?? title }
    func passageTime() -> String { homeBoundary?.time ?? time }
    var passageText: String { [passageTime(), passageTitle(), detail].filter { !$0.isEmpty }.joined(separator: " · ") }
    let detail: String
    var recordingLabel: String { entry.stay == nil ? "行程原声" : "停留原声" }
    let notes: [String]
    var photos: [JournalPhoto]
    var recordings: [JournalRecording] = []
    var id: String { entry.journalKey }

    func weight(hasWorkout: Bool = false) -> Weight {
        if hasWorkout || !notes.isEmpty || !photos.isEmpty || !recordings.isEmpty { return .chapter }
        return entry.stay != nil && !home ? .stop : .passage
    }

    func photoRows(cover: JournalPhoto? = nil, showing selection: [JournalPhoto]? = nil) -> [JournalPhotoRow] {
        let photos = selection ?? self.photos
        var rows: [JournalPhotoRow] = []
        var index = 0
        while index < photos.count {
            let first = photos[index]
            let next = index + 1 < photos.count ? photos[index + 1] : nil
            let pairable = !first.voiced && next?.voiced == false && !first.matches(cover) && next?.matches(cover) != true
            let second = pairable ? next : nil
            rows.append(JournalPhotoRow(first: first, second: second))
            index += second == nil ? 1 : 2
        }
        return rows
    }
}

struct JournalMetric: Sendable {
    let label: String
    let value: String
}

// Both editions resolve the same selected material before deciding its visual weight.
struct JournalLayout {
    struct GapNote: Identifiable {
        let id: RouteMemoryKey
        let start: Date
        let time: String
        let words: String
    }
    enum Passage: Identifiable {
        case section(Int, JournalSection), gap(GapNote)

        var id: String {
            switch self {
            case let .section(_, section): "section/" + section.id
            case let .gap(note): "gap/" + note.id.value
            }
        }

        var start: Date {
            switch self {
            case let .section(_, section): section.entry.startedAt
            case let .gap(note): note.start
            }
        }
    }

    var passages: [Passage] {
        (sections.enumerated().map { Passage.section($0.offset, $0.element) } + gapNotes.map(Passage.gap)).sorted { $0.start < $1.start }
    }
    let gapNotes: [GapNote]
    let sections: [JournalSection]
    let routeMetrics: [JournalMetric]
    let mediaMetrics: [JournalMetric]
    let voiceCount: Int
    let summary: String
    let coverTitle: String
    let date: Date
    private let calendar: Calendar

    @MainActor init(source: RouteReviewDay, picked: RouteReviewDay, title: String,
                    dates: [RouteMemoryKey: [Date]], memories: DayMemories, library: DayLibraryContext,
                    names: RoutePlaceNames, resolver: PlaceResolver, calendar: Calendar) {
        self.calendar = calendar
        date = picked.date
        coverTitle = title.isEmpty ? Self.dateTitle(picked.date, calendar: calendar) : title
        gapNotes = picked.gaps.compactMap { gap in
            let account = GapAccount(memories.notes[gap.key.value])
            guard !account.isEmpty else { return nil }
            return GapNote(id: gap.key, start: max(picked.date, gap.interval.start), time: Self.time(gap.interval.start, gap.interval.end, day: picked.date, calendar: calendar),
                           words: [account.place, account.details].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        let placement = JournalMediaPlacement(day: source, picked: picked, calendar: calendar)
        func named(_ coordinate: CLLocationCoordinate2D) -> String? { resolver.label(near: coordinate, names: names) }

        let savedPlaces = names.snapshot
        var awayStops: [StayEvent] = []
        var stops: [String] = []
        var sections = picked.journalEntries.map { entry in
            let stay = entry.stay
            let name = stay.flatMap { $0.visitName ?? named($0.coordinate) }
            let home = stay.map { savedPlaces.isJournalHome(near: $0.coordinate, visitName: $0.visitName) } == true
            if let stay, !home {
                awayStops.append(stay)
                if stay.isCandidate != true, let name, stops.last != name { stops.append(name) }
            }
            let title = stay == nil ? picked.title(for: entry, named: named) : (name ?? "途中一站")
            let notes = entry.memoryKeys.compactMap { key -> String? in
                guard placement.includes(key, entry: entry), let text = memories.notes[key.value]?.text, !text.isEmpty else { return nil }
                return text
            }
            let recordings = entry.memoryKeys.compactMap { key -> JournalRecording? in
                guard RouteReviewDay.journalDay(for: nil, on: dates[key] ?? [picked.date], calendar: calendar) == picked.date,
                      placement.includes(key, entry: entry), let memory = memories.notes[key.value],
                      let duration = memory.voiceDuration else { return nil }
                return JournalRecording(key: key, duration: duration,
                                        transcript: memory.voiceTranscript.flatMap { $0.isEmpty ? nil : $0 },
                                        readAudio: { memory.voiceAudio })
            }
            let photos = entry.memoryKeys.flatMap { key in
                GalleryPhoto.visible(attachments: memories.photos[key.value] ?? [], key: key, libraryContext: library,
                                     on: picked, calendar: calendar, ownerDays: dates[key])
                    .filter { placement.includes(key, entry: entry, taken: $0.taken) }.map { JournalPhoto(sectionID: entry.journalKey, key: key, photo: $0) }
            }.sorted { $0.order < $1.order }

            let moves = entry.moves
            var details: [String] = []
            let durations = moves.reduce(into: [TravelMode: TimeInterval]()) { result, segment in
                result[segment.mode, default: 0] += max(0, segment.duration)
            }
            if stay == nil, durations.values.contains(where: { $0 > 0 }) {
                let mode = RouteJourney.dominantMode(in: durations)
                if mode != .unknown, mode.recordedTitle != title { details.append(mode.recordedTitle) }
            }
            let distance = moves.reduce(0) { $0 + $1.distanceMeters }
            if distance > 0 { details.append(Self.distance(distance)) }
            return JournalSection(entry: entry, title: title, home: home,
                                  time: Self.time(entry.startedAt, entry.endedAt, day: picked.date, calendar: calendar),
                                  detail: details.joined(separator: " · "), notes: notes, photos: photos, recordings: recordings)
        }
        Self.groupArrivalPhotos(in: &sections, source: source)
        if sections.count > 1 {
            let last = sections.count - 1
            for (i, neighbor, departure) in [(0, 1, true), (last, last - 1, false)] where sections[i].home {
                if let instant = source.journalHomeTransition(home: sections[i].entry, nextTo: sections[neighbor].entry,
                                                             departure: departure, calendar: calendar) {
                    sections[i].homeBoundary = (departure ? "从家出发" : "回到家",
                                                Self.time(instant, instant, day: date, calendar: calendar))
                }
            }
        }
        self.sections = sections
        switch stops.count {
        case 0: summary = ""
        case 1: summary = "在" + stops[0] + "留下足迹。"
        case 2: summary = "从" + stops[0] + "到" + stops[1] + "。"
        default: summary = "先到" + stops[0] + "，途经" + stops[1] + "，最后来到" + stops[stops.count - 1] + "。"
        }
        // When a page includes provisional stops, count its contents without asserting a visit.
        let placeLabel = awayStops.contains { $0.isCandidate == true } ? "收录地点" : "外出地点"
        let places = picked.journalPlaceCount(for: awayStops)
        var route: [JournalMetric] = []
        if picked.movingDistanceMeters > 0 { route.append(JournalMetric(label: "行程里程", value: Self.distance(picked.movingDistanceMeters))) }
        if places > 0 { route.append(JournalMetric(label: placeLabel, value: "\(places) 处")) }
        routeMetrics = route
        let photos = sections.flatMap(\.photos)
        voiceCount = photos.filter(\.voiced).count + sections.reduce(0) { $0 + $1.recordings.count }
        var media: [JournalMetric] = []
        if !photos.isEmpty { media.append(JournalMetric(label: "收录照片", value: "\(photos.count) 张")) }
        if voiceCount > 0 { media.append(JournalMetric(label: "语音瞬间", value: "\(voiceCount) 段")) }
        mediaMetrics = media
    }

    private static func groupArrivalPhotos(in sections: inout [JournalSection], source: RouteReviewDay) {
        // Only move the display of an arrival photo when both original, consecutive rows are included.
        let following = Dictionary(grouping: zip(source.entries, source.entries.dropFirst()), by: { $0.0.journalKey })
        for i in sections.indices.dropFirst() {
            let previous = sections[i - 1], next = sections[i]
            guard previous.notes.isEmpty, !previous.photos.isEmpty,
                  let neighbors = following[previous.id], neighbors.count == 1, neighbors.first?.1.journalKey == next.id,
                  let stay = next.entry.stay else { continue }
            let arrival = previous.photos.filter { item in
                previous.entry.presentsPhotoAtArrival(taken: item.photo.taken, coordinate: item.photo.coordinate, at: stay)
            }
            let ids = Set(arrival.map(\.id))
            sections[i - 1].photos.removeAll { ids.contains($0.id) }
            sections[i].photos.insert(contentsOf: arrival, at: 0)
        }
    }

    func span(workouts: [DateInterval] = []) -> String? {
        let active = sections.filter { !$0.home }.map { DateInterval(start: $0.entry.startedAt, end: $0.entry.endedAt) } + workouts
        let ranges = active.isEmpty ? sections.map { DateInterval(start: $0.entry.startedAt, end: $0.entry.endedAt) } : active
        guard let start = ranges.map(\.start).min(), let end = ranges.map(\.end).max() else { return nil }
        return Self.time(start, end, day: date, calendar: calendar)
    }

    private static func time(_ start: Date, _ end: Date, day: Date, calendar: Calendar) -> String {
        let window = calendar.dateInterval(of: .day, for: day)
        if let window, start <= window.start, end >= window.end { return "全天" }
        func clock(_ value: Date) -> String {
            let parts = calendar.dateComponents([.hour, .minute], from: value)
            return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        }
        let first = clock(max(start, window?.start ?? start))
        let last = window.map { end >= $0.end } == true ? "24:00" : clock(end)
        return first == last ? first : first + "–" + last
    }

    private static func dateTitle(_ date: Date, calendar: Calendar) -> String {
        "\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日"
    }

    private static func distance(_ meters: Double) -> String {
        meters < 1000 ? "\(Int(meters.rounded())) m" : "\((meters / 1000).formatted(.number.precision(.fractionLength(0...1)))) km"
    }
}
