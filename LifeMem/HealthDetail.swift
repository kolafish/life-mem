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
