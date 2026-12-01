import HealthKit
import SwiftUI

struct HealthWorkout: Identifiable {
    let id: UUID
    let activity: HKWorkoutActivityType
    let start: Date
    let end: Date
    let duration: TimeInterval
    let meters: Double?
    let source: String
    let indoor: Bool?

    var title: String {
        switch activity {
        case .walking: return indoor == true ? "室内步行" : "步行训练"
        case .running: return indoor.map { $0 ? "室内跑步" : "户外跑步" } ?? "跑步"
        case .cycling: return indoor.map { $0 ? "室内骑行" : "户外骑行" } ?? "骑行训练"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "力量训练"
        case .swimming: return "游泳"
        case .hiking: return "徒步"
        case .yoga: return "瑜伽"
        case .pilates: return "普拉提"
        case .highIntensityIntervalTraining: return "高强度间歇训练"
        case .elliptical: return "椭圆机训练"
        case .rowing: return "划船"
        case .badminton: return "羽毛球"
        case .tennis: return "网球"
        case .soccer: return "足球"
        case .basketball: return "篮球"
        case .dance, .cardioDance: return "舞蹈"
        case .coreTraining: return "核心训练"
        default: return "其他体能训练"
        }
    }

    var metrics: String {
        var text = routeDuration(duration)
        if let meters {
            text += " · \(routeDistance(meters))"
        }
        return text
    }
}

@MainActor
@Observable
final class HealthWorkouts {
    private let store = HKHealthStore()
    private let defaults: UserDefaults
    private let connectionKey = "readsHealthWorkouts"
    private var request = UUID()
    private(set) var connected: Bool
    private(set) var busy = false
    private(set) var message: String?
    private(set) var workouts: [HealthWorkout] = []

    init(defaults: UserDefaults) {
        self.defaults = defaults
        connected = defaults.bool(forKey: connectionKey)
    }

    private static let distances: [HKQuantityTypeIdentifier] = [
        .distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair,
        .distanceDownhillSnowSports
    ]

    func connect() async {
        guard !busy, !connected else { return }
        let token = UUID()
        request = token
        busy = true
        message = nil
        defer { if request == token { busy = false } }
        do {
            #if DEBUG && targetEnvironment(simulator)
            if !usesFixture { try await authorize() }
            #else
            try await authorize()
            #endif
            guard request == token else { return }
            connected = true
            defaults.set(true, forKey: connectionKey)
            await refresh()
        } catch {
            guard request == token else { return }
            message = "暂时无法关联。请检查 Apple 健康是否可用，再重试。"
        }
    }

    private func authorize() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw HKError(.errorHealthDataUnavailable) }
        var types: Set<HKObjectType> = [HKObjectType.workoutType()]
        for distance in Self.distances { types.insert(HKQuantityType(distance)) }
        try await store.requestAuthorization(toShare: [], read: types)
    }

    func refresh() async {
        guard connected else { return }
        let token = UUID()
        request = token
        busy = true
        defer { if request == token { busy = false } }
        do {
            let items: [HealthWorkout]
            #if DEBUG && targetEnvironment(simulator)
            if usesFixture { items = fixtureWorkouts }
            else { items = try await query() }
            #else
            items = try await query()
            #endif
            guard request == token else { return }
            workouts = items
            message = nil
        } catch {
            guard request == token else { return }
            workouts = []
            message = "暂时无法读取训练。请解锁 iPhone 后再刷新。"
        }
    }

    private func query() async throws -> [HealthWorkout] {
        let query = HKSampleQueryDescriptor(predicates: [.workout()], sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)])
        let samples = try await query.result(for: store)
        return samples.map { sample in
            let meters = Self.distances.lazy.compactMap {
                sample.statistics(for: HKQuantityType($0))?.sumQuantity()?.doubleValue(for: .meter())
            }.reduce(0, +)
            return HealthWorkout(id: sample.uuid, activity: sample.workoutActivityType, start: sample.startDate,
                                 end: sample.endDate, duration: sample.duration, meters: meters > 0 ? meters : nil,
                                 source: sample.sourceRevision.source.name, indoor: sample.metadata?[HKMetadataKeyIndoorWorkout] as? Bool)
        }
    }

    func disconnect() {
        request = UUID()
        defaults.removeObject(forKey: connectionKey)
        connected = false
        workouts = []
        message = nil
        busy = false
    }

    #if DEBUG && targetEnvironment(simulator)
    private var usesFixture: Bool {
        ReviewTestFixture.scenario?.hasPrefix("health-") == true
    }

    private var fixtureWorkouts: [HealthWorkout] {
        guard ReviewTestFixture.scenario != "health-empty" else { return [] }
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(8 * 3600 + 630)
        return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000001")!, activity: .running,
                              start: start, end: start.addingTimeInterval(180), duration: 180, meters: 560,
                              source: "测试手表", indoor: false)]
    }
    #endif
}

struct HealthWorkoutSettings: View {
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsDisconnect = false

    var body: some View {
        List {
            Section {
                if health.connected {
                    Button("刷新训练") { Task { await health.refresh() } }.disabled(health.busy)
                    Button("断开并清除运动数据", role: .destructive) { confirmsDisconnect = true }
                } else {
                    Button("关联 Apple 健康") { Task { await health.connect() } }.disabled(health.busy)
                }
                if health.busy { ProgressView() }
                if let message = health.message { Text(message) }
            } footer: {
                Text("在本机回顾训练类型、时间和距离。Apple Watch 完成的训练同步到 iPhone 后即可读取。可在系统「健康」中调整访问权限。")
            }
            if health.connected {
                Section("体能训练") {
                    if health.workouts.isEmpty && !health.busy && health.message == nil {
                        Text("暂无可读取的训练")
                    }
                    ForEach(health.workouts) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.headline)
                            Text(item.start, format: .dateTime.year().month().day().hour().minute())
                            Text(item.metrics)
                            Text(item.source).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("健康与运动")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .confirmationDialog("从 Life Mem 清除运动数据？", isPresented: $confirmsDisconnect, titleVisibility: .visible) {
            Button("断开并清除", role: .destructive) { health.disconnect() }
        } message: { Text("原始训练仍保存在 Apple 健康中。") }
    }
}
