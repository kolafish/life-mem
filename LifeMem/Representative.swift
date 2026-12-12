import Foundation

struct ReviewPhotoCandidate: Sendable {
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
    static func shortlist(_ input: [Self], limit: Int = 12) -> [Self] {
        let sorted = input.sorted(by: preferred)
        var counts: [String: Int] = [:]
        var rounds = [[Self]]()
        var moments: [String: [Self]] = [:]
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

    static func select(_ input: [Self], similar: (String, String) -> Bool = { _, _ in false }) -> [String] {
        var chosen = [Self]()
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

struct ReviewVideoRevision: Equatable {
    let id: String
    let modified: Date?

    func canContinue(active: Bool, matches: [Self]) -> Bool {
        active && matches.contains(self)
    }
}
