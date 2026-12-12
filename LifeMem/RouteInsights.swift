import CoreLocation
import Foundation

struct RouteInsights: Sendable {
    struct FrequentRoute: Identifiable, Sendable {
        let pattern: RouteBehavior.RoutePattern
        let count: Int
        let average: TimeInterval
        let fastest: TimeInterval
        let slowest: TimeInterval

        var id: RouteBehavior.RoutePattern.ID { pattern.id }
    }

    struct CommuteChange: Sendable {
        let pattern: RouteBehavior.RoutePattern
        let average: TimeInterval
        let previousAverage: TimeInterval
        let sampleCount: Int
        let previousSampleCount: Int
        let fastestSample: RouteBehavior.TravelSample
    }

    struct HomeShare: Sendable {
        let share: Double
        let trackedDuration: TimeInterval
        let elapsedDuration: TimeInterval
        let previousShare: Double?
    }

    let newPlaceCount: Int
    let home: HomeShare?
    let commute: CommuteChange?
    let routes: [FrequentRoute]

    init(
        summary: RouteSummary, analytics: RouteAnalytics, range: ClosedRange<Date>, calendar: Calendar,
        now: Date = .now, patterns: [RouteBehavior.RoutePattern], hasHome: Bool, priorHomeShare: Double?,
        periodKind: InsightsPeriodKind = .custom
    ) {
        let start = calendar.startOfDay(for: range.lowerBound)
        let fullEnd = calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? range.upperBound
        let end = min(fullEnd, now)
        guard end > start else {
            newPlaceCount = 0
            home = nil
            commute = nil
            routes = []
            return
        }
        let current = DateInterval(start: start, end: end)
        let previous = Self.previousComparisonWindow(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, calendar: calendar
        )
        let compared = patterns.compactMap { pattern -> (RouteBehavior.RoutePattern, [RouteBehavior.TravelSample])? in
            let samples = Self.completedSamples(pattern.samples, departingIn: current, asOf: now)
            return samples.count >= 2 ? (pattern, samples) : nil
        }.sorted { $0.1.count > $1.1.count }

        routes = compared.prefix(5).compactMap { pattern, samples in
            let history = pattern.samples.compactMap { sample in
                sample.arrivedAt.map { $0 <= now } == true ? sample.duration : nil
            }
            guard let fastest = history.min(), let slowest = history.max() else { return nil }
            return FrequentRoute(pattern: pattern, count: samples.count, average: Self.average(samples),
                                 fastest: fastest, slowest: slowest)
        }

        commute = previous.flatMap { interval in
            compared.compactMap { pattern, samples -> CommuteChange? in
                let origin = pattern.startCategory
                let destination = pattern.endCategory
                guard (origin == .home && destination == .work) || (origin == .work && destination == .home) else { return nil }
                let earlier = Self.completedSamples(pattern.samples, departingIn: interval, asOf: now)
                guard earlier.count >= 2, let fastest = samples.min(by: { $0.duration < $1.duration }) else { return nil }
                return CommuteChange(pattern: pattern, average: Self.average(samples), previousAverage: Self.average(earlier),
                                     sampleCount: samples.count, previousSampleCount: earlier.count, fastestSample: fastest)
            }.first
        }

        newPlaceCount = summary.places.filter { place in
            guard let visit = place.visits.first else { return false }
            return visit.startedAt >= current.start && visit.startedAt < current.end
        }.count

        if hasHome, let share = Self.recordedHomeShare(analytics) {
            home = HomeShare(share: share, trackedDuration: analytics.trackedDuration,
                             elapsedDuration: analytics.elapsedDuration, previousShare: priorHomeShare)
        } else {
            home = nil
        }
    }

    static func homeShareBefore(_ start: Date, summary: RouteSummary, calendar: Calendar,
                                category: (CLLocationCoordinate2D) -> PlaceCategory?) -> Double? {
        guard let priorStart = calendar.date(byAdding: .day, value: -30, to: start),
              let priorEnd = calendar.date(byAdding: .day, value: -1, to: start) else { return nil }
        return RouteAnalytics.homeShare(in: summary, range: priorStart...priorEnd, calendar: calendar, category: category)
    }

    static func routePatterns(in journeys: [RouteJourney], calendar: Calendar,
                              places: RoutePlaceSnapshot? = nil,
                              category: (CLLocationCoordinate2D) -> PlaceCategory?) -> [RouteBehavior.RoutePattern] {
        let complete = journeys.filter { $0.departureStay != nil && $0.arrivalStay != nil }
        return RouteBehavior.routePatterns(in: complete, calendar: calendar, places: places, category: category)
    }

    static func previousComparisonWindow(
        for range: ClosedRange<Date>, periodKind: InsightsPeriodKind = .custom,
        end: Date, fullEnd: Date, calendar: Calendar
    ) -> DateInterval? {
        let start = calendar.startOfDay(for: range.lowerBound)
        guard end > start else { return nil }
        let previousStart: Date
        switch periodKind {
        case .week:
            previousStart = calendar.date(byAdding: .weekOfYear, value: -1, to: start) ?? start
        case .month:
            previousStart = calendar.date(byAdding: .month, value: -1, to: start) ?? start
        case .threeMonths, .custom:
            let spanDays = max(1, calendar.dateComponents([.day], from: start, to: fullEnd).day ?? 1)
            previousStart = calendar.date(byAdding: .day, value: -spanDays, to: start) ?? start
        }
        let previousEnd = end >= fullEnd
            ? start
            : alignedPreviousEnd(from: previousStart, currentStart: start, currentEnd: end, calendar: calendar)
        guard previousStart < previousEnd else { return nil }
        return DateInterval(start: previousStart, end: previousEnd)
    }

    private static func alignedPreviousEnd(
        from previousStart: Date, currentStart: Date, currentEnd: Date, calendar: Calendar
    ) -> Date {
        let endDay = calendar.startOfDay(for: currentEnd)
        let elapsedDays = max(0, calendar.dateComponents([.day], from: currentStart, to: endDay).day ?? 0)
        guard let targetDay = calendar.date(byAdding: .day, value: elapsedDays, to: previousStart) else {
            return min(currentStart, previousStart.addingTimeInterval(currentEnd.timeIntervalSince(currentStart)))
        }
        var components = calendar.dateComponents([.era, .year, .month, .day], from: targetDay)
        let time = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: currentEnd)
        components.hour = time.hour
        components.minute = time.minute
        components.second = time.second
        components.nanosecond = time.nanosecond
        let aligned = calendar.date(from: components) ?? targetDay
        return min(currentStart, aligned)
    }

    private static func completedSamples(
        _ samples: [RouteBehavior.TravelSample], departingIn interval: DateInterval, asOf now: Date
    ) -> [RouteBehavior.TravelSample] {
        samples.filter { sample in
            guard let arrivedAt = sample.arrivedAt else { return false }
            return sample.departedAt >= interval.start && sample.departedAt < interval.end && arrivedAt <= now
        }
    }

    private static func average(_ samples: [RouteBehavior.TravelSample]) -> TimeInterval {
        samples.reduce(0) { $0 + $1.duration } / Double(samples.count)
    }

    private static func recordedHomeShare(_ analytics: RouteAnalytics) -> Double? {
        guard analytics.trackedDuration > 0 else { return nil }
        let home = analytics.time.first { $0.use == .home }?.seconds ?? 0
        return home / analytics.trackedDuration
    }
}

