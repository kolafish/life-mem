import CoreLocation
import Foundation

struct MemoryAnchor: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case stay, trip, gap }
    var start: Date
    var end: Date
    let kind: Kind
    var coordinate: StoredCoordinate?
    var source: UUID?

    func overlap(with other: Self) -> TimeInterval? {
        guard kind == other.kind else { return nil }
        if kind == .stay, let a = coordinate, let b = other.coordinate,
           a.coordinate.location.distance(from: b.coordinate.location) > SegmentBuilder.stayRadius { return nil }
        let seconds = min(end, other.end).timeIntervalSince(max(start, other.start))
        if seconds == 0, start == end || other.start == other.end { return 0 }
        return seconds > 0 ? seconds : nil
    }

    mutating func include(_ other: Self) {
        start = min(start, other.start)
        end = max(end, other.end)
    }
}

extension RouteReviewEntry {
    var isJournalSlice: Bool { journalKey.contains("/interval/") }

    func matchesJournalAnchor(_ saved: MemoryAnchor) -> Bool {
        let current = semanticAnchor
        guard saved.source == nil || saved.source == current.source || saved.source.map(sourceRoutes.contains) == true else { return false }
        return saved.overlap(with: current) != nil || sourceAnchors.contains {
            saved.source != nil && $0.source == saved.source && saved.overlap(with: $0) != nil
        }
    }

    var semanticAnchor: MemoryAnchor {
        .init(start: startedAt, end: endedAt, kind: stay == nil ? .trip : .stay,
              coordinate: stay?.journalPosition ?? endpoints?.journalOrigin,
              source: journalKey.split(separator: "/").first.flatMap { UUID(uuidString: String($0)) } ?? memoryKey?.owner)
    }
}


enum EarlierRouteLayout: CaseIterable, Sendable { case original, indoor, intermediate, archive }

// Saved selections refer to the row boundaries in effect when they were made.
// Rebuild those rows only when an existing custom journal is opened.
final class LegacyJournalTimeline {
    private var loadAll: (() -> [RouteReviewDay])?
    private let loadDay: ((Date) -> RouteReviewDay)?
    private var cached: [Date: RouteReviewDay] = [:]

    init(load: @escaping () -> [RouteReviewDay]) { loadAll = load; loadDay = nil }
    init(loadDay: @escaping (Date) -> RouteReviewDay) { self.loadDay = loadDay }

    func day(_ date: Date) -> RouteReviewDay {
        if let loadAll {
            cached = Dictionary(uniqueKeysWithValues: loadAll().map { ($0.date, $0) })
            self.loadAll = nil
        }
        if let day = cached[date] { return day }
        let day = loadDay?(date) ?? RouteReviewDay(date: date, entries: [])
        cached[date] = day
        return day
    }

}

struct JournalEdition: Codable, Equatable {
    var title = ""
    // nil follows the whole day, including later recordings. An empty set is a deliberate empty page.
    var selected: Set<String>?

    var selectedIntervals: Set<MemoryAnchor>?

    func anchored(in day: RouteReviewDay, editing displayed: RouteReviewDay? = nil) -> Self {
        guard selectedIntervals == nil, let selected else { return self }
        let parts = (displayed ?? source(for: day)).entries.flatMap(\.journalParts)
        guard selected.isSubset(of: Set(parts.map(\.journalKey))) else { return self }
        var edition = self
        let chosen = parts.filter { selected.contains($0.journalKey) }
        let intervals = Set(chosen.map(\.semanticAnchor))
        let current = day.entries.flatMap(\.journalParts)
        // Keep the historical projection when a merged row would widen a curated selection.
        guard intervals.allSatisfy({ interval in
            current.contains { $0.semanticAnchor == interval } ||
                chosen.contains { $0.isJournalSlice && $0.semanticAnchor == interval }
        }) else { return self }
        edition.selectedIntervals = intervals
        return edition
    }

