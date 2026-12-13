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
    private var checks: [UUID: HealthWorkout] = [:]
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
            let surviving = batch.deleted.isDisjoint(with: checks.keys)
                ? checks : Self.visibilityChecks(in: workouts, excluding: batch.deleted)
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
            next.checks = Self.visibilityChecks(in: next.workouts)
        }
        return (next, deletions, true)
    }

    private static func visibilityChecks(in workouts: [HealthWorkout], excluding deleted: Set<UUID> = []) -> [UUID: HealthWorkout] {
        var result: [UUID: HealthWorkout] = [:]
        var covered = Set<HKQuantityTypeIdentifier>()
        var missing = Set<HKWorkoutActivityType>()
        var legacy = Set<HKWorkoutActivityType>()
        for item in workouts.reversed() where !deleted.contains(item.id) {
            if item.distances.isEmpty {
                // Full access and denial both lack a date limit. Check one sample
                // per activity, separating legacy totals from missing distances.
                let first = item.meters == nil ? missing.insert(item.activity).inserted : legacy.insert(item.activity).inserted
                if first { result[item.id] = item }
            } else if !covered.isSuperset(of: item.distances.keys) {
                result[item.id] = item
                covered.formUnion(item.distances.keys)
            }
        }
        return result
    }
}