struct WeeklyVisits: Sendable {
    struct Week: Identifiable, Sendable {
        let start: Date
        let visits: [RouteVisit] // The first arrival on each distinct local day.
        var id: Date { start }
    }

    struct Place: Identifiable, Sendable {
        let place: RoutePlace
        let ordinal: Int
        let current: Week
        let history: [Week]
        var id: RoutePlace.ID { place.id }

        var usualDays: Double? {
            guard history.count == 4 else { return nil }
            let counts = history.map { $0.visits.count }.sorted()
            return Double(counts[1] + counts[2]) / 2
        }
    }

    let places: [Place]

    init(summary: RouteSummary, calendar: Calendar, now: Date) {
        guard let week = calendar.dateInterval(of: .weekOfYear, for: now), week.start < now else {
            places = []
            return
        }
        let wallTime: Set<Calendar.Component> = [.hour, .minute, .second]
        let windows = (0...4).compactMap { offset -> DateInterval? in
            guard let end = calendar.date(byAdding: .weekOfYear, value: -offset, to: now),
                  calendar.dateComponents(wallTime, from: end) == calendar.dateComponents(wallTime, from: now),
                  let start = calendar.dateInterval(of: .weekOfYear, for: end)?.start, start < end else { return nil }
            return DateInterval(start: start, end: end)
        }
        guard let current = windows.first else { places = []; return }
        let days = Dictionary(uniqueKeysWithValues: summary.days.map { ($0.date, $0) })
        func dailyCoverage(_ window: DateInterval) -> [[DateInterval]] {
            var result: [[DateInterval]] = []
            var day = window.start
            while day < window.end, let next = calendar.dateInterval(of: .day, for: day)?.end {
                let interval = DateInterval(start: day, end: min(next, window.end))
                result.append(RouteAnalytics.observedIntervals(days[day], during: interval))
                day = next
            }
            return result
        }
        let observed = dailyCoverage(current)
        let comparable = windows.count == 5 && windows.dropFirst().enumerated().allSatisfy { index, window in
            let history = dailyCoverage(window)
            guard history.count == observed.count else { return false }
            return zip(observed, history).allSatisfy { a, b in
                let longest = max(a.reduce(0) { $0 + $1.duration }, b.reduce(0) { $0 + $1.duration })
                let historical = b.compactMap { span -> DateInterval? in
                    guard let begin = calendar.date(byAdding: .weekOfYear, value: index + 1, to: span.start),
                          let end = calendar.date(byAdding: .weekOfYear, value: index + 1, to: span.end), begin < end,
                          calendar.dateComponents(wallTime, from: begin) == calendar.dateComponents(wallTime, from: span.start),
                          calendar.dateComponents(wallTime, from: end) == calendar.dateComponents(wallTime, from: span.end),
                          abs(end.timeIntervalSince(begin) - span.duration) < 1
                    else { return nil }
                    return DateInterval(start: begin, end: end)
                }
                guard historical.count == b.count,
                      zip(historical, historical.dropFirst()).allSatisfy({ $0.end <= $1.start })
                else { return false }
                var overlap = 0.0, i = 0, j = 0
                while i < a.count && j < historical.count {
                    let left = a[i], right = historical[j]
                    overlap += max(0, min(left.end, right.end).timeIntervalSince(max(left.start, right.start)))
                    if left.end <= right.end { i += 1 } else { j += 1 }
                }
                return overlap >= 15 * 60 && overlap >= longest / 2
            }
        }
        func slice(_ place: RoutePlace, in interval: DateInterval) -> Week {
            var seen = Set<Date>()
            let visits = place.visits.filter { visit in
                visit.startedAt >= interval.start && visit.startedAt < interval.end &&
                    seen.insert(calendar.startOfDay(for: visit.startedAt)).inserted
            }
            return Week(start: interval.start, visits: visits)
        }
        places = summary.places.enumerated().compactMap { index, place -> Place? in
            let recent = slice(place, in: current)
            let previous = comparable ? windows.dropFirst().map { slice(place, in: $0) } : []
            let item = Place(place: place, ordinal: index + 1, current: recent, history: previous)
            guard !recent.visits.isEmpty || (item.usualDays ?? 0) > 0 else { return nil }
            return item
        }.sorted {
            let lhs = Double($0.current.visits.count), rhs = Double($1.current.visits.count)
            let changeA = abs(lhs - ($0.usualDays ?? lhs)), changeB = abs(rhs - ($1.usualDays ?? rhs))
            if changeA != changeB { return changeA > changeB }
            if lhs != rhs { return lhs > rhs }
            return $0.place.mostRecentVisit.startedAt > $1.place.mostRecentVisit.startedAt
        }
    }
}

enum InsightsPeriodKind: String, Hashable, Sendable {
    case week
    case month
    case threeMonths
    case custom
}

enum InsightsDefaultPeriod: String, CaseIterable, Identifiable, Sendable {
    case week
    case month
    case threeMonths

    static let storageKey = "insightsDefaultPeriod"

    var id: Self { self }

    var title: String {
        switch self {
        case .week: "本周"
        case .month: "本月"
        case .threeMonths: "近 3 个月"
        }
    }

    var shortTitle: String {
        switch self {
        case .week: "本周"
        case .month: "本月"
        case .threeMonths: "近3月"
        }
    }

    func dateRange(anchoredAt anchor: Date?, now: Date, calendar: Calendar) -> ClosedRange<Date> {
        let base = calendar.startOfDay(for: anchor ?? now)
        switch self {
        case .week:
            if let interval = calendar.dateInterval(of: .weekOfYear, for: base) {
                return interval.start...calendar.startOfDay(for: interval.end.addingTimeInterval(-1))
            }
            return base...base
        case .month:
            if let interval = calendar.dateInterval(of: .month, for: base) {
                return interval.start...calendar.startOfDay(for: interval.end.addingTimeInterval(-1))
            }
            return base...base
        case .threeMonths:
            let shifted = calendar.date(byAdding: .month, value: -3, to: base) ?? base
            let start = calendar.date(byAdding: .day, value: 1, to: shifted) ?? shifted
            return min(start, base)...base
        }
    }
}

struct InsightDayMetric: Hashable, Sendable {
    let date: Date
    let movingDistanceMeters: Double
    let activeTravelMeters: Double
    let movingDuration: TimeInterval