    func includes(_ entry: RouteReviewEntry) -> Bool {
        if let selectedIntervals {
            if entry.isLocationlessMemory, selected?.contains(entry.journalKey) == true {
                return selectedIntervals.contains(where: entry.matchesJournalAnchor)
            }
            let current = entry.semanticAnchor
            return selectedIntervals.contains { interval in
                interval.start <= current.start && current.end <= interval.end && entry.matchesJournalAnchor(interval)
            }
        }
        return selected?.contains(entry.journalKey) ?? true
    }

    var usesIndoorLayout: Bool?

    var includesIntermediateStops: Bool?

    var coalescesNearbyStays: Bool?

    private var earlierLayout: EarlierRouteLayout? {
        guard selectedIntervals == nil, selected != nil, coalescesNearbyStays != true else { return nil }
        if includesIntermediateStops == true { return .intermediate }
        return usesIndoorLayout == true ? .indoor : .original
    }

    // Early editions retained the selected journal keys but omitted each interval's source.
    func resolvingSources(in day: RouteReviewDay) -> Self {
        guard let intervals = selectedIntervals, intervals.contains(where: { $0.source == nil }) else { return self }
        let keys = selected ?? []
        func owner(of key: String) -> UUID? {
            key.split(separator: "/").first.flatMap { UUID(uuidString: String($0)) }
        }
        func savedStart(_ key: String) -> Date? {
            let fields = key.split(separator: "/")
            if let cut = fields.lastIndex(of: "interval"), fields.indices.contains(cut + 1), let bits = UInt64(fields[cut + 1]) {
                return Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))
            }
            guard fields.count == 3, ["observation", "venue-observation", "pause", "intermediate-pause", "approach"].contains(String(fields[1])),
                  let bits = UInt64(fields[2]) else { return nil }
            return Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))
        }
        var candidates = day.entries.flatMap(\.journalParts)
        if let former = day.archiveFallback?.day(day.date) {
            candidates += former.entries.flatMap(\.journalParts)
            for timeline in former.earlierTimelines.values { candidates += timeline.day(day.date).entries.flatMap(\.journalParts) }
        }
        for timeline in day.earlierTimelines.values { candidates += timeline.day(day.date).entries.flatMap(\.journalParts) }
        var resolved = Set(intervals.filter { $0.source != nil })
        let missing = intervals.filter { $0.source == nil }
        for key in keys {
            let keyedRows = candidates.filter { $0.journalKey == key }
            let sources = Set(keyedRows.compactMap { $0.semanticAnchor.source })
            guard let source = owner(of: key) ?? (sources.count == 1 ? sources.first : nil) else { continue }
            let related = candidates.filter { $0.semanticAnchor.source == source || $0.sourceRoutes.contains(source) }
            guard !related.isEmpty else { continue }
            // The stored key predates reprojection. Its start may have been on the previous day.
            // A trip may draw from its preceding stay point before its first keyed moving fix.
            let starts = Set(keyedRows.map(\.startedAt) + (savedStart(key).map { [max(day.date, $0)] } ?? []))
            let possible = missing.filter { interval in
                (starts.contains(interval.start) || keys.count == 1 && missing.count == 1) &&
                    related.contains { $0.semanticAnchor.kind == interval.kind || $0.sourceAnchors.contains { $0.kind == interval.kind } }
            }
            let sameOrigin = possible.filter { option in
                guard let origin = option.coordinate else { return false }
                return related.contains { row in
                    guard row.startedAt == option.start, let site = row.semanticAnchor.coordinate else { return false }
                    return origin.coordinate.location.distance(from: site.coordinate.location) < 1
                }
            }
            let options = sameOrigin.isEmpty ? possible : possible.filter { $0.coordinate == nil || sameOrigin.contains($0) }
            guard var guaranteed = options.first else { continue }
            // Two old keys can share their origin and timestamp, and one route can later disappear.
            // Even a current exact endpoint cannot prove which original interval was longer.
            guaranteed.start = options.map(\.start).max()!
            guaranteed.end = options.map(\.end).min()!
            guard guaranteed.start < guaranteed.end || options.allSatisfy({ $0.start == guaranteed.start && $0.end == guaranteed.start }) else { continue }
            guaranteed.source = source
            resolved.insert(guaranteed)
        }
        var copy = self
        copy.selectedIntervals = resolved
        return copy
    }

    func source(for day: RouteReviewDay) -> RouteReviewDay {
        if selectedIntervals?.contains(where: { $0.source == nil }) == true { return resolvingSources(in: day).source(for: day) }
        if let archive = day.archiveFallback, let selected {
            if let selectedIntervals {
                let parts = day.entries.flatMap(\.journalParts)
                if selectedIntervals.contains(where: { anchor in
                    !parts.contains { $0.semanticAnchor == anchor || ($0.isLocationlessMemory && $0.matchesJournalAnchor(anchor)) }
                }) {
                    let former = archive.day(day.date)
                    if selected.isSubset(of: former.journalKeys),
                       selectedIntervals.allSatisfy({ anchor in former.entries.flatMap(\.journalParts).contains { $0.semanticAnchor == anchor } }) {
                        return former
                    }
                    return day.splittingEntries(at: selectedIntervals)
                }
            } else {
                let former = archive.day(day.date)
                return source(for: former)
            }
        }
        if let selectedIntervals { return day.splittingEntries(at: selectedIntervals) }
        guard let layout = earlierLayout else { return day }
        let timeline = day.earlierTimelines[layout] ?? day.earlierTimelines[.intermediate]
        return timeline?.day(day.date) ?? day
    }

    func project(_ day: RouteReviewDay) -> RouteReviewDay {
        if selectedIntervals?.contains(where: { $0.source == nil }) == true { return resolvingSources(in: day).project(day) }
        guard selected != nil || selectedIntervals != nil else { return day }
        let source = source(for: day)
        let entries = source.entries.flatMap { entry in
            let parts = entry.journalParts
            let included = parts.filter(includes)
            return included.count == parts.count ? [entry] : included
        }
        return RouteReviewDay(date: day.date, entries: entries, journalLayout: earlierLayout, photoContext: source.photoContext)
    }

    mutating func toggle(_ entry: RouteReviewEntry, in day: RouteReviewDay) {
        var keys = selected ?? day.journalKeys
        let parts = entry.journalParts.map(\.journalKey)
        if parts.allSatisfy(keys.contains) { keys.subtract(parts) } else { keys.formUnion(parts) }
        selected = keys
    }
}

