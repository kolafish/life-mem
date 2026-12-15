import Foundation

enum CourtSport: String, CaseIterable, Sendable {
    case badminton = "羽毛球", tennis = "网球", tableTennis = "乒乓", basketball = "篮球"
    case volleyball = "排球", squash = "壁球", pickleball = "匹克球"

    var symbol: String {
        switch self {
        case .badminton: return "figure.badminton"
        case .tennis: return "figure.tennis"
        case .tableTennis: return "figure.table.tennis"
        case .basketball: return "figure.basketball"
        case .volleyball: return "figure.volleyball"
        case .squash: return "figure.squash"
        case .pickleball: return "figure.pickleball"
        }
    }

    func uniqueVenue<T>(among candidates: [T], named: (T) -> String?) -> T? {
        if candidates.count == 1 { return candidates[0] }
        let matching = candidates.filter { recognizes(named($0)) }
        return matching.count == 1 ? matching[0] : nil
    }

    func recognizes(_ name: String?) -> Bool {
        guard let name else { return false }
        if name.contains(rawValue) { return true }
        if self == .tennis && name.localizedCaseInsensitiveContains("table tennis") { return false }
        let english = self == .tableTennis ? "table tennis" : String(describing: self)
        return name.localizedCaseInsensitiveContains(english)
    }
}

struct CourtWorkoutWindow {
    let interval: DateInterval
    private let active: [DateInterval]?
    private let duration: TimeInterval?

    init?(timing: WorkoutTiming, day: DateInterval) {
        guard timing.duration > 0, let interval = timing.interval(on: day), interval.duration > 0 else { return nil }
        self.interval = interval
        active = timing.active?.compactMap { $0.intersection(with: day) }
        duration = active?.reduce(0) { $0 + $1.duration }
        if duration == 0 { return nil }
    }

    func overlaps(_ window: DateInterval) -> Bool {
        (active ?? [interval]).contains { ($0.intersection(with: window)?.duration ?? 0) > 0 }
    }

    func qualifies(_ window: DateInterval) -> Bool {
        // Without pause timestamps only full containment establishes where the active minutes fell.
        guard let active, let duration else { return window.start <= interval.start && interval.end <= window.end }
        let overlap = active.reduce(0) { $0 + ($1.intersection(with: window)?.duration ?? 0) }
        return overlap >= 0.8 * duration
    }
}

enum WorkoutMotion: Equatable {
    case onFoot, bicycle, atPlace, other
    case court(CourtSport)
}

struct WorkoutChoice: Codable, Hashable, Sendable {
    enum Link: Codable, Hashable, Sendable {
        case independent
        case entry(String, DateInterval)
    }
    struct Selection: Codable, Hashable, Sendable {
        let interval: DateInterval
        let link: Link
    }

    var selections: [Selection] = []
    var hidden = false

    private func overlaps(_ first: DateInterval, _ second: DateInterval) -> Bool {
        first == second || max(first.start, second.start) < min(first.end, second.end)
    }

    func link(during interval: DateInterval) -> Link? {
        let matches = selections.filter { overlaps($0.interval, interval) }
        guard let first = matches.first else { return nil }
        // A timezone change can combine previously separate decisions in today's slice.
        guard matches.allSatisfy({ $0.link == first.link }),
              matches.reduce(0, { $0 + ($1.interval.intersection(with: interval)?.duration ?? 0) }) >= interval.duration
        else { return .independent }
        return first.link
    }

    mutating func setLink(_ link: Link?, during interval: DateInterval) {
        selections = selections.flatMap { selection -> [Selection] in
            guard overlaps(selection.interval, interval) else { return [selection] }
            var remainder: [Selection] = []
            if selection.interval.start < interval.start {
                remainder.append(Selection(interval: DateInterval(start: selection.interval.start, end: interval.start), link: selection.link))
            }
            if selection.interval.end > interval.end {
                remainder.append(Selection(interval: DateInterval(start: interval.end, end: selection.interval.end), link: selection.link))
            }
            return remainder
        }
        if let link { selections.append(Selection(interval: interval, link: link)) }
    }
}

/// Transient projection input. No workout identifiers or health samples are persisted.
struct CourtTraining: Hashable, Sendable {
    let sport: CourtSport
    let timing: WorkoutTiming
    var choice = WorkoutChoice()