    init(date: Date, movingDistanceMeters: Double, activeTravelMeters: Double, movingDuration: TimeInterval) {
        self.date = date
        self.movingDistanceMeters = movingDistanceMeters
        self.activeTravelMeters = activeTravelMeters
        self.movingDuration = movingDuration
    }

    init(day: RouteReviewDay) {
        date = day.date
        movingDistanceMeters = day.movingDistanceMeters
        activeTravelMeters = day.moves
            .filter { $0.mode == .walking || $0.mode == .cycling }
            .reduce(0) { $0 + $1.distanceMeters }
        movingDuration = day.movingDuration
    }
}

struct WorkoutInsightSample: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let symbol: String
    let timing: WorkoutTiming
    let distanceMeters: Double?
}

struct WorkoutPeriodSummary: Sendable {
    struct ActivityStat: Identifiable, Equatable, Sendable {
        let title: String
        let symbol: String
        let count: Int
        let duration: TimeInterval
        let distanceMeters: Double
        let unallocatedBoundaryCount: Int
        let unallocatedBoundaryFullDuration: TimeInterval

        var id: String { title }
    }

    let count: Int
    let duration: TimeInterval
    let unallocatedBoundaryCount: Int
    let unallocatedBoundaryFullDuration: TimeInterval
    let activeDays: Int
    let distanceMeters: Double
    let previousCount: Int
    let previousDuration: TimeInterval
    let previousActiveDays: Int
    let hasComparablePrevious: Bool
    let isFullPeriodComparison: Bool
    let activities: [ActivityStat]
    let longestWorkout: WorkoutInsightSample?
    let latestWorkoutDay: Date?
    let recentDroughtPriorCount: Int?

    var hasAnyActivity: Bool {
        count > 0 || duration > 0 || activeDays > 0 || unallocatedBoundaryCount > 0
    }

    init(
        samples: [WorkoutInsightSample], range: ClosedRange<Date>, calendar: Calendar, now: Date = .now,
        periodKind: InsightsPeriodKind = .custom
    ) {
        let start = calendar.startOfDay(for: range.lowerBound)
        let fullEnd = calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? range.upperBound
        let end = min(fullEnd, now)
        guard end > start else {
            count = 0
            duration = 0
            unallocatedBoundaryCount = 0
            unallocatedBoundaryFullDuration = 0
            activeDays = 0
            distanceMeters = 0
            previousCount = 0
            previousDuration = 0
            previousActiveDays = 0
            hasComparablePrevious = false
            isFullPeriodComparison = false
            activities = []
            longestWorkout = nil
            latestWorkoutDay = nil
            recentDroughtPriorCount = nil
            return
        }

        let currentWindow = DateInterval(start: start, end: end)
        let currentMetrics = Self.aggregate(samples, during: currentWindow, calendar: calendar)
        count = currentMetrics.count
        duration = currentMetrics.duration
        unallocatedBoundaryCount = currentMetrics.unallocatedBoundaryCount
        unallocatedBoundaryFullDuration = currentMetrics.unallocatedBoundaryFullDuration
        activeDays = currentMetrics.activeDays
        distanceMeters = currentMetrics.distanceMeters
        activities = currentMetrics.activities
        longestWorkout = currentMetrics.longestWorkout
        latestWorkoutDay = currentMetrics.latestWorkoutDay

        isFullPeriodComparison = end >= fullEnd
        if let priorWindow = RouteInsights.previousComparisonWindow(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, calendar: calendar
        ) {
            let priorMetrics = Self.aggregate(samples, during: priorWindow, calendar: calendar)
            previousCount = priorMetrics.count
            previousDuration = priorMetrics.duration
            previousActiveDays = priorMetrics.activeDays
            hasComparablePrevious = priorMetrics.count > 0 || samples.contains { $0.timing.start < start }
        } else {
            previousCount = 0
            previousDuration = 0
            previousActiveDays = 0
            hasComparablePrevious = false
        }

        let today = calendar.startOfDay(for: now)
        if range.contains(today),
           let twoWeeksAgo = calendar.date(byAdding: .day, value: -14, to: now),
           let sixWeeksAgo = calendar.date(byAdding: .day, value: -42, to: now),
           twoWeeksAgo < now, sixWeeksAgo < twoWeeksAgo {
            let recentWindow = DateInterval(start: twoWeeksAgo, end: now)
            let priorFourWeeks = DateInterval(start: sixWeeksAgo, end: twoWeeksAgo)
            let recentAny = samples.contains { sample in
                if let known = sample.timing.duration(on: recentWindow) {
                    return known > 0
                }
                return sample.timing.interval(on: recentWindow) != nil
            }
            let priorCount = samples.filter { $0.timing.start >= priorFourWeeks.start && $0.timing.start < priorFourWeeks.end }.count
            recentDroughtPriorCount = (!recentAny && priorCount >= 3) ? priorCount : nil
        } else {
            recentDroughtPriorCount = nil
        }
    }

    private struct WindowMetrics {
        let count: Int
        let duration: TimeInterval
        let unallocatedBoundaryCount: Int
        let unallocatedBoundaryFullDuration: TimeInterval
        let activeDays: Int
        let distanceMeters: Double
        let activities: [ActivityStat]
        let longestWorkout: WorkoutInsightSample?
        let latestWorkoutDay: Date?
    }