extension RouteReviewDay {
    /// Combine after edition selection. Never span an omitted or clipped observation.
    var journalEntries: [RouteReviewEntry] {
        var result: [RouteReviewEntry] = []
        for row in entries {
            guard let previous = row.previousHomeVisit, let stay = row.stay,
                  var group = result.last, let last = group.journalParts.last,
                  last.stay?.id == previous, group.stay?.visitID == stay.visitID,
                  !last.isJournalSlice, !row.isJournalSlice else {
                result.append(row)
                continue
            }
            group.journalLegs = group.journalParts + [row]
            group.stay?.endedAt = row.endedAt
            let existing = Set(group.memoryKeys)
            group.additionalMemoryKeys += row.memoryKeys.filter { !existing.contains($0) }
            result[result.count - 1] = group
        }
        return result
    }

    func journalPlaceCount(for stops: [StayEvent]) -> Int {
        let visits = stops.map { stay in
            var visit = RouteVisit(id: stay.visitID, date: date, startedAt: stay.startedAt,
                                   endedAt: stay.endedAt, coordinate: stay.coordinate)
            visit.visitName = stay.visitName
            return visit
        }
        return RoutePlace.group(visits, within: SegmentBuilder.stayRadius).count
    }

    /// Keep the unselected portions in the source so they continue to bound shared notes and photos.
    fileprivate func splittingEntries(at intervals: Set<MemoryAnchor>) -> Self {
        func split(_ row: RouteReviewEntry) -> [RouteReviewEntry] {
            if row.isLocationlessMemory { return [row] }
            let selections = intervals.filter(row.matchesJournalAnchor)
            let cuts = Set(selections.flatMap { [$0.start, $0.end] }.filter { row.startedAt < $0 && $0 < row.endedAt })
            let instants = Set(selections.filter { $0.start == $0.end && row.startedAt < row.endedAt }.map(\.start))
            guard !cuts.isEmpty || !instants.isEmpty else { return [row] }
            let boundaries = [row.startedAt] + cuts.sorted() + [row.endedAt]
            let windows = Array(zip(boundaries, boundaries.dropFirst())) + instants.map { ($0, $0) }
            return windows.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.compactMap { start, end in
                var part = row
                part.journalKey += "/interval/" + String(start.timeIntervalSinceReferenceDate.bitPattern)
                if start == end { part.journalKey += "/point" }
                if let stay = row.stay {
                    part.stay?.startedAt = start
                    part.stay?.endedAt = end
                    part.stay?.observedSpans = stay.observedSpans?.compactMap { $0.intersection(with: DateInterval(start: start, end: end)) }
                } else {
                    part.segments = row.segments.compactMap { $0.clipped(from: start, to: end) }
                    if start == end { part.kind = .fragment; part.segments = Array(part.segments.prefix(1)) }
                    guard let first = part.segments.first, let last = part.segments.last else { return nil }
                    var ends = RouteReviewEntry.Endpoints(start: first.firstCoordinate, end: last.lastCoordinate)
                    ends.startName = start == row.startedAt ? row.endpoints?.startName : nil
                    ends.endName = end == row.endedAt ? row.endpoints?.endName : nil
                    part.endpoints = ends
                }
                return part
            }
        }
        let parts = entries.flatMap { row -> [RouteReviewEntry] in
            let legs = row.journalParts.flatMap(split)
            return legs.contains(where: \.isJournalSlice) ? legs : [row]
        }
        return RouteReviewDay(date: date, entries: parts, gaps: gaps, journalLayout: journalLayout, photoContext: photoContext)
    }