    static func venues(for trainings: [Self], in days: [RouteReviewDay], calendar: Calendar,
                       places: RoutePlaceSnapshot?) -> [StayEvent.ID: StoredCoordinate] {
        guard let places, !trainings.isEmpty else { return [:] }
        let byDate = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0.entries) })
        var matches: [StayEvent.ID: Set<StoredCoordinate>] = [:]
        for training in trainings where !training.choice.hidden {
            for date in training.timing.days(in: calendar) {
                guard let entries = byDate[date], let day = calendar.dateInterval(of: .day, for: date),
                      let interval = training.timing.interval(on: day) else { continue }
                let placement = WorkoutPlacement.resolve(
                    timing: training.timing, day: day, motion: .court(training.sport), entries: entries,
                    choice: training.choice.link(during: interval),
                    placeName: { $0.visitName ?? places.savedPlace(near: $0.coordinate)?.name }
                )
                guard let stay = placement?.entry.stay, stay.visitName == nil,
                      let raw = stay.venueObservation?.coordinate,
                      let center = places.courtCenter(for: training.sport, near: raw, accuracy: stay.venueAccuracy ?? 0)
                else { continue }
                matches[stay.visitID, default: []].insert(StoredCoordinate(center))
            }
        }
        return matches.compactMapValues { $0.count == 1 ? $0.first : nil }
    }
}

struct WorkoutChoiceFile {
    let url: URL

