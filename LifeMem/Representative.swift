import CoreGraphics
import CoreMedia
import Foundation
import Observation

struct ReviewPhotoCandidate: Equatable, Sendable {
    let id: String
    let event: String
    let taken: Date?
    var burst: String?
    var manual = false
    var voiced = false
    var favorite = false
    var userPick = false
    var noted = false
    var autoPick = false
    var utility = false
    var aesthetic: Float = 0

    private var priority: Int {
        (manual ? 32 : 0) + (voiced ? 16 : 0) + (favorite ? 8 : 0) +
        (userPick ? 4 : 0) + (noted ? 2 : 0) + (autoPick ? 1 : 0)
    }

    private static func preferred(_ a: Self, _ b: Self) -> Bool {
        if a.priority != b.priority { return a.priority > b.priority }
        if a.utility != b.utility { return !a.utility }
        if a.aesthetic != b.aesthetic { return a.aesthetic > b.aesthetic }
        if a.taken != b.taken { return (a.taken ?? .distantFuture) < (b.taken ?? .distantFuture) }
        return a.id < b.id
    }

    // Round robin over timeline events before spending a second slot on the same stop.
    static func shortlist(_ input: [Self], limit: Int = 12, reserving voices: [Self] = []) -> [Self] {
        let sorted = input.sorted(by: preferred)
        var counts: [String: Int] = [:]
        var rounds = [[Self]]()
        var moments = Dictionary(grouping: voices, by: \.event)
        var alternates = [Self]()
        for item in sorted {
            let round = counts[item.event, default: 0]
            guard round < limit else { continue }
            let repeated = moments[item.event, default: []].contains { earlier in
                if let burst = item.burst, burst == earlier.burst { return true }
                guard let a = earlier.taken, let b = item.taken else { return false }
                return abs(a.timeIntervalSince(b)) < 8
            }
            if repeated {
                if alternates.count < limit { alternates.append(item) }
                continue
            }
            moments[item.event, default: []].append(item)
            if rounds.count == round { rounds.append([]) }
            rounds[round].append(item)
            counts[item.event] = round + 1
        }
        let distinct = Array(rounds.joined().prefix(limit))
        return distinct + alternates.prefix(limit - distinct.count)
    }

    // Reading a timeline or a journal must keep every recording and transcript accessible.
    static func readingShortlist(_ input: [Self]) -> [Self] {
        let voices = input.filter(\.voiced)
        guard voices.count < 3 else { return voices }
        return voices + shortlist(input.filter { !$0.voiced }, limit: 12 - voices.count, reserving: voices)
    }

    static func select(_ input: [Self], keepVoices: Bool = false,
                       similar: (String, String) -> Bool = { _, _ in false }) -> [String] {
        var chosen = keepVoices ? input.filter(\.voiced) : []
        if chosen.count >= 3 { return chosen.map(\.id) }
        let ranked = input.sorted(by: preferred)
        for requireNewEvent in [true, false] {
            for item in ranked {
                guard !chosen.contains(where: { other in
                    if item.id == other.id || (item.burst != nil && item.burst == other.burst) { return true }
                    guard item.event == other.event else { return false }
                    if requireNewEvent || similar(item.id, other.id) { return true }
                    guard let left = item.taken, let right = other.taken else { return false }
                    return abs(left.timeIntervalSince(right)) < 8
                }) else { continue }
                chosen.append(item)
                if chosen.count == 3 { return chosen.map(\.id) }
            }
        }
        return chosen.map(\.id)
    }
}

struct ReviewVideoRevision: Hashable {
    let id: String
    let modified: Date?

    func canContinue(active: Bool, matches: [Self]) -> Bool {
        active && matches.contains(self)
    }
}

struct ReviewVideoHighlights {
    let frame: CMTime?
    let starts: [CMTime]
    var cover: CGImage?

    init(duration: TimeInterval, frame: CMTime?, ranges: [CMTimeRange]) {
        func valid(_ time: CMTime) -> Bool {
            time.seconds.isFinite && time.seconds >= 0 && time.seconds < duration
        }
        self.frame = frame.flatMap { valid($0) ? $0 : nil }
        starts = Array(ranges.lazy.filter {
            valid($0.start) && $0.duration.seconds.isFinite && $0.duration.seconds > 0
        }.prefix(3).map(\.start))
    }

    var isEmpty: Bool { frame == nil && starts.isEmpty }
}

@MainActor @Observable
final class ReviewVideoSelections {
    private var results: [ReviewVideoRevision: ReviewVideoHighlights] = [:]
    private static var recent: [(ReviewVideoRevision, ReviewVideoHighlights)] = []

    subscript(_ revision: ReviewVideoRevision) -> ReviewVideoHighlights? { results[revision] }

    // Show cached results immediately, even when an earlier video is still being analyzed.
    func prepare<Asset>(_ assets: [Asset], revision: (Asset) -> ReviewVideoRevision,
                        analyze: (Asset) async -> ReviewVideoHighlights?) async {
        guard !Task.isCancelled else { return }
        let matches = Set(assets.map(revision))
        var ready = results.filter { matches.contains($0.key) }
        for (key, selection) in Self.recent where matches.contains(key) {
            ready[key] = selection
        }
        results = ready
        for asset in assets {
            guard !Task.isCancelled else { return }
            let key = revision(asset)
            if results[key] != nil { continue }
            let selection = await analyze(asset)
            guard !Task.isCancelled else { return }
            // A missing local file or a transient error should be retried on the next visit.
            results[key] = selection ?? ReviewVideoHighlights(duration: 0, frame: nil, ranges: [])
            if let selection, key.modified != nil {
                Self.recent.removeAll { $0.0.id == key.id }
                Self.recent.append((key, selection))
                if Self.recent.count > 24 { Self.recent.removeFirst() }
            }
        }
    }
}
