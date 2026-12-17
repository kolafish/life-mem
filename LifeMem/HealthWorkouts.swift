import HealthKit
import CoreLocation
import SwiftUI

extension HealthWorkout {
    var timing: WorkoutTiming {
        WorkoutTiming(start: start, end: end, duration: duration, transitions: transitions)
    }

    var courtSport: CourtSport? {
        switch activity {
        case .badminton: return .badminton
        case .tennis: return .tennis
        case .tableTennis: return .tableTennis
        case .basketball: return .basketball
        case .volleyball: return .volleyball
        case .squash: return .squash
        case .pickleball: return .pickleball
        default: return nil
        }
    }

    var symbol: String {
        if let courtSport { return courtSport.symbol }
        switch activity {
        case .running: return "figure.run"
        case .walking, .hiking: return "figure.walk"
        case .cycling: return "bicycle"
        case .swimming: return "figure.pool.swim"
        case .yoga: return "figure.yoga"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "dumbbell.fill"
        default: return "figure.mixed.cardio"
        }
    }

    var motion: WorkoutMotion {
        if let courtSport { return .court(courtSport) }
        if indoor == true { return .atPlace }
        switch activity {
        case .walking, .running, .hiking: return .onFoot
        case .cycling: return .bicycle
        case .traditionalStrengthTraining, .functionalStrengthTraining, .coreTraining, .pilates,
             .yoga, .elliptical, .barre, .flexibility, .stairs, .stairClimbing: return .atPlace
        default: return .other
        }
    }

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
        case .americanFootball: return "美式橄榄球"
        case .archery: return "射箭"
        case .australianFootball: return "澳式橄榄球"
        case .baseball: return "棒球"
        case .bowling: return "保龄球"
        case .boxing: return "拳击"
        case .climbing: return "攀岩"
        case .cricket: return "板球"
        case .crossTraining: return "交叉训练"
        case .curling: return "冰壶"
        case .danceInspiredTraining: return "舞蹈训练"
        case .equestrianSports: return "马术"
        case .fencing: return "击剑"
        case .fishing: return "钓鱼"
        case .golf: return "高尔夫"
        case .gymnastics: return "体操"
        case .handball: return "手球"
        case .hockey: return "曲棍球"
        case .hunting: return "狩猎"
        case .lacrosse: return "长曲棍球"
        case .martialArts: return "武术"
        case .mindAndBody: return "身心训练"
        case .mixedMetabolicCardioTraining: return "混合有氧训练"
        case .paddleSports: return "桨类运动"
        case .play: return "体能游戏"
        case .preparationAndRecovery: return "准备与恢复"
        case .racquetball: return "美式壁球"
        case .rugby: return "英式橄榄球"
        case .sailing: return "帆船"
        case .skatingSports: return "滑冰与轮滑"
        case .snowSports: return "雪上运动"
        case .softball: return "垒球"
        case .squash: return "壁球"
        case .stairClimbing: return "爬楼训练"
        case .surfingSports: return "冲浪"
        case .tableTennis: return "乒乓球"
        case .trackAndField: return "田径"
        case .volleyball: return "排球"
        case .waterFitness: return "水中健身"
        case .waterPolo: return "水球"
        case .waterSports: return "水上运动"
        case .wrestling: return "摔跤"
        case .barre: return "芭杆训练"
        case .crossCountrySkiing: return "越野滑雪"
        case .downhillSkiing: return "高山滑雪"
        case .flexibility: return "柔韧性训练"
        case .jumpRope: return "跳绳"
        case .kickboxing: return "踢拳"
        case .snowboarding: return "单板滑雪"
        case .stairs: return "楼梯"
        case .stepTraining: return "踏板训练"
        case .wheelchairWalkPace: return "轮椅步行配速"
        case .wheelchairRunPace: return "轮椅跑步配速"
        case .taiChi: return "太极"
        case .mixedCardio: return "混合有氧"
        case .handCycling: return "手摇自行车"
        case .discSports: return "飞盘"
        case .fitnessGaming: return "健身游戏"
        case .socialDance: return "社交舞"
        case .pickleball: return "匹克球"
        case .cooldown: return "整理放松"
        case .swimBikeRun: return "游泳骑行跑步"
        case .transition: return "转换区"
        case .underwaterDiving: return "水肺潜水"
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

