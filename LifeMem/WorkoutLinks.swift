import Foundation

enum WorkoutMotion {
    case onFoot, bicycle, atPlace, other
}

struct WorkoutChoice: Codable, Equatable {
    enum Link: Codable, Equatable {
        case independent
        case entry(String, DateInterval)
    }
    struct Selection: Codable, Equatable {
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
        guard kind != .fragment && stay?.isCandidate != true else { return nil }
        return (stay == nil ? "trip/" : "visit/") + journalKey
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
        guard workoutTarget != nil else { return [] }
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

struct WorkoutPlacement {
    let entry: RouteReviewEntry
    let observed: [DateInterval]

    static func resolve(timing: WorkoutTiming, day: DateInterval, motion: WorkoutMotion,
                        entries: [RouteReviewEntry], choice: WorkoutChoice.Link?) -> Self? {
        if let choice {
            guard case let .entry(key, original) = choice,
                  let required = original.intersection(with: day) else { return nil }
            let matches = entries.filter { entry in
                entry.workoutTarget != nil && entry.journalParts.contains { part in
                    part.workoutTarget == key && part.startedAt <= required.start && part.endedAt >= required.end
                }
            }
            guard matches.count == 1 else { return nil }
            return Self(entry: matches[0], observed: [])
        }
        guard let active = timing.active else { return nil }
        let local = active.compactMap { $0.intersection(with: day) }.filter { $0.duration > 0 }
        let duration = local.reduce(0) { $0 + $1.duration }
        guard duration > 0 else { return nil }

        var candidate: Self?
        for entry in entries {
            let spans = entry.workoutSpans(for: motion)
            let overlap = local.flatMap { active in spans.compactMap { $0.intersection(with: active) } }
                .filter { $0.duration > 0 }.sorted { $0.start < $1.start }
            guard !overlap.isEmpty else { continue }
            // Two compatible observations make a single automatic destination ambiguous.
            if candidate != nil { return nil }
            var merged: [DateInterval] = []
            for span in overlap {
                if let last = merged.last, span.start <= last.end {
                    merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, span.end))
                } else {
                    merged.append(span)
                }
            }
            candidate = Self(entry: entry, observed: merged)
        }
        guard let candidate, candidate.observed.reduce(0, { $0 + $1.duration }) >= duration * 0.8 else { return nil }
        return candidate
    }
}