    func read(removing deleted: Set<UUID> = []) throws -> [UUID: WorkoutChoice] {
        do {
            let saved = try JSONDecoder().decode([UUID: WorkoutChoice].self, from: Data(contentsOf: url))
            guard !deleted.isEmpty else { return saved }
            let kept = saved.filter { !deleted.contains($0.key) }
            if kept.count != saved.count { try save(kept) }
            return kept
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    func save(_ choices: [UUID: WorkoutChoice]) throws {
        if choices.isEmpty {
            do { try FileManager.default.removeItem(at: url) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
        } else {
            try JSONEncoder().encode(choices).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
}

extension RouteReviewEntry {
    var workoutTarget: String? {
        guard kind != .fragment else { return nil }
        let original = journalKey.components(separatedBy: "/interval/")[0]
        return (stay == nil ? "trip/" : "visit/") + original
    }

    func matchesWorkoutTarget(_ key: String, during range: DateInterval) -> Bool {
        guard workoutTarget != nil,
              workoutTarget == key || previousTripKey.map({ "trip/" + $0 == key }) == true || previousVisitKeys.contains(key) else { return false }
        if startedAt <= range.start, endedAt >= range.end { return true }
        // A manual link preserves the interval selected from the old card. Raw system
        // visits cannot reconstruct it when GPS also contributed to the displayed stop.
        return stay != nil && visitBoundaryWasCorrected && max(startedAt, range.start) < min(endedAt, range.end)
    }

    func workoutLink(during interval: DateInterval) -> WorkoutChoice.Link? {
        guard workoutTarget != nil else { return nil }
        // Merged trips can split again. Remember the original leg that overlaps the workout.
        let parts = journalParts.compactMap { part -> (String, DateInterval)? in
            guard let key = part.workoutTarget else { return nil }
            return (key, DateInterval(start: part.startedAt, end: part.endedAt))
        }
        let chosen = parts.max { lhs, rhs in
            let left = lhs.1.intersection(with: interval)?.duration ?? 0
            let right = rhs.1.intersection(with: interval)?.duration ?? 0
            if left != right { return left < right }
            let center = interval.start.addingTimeInterval(interval.duration / 2)
            func distance(_ span: DateInterval) -> TimeInterval {
                max(0, span.start.timeIntervalSince(center), center.timeIntervalSince(span.end))
            }
            return distance(lhs.1) > distance(rhs.1)
        }
        guard let (key, span) = chosen else { return nil }
        let covered = span.intersection(with: interval)
        return .entry(key, covered.flatMap { $0.duration > 0 ? $0 : nil } ?? span)
    }

    func workoutSpans(for motion: WorkoutMotion) -> [DateInterval] {
        guard workoutTarget != nil, stay?.isCandidate != true else { return [] }
        if let stay {
            guard motion == .atPlace else { return [] }
            if stay.isInferred == true {
                return observedPauseSpans + observedVisits.flatMap { $0.observedSpans ?? [DateInterval(start: $0.startedAt, end: $0.endedAt)] }
            }
            return stay.coverage
        }
        return moves.compactMap { move in
            guard (motion == .onFoot && move.mode == .walking) || (motion == .bicycle && move.mode == .cycling)
            else { return nil }
            return DateInterval(start: move.startedAt, end: move.endedAt)
        }
    }
}

private func mergedWorkoutIntervals(_ intervals: [DateInterval]) -> [DateInterval] {
    var merged: [DateInterval] = []
    for span in intervals.sorted(by: { $0.start < $1.start }) {
        if let last = merged.last, span.start <= last.end {
            merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, span.end))
        } else {
            merged.append(span)
        }
    }
    return merged
}

struct WorkoutPlacement {
    let entry: RouteReviewEntry
    let observed: [DateInterval]

    func appears(in journalEntry: RouteReviewEntry, choice: WorkoutChoice.Link?) -> Bool {
        if journalEntry.stay != nil, !journalEntry.journalLegs.isEmpty {
            return journalEntry.journalLegs.contains { $0.journalKey == entry.journalKey &&
                $0.startedAt == entry.startedAt && $0.endedAt == entry.endedAt }
        }
        if entry.journalKey == journalEntry.journalKey && entry.startedAt == journalEntry.startedAt && entry.endedAt == journalEntry.endedAt {
            return true
        }
        guard entry.journalParts.count > 1 else { return false }
        let selected = journalEntry.journalParts
        if case let .entry(key, span) = choice {
            return selected.contains { $0.matchesWorkoutTarget(key, during: span) }
        }
        let included = entry.journalParts.filter { leg in
            selected.contains { $0.journalKey == leg.journalKey && $0.startedAt == leg.startedAt && $0.endedAt == leg.endedAt }
        }
        return !observed.isEmpty && observed.allSatisfy { span in
            included.contains { $0.startedAt <= span.start && span.end <= $0.endedAt }
        }
    }

    static func resolve(timing: WorkoutTiming, day: DateInterval, motion: WorkoutMotion,
                        entries: [RouteReviewEntry], choice: WorkoutChoice.Link?,
                        placeName: (StayEvent) -> String? = { $0.visitName }) -> Self? {
        if let choice {
            guard case let .entry(key, original) = choice,
                  let required = original.intersection(with: day) else { return nil }
            let matches = entries.filter { entry in
                entry.workoutTarget != nil && entry.journalParts.contains { part in
                    part.matchesWorkoutTarget(key, during: required)
                }
            }
            guard matches.count == 1 else { return nil }
            return Self(entry: matches[0], observed: [])
        }
        if case let .court(sport) = motion {
            guard let workout = CourtWorkoutWindow(timing: timing, day: day) else { return nil }
            let candidates = entries.filter { entry in
                guard let stay = entry.stay else { return false }
                return workout.qualifies(DateInterval(start: stay.startedAt, end: stay.endedAt))
            }
            let match = sport.uniqueVenue(among: candidates) { entry in entry.stay.flatMap(placeName) }
            return match.map { Self(entry: $0, observed: []) }
        }
        guard let active = timing.active else { return nil }
        let local = active.compactMap { $0.intersection(with: day) }.filter { $0.duration > 0 }
        let duration = local.reduce(0) { $0 + $1.duration }
        guard duration > 0 else { return nil }

        var candidate: Self?
        for entry in entries {
            let spans = entry.workoutSpans(for: motion)
            let overlap = local.flatMap { active in spans.compactMap { $0.intersection(with: active) } }
                .filter { $0.duration > 0 }
            guard !overlap.isEmpty else { continue }
            // Two compatible observations make a single automatic destination ambiguous.
            if candidate != nil { return nil }
            let merged = mergedWorkoutIntervals(overlap)
            candidate = Self(entry: entry, observed: merged)
        }
        guard let candidate, candidate.observed.reduce(0, { $0 + $1.duration }) >= duration * 0.8 else { return nil }
        return candidate
    }
}

/// Day-detail association only. Journal selection still resolves against individual entries.
struct WalkWorkoutMatch {
    let walkID: RouteReviewEntry.ID
    let legCount: Int

    static func resolve(timing: WorkoutTiming, day: DateInterval, walks: [ReviewWalk],
                        entries: [RouteReviewEntry], choice: WorkoutChoice.Link?) -> Self? {
        guard choice == nil, !walks.isEmpty, timing.start >= day.start, timing.end <= day.end,
              let active = timing.active, timing.duration > 0 else { return nil }
        func overlap(_ span: DateInterval) -> TimeInterval {
            active.reduce(0) { $0 + ($1.intersection(with: span)?.duration ?? 0) }
        }
        let observed = entries.filter { entry in
            entry.workoutSpans(for: .onFoot).contains { overlap($0) > 0 }
        }
        guard !observed.isEmpty else { return nil }
        let candidates = walks.filter { walk in
            let ids = Set(walk.entries.map(\.id))
            return observed.allSatisfy { ids.contains($0.id) }
        }
        guard candidates.count == 1, let walk = candidates.first else { return nil }

        // Union overlapping phone samples before comparing coverage in both directions.
        let spans = walk.entries.flatMap { $0.workoutSpans(for: .onFoot) }
        let merged = mergedWorkoutIntervals(spans)
        let covered = merged.reduce(0.0) { $0 + overlap($1) }
        let walking = merged.reduce(0.0) { $0 + $1.duration }
        guard covered >= 0.8 * timing.duration, covered >= 0.8 * walking else { return nil }
        return Self(walkID: walk.id, legCount: observed.count)
    }
}