    var insightSample: WorkoutInsightSample {
        WorkoutInsightSample(id: id, title: title, symbol: symbol, timing: timing, distanceMeters: meters)
    }
}

@MainActor
@Observable
final class HealthWorkouts {
    private let store = HKHealthStore()
    private let defaults: UserDefaults
    private let connectionKey = "readsHealthWorkouts"
    private let pendingRemovalKey = "pendingWorkoutChoiceRemoval"
    private var request = UUID()
    @ObservationIgnored private var lastSuccess: ContinuousClock.Instant?
    private(set) var connected: Bool
    private(set) var busy = false
    private(set) var hasLoaded = false
    private(set) var message: String?
    @ObservationIgnored private var history = WorkoutHistory()
    private(set) var workouts: [HealthWorkout] = []

    private let choiceFile: WorkoutChoiceFile
    private(set) var choices: [UUID: WorkoutChoice] = [:]
    private(set) var choiceError: String?
    private(set) var needsRemoval: Bool

    var readError: String? { message ?? choiceError }
    var isReady: Bool { connected && hasLoaded && readError == nil }

    var courtTrainings: [CourtTraining] {
        guard isReady else { return [] }
        return visibleWorkouts.compactMap { workout in
            guard let sport = workout.courtSport else { return nil }
            return CourtTraining(sport: sport, timing: workout.timing, choice: choices[workout.id] ?? WorkoutChoice())
        }
    }

    var visibleWorkouts: [HealthWorkout] {
        guard choiceError == nil else { return [] }
        return workouts.filter { choices[$0.id]?.hidden != true }
    }

    init(defaults: UserDefaults, directory: URL) {
        choiceFile = WorkoutChoiceFile(url: directory.appending(path: "workout-choices.json"))
        self.defaults = defaults
        connected = defaults.bool(forKey: connectionKey)
        needsRemoval = defaults.bool(forKey: pendingRemovalKey)
        if connected {
            enabledDetails = Set(HealthDetail.allCases.filter { defaults.bool(forKey: $0.key) })
        }
    }

    private static let distances: [HKQuantityTypeIdentifier] = [
        .distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair,
        .distanceDownhillSnowSports, .distanceRowing, .distancePaddleSports,
        .distanceSkatingSports, .distanceCrossCountrySkiing
    ]

    private static func distance(of sample: HKWorkout) -> (meters: Double?, types: [HKQuantityTypeIdentifier: Double]) {
        var distances = [HKQuantityTypeIdentifier: Double]()
        for type in Self.distances {
            distances[type] = sample.statistics(for: HKQuantityType(type))?.sumQuantity()?.doubleValue(for: .meter())
        }
        return (distances.isEmpty ? sample.totalDistance?.doubleValue(for: .meter()) : distances.values.reduce(0, +), distances)
    }

    private static func summary(of sample: HKWorkout) -> HealthWorkout {
        let (meters, distances) = distance(of: sample)
        return HealthWorkout(id: sample.uuid, activity: sample.workoutActivityType, start: sample.startDate,
                             end: sample.endDate, duration: sample.duration, meters: meters,
                             source: sample.sourceRevision.source.name, indoor: sample.metadata?[HKMetadataKeyIndoorWorkout] as? Bool,
                             ascent: (sample.metadata?[HKMetadataKeyElevationAscended] as? HKQuantity)?.doubleValue(for: .meter()),
                             transitions: transitions(of: sample), distances: distances)
    }

    private(set) var enabledDetails: Set<HealthDetail> = []
    private(set) var detailRevision = UUID()
    private(set) var authorizing: HealthDetail?
    private(set) var detailError: String?