    private static func aggregate(_ samples: [WorkoutInsightSample], during window: DateInterval, calendar: Calendar) -> WindowMetrics {
        var count = 0
        var totalDuration: TimeInterval = 0
        var unallocatedCount = 0
        var unallocatedFullDuration: TimeInterval = 0
        var totalDistance: Double = 0
        var days: Set<Date> = []
        var longest: WorkoutInsightSample?
        var latestDay: Date?
        var byTitle: [String: (symbol: String, count: Int, duration: TimeInterval, distance: Double, unallocatedCount: Int, unallocatedFullDuration: TimeInterval)] = [:]

        for sample in samples {
            guard sample.timing.interval(on: window) != nil else { continue }
            let startsInWindow = sample.timing.start >= window.start && sample.timing.start < window.end
            let pieceDuration = sample.timing.duration(on: window)
            if let pieceDuration {
                totalDuration += pieceDuration
            } else {
                unallocatedCount += 1
                unallocatedFullDuration += sample.timing.duration
            }

            for day in sample.timing.days(in: calendar) where day >= window.start && day < window.end {
                guard let dayInterval = calendar.dateInterval(of: .day, for: day),
                      let clipped = dayInterval.intersection(with: window) else { continue }
                if let active = sample.timing.active {
                    if active.contains(where: { ($0.intersection(with: clipped)?.duration ?? 0) > 0 }) {
                        days.insert(day)
                    }
                } else if sample.timing.interval(on: clipped) != nil {
                    days.insert(day)
                }
            }

            var entry = byTitle[sample.title] ?? (symbol: sample.symbol, count: 0, duration: 0, distance: 0, unallocatedCount: 0, unallocatedFullDuration: 0)
            if startsInWindow {
                count += 1
                let distance = sample.distanceMeters ?? 0
                totalDistance += distance
                if longest == nil || sample.timing.duration > (longest?.timing.duration ?? 0) {
                    longest = sample
                }
                let startDay = calendar.startOfDay(for: sample.timing.start)
                if latestDay == nil || startDay > latestDay! {
                    latestDay = startDay
                }
                entry.count += 1
                entry.distance += distance
            }
            if let pieceDuration {
                entry.duration += pieceDuration
            } else {
                entry.unallocatedCount += 1
                entry.unallocatedFullDuration += sample.timing.duration
            }
            if startsInWindow || (pieceDuration ?? 0) > 0 || pieceDuration == nil {
                byTitle[sample.title] = entry
            }
        }

        let activities = byTitle.map { title, value in
            ActivityStat(
                title: title, symbol: value.symbol, count: value.count, duration: value.duration,
                distanceMeters: value.distance, unallocatedBoundaryCount: value.unallocatedCount,
                unallocatedBoundaryFullDuration: value.unallocatedFullDuration
            )
        }
        .filter { $0.count > 0 || $0.duration > 0 || $0.unallocatedBoundaryCount > 0 }
        .sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            let lhsWeight = lhs.duration + lhs.unallocatedBoundaryFullDuration
            let rhsWeight = rhs.duration + rhs.unallocatedBoundaryFullDuration
            if lhsWeight != rhsWeight { return lhsWeight > rhsWeight }
            return lhs.title < rhs.title
        }

        return WindowMetrics(
            count: count, duration: totalDuration, unallocatedBoundaryCount: unallocatedCount,
            unallocatedBoundaryFullDuration: unallocatedFullDuration, activeDays: days.count,
            distanceMeters: totalDistance, activities: Array(activities.prefix(4)),
            longestWorkout: longest, latestWorkoutDay: latestDay
        )
    }
}

struct WeekdayWeekendComparison: Equatable, Sendable {
    struct Bucket: Equatable, Sendable {
        let observedDays: Int
        let averageDistanceMeters: Double
        let averageMovingDuration: TimeInterval
        let averageDepartureHour: Double?
        let averageReturnHour: Double?
    }

    let weekday: Bucket
    let weekend: Bucket
}

struct InsightFinding: Identifiable, Sendable {
    enum Tone: Sendable {
        case positive
        case neutral
        case attention
    }

    enum Destination: Sendable {
        case day(Date)
        case place(RoutePlace)
    }

    enum Payload: Sendable {
        case visitFrequency(place: RoutePlace, currentDays: Int, usualDays: Double)
        case dormantPlace(place: RoutePlace, weeksSinceLast: Int, totalDays: Int, lastVisitedAt: Date)
        case routineShift(day: Date, kind: RouteBehavior.RoutineKind, time: Date, baselineHour: Double, deltaMinutes: Int)
        case commuteChange(RouteInsights.CommuteChange)
        case frequentRouteChange(pattern: RouteBehavior.RoutePattern, average: TimeInterval, previousAverage: TimeInterval,
                                 sampleCount: Int, fastest: TimeInterval)
        case homeShareShift(currentShare: Double, previousShare: Double)
        case workoutChange(currentCount: Int, previousCount: Int, currentDuration: TimeInterval,
                               hasUnallocatedBoundary: Bool, latestDay: Date?)
        case workoutDrought(priorFourWeekCount: Int)
        case distanceRecord(day: Date, meters: Double, movingDuration: TimeInterval, lookbackDays: Int)
        case newPlaces(count: Int, featured: RoutePlace)
        case activeTravelShare(share: Double, activeMeters: Double, totalMeters: Double)
    }

    let id: String
    let priority: Double
    let symbol: String
    let tone: Tone
    let payload: Payload
    let destination: Destination?

    var unnamedCoordinates: [StoredCoordinate] {
        switch payload {
        case let .visitFrequency(place, _, _), let .dormantPlace(place, _, _, _), let .newPlaces(_, place):
            return place.visitName == nil ? [StoredCoordinate(place.coordinate)] : []
        case let .commuteChange(change):
            return endpointCoordinates(for: change.pattern)
        case let .frequentRouteChange(pattern, _, _, _, _):
            return endpointCoordinates(for: pattern)
        case .routineShift, .homeShareShift, .workoutChange, .workoutDrought, .distanceRecord, .activeTravelShare:
            return []
        }
    }

    private func endpointCoordinates(for pattern: RouteBehavior.RoutePattern) -> [StoredCoordinate] {
        var result: [StoredCoordinate] = []
        if pattern.startName == nil { result.append(StoredCoordinate(pattern.start)) }
        if pattern.endName == nil { result.append(StoredCoordinate(pattern.end)) }
        return result
    }
}

struct PeriodInsights: Sendable {
    let findings: [InsightFinding]
    let workouts: WorkoutPeriodSummary?
    let weekdayWeekend: WeekdayWeekendComparison?
    let activeTravelMeters: Double
    let totalMovingMeters: Double
    let workPlaceCandidates: [RoutePlace]

