import Foundation

enum WorkoutMotion {
    case onFoot, bicycle, atPlace, other
}

struct WorkoutChoice: Codable, Equatable {
    enum Link: Codable, Equatable {
        case independent
        case entry(String)
    }
    var link: Link?
    var hidden = false
}

struct WorkoutChoiceFile {
    let url: URL

    func read() throws -> [UUID: WorkoutChoice] {
        do {
            return try JSONDecoder().decode([UUID: WorkoutChoice].self, from: Data(contentsOf: url))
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

    func workoutSpans(for motion: WorkoutMotion) -> [DateInterval] {
        guard workoutTarget != nil else { return [] }
        if let stay {
            guard motion == .atPlace else { return [] }
            if stay.isInferred == true {
                return observedVisits.flatMap { $0.observedSpans ?? [DateInterval(start: $0.startedAt, end: $0.endedAt)] }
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
            guard case let .entry(key) = choice else { return nil }
            let matches = entries.filter { entry in
                entry.workoutTarget != nil && entry.journalParts.contains { $0.workoutTarget == key }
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