    var journalKeys: Set<String> { Set(entries.flatMap(\.journalParts).map(\.journalKey)) }
}

// Two resumed drive legs can share a note owner but appear as separate rows when a
// different route falls between them. Only publish shared material with a clear owner.
struct JournalMediaPlacement {
    private let groups: [RouteMemoryKey: [RouteReviewEntry]]
    private let picked: Set<String>
    private let includesWholeDay: Bool
    private let dayParts: [RouteReviewEntry]
    private let dayWindow: DateInterval

    init(day: RouteReviewDay, picked: RouteReviewDay, calendar: Calendar = .current) {
        dayWindow = calendar.dateInterval(of: .day, for: day.date) ?? DateInterval(start: day.date, duration: 86400)
        let day = picked.journalLayout.flatMap {
            (day.earlierTimelines[$0] ?? day.earlierTimelines[.intermediate])?.day(day.date)
        } ?? day
        var groups: [RouteMemoryKey: [RouteReviewEntry]] = [:]
        for entry in day.entries.flatMap(\.journalParts) {
            for key in entry.memoryKeys { groups[key, default: []].append(entry) }
        }
        self.groups = groups
        self.picked = picked.journalKeys
        includesWholeDay = picked.journalKeys == day.journalKeys
        dayParts = day.entries.flatMap(\.journalParts)
    }