    init(
        summary: RouteSummary,
        analytics: RouteAnalytics,
        behavior: RouteBehavior?,
        weekly: WeeklyVisits?,
        routeInsights: RouteInsights,
        allPatterns: [RouteBehavior.RoutePattern],
        dayMetrics: [InsightDayMetric],
        workouts: [WorkoutInsightSample],
        healthConnected: Bool,
        range: ClosedRange<Date>,
        calendar: Calendar,
        now: Date = .now,
        places: RoutePlaceSnapshot? = nil,
        category: (CLLocationCoordinate2D) -> PlaceCategory?,
        hasHome: Bool,
        hasWork: Bool,
        periodKind: InsightsPeriodKind = .custom
    ) {
        let start = calendar.startOfDay(for: range.lowerBound)
        let fullEnd = calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? range.upperBound
        let end = min(fullEnd, now)
        let today = calendar.startOfDay(for: now)

        let periodMetrics = dayMetrics.filter { $0.date >= start && $0.date < end }
        activeTravelMeters = periodMetrics.reduce(0) { $0 + $1.activeTravelMeters }
        totalMovingMeters = periodMetrics.reduce(0) { $0 + $1.movingDistanceMeters }

        let workoutSummary = healthConnected
            ? WorkoutPeriodSummary(samples: workouts, range: range, calendar: calendar, now: now, periodKind: periodKind)
            : nil
        self.workouts = workoutSummary

        weekdayWeekend = Self.buildWeekdayWeekend(
            summary: summary, behavior: behavior, dayMetrics: dayMetrics,
            range: range, calendar: calendar, now: now
        )
        workPlaceCandidates = hasWork ? [] : Self.buildWorkPlaceCandidates(
            summary: summary, calendar: calendar, now: now, category: category
        )

        guard end > start else {
            findings = []
            return
        }

        var items: [InsightFinding] = []

        // 1. Weekly visit frequency spikes or drops (coverage-verified by WeeklyVisits).
        if let weekly {
            let candidates = weekly.places.compactMap { item -> (WeeklyVisits.Place, Double)? in
                guard let usual = item.usualDays, category(item.place.coordinate) != .home else { return nil }
                let diff = Double(item.current.visits.count) - usual
                if diff >= 1.5 && item.current.visits.count >= 2 { return (item, diff) }
                if diff <= -1.5 && usual >= 2 { return (item, diff) }
                return nil
            }
            if let spike = candidates.filter({ $0.1 > 0 }).max(by: { $0.1 < $1.1 }) {
                items.append(InsightFinding(
                    id: "visit-spike-\(spike.0.id.hashValue)",
                    priority: 86 + min(spike.1 * 4, 12),
                    symbol: "arrow.up.right.circle.fill",
                    tone: .positive,
                    payload: .visitFrequency(place: spike.0.place, currentDays: spike.0.current.visits.count, usualDays: spike.0.usualDays ?? 0),
                    destination: .place(spike.0.place)
                ))
            }
            if let drop = candidates.filter({ $0.1 < 0 }).min(by: { $0.1 < $1.1 }) {
                items.append(InsightFinding(
                    id: "visit-drop-\(drop.0.id.hashValue)",
                    priority: 83 + min(abs(drop.1) * 4, 10),
                    symbol: "arrow.down.right.circle.fill",
                    tone: .neutral,
                    payload: .visitFrequency(place: drop.0.place, currentDays: drop.0.current.visits.count, usualDays: drop.0.usualDays ?? 0),
                    destination: .place(drop.0.place)
                ))
            }
        }

        // 2. Commute or general frequent-route duration change.
        if let commute = routeInsights.commute,
           abs(commute.average - commute.previousAverage) >= 180,
           commute.previousAverage > 0,
           abs(commute.average - commute.previousAverage) / commute.previousAverage >= 0.12 {
            let faster = commute.average < commute.previousAverage
            items.append(InsightFinding(
                id: "commute-\(commute.pattern.id.hashValue)",
                priority: 85,
                symbol: faster ? "bolt.circle.fill" : "clock.badge.exclamationmark.fill",
                tone: faster ? .positive : .attention,
                payload: .commuteChange(commute),
                destination: nil
            ))
        } else if let routeChange = Self.generalRouteChange(
            patterns: allPatterns, range: range, periodKind: periodKind, fullEnd: fullEnd, end: end, calendar: calendar, now: now
        ) {
            let faster = routeChange.average < routeChange.previousAverage
            items.append(InsightFinding(
                id: "route-\(routeChange.pattern.id.hashValue)",
                priority: 74,
                symbol: faster ? "bolt.circle.fill" : "clock.badge.exclamationmark.fill",
                tone: faster ? .positive : .neutral,
                payload: .frequentRouteChange(
                    pattern: routeChange.pattern,
                    average: routeChange.average,
                    previousAverage: routeChange.previousAverage,
                    sampleCount: routeChange.sampleCount,
                    fastest: routeChange.fastest
                ),
                destination: nil
            ))
        }

        // 3. Routine shift (late return or early/late departure vs 8-week baseline).
        if hasHome, let behavior, !behavior.routine.isEmpty,
           let shift = Self.findRoutineShift(
               summary: summary, currentRoutine: behavior.routine, range: range,
               calendar: calendar, now: now, category: category
           ) {
            items.append(InsightFinding(
                id: "routine-\(Int(shift.day.timeIntervalSince1970))-\(shift.kind.rawValue)",
                priority: 82,
                symbol: shift.kind == .arrival ? "moon.stars.fill" : "sunrise.fill",
                tone: shift.deltaMinutes > 0 && shift.kind == .arrival ? .attention : .neutral,
                payload: .routineShift(
                    day: shift.day, kind: shift.kind, time: shift.time,
                    baselineHour: shift.baselineHour, deltaMinutes: shift.deltaMinutes
                ),
                destination: .day(shift.day)
            ))
        }

        // 4. Workout change or drought (only when HealthKit is connected).
        if let workoutSummary {
            let elapsedDays = max(1, calendar.dateComponents([.day], from: start, to: end).day ?? 1)
            if workoutSummary.hasComparablePrevious {
                let delta = workoutSummary.count - workoutSummary.previousCount
                if workoutSummary.count >= 2 && delta >= 2 {
                    items.append(InsightFinding(
                        id: "workout-up-\(workoutSummary.count)",
                        priority: 81,
                        symbol: "flame.fill",
                        tone: .positive,
                        payload: .workoutChange(
                            currentCount: workoutSummary.count, previousCount: workoutSummary.previousCount,
                            currentDuration: workoutSummary.duration,
                            hasUnallocatedBoundary: workoutSummary.unallocatedBoundaryCount > 0,
                            latestDay: workoutSummary.latestWorkoutDay
                        ),
                        destination: workoutSummary.latestWorkoutDay.map(InsightFinding.Destination.day)
                    ))
                } else if workoutSummary.previousCount >= 3 && delta <= -2 && (workoutSummary.isFullPeriodComparison || elapsedDays >= 3) {
                    items.append(InsightFinding(
                        id: "workout-down-\(workoutSummary.count)",
                        priority: 77,
                        symbol: "figure.cooldown",
                        tone: .attention,
                        payload: .workoutChange(
                            currentCount: workoutSummary.count, previousCount: workoutSummary.previousCount,
                            currentDuration: workoutSummary.duration,
                            hasUnallocatedBoundary: workoutSummary.unallocatedBoundaryCount > 0,
                            latestDay: workoutSummary.latestWorkoutDay
                        ),
                        destination: workoutSummary.latestWorkoutDay.map(InsightFinding.Destination.day)
                    ))
                }
            }
            if let priorCount = workoutSummary.recentDroughtPriorCount,
               !items.contains(where: { if case .workoutChange = $0.payload { return true }; return false }) {
                items.append(InsightFinding(
                    id: "workout-drought-\(priorCount)",
                    priority: 79,
                    symbol: "figure.walk.circle.fill",
                    tone: .attention,
                    payload: .workoutDrought(priorFourWeekCount: priorCount),
                    destination: nil
                ))
            }
        }

        // 5. Distance record within the last 90 days.
        if let record = Self.findDistanceRecord(
            periodMetrics: periodMetrics, allMetrics: dayMetrics, range: range, calendar: calendar, now: now
        ) {
            items.append(InsightFinding(
                id: "distance-record-\(Int(record.date.timeIntervalSince1970))",
                priority: 78,
                symbol: "figure.walk.motion",
                tone: .positive,
                payload: .distanceRecord(
                    day: record.date, meters: record.movingDistanceMeters,
                    movingDuration: record.movingDuration, lookbackDays: 90
                ),
                destination: .day(record.date)
            ))
        }

        // 6. Home-share shift compared to prior 30 days (classifiable time only, matching donut chart).
        if hasHome,
           let homeShift = Self.findHomeShareShift(
               summary: summary, analytics: analytics, range: range, calendar: calendar, category: category
           ) {
            items.append(InsightFinding(
                id: "home-share-\(Int((homeShift.current * 100).rounded()))",
                priority: 76,
                symbol: "house.fill",
                tone: .neutral,
                payload: .homeShareShift(currentShare: homeShift.current, previousShare: homeShift.previous),
                destination: nil
            ))
        }

        // 7. Dormant frequent place (21-180 days since last visit, guarded by recent recording coverage).
        let periodNearNow = (calendar.dateComponents([.day], from: range.upperBound, to: today).day ?? 999) <= 7
        if periodNearNow,
           let dormant = Self.findDormantPlace(summary: summary, calendar: calendar, now: now, category: category) {
            items.append(InsightFinding(
                id: "dormant-\(dormant.place.id.hashValue)",
                priority: 72,
                symbol: "clock.arrow.circlepath",
                tone: .neutral,
                payload: .dormantPlace(
                    place: dormant.place, weeksSinceLast: dormant.weeks,
                    totalDays: dormant.totalDays, lastVisitedAt: dormant.lastVisitedAt
                ),
                destination: .place(dormant.place)
            ))
        }

        // 8. Newly discovered places in this period.
        let newPlaces = summary.places.filter { place in
            guard let first = place.visits.first else { return false }
            return first.startedAt >= start && first.startedAt < end
        }
        if !newPlaces.isEmpty {
            let durationsByPlace = Dictionary(uniqueKeysWithValues: analytics.places.map { ($0.id, $0.seconds) })
            if let featured = newPlaces.max(by: { durationsByPlace[$0.id, default: 0] < durationsByPlace[$1.id, default: 0] }) {
                items.append(InsightFinding(
                    id: "new-places-\(newPlaces.count)-\(featured.id.hashValue)",
                    priority: 68,
                    symbol: "sparkles",
                    tone: .positive,
                    payload: .newPlaces(count: newPlaces.count, featured: featured),
                    destination: .place(featured)
                ))
            }
        }

        // 9. Active travel (walking + cycling) share highlight.
        if totalMovingMeters >= 5_000, activeTravelMeters >= 2_000 {
            let share = activeTravelMeters / totalMovingMeters
            if share >= 0.35 {
                items.append(InsightFinding(
                    id: "active-travel-\(Int((share * 100).rounded()))",
                    priority: 62,
                    symbol: "bicycle",
                    tone: .positive,
                    payload: .activeTravelShare(share: share, activeMeters: activeTravelMeters, totalMeters: totalMovingMeters),
                    destination: nil
                ))
            }
        }

        findings = Array(items.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.id < rhs.id
        }.prefix(5))
    }

    static func circularMeanHour(_ hours: [Double]) -> Double? {
        guard !hours.isEmpty else { return nil }
        var sumCos = 0.0
        var sumSin = 0.0
        for hour in hours {
            let radians = (hour / 24.0) * 2.0 * .pi
            sumCos += cos(radians)
            sumSin += sin(radians)
        }
        guard hypot(sumCos, sumSin) > 1e-6 else {
            return hours.reduce(0, +) / Double(hours.count)
        }
        let angle = atan2(sumSin, sumCos)
        return (angle >= 0 ? angle : angle + 2.0 * .pi) / (2.0 * .pi) * 24.0
    }

    static func circularDeltaHours(from reference: Double, to value: Double) -> Double {
        var diff = (value - reference).truncatingRemainder(dividingBy: 24)
        if diff > 12 { diff -= 24 }
        if diff <= -12 { diff += 24 }
        return diff
    }

    private static func circularMedianHour(_ hours: [Double]) -> Double? {
        guard hours.count >= 5 else { return nil }
        var sumCos = 0.0
        var sumSin = 0.0
        for hour in hours {
            let radians = (hour / 24.0) * 2.0 * .pi
            sumCos += cos(radians)
            sumSin += sin(radians)
        }
        // Require moderate concentration so scattered random hours do not produce a fake baseline.
        guard hypot(sumCos, sumSin) / Double(hours.count) >= 0.35 else { return nil }
        let angle = atan2(sumSin, sumCos)
        let center = (angle >= 0 ? angle : angle + 2.0 * .pi) / (2.0 * .pi) * 24.0
        let offsets = hours.map { circularDeltaHours(from: center, to: $0) }.sorted()
        let medianOffset = (offsets[offsets.count / 2] + offsets[(offsets.count - 1) / 2]) / 2
        return ((center + medianOffset).truncatingRemainder(dividingBy: 24) + 24).truncatingRemainder(dividingBy: 24)
    }

    private static func buildWeekdayWeekend(
        summary: RouteSummary,
        behavior: RouteBehavior?,
        dayMetrics: [InsightDayMetric],
        range: ClosedRange<Date>,
        calendar: Calendar,
        now: Date
    ) -> WeekdayWeekendComparison? {
        let start = calendar.startOfDay(for: range.lowerBound)
        let today = calendar.startOfDay(for: now)
        let last = min(calendar.startOfDay(for: range.upperBound), today)
        guard start <= last else { return nil }

        let metricsByDay = Dictionary(
            dayMetrics.map { (calendar.startOfDay(for: $0.date), $0) },
            uniquingKeysWith: { lhs, rhs in
                InsightDayMetric(
                    date: lhs.date,
                    movingDistanceMeters: lhs.movingDistanceMeters + rhs.movingDistanceMeters,
                    activeTravelMeters: lhs.activeTravelMeters + rhs.activeTravelMeters,
                    movingDuration: lhs.movingDuration + rhs.movingDuration
                )
            }
        )
        let summariesByDay = Dictionary(uniqueKeysWithValues: summary.days.map { ($0.date, $0) })
        let routineByDay = Dictionary(grouping: behavior?.routine ?? [], by: \.day)

        var weekdayDays: [Date] = []
        var weekendDays: [Date] = []
        var cursor = start
        while cursor <= last, let interval = calendar.dateInterval(of: .day, for: cursor) {
            let elapsed = DateInterval(start: cursor, end: min(interval.end, now))
            let metric = metricsByDay[cursor]
            let sensorSeconds = RouteAnalytics.observedIntervals(summariesByDay[cursor], during: elapsed)
                .reduce(0) { $0 + $1.duration }
            let confirmedSeconds = (summariesByDay[cursor]?.stays ?? [])
                .compactMap(\.confirmedInterval)
                .reduce(0) { $0 + ($1.intersection(with: elapsed)?.duration ?? 0) }
            let isObserved = (metric?.movingDistanceMeters ?? 0) > 0 || max(sensorSeconds, confirmedSeconds) >= 2 * 3600
            if isObserved {
                if calendar.isDateInWeekend(cursor) {
                    weekendDays.append(cursor)
                } else {
                    weekdayDays.append(cursor)
                }
            }
            cursor = interval.end
        }

        guard !weekdayDays.isEmpty, !weekendDays.isEmpty, weekdayDays.count + weekendDays.count >= 3 else {
            return nil
        }

        func bucket(for dates: [Date]) -> WeekdayWeekendComparison.Bucket {
            let totalDistance = dates.reduce(0.0) { $0 + (metricsByDay[$1]?.movingDistanceMeters ?? 0) }
            let totalDuration = dates.reduce(0.0) { $0 + (metricsByDay[$1]?.movingDuration ?? 0) }
            let points = dates.flatMap { routineByDay[$0] ?? [] }
            let departures = points.filter { $0.kind == .departure }.map(\.clockHour)
            let returns = points.filter { $0.kind == .arrival }.map(\.clockHour)
            return WeekdayWeekendComparison.Bucket(
                observedDays: dates.count,
                averageDistanceMeters: totalDistance / Double(dates.count),
                averageMovingDuration: totalDuration / Double(dates.count),
                averageDepartureHour: circularMeanHour(departures),
                averageReturnHour: circularMeanHour(returns)
            )
        }

        return WeekdayWeekendComparison(weekday: bucket(for: weekdayDays), weekend: bucket(for: weekendDays))
    }

    private static func buildWorkPlaceCandidates(
        summary: RouteSummary,
        calendar: Calendar,
        now: Date,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> [RoutePlace] {
        var candidates: [RoutePlace] = []
        if let suggested = PlaceSuggestions.candidates(in: summary.places, calendar: calendar, now: now, category: category)
            .first(where: { $0.category == .work }) {
            candidates.append(suggested.place)
        }

        let frequentUncategorized = summary.places
            .filter { place in
                category(place.coordinate) == nil && !candidates.contains(where: { $0.id == place.id })
            }
            .map { place -> (RoutePlace, Int) in
                let distinctDays = Set(place.visits.map { calendar.startOfDay(for: $0.startedAt) }).count
                return (place, distinctDays)
            }
            .filter { $0.1 >= 2 }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.mostRecentVisit.startedAt > rhs.0.mostRecentVisit.startedAt
            }
            .map(\.0)

        for place in frequentUncategorized where candidates.count < 3 {
            candidates.append(place)
        }
        return candidates
    }

    private struct GeneralRouteDelta {
        let pattern: RouteBehavior.RoutePattern
        let average: TimeInterval
        let previousAverage: TimeInterval
        let sampleCount: Int
        let fastest: TimeInterval
    }

    private static func generalRouteChange(
        patterns: [RouteBehavior.RoutePattern],
        range: ClosedRange<Date>,
        periodKind: InsightsPeriodKind,
        fullEnd: Date,
        end: Date,
        calendar: Calendar,
        now: Date
    ) -> GeneralRouteDelta? {
        let start = calendar.startOfDay(for: range.lowerBound)
        let current = DateInterval(start: start, end: end)
        guard let prior = RouteInsights.previousComparisonWindow(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, calendar: calendar
        ) else {
            return nil
        }

        var best: (delta: GeneralRouteDelta, score: Double)?
        for pattern in patterns {
            let currentSamples = pattern.samples.filter { sample in
                guard let arrivedAt = sample.arrivedAt else { return false }
                return sample.departedAt >= current.start && sample.departedAt < current.end && arrivedAt <= now
            }
            let priorSamples = pattern.samples.filter { sample in
                guard let arrivedAt = sample.arrivedAt else { return false }
                return sample.departedAt >= prior.start && sample.departedAt < prior.end && arrivedAt <= now
            }
            guard currentSamples.count >= 2, priorSamples.count >= 2,
                  let fastest = currentSamples.map(\.duration).min() else { continue }
            let avg = currentSamples.reduce(0) { $0 + $1.duration } / Double(currentSamples.count)
            let prevAvg = priorSamples.reduce(0) { $0 + $1.duration } / Double(priorSamples.count)
            guard prevAvg > 0 else { continue }
            let absDiff = abs(avg - prevAvg)
            let relDiff = absDiff / prevAvg
            guard absDiff >= 180, relDiff >= 0.15 else { continue }
            let score = relDiff * Double(currentSamples.count)
            if best == nil || score > best!.score {
                best = (GeneralRouteDelta(pattern: pattern, average: avg, previousAverage: prevAvg,
                                          sampleCount: currentSamples.count, fastest: fastest), score)
            }
        }
        return best?.delta
    }

    private struct RoutineDeviation {
        let day: Date
        let kind: RouteBehavior.RoutineKind
        let time: Date
        let baselineHour: Double
        let deltaMinutes: Int
    }

    private static func findRoutineShift(
        summary: RouteSummary,
        currentRoutine: [RouteBehavior.RoutinePoint],
        range: ClosedRange<Date>,
        calendar: Calendar,
        now: Date,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> RoutineDeviation? {
        let upper = min(calendar.startOfDay(for: range.upperBound), calendar.startOfDay(for: now))
        guard let baselineStart = calendar.date(byAdding: .day, value: -55, to: upper) else { return nil }
        let baselineBehavior = RouteBehavior(summary: summary, range: baselineStart...upper, calendar: calendar, category: category)

        var best: RoutineDeviation?
        for kind in RouteBehavior.RoutineKind.allCases {
            let baselinePoints = baselineBehavior.routine.filter { $0.kind == kind }
            for point in currentRoutine where point.kind == kind {
                let referenceHours = baselinePoints.filter { $0.day != point.day }.map(\.clockHour)
                guard let median = circularMedianHour(referenceHours) else { continue }
                let deltaMinutes = Int((circularDeltaHours(from: median, to: point.clockHour) * 60).rounded())
                let notable: Bool
                switch kind {
                case .arrival: notable = deltaMinutes >= 90
                case .departure: notable = deltaMinutes <= -90 || deltaMinutes >= 120
                }
                guard notable else { continue }
                if best == nil || abs(deltaMinutes) > abs(best!.deltaMinutes) {
                    best = RoutineDeviation(day: point.day, kind: kind, time: point.time,
                                            baselineHour: median, deltaMinutes: deltaMinutes)
                }
            }
        }
        return best
    }

    private static func findDistanceRecord(
        periodMetrics: [InsightDayMetric],
        allMetrics: [InsightDayMetric],
        range: ClosedRange<Date>,
        calendar: Calendar,
        now: Date
    ) -> InsightDayMetric? {
        let upper = min(calendar.startOfDay(for: range.upperBound), calendar.startOfDay(for: now))
        guard let lookbackStart = calendar.date(byAdding: .day, value: -89, to: upper) else { return nil }
        let candidates = periodMetrics.filter { $0.date >= lookbackStart && $0.date <= upper }
        guard let best = candidates.max(by: { $0.movingDistanceMeters < $1.movingDistanceMeters }),
              best.movingDistanceMeters >= 3_000 else { return nil }
        let windowDays = allMetrics.filter { $0.date >= lookbackStart && $0.date <= upper && $0.movingDistanceMeters > 0 }
        guard windowDays.count >= 5 else { return nil }
        let maxInWindow = windowDays.map(\.movingDistanceMeters).max() ?? 0
        guard best.movingDistanceMeters >= maxInWindow - 1 else { return nil }
        let sorted = windowDays.map(\.movingDistanceMeters).sorted()
        let median = (sorted[sorted.count / 2] + sorted[(sorted.count - 1) / 2]) / 2
        guard median > 0, best.movingDistanceMeters >= median * 1.25 else { return nil }
        return best
    }

    private static func findHomeShareShift(
        summary: RouteSummary,
        analytics: RouteAnalytics,
        range: ClosedRange<Date>,
        calendar: Calendar,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> (current: Double, previous: Double)? {
        let classifiable = analytics.allocation
            .filter { $0.group != .unclassified }
            .reduce(0.0) { $0 + $1.seconds }
        guard classifiable >= 6 * 3600 else { return nil }
        let homeSeconds = analytics.allocation.first { $0.group == .home }?.seconds ?? 0
        let currentShare = homeSeconds / classifiable

        guard let priorStart = calendar.date(byAdding: .day, value: -30, to: range.lowerBound),
              let priorEnd = calendar.date(byAdding: .day, value: -1, to: range.lowerBound) else { return nil }
        let priorAnalytics = RouteAnalytics(
            summary: summary, range: priorStart...priorEnd, calendar: calendar,
            now: calendar.startOfDay(for: range.lowerBound), category: category
        )
        let priorClassifiable = priorAnalytics.allocation
            .filter { $0.group != .unclassified }
            .reduce(0.0) { $0 + $1.seconds }
        guard priorClassifiable >= 12 * 3600 else { return nil }
        let priorHome = priorAnalytics.allocation.first { $0.group == .home }?.seconds ?? 0
        let priorShare = priorHome / priorClassifiable

        guard abs(currentShare - priorShare) >= 0.08 else { return nil }
        return (currentShare, priorShare)
    }

    private struct DormantCandidate {
        let place: RoutePlace
        let weeks: Int
        let totalDays: Int
        let lastVisitedAt: Date
    }

    private static func findDormantPlace(
        summary: RouteSummary,
        calendar: Calendar,
        now: Date,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> DormantCandidate? {
        let today = calendar.startOfDay(for: now)
        guard let coverageStart = calendar.date(byAdding: .day, value: -20, to: today) else { return nil }
        let observedRecentDays = summary.days.filter { day in
            guard day.date >= coverageStart && day.date <= today else { return false }
            let sensor = day.sensorIntervals.reduce(0) { $0 + $1.duration }
            let stays = day.stays.compactMap(\.confirmedInterval).reduce(0) { $0 + $1.duration }
            return max(sensor, stays) >= 30 * 60 || day.movingDuration > 0
        }.count
        // Require recent active recording coverage so recording pauses are not misreported as dormant places.
        guard observedRecentDays >= 10 else { return nil }

        let candidates = summary.places.compactMap { place -> DormantCandidate? in
            guard category(place.coordinate) != .home else { return nil }
            let distinctDays = Set(place.visits.map { calendar.startOfDay(for: $0.startedAt) }).count
            guard distinctDays >= 4 else { return nil }
            let last = place.mostRecentVisit.startedAt
            let daysAgo = calendar.dateComponents([.day], from: calendar.startOfDay(for: last), to: today).day ?? 0
            guard (21...180).contains(daysAgo) else { return nil }
            return DormantCandidate(place: place, weeks: max(3, daysAgo / 7), totalDays: distinctDays, lastVisitedAt: last)
        }

        return candidates.sorted { lhs, rhs in
            if lhs.totalDays != rhs.totalDays { return lhs.totalDays > rhs.totalDays }
            return lhs.lastVisitedAt > rhs.lastVisitedAt
        }.first
    }
}

struct WeeklyMemory {
    struct Session {
        let id: UUID
        let start: Date
        let end: Date
        let sport: String
        let visit: RouteVisit.ID?
    }

    let place: RoutePlace
    let dates: [Date]
    let sport: String?

    func title(at name: String) -> String {
        if let sport { return "这周有 \(dates.count) 次\(sport)训练在\(name)。" }
        return "这周又去了\(name)。"
    }

    static func choose(week: DateInterval, now: Date, places: [RoutePlace], sessions: [Session],
                       calendar: Calendar, eligible: (RoutePlace) -> Bool) -> Self? {
        let end = min(now, week.end)
        guard week.start < end else { return nil }
        var seen = Set<UUID>()
        let sorted = sessions.filter {
            $0.start >= week.start && $0.start < end && $0.end > $0.start && $0.end <= now && seen.insert($0.id).inserted
        }.sorted { $0.start < $1.start }
        // Two sources can record the same workout with slightly different start and end times.
        let unique = sorted.filter { item in
            !sorted.contains { other in
                item.id != other.id && item.sport == other.sport && item.start < other.end && other.start < item.end
            }
        }
        let byVisit = Dictionary(grouping: unique.compactMap { item in item.visit.map { ($0, item) } }, by: { $0.0 })
        var best: WeeklyMemory?
        var revisit: WeeklyMemory?
        for place in places where eligible(place) {
            if !byVisit.isEmpty {
                let atPlace = place.visits.flatMap { byVisit[$0.id] ?? [] }.map { $0.1 }
                let groups = Dictionary(grouping: atPlace, by: { $0.sport })
                for sport in groups.keys.sorted() {
                    let dates = groups[sport, default: []].map(\.start).sorted()
                    guard Set(dates.map { calendar.startOfDay(for: $0) }).count >= 2,
                          dates.count > (best?.dates.count ?? 0) else { continue }
                    best = Self(place: place, dates: dates, sport: sport)
                }
            }
            guard revisit == nil, let first = place.visits.firstIndex(where: { $0.startedAt >= week.start }),
                  first > 0, place.visits[first].startedAt < end else { continue }
            let previous = place.visits[first - 1]
            let current = place.visits[first]
            if let threshold = calendar.date(byAdding: .day, value: -90, to: current.startedAt),
               previous.endedAt <= threshold {
                revisit = Self(place: place, dates: [previous.startedAt, current.startedAt], sport: nil)
            }
        }
        return best ?? revisit
    }
}