    func setDetail(_ detail: HealthDetail, enabled: Bool) async {
        guard connected else { return }
        detailError = nil
        if enabled {
            guard authorizing == nil else { return }
            let token = detailRevision
            authorizing = detail
            defer { if token == detailRevision { authorizing = nil } }
            do {
                try await requestReadAccess(to: detail.readTypes)
                guard token == detailRevision, connected else { return }
                enabledDetails.insert(detail)
                authorizing = nil
            } catch {
                guard token == detailRevision else { return }
                detailError = "无法请求读取权限，请稍后重试。"
                return
            }
        } else {
            enabledDetails.remove(detail)
            authorizing = nil
        }
        defaults.set(enabled, forKey: detail.key)
        detailRevision = UUID()
    }

    func periodFinding(_ period: HealthPeriod) async -> String? {
        let token = detailRevision
        guard connected, !enabledDetails.isDisjoint(with: [.sleep, .daylight]) else { return nil }
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture {
            guard ["health-insights-court", "health-insights-daylight"].contains(ReviewTestFixture.scenario) else { return nil }
            return enabledDetails.contains(.sleep) ? "本期有记录的主要睡眠比此前多了35分钟。" : "本期有记录的日照比此前多了20分钟。"
        }
        #endif
        var sleep: [Date: TimeInterval] = [:]
        var daylight: [Date: TimeInterval] = [:]
        if enabledDetails.contains(.sleep) {
            let predicate = HKQuery.predicateForSamples(withStart: period.previous.addingTimeInterval(-86400),
                                                         end: min(.now, period.end.addingTimeInterval(86400)))
            let query = HKSampleQueryDescriptor(predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis),
                                                                              predicate: predicate)], sortDescriptors: [])
            if let samples = try? await query.result(for: store) {
                guard token == detailRevision, !Task.isCancelled else { return nil }
                let asleep = samples.compactMap { sample -> DateInterval? in
                    guard let stage = HKCategoryValueSleepAnalysis(rawValue: sample.value),
                          HKCategoryValueSleepAnalysis.allAsleepValues.contains(stage),
                          sample.startDate < sample.endDate else { return nil }
                    return DateInterval(start: sample.startDate, end: sample.endDate)
                }
                sleep = period.nights(asleep)
            }
        }
        guard token == detailRevision, !Task.isCancelled else { return nil }
        if enabledDetails.contains(.daylight) {
            let predicate = HKQuery.predicateForSamples(withStart: period.previous, end: period.end)
            let query = HKStatisticsCollectionQueryDescriptor(
                predicate: .quantitySample(type: HKQuantityType(.timeInDaylight), predicate: predicate),
                options: .cumulativeSum, anchorDate: period.start,
                intervalComponents: DateComponents(calendar: period.calendar, timeZone: period.calendar.timeZone, day: 1)
            )
            if let result = try? await query.result(for: store) {
                for day in result.statistics() {
                    guard let total = day.sumQuantity()?.doubleValue(for: .second()) else { continue }
                    daylight[period.calendar.startOfDay(for: day.startDate)] = total
                }
            }
        }
        guard token == detailRevision, !Task.isCancelled else { return nil }
        return period.finding(sleep: sleep, daylight: daylight)
    }

    func trainingDetails(for id: UUID) async throws -> [String] {
        let selected = enabledDetails.intersection([.heartRate, .energy])
        guard !selected.isEmpty, visibleWorkouts.contains(where: { $0.id == id }) else { return [] }
        let token = detailRevision
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture {
            var values = [String]()
            if selected.contains(.heartRate) { values.append("平均心率 138 次/分") }
            if selected.contains(.energy) { values.append("活动能量 200 千卡") }
            return values
        }
        #endif
        let query = HKSampleQueryDescriptor(predicates: [.workout(HKQuery.predicateForObject(with: id))],
                                            sortDescriptors: [], limit: 1)
        guard let sample = try await query.result(for: store).first, token == detailRevision else { return [] }
        var values = [String]()
        if selected.contains(.heartRate),
           let rate = sample.statistics(for: HKQuantityType(.heartRate))?.averageQuantity()?
               .doubleValue(for: HKUnit.count().unitDivided(by: .minute())), rate > 0, rate.isFinite {
            values.append("平均心率 \(Int(rate.rounded())) 次/分")
        }
        if selected.contains(.energy),
           let kcal = sample.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?
               .doubleValue(for: .kilocalorie()), kcal > 0, kcal.isFinite {
            values.append("活动能量 \(Int(kcal.rounded())) 千卡")
        }
        return values
    }

    func steps(in window: DateInterval) async throws -> Int? {
        guard connected, enabledDetails.contains(.steps), window.duration > 0 else { return nil }
        let token = detailRevision
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture { return ReviewTestFixture.scenario == "health-links" ? 376 : nil }
        #endif
        // Keep samples inside the interval. HealthKit merges overlapping sources for the sum.
        let filter = HKQuery.predicateForSamples(withStart: window.start, end: window.end,
                                                 options: [.strictStartDate, .strictEndDate])
        let query = HKStatisticsQueryDescriptor(predicate: .quantitySample(type: HKQuantityType(.stepCount),
                                                                           predicate: filter),
                                                options: .cumulativeSum)
        let count = try await query.result(for: store)?.sumQuantity()?.doubleValue(for: .count())
        guard token == detailRevision, let count, count > 0, count.isFinite else { return nil }
        return Int(count.rounded())
    }

    func routeLines(for id: UUID) async throws -> [[CLLocationCoordinate2D]] {
        guard enabledDetails.contains(.routes), visibleWorkouts.contains(where: { $0.id == id }) else { return [] }
        let token = detailRevision
        var result = WorkoutRouteLines()
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture {
            guard ReviewTestFixture.scenario == "health-links" else { return [] }
            for offset in [0, 20, 200, 220] {
                result.append(CLLocation(coordinate: .init(latitude: 0, longitude: Double(offset) / 100_000),
                                         altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                         timestamp: Date(timeIntervalSinceReferenceDate: Double(offset))))
            }
            result.finishSample()
            return result.lines
        }
        #endif
        let workouts = HKSampleQueryDescriptor(predicates: [.workout(HKQuery.predicateForObject(with: id))],
                                               sortDescriptors: [], limit: 1)
        guard let sample = try await workouts.result(for: store).first, token == detailRevision else { return [] }
        let routes = HKSampleQueryDescriptor(predicates: [.workoutRoute(HKQuery.predicateForObjects(from: sample))],
                                             sortDescriptors: [SortDescriptor(\.startDate)])
        for route in try await routes.result(for: store) {
            try Task.checkCancellation()
            guard token == detailRevision else { return [] }
            for try await point in HKWorkoutRouteQueryDescriptor(route).results(for: store) {
                try Task.checkCancellation()
                guard token == detailRevision else { return [] }
                result.append(point)
            }
            result.finishSample()
        }
        return result.lines
    }

    func connect() async {
        guard !busy, !connected, !needsRemoval else { return }
        let token = UUID()
        request = token
        busy = true
        message = nil
        defer { if request == token { busy = false } }
        do {
            try await requestReadAccess(to: Self.workoutTypes)
            guard request == token else { return }
            connected = true
            defaults.set(true, forKey: connectionKey)
            await refresh()
        } catch {
            guard request == token else { return }
            message = "暂时无法关联。请检查 Apple 健康是否可用，再重试。"
        }
    }

    private func requestReadAccess(to types: Set<HKObjectType>) async throws {
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture { return }
        #endif
        guard HKHealthStore.isHealthDataAvailable() else { throw HKError(.errorHealthDataUnavailable) }
        try await store.requestAuthorization(toShare: [], read: types)
    }

    // Tab changes may reuse a recent read. Foreground returns always check for
    // changes, but visible detail views already reload when their scene activates.
    func refreshIfNeeded() async {
        guard !busy else { return }
        if isReady, let lastSuccess, lastSuccess.duration(to: .now) < .seconds(30) { return }
        await refresh(full: false)
    }

    func refresh(full: Bool = true) async {
        if needsRemoval { clearChoices() }
        guard connected else { return }
        let token = UUID()
        request = token
        busy = true
        defer { if request == token { busy = false } }
        do {
            let limits = try await accessLimits()
            guard request == token else { return }
            // Explicit refresh is also the recovery path for permissions or late
            // statistics that don't generate a new workout change in HealthKit.
            let base = full ? WorkoutHistory() : history
            let result = try await base.updating(limits: limits) { anchor in
                guard self.request == token else { throw CancellationError() }
                return try await self.query(since: anchor)
            } verify: { ids in
                guard self.request == token else { throw CancellationError() }
                return try await self.checkVisibility(ids)
            }
            guard request == token else { return }
            do {
                if result.changed || choiceError != nil {
                    choices = try choiceFile.read(removing: result.deleted)
                    choiceError = nil
                }
                history = result.history
            } catch {
                // Retry from a full snapshot if deletion cleanup couldn't be committed.
                history = WorkoutHistory()
                choiceError = "暂时无法读取或更新运动关联，请稍后刷新。"
            }
            if result.changed { workouts = result.history.workouts }
            if authorizing == nil, result.changed { detailRevision = UUID() }
            message = nil
            hasLoaded = choiceError == nil
            lastSuccess = hasLoaded ? .now : nil
        } catch {
            guard request == token else { return }
            history = WorkoutHistory()
            workouts = []
            hasLoaded = false
            message = (error as? HKError)?.code == .errorDatabaseInaccessible
                ? "请解锁 iPhone 后再刷新训练。"
                : "暂时无法读取训练，请稍后再刷新。"
        }
    }

    private static func transitions(of sample: HKWorkout) -> [(time: Date, paused: Bool)] {
        // HealthKit uses recording state changes, not motion notifications, to calculate workout duration.
        (sample.workoutEvents ?? []).compactMap { event in
            switch event.type {
            case .pause: return (event.dateInterval.start, true)
            case .resume: return (event.dateInterval.start, false)
            default: return nil
            }
        }
    }

    private static let workoutTypes: Set<HKObjectType> = {
        var types: Set<HKObjectType> = [HKObjectType.workoutType()]
        for distance in distances { types.insert(HKQuantityType(distance)) }
        return types
    }()

    private func accessLimits() async throws -> [HKObjectType: Date] {
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture { return [:] }
        #endif
        return try await store.earliestAuthorizedSampleDate(for: Self.workoutTypes)
    }

    private func checkVisibility(_ ids: Set<UUID>) async throws -> [HealthWorkout] {
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture { return workouts.filter { ids.contains($0.id) } }
        #endif
        let predicate = HKQuery.predicateForObjects(with: ids)
        let query = HKSampleQueryDescriptor(predicates: [.workout(predicate)], sortDescriptors: [], limit: ids.count)
        return try await query.result(for: store).map(Self.summary)
    }

    private func query(since anchor: HKQueryAnchor?) async throws -> WorkoutHistory.Batch {
        #if DEBUG && targetEnvironment(simulator)
        if usesFixture {
            let rows = try loadFixture()
            return .init(anchor: HKQueryAnchor(fromValue: fixtureReads), added: anchor == nil ? rows : [], deleted: [])
        }
        #endif
        let query = HKAnchoredObjectQueryDescriptor(predicates: [.workout()], anchor: anchor)
        let result = try await query.result(for: store)
        return .init(anchor: result.newAnchor, added: result.addedSamples.map(Self.summary),
                     deleted: Set(result.deletedObjects.map(\.uuid)))
    }

    func updateChoice(for id: UUID, _ edit: (inout WorkoutChoice) -> Void) throws {
        guard connected, workouts.contains(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
        var saved = try choiceFile.read()
        var choice = saved[id] ?? WorkoutChoice()
        edit(&choice)
        saved[id] = choice == WorkoutChoice() ? nil : choice
        try choiceFile.save(saved)
        choices = saved
        choiceError = nil
    }

    func disconnect() {
        request = UUID()
        lastSuccess = nil
        detailRevision = UUID()
        authorizing = nil
        detailError = nil
        enabledDetails.removeAll()
        for detail in HealthDetail.allCases { defaults.removeObject(forKey: detail.key) }
        connected = false
        defaults.removeObject(forKey: connectionKey)
        history = WorkoutHistory()
        workouts = []
        choices = [:]
        hasLoaded = false
        message = nil
        busy = false
        needsRemoval = true
        defaults.set(true, forKey: pendingRemovalKey)
        clearChoices()
    }

    func clearChoices() {
        guard needsRemoval else { return }
        do {
            try choiceFile.save([:])
            needsRemoval = false
            defaults.removeObject(forKey: pendingRemovalKey)
            choiceError = nil
        } catch {
            choiceError = "健康读取已关闭。请解锁并检查可用空间后，重试清除本机关联。"
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private var usesFixture: Bool {
        ReviewTestFixture.scenario?.hasPrefix("health-") == true
    }

    private var fixtureReads = 0

    private func loadFixture() throws -> [HealthWorkout] {
        fixtureReads += 1
        if ["health-moment-run", "health-moment-journey", "health-moment-watch"].contains(ReviewTestFixture.scenario) {
            let start = ReviewTestFixture.momentStart
            return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000009")!, activity: .running,
                                  start: start, end: start.addingTimeInterval(900), duration: 900,
                                  meters: 2670, source: "合成手表", indoor: false)]
        }
        if ["health-retry", "health-insights-retry"].contains(ReviewTestFixture.scenario), fixtureReads == 2 {
            throw HKError(.errorHealthDataUnavailable)
        }
        if ReviewTestFixture.scenario == "health-visibility" && fixtureReads == 2 { return [] }
        if ["health-empty", "health-insights-daylight"].contains(ReviewTestFixture.scenario) { return [] }
        if ReviewTestFixture.scenario == "health-insights-places" {
            let calendar = Calendar.current
            return [2, 4, 6].map { offset in
                let day = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: .now))!
                let start = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: day)!
                return HealthWorkout(id: UUID(uuidString: "AC600000-0000-0000-0000-00000000000\(offset)")!,
                                     activity: .badminton, start: start, end: start.addingTimeInterval(1800),
                                     duration: 1800, meters: nil, source: "测试手表", indoor: nil)
            }
        }
        if ["health-insights-court", "health-insights-retry"].contains(ReviewTestFixture.scenario) {
            let now = Date.now
            let weekStart = Calendar.current.dateInterval(of: .weekOfYear, for: now)?.start ?? Calendar.current.startOfDay(for: now)
            let elapsed = max(1, now.timeIntervalSince(weekStart))
            let end = now.addingTimeInterval(-min(60, elapsed / 2))
            let duration = min(1800, max(1, end.timeIntervalSince(weekStart)))
            let start = end.addingTimeInterval(-duration)
            if ReviewTestFixture.scenario == "health-insights-court" {
                return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000005")!, activity: .badminton,
                                      start: start, end: end, duration: duration,
                                      meters: nil, source: "测试手表", indoor: nil)]
            }
            return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000006")!, activity: .running,
                                  start: start, end: end, duration: duration, meters: 3_000,
                                  source: "测试手表", indoor: false)]
        }
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(8 * 3600 + 630)
        if ["health-live-court", "health-overnight-court"].contains(ReviewTestFixture.scenario) {
            let end = ReviewTestFixture.scenario == "health-overnight-court"
                ? min(.now, Calendar.current.startOfDay(for: .now).addingTimeInterval(360))
                : Date.now.addingTimeInterval(-60)
            return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000004")!, activity: .badminton,
                                  start: end.addingTimeInterval(-180), end: end, duration: 180,
                                  meters: nil, source: "测试手表", indoor: false)]
        }
        if ReviewTestFixture.scenario == "health-hike" {
            let departure = Calendar.current.startOfDay(for: .now).addingTimeInterval(-12 * 3600)
            return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000007")!, activity: .hiking,
                                  start: departure, end: departure.addingTimeInterval(5400), duration: 4800,
                                  meters: 4600, source: "合成手表", indoor: false,
                                  transitions: [(departure.addingTimeInterval(2400), true), (departure.addingTimeInterval(3000), false)])]
        }
        if ["health-court", "health-neighboring-court"].contains(ReviewTestFixture.scenario) {
            return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000003")!, activity: .badminton,
                                  start: start, end: start.addingTimeInterval(2400), duration: 2100,
                                  meters: nil, source: "测试手表", indoor: nil)]
        }
        if ReviewTestFixture.scenario == "health-rowing" {
            let end = start.addingTimeInterval(300)
            let sample = HKWorkout(activityType: .rowing, start: start, end: end, duration: 300,
                                   totalEnergyBurned: nil, totalDistance: HKQuantity(unit: .meter(), doubleValue: 1000), metadata: nil)
            return [HealthWorkout(id: sample.uuid, activity: .rowing, start: start, end: end, duration: sample.duration,
                                  meters: Self.distance(of: sample).meters, source: "测试手表", indoor: false)]
        }
        if ReviewTestFixture.scenario == "health-midnight" {
            let midnight = Calendar.current.startOfDay(for: start)
            let start = midnight.addingTimeInterval(-600)
            let changes: [(Double, HKWorkoutEventType)] = [(240, .pause), (420, .motionResumed), (600, .resume),
                                                            (800, .motionPaused), (980, .motionResumed)]
            let events = changes.map { offset, type in
                HKWorkoutEvent(type: type, dateInterval: DateInterval(start: start.addingTimeInterval(offset), duration: 0), metadata: nil)
            }
            let sample = HKWorkout(activityType: .running, start: start, end: midnight.addingTimeInterval(600),
                                   workoutEvents: events, totalEnergyBurned: nil, totalDistance: nil, metadata: nil)
            return [HealthWorkout(id: UUID(uuidString: "AC500000-0000-0000-0000-000000000002")!, activity: .running, start: sample.startDate, end: sample.endDate,
                                  duration: sample.duration, meters: nil, source: "测试手表", indoor: false,
                                  transitions: Self.transitions(of: sample))]
        }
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
    @State private var saveFailed = false

    var body: some View {
        List {
            Section {
                if health.connected {
                    Button("刷新训练") { Task { await health.refresh() } }.disabled(health.busy)
                    Button("断开并清除运动数据", role: .destructive) { confirmsDisconnect = true }
                } else if health.needsRemoval {
                    Button("重试清除运动关联") { health.clearChoices() }
                } else {
                    Button("关联 Apple 健康") { Task { await health.connect() } }.disabled(health.busy)
                }
                if health.busy { ProgressView() }
                if let message = health.message { Text(message) }
                if let error = health.choiceError { Text(error) }
            } footer: {
                Text("在本机回顾训练类型、时间和距离。Apple Watch 完成的训练同步到 iPhone 后即可读取。可在系统「健康」中调整访问权限。")
            }
            if health.connected {
                Section {
                    ForEach(HealthDetail.allCases) { detail in
                        Toggle(detail.rawValue, isOn: Binding(
                            get: { health.enabledDetails.contains(detail) },
                            set: { value in Task { await health.setDetail(detail, enabled: value) } }
                        ))
                        .disabled(health.authorizing != nil)
                    }
                    if let error = health.detailError { Text(error) }
                } header: {
                    Text("可选健康数据")
                } footer: {
                    Text("开启后尝试读取相应数据，仅在本机回顾。若没有可读内容，请检查系统健康权限。关闭后停止读取。")
                }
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
                            Button(health.choices[item.id]?.hidden == true ? "在时间线显示" : "从时间线隐藏") {
                                do { try health.updateChoice(for: item.id) { $0.hidden.toggle() } }
                                catch { saveFailed = true }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .navigationTitle("健康与运动")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .alert("暂时无法保存显示设置", isPresented: $saveFailed) { Button("好", role: .cancel) {} }
        .confirmationDialog("从海马卷卷清除运动数据？", isPresented: $confirmsDisconnect, titleVisibility: .visible) {
            Button("断开并清除", role: .destructive) { health.disconnect() }
        } message: { Text("原始训练仍保存在 Apple 健康中。") }
    }
}
