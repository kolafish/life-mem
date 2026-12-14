import HealthKit

enum HealthDetail: String, CaseIterable, Identifiable {
    case routes = "训练路线"
    case steps = "时段步数"
    case heartRate = "训练心率"
    case energy = "训练活动能量"
    case sleep = "睡眠回顾"
    case daylight = "日照回顾"

    var id: Self { self }
    var key: String { "healthDetail." + rawValue }
    var readTypes: Set<HKObjectType> {
        switch self {
        // HealthKit validates the parent workout in this request, even after an earlier connection.
        case .routes: [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
        case .steps: [HKQuantityType(.stepCount)]
        case .heartRate: [HKQuantityType(.heartRate)]
        case .energy: [HKQuantityType(.activeEnergyBurned)]
        case .sleep: [HKCategoryType(.sleepAnalysis)]
        case .daylight: [HKQuantityType(.timeInDaylight)]
        }
    }
}

struct HealthWorkout: Identifiable {
    let id: UUID
    let activity: HKWorkoutActivityType
    let start: Date
    let end: Date
    let duration: TimeInterval
    let meters: Double?
    let source: String
    let indoor: Bool?
    var groupsOutdoorWalk: Bool {
        (activity == .hiking && indoor != true) || (activity == .walking && indoor == false)
    }

    var ascent: Double? = nil
    var transitions: [(time: Date, paused: Bool)] = []
    var distances: [HKQuantityTypeIdentifier: Double] = [:]
}

/// A cursor and its summaries live together for one connection, in memory only.
struct WorkoutHistory {
    struct Batch {
        let anchor: HKQueryAnchor
        let added: [HealthWorkout]
        let deleted: Set<UUID>
    }

    private var anchor: HKQueryAnchor?
    private var limits: [HKObjectType: Date] = [:]
    private var checkGroups: [[Int]] = []
    private var checkIndex = 0
    private(set) var workouts: [HealthWorkout] = []

    init() {}

    @MainActor
    func updating(limits: [HKObjectType: Date],
                  read: (HKQueryAnchor?) async throws -> Batch,
                  verify: (Set<UUID>) async throws -> [HealthWorkout]) async throws
        -> (history: Self, deleted: Set<UUID>, changed: Bool) {
        let previous = self.limits == limits ? anchor : nil
        var incremental = previous != nil
        var batch: Batch
        do {
            batch = try await read(previous)
        } catch let error as HKError where incremental && error.code == .errorInvalidArgument {
            batch = try await read(nil)
            incremental = false
        }

        var deletions = batch.deleted
        // An empty delta can also mean the app's read access changed. Compare
        // a bounded set of surviving workouts before reusing the snapshot.
        if incremental {
            let groups = batch.deleted.isEmpty ? checkGroups : Self.visibilityGroups(in: workouts, excluding: batch.deleted)
            var surviving: [UUID: HealthWorkout] = [:]
            for group in groups {
                let item = workouts[group[checkIndex % group.count]]
                surviving[item.id] = item
            }
            if !surviving.isEmpty {
                let visible = try await verify(Set(surviving.keys))
                let matches = visible.allSatisfy { item in
                    guard let old = surviving[item.id] else { return false }
                    return old.distances == item.distances && (!item.distances.isEmpty || old.meters == item.meters)
                }
                if !matches || Set(visible.map(\.id)) != Set(surviving.keys) {
                    batch = try await read(nil)
                    deletions.formUnion(batch.deleted)
                    incremental = false
                }
            }
        }

        var next = Self()
        if incremental && batch.added.isEmpty && batch.deleted.isEmpty {
            next = self
            next.anchor = batch.anchor
            next.checkIndex += 1
            return (next, [], false)
        }
        var additions = [UUID: HealthWorkout]()
        for workout in batch.added where !deletions.contains(workout.id) {
            additions[workout.id] = workout
        }
        if incremental {
            next.workouts = workouts.filter { !deletions.contains($0.id) && additions[$0.id] == nil }
        }
        next.workouts.append(contentsOf: additions.values)
        next.workouts.sort {
            $0.start == $1.start ? $0.id < $1.id : $0.start > $1.start
        }
        // An empty or inaccessible store has no sample to validate on the next read.
        if !next.workouts.isEmpty {
            next.anchor = batch.anchor
            next.limits = limits
            next.checkGroups = Self.visibilityGroups(in: next.workouts)
            if incremental { next.checkIndex = checkIndex + 1 }
        }
        return (next, deletions, true)
    }

    // Rotate witnesses even when the delta is empty. An indoor workout with no
    // distance must not permanently mask newly readable outdoor workouts.
    private static func visibilityGroups(in workouts: [HealthWorkout], excluding deleted: Set<UUID> = []) -> [[Int]] {
        var known = [HKQuantityTypeIdentifier: [Int]]()
        var missing = [HKWorkoutActivityType: [Int]]()
        var legacy = [HKWorkoutActivityType: [Int]]()
        for index in workouts.indices.reversed() {
            let item = workouts[index]
            guard !deleted.contains(item.id) else { continue }
            if !item.distances.isEmpty {
                for type in item.distances.keys { known[type, default: []].append(index) }
            } else if item.meters == nil {
                missing[item.activity, default: []].append(index)
            } else {
                legacy[item.activity, default: []].append(index)
            }
        }
        return Array(known.values) + Array(missing.values) + Array(legacy.values)
    }
}