    func includes(_ key: RouteMemoryKey, entry: RouteReviewEntry, taken: Date? = nil) -> Bool {
        guard let group = groups[key], let first = group.first else { return false }
        let parts = entry.journalParts
        func shows(_ row: RouteReviewEntry) -> Bool {
            picked.contains(row.journalKey) && parts.contains { $0.journalKey == row.journalKey }
        }
        if entry.isLocationlessMemory, group.contains(where: { $0.isLocationlessMemory && shows($0) }) { return true }
        // A pre-split note and untimed media may describe the entire former trip.
        // For a partial journal, only share them when the original span is covered.
        if !includesWholeDay, let anchor = key.anchor {
            let start = max(anchor.start, dayWindow.start)
            let end = min(anchor.end, dayWindow.end)
            guard start <= end else { return false }
            let original = dayParts.filter { row in
                guard row.semanticAnchor.source == key.owner || row.memoryKeys.contains(key) else { return false }
                if start == end { return row.startedAt <= start && start <= row.endedAt }
                if row.startedAt == row.endedAt { return start <= row.startedAt && row.startedAt < end }
                return row.startedAt < end && start < row.endedAt
            }
            let selected = original.filter { picked.contains($0.journalKey) }
            let complete = !original.isEmpty && original.count == selected.count &&
                selected.contains { $0.startedAt <= start } && selected.contains { $0.endedAt >= end }
            if !complete {
                guard let taken, selected.contains(where: { $0.startedAt <= taken && taken <= $0.endedAt }) else { return false }
            }
        }
        if !includesWholeDay, group.contains(where: \.isJournalSlice) {
            if let taken {
                return group.contains { shows($0) && $0.startedAt <= taken && (taken < $0.endedAt || $0.startedAt == taken && taken == $0.endedAt) }
            }
            guard let anchor = key.anchor else { return false }
            return group.contains { shows($0) && $0.startedAt <= max(anchor.start, dayWindow.start) &&
                min(anchor.end, dayWindow.end) <= $0.endedAt }
        }
        if let taken, group.count > 1 {
            let matching = group.filter { $0.startedAt <= taken && taken <= $0.endedAt }
            if matching.count == 1 { return shows(matching[0]) }
        }
        return shows(first) && group.allSatisfy { picked.contains($0.journalKey) }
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
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return JournalEdition(usesIndoorLayout: true, includesIntermediateStops: true, coalescesNearbyStays: true) }
    }

    func recover(with edition: JournalEdition) throws {
        do {
            _ = try read()
            throw CocoaError(.fileWriteFileExists)
        } catch is DecodingError {
            let backup = url.deletingPathExtension().appendingPathExtension(UUID().uuidString + ".damaged")
            try FileManager.default.copyItem(at: url, to: backup)
            do { try save(edition) }
            catch { try? FileManager.default.removeItem(at: backup); throw error }
        }
    }

    func save(_ edition: JournalEdition) throws {
        try JSONEncoder().encode(edition).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

extension RouteReviewDay {
    /// Mark only a midnight home stay that actually borders this selected trip in the source day.
    func journalHomeTransition(home: RouteReviewEntry, nextTo trip: RouteReviewEntry, departure: Bool, calendar: Calendar) -> Date? {
        guard let window = calendar.dateInterval(of: .day, for: date), let stay = home.stay, let ends = trip.endpoints,
              trip.kind == .trip, !trip.moves.isEmpty,
              departure ? stay.startedAt <= window.start : stay.endedAt >= window.end.addingTimeInterval(-1),
              let boundary = departure ? home.journalParts.last : home.journalParts.first,
              let index = entries.firstIndex(where: { $0.journalKey == boundary.journalKey }) else { return nil }
        let neighbor = index + (departure ? 1 : -1)
        guard entries.indices.contains(neighbor) else { return nil }
        let source = entries[neighbor]
        let edgePart = departure ? source.journalParts.first : source.journalParts.last
        let selectedPart = departure ? trip.journalParts.first : trip.journalParts.last
        guard edgePart?.journalKey == selectedPart?.journalKey,
              departure ? source.startedAt == trip.startedAt : source.endedAt == trip.endedAt else { return nil }
        let instant = departure ? trip.startedAt : trip.endedAt
        let edge = departure ? stay.endedAt : stay.startedAt
        let point = departure ? ends.start : ends.end
        guard abs(instant.timeIntervalSince(edge)) <= 120,
              point.location.distance(from: stay.coordinate.location) <= RouteReview.placeRadius else { return nil }
        return instant
    }
}

// Build from the edition's projected rows, including its clipped observations.
struct JournalRoute {
    struct Path {
        let section: String
        let points: [StoredCoordinate]
    }

    enum PlaceKind { case named, waypoint, observation }

    struct Place {
        let kind: PlaceKind
        let coordinate: StoredCoordinate
        let name: String
        var sections: Set<String>
    }

    let paths: [Path]
    let places: [Place]

    init(day: RouteReviewDay, named: (CLLocationCoordinate2D) -> String?) {
        var lines: [Path] = [], pins: [Place] = []
        func pin(_ coordinate: CLLocationCoordinate2D, _ name: String?, fallback: String, kind: PlaceKind = .waypoint, section: String) {
            let kind: PlaceKind = name == nil ? kind : .named
            let label = name ?? fallback
            if kind != .observation, let index = pins.firstIndex(where: {
                $0.kind == kind && $0.name == label && $0.coordinate.coordinate.location.distance(from: coordinate.location) < SegmentBuilder.stayRadius
            }) {
                pins[index].sections.insert(section)
            } else {
                pins.append(Place(kind: kind, coordinate: StoredCoordinate(coordinate), name: label, sections: [section]))
            }
        }
        for entry in day.entries {
            if let stay = entry.stay {
                pin(stay.coordinate, stay.visitName ?? named(stay.coordinate), fallback: "途中一站", section: entry.journalKey)
                continue
            }
            if entry.kind == .fragment && entry.moves.isEmpty {
                for segment in entry.segments {
                    guard let point = segment.coordinates.first else { continue }
                    pin(point, named(point), fallback: "记录点", kind: .observation, section: entry.journalKey)
                }
                continue
            }
            for segment in entry.segments {
                let points = segment.coordinates.map(StoredCoordinate.init)
                if !points.isEmpty { lines.append(Path(section: entry.journalKey, points: points)) }
            }
            let parts = entry.journalParts
            for (i, part) in parts.enumerated() {
                if let start = part.endpoints?.start ?? part.segments.first?.firstCoordinate {
                    let name = part.endpoints?.startName ?? named(start)
                    if name != nil || i == 0 { pin(start, name, fallback: "起点", section: entry.journalKey) }
                }
                if let end = part.endpoints?.end ?? part.segments.last?.lastCoordinate {
                    let name = part.endpoints?.endName ?? named(end)
                    if name != nil || i == parts.count - 1 { pin(end, name, fallback: "终点", section: entry.journalKey) }
                }
            }
        }
        paths = lines
        places = pins
    }

    struct Marker {
        let point: CGPoint
        var places: [Place]
        let numbered: Bool

        var names: [String] {
            let named = places.filter { $0.kind == .named }
            let landmarks = places.filter { $0.kind != .observation }
            let visible = !named.isEmpty ? named : (landmarks.isEmpty ? places : landmarks)
            var seen = Set<String>()
            return visible.map(\.name).filter { seen.insert($0).inserted }
        }

        var name: String { names.joined(separator: " / ") }
    }

    // Places too close for separate printed numbers share one marker and one legend entry.
    func markers(at points: [CGPoint]) -> [Marker] {
        var result: [Marker] = []
        let projected = Array(zip(places, points))
        let landmarks = projected.filter { $0.0.kind != .observation }
        let observations = projected.filter { $0.0.kind == .observation }
        // Place numbered landmarks first so a nearby sample cannot move their printed position.
        for (place, point) in landmarks + observations {
            if let i = result.firstIndex(where: { abs($0.point.x - point.x) < 18 && abs($0.point.y - point.y) < 18 }) {
                result[i].places.append(place)
            } else {
                result.append(Marker(point: point, places: [place], numbered: place.kind != .observation || result.isEmpty))
            }
        }
        return result
    }
}
