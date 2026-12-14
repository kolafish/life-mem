import CoreLocation
import Foundation

enum RouteTimeUse: String, CaseIterable, Identifiable, Sendable {
    case home, work, moving, leisure, exercise, other, observed, untracked

    var id: Self { self }

    var title: String {
        switch self {
        case .home: "居家"
        case .work: "工作／学习"
        case .moving: "出行"
        case .leisure: "餐饮休闲"
        case .exercise: "运动"
        case .other: "其他停留"
        case .observed: "已观测 · 活动未分类"
        case .untracked: "未记录"
        }
    }

    var allocationGroup: RouteAnalytics.AllocationGroup? {
        switch self {
        case .home: .home
        case .work: .work
        case .moving: .moving
        case .leisure, .exercise, .other: .away
        case .observed: .unclassified
        case .untracked: nil
        }
    }

    init(category: PlaceCategory?) {
        switch category {
        case .home: self = .home
        case .work: self = .work
        case .dining, .shopping, .leisure: self = .leisure
        case .exercise: self = .exercise
        case .other, nil: self = .other
        }
    }
}

struct RouteAnalysisRequest: Hashable, Sendable {
    struct Scope: Hashable, Sendable {
        let summaryID: UUID
        let placesRevision: UUID
        let calendar: Calendar
        let range: ClosedRange<Date>
        var periodKind: InsightsPeriodKind = .custom
        var dayMetrics: [InsightDayMetric] = []
        var workouts: [WorkoutInsightSample] = []
        var healthConnected: Bool = false
    }

    let scope: Scope
    let now: Date
}

struct RouteAnalysisReport: Sendable {
    let scope: RouteAnalysisRequest.Scope
    let analytics: RouteAnalytics
    let behavior: RouteBehavior?
    let insights: RouteInsights
    let periodInsights: PeriodInsights
    let placesByVisits: [RouteAnalytics.PlaceRank]
    let placesByDuration: [RouteAnalytics.PlaceRank]
    let weekly: WeeklyVisits?
    let placeNumbers: [RouteVisit.ID: Int]
}

actor RouteAnalysisWorker {
    func metrics(for days: [RouteReviewDay]) -> [InsightDayMetric]? {
        var result: [InsightDayMetric] = []
        result.reserveCapacity(days.count)
        for day in days {
            guard !Task.isCancelled else { return nil }
            result.append(InsightDayMetric(day: day))
        }
        return result
    }

    private struct PatternKey: Equatable {
        let summaryID: UUID
        let placesRevision: UUID
        let calendar: Calendar
    }

    private var period: (scope: RouteAnalysisRequest.Scope, behavior: RouteBehavior)?
    private var patternCache: (key: PatternKey, patterns: [RouteBehavior.RoutePattern])?
    private var previous: (request: RouteAnalysisRequest, report: RouteAnalysisReport)?

    func report(for request: RouteAnalysisRequest, summary: RouteSummary, places: RoutePlaceSnapshot) -> RouteAnalysisReport? {
        guard !Task.isCancelled else { return nil }
        if let previous, previous.request == request { return previous.report }

        let scope = request.scope
        let data = RouteAnalytics(summary: summary, range: scope.range, calendar: scope.calendar,
                                  now: request.now, includeRhythm: true, category: places.category(for:))
        var behavior: RouteBehavior?
        if data.trackedDuration > 0 {
            if let period, period.scope == scope {
                behavior = period.behavior
            } else {
                guard !Task.isCancelled else { return nil }
                let value = RouteBehavior(summary: summary, range: scope.range, calendar: scope.calendar,
                                          places: places, category: places.category(for:))
                guard !Task.isCancelled else { return nil }
                period = (scope, value)
                behavior = value
            }
        }

        guard !Task.isCancelled else { return nil }
        let patternKey = PatternKey(summaryID: scope.summaryID, placesRevision: scope.placesRevision, calendar: scope.calendar)
        let allPatterns: [RouteBehavior.RoutePattern]
        if let patternCache, patternCache.key == patternKey {
            allPatterns = patternCache.patterns
        } else {
            let computed = RouteInsights.routePatterns(
                in: summary.journeys, calendar: scope.calendar, places: places, category: places.category(for:)
            )
            guard !Task.isCancelled else { return nil }
            patternCache = (patternKey, computed)
            allPatterns = computed
        }

        guard !Task.isCancelled else { return nil }
        let hasHome = places.hasCategory(.home)
        let hasWork = places.hasCategory(.work)
        let priorHomeShare = hasHome
            ? RouteInsights.homeShareBefore(scope.range.lowerBound, summary: summary, calendar: scope.calendar, category: places.category(for:))
            : nil
        let routeInsights = RouteInsights(
            summary: summary, analytics: data, range: scope.range, calendar: scope.calendar, now: request.now,
            patterns: allPatterns, hasHome: hasHome, priorHomeShare: priorHomeShare, periodKind: scope.periodKind
        )
        let isCurrentWeek = scope.periodKind == .week
            && scope.calendar.dateInterval(of: .weekOfYear, for: request.now)?.start == scope.range.lowerBound
            && scope.calendar.dateInterval(of: .weekOfYear, for: request.now).map {
                scope.calendar.startOfDay(for: $0.end.addingTimeInterval(-1)) == scope.range.upperBound
            } == true
        let weekly = isCurrentWeek ? WeeklyVisits(summary: summary, calendar: scope.calendar, now: request.now) : nil

        guard !Task.isCancelled else { return nil }
        let periodInsights = PeriodInsights(
            summary: summary,
            analytics: data,
            behavior: behavior,
            weekly: weekly,
            routeInsights: routeInsights,
            allPatterns: allPatterns,
            dayMetrics: scope.dayMetrics,
            workouts: scope.workouts,
            healthConnected: scope.healthConnected,
            range: scope.range,
            calendar: scope.calendar,
            now: request.now,
            places: places,
            category: places.category(for:),
            hasHome: hasHome,
            hasWork: hasWork,
            periodKind: scope.periodKind
        )

        let result = RouteAnalysisReport(
            scope: scope, analytics: data, behavior: behavior,
            insights: routeInsights, periodInsights: periodInsights,
            placesByVisits: data.topPlaces(by: .visits), placesByDuration: data.topPlaces(by: .duration),
            weekly: weekly,
            placeNumbers: Dictionary(uniqueKeysWithValues: data.places.enumerated().map { ($0.element.id, $0.offset + 1) })
        )
        previous = (request, result)
        return result
    }
}

struct RouteAnalytics: Sendable {
    enum PlaceRanking: String, CaseIterable, Identifiable {
        case visits = "到访次数"
        case duration = "停留时长"

        var id: Self { self }
    }

    enum AllocationGroup: String, CaseIterable, Identifiable, Sendable {
        case home = "家"
        case work = "工作"
        case away = "其他停留"
        case moving = "移动"
        case unclassified = "未分类"

        var id: Self { self }
    }

    struct AllocationBucket: Identifiable, Equatable, Sendable {
        let group: AllocationGroup
        let seconds: TimeInterval

        var id: AllocationGroup { group }
    }

    struct WeeklyRhythm: Sendable {
        struct Hour: Sendable {
            var seconds: [AllocationGroup: TimeInterval] = [:]

            // Cumulative time, not coverage. Keep a few minutes distinct from repeated full hours.
            var intensity: Double {
                sqrt(min(1, seconds.values.reduce(0, +) / (3 * 3600)))
            }

            var leaders: [AllocationGroup] {
                guard let maximum = seconds.values.max() else { return [] }
                return AllocationGroup.allCases.filter { seconds[$0] == maximum }
            }
        }

        // Rows start on Monday regardless of the locale's first day of the week.
        private(set) var hours = Array(repeating: Hour(), count: 7 * 24)
        private(set) var recordedDays = Set<Date>()

        subscript(weekday: Int, hour: Int) -> Hour { hours[weekday * 24 + hour] }

        mutating func record(_ group: AllocationGroup, from start: Date, to end: Date, calendar: Calendar) {
            var cursor = start
            while cursor < end, let hour = calendar.dateInterval(of: .hour, for: cursor), cursor < hour.end {
                // Some zones change offset inside a clock hour (e.g. Chatham at :45).
                var next = min(end, hour.end)
                if let shift = calendar.timeZone.nextDaylightSavingTimeTransition(after: cursor),
                   cursor < shift, shift < next {
                    next = shift
                }
                let weekday = (calendar.component(.weekday, from: cursor) + 5) % 7
                let column = calendar.component(.hour, from: cursor)
                hours[weekday * 24 + column].seconds[group, default: 0] += next.timeIntervalSince(cursor)
                recordedDays.insert(calendar.startOfDay(for: cursor))
                cursor = next
            }
        }
    }

    struct TimeBucket: Identifiable, Sendable {
        let use: RouteTimeUse
        let seconds: TimeInterval

        var id: RouteTimeUse { use }
    }

    struct Day: Identifiable, Sendable {
        let date: Date
        let time: [TimeBucket]

        var id: Date { date }
    }

    struct PlaceRank: Identifiable, Sendable {
        let place: RoutePlace
        let visits: Int
        let seconds: TimeInterval

        var id: RoutePlace.ID { place.id }
    }

    let days: [Day]
    let rhythm: WeeklyRhythm
    let time: [TimeBucket]
    let places: [PlaceRank]
    let sensorDuration: TimeInterval
    let confirmedAdditionalDuration: TimeInterval

    var trackedDuration: TimeInterval {
        time.filter { $0.use != .untracked }.reduce(0) { $0 + $1.seconds }
    }

    var elapsedDuration: TimeInterval { time.reduce(0) { $0 + $1.seconds } }

    var outingDays: Int {
        days.filter { day in
            day.time.contains { bucket in
                switch bucket.use {
                case .moving, .work, .leisure, .exercise, .other: true
                case .home, .observed, .untracked: false
                }
            }
        }.count
    }

    var allocation: [AllocationBucket] {
        var totals: [AllocationGroup: TimeInterval] = [:]
        for bucket in time {
            if let group = bucket.use.allocationGroup { totals[group, default: 0] += bucket.seconds }
        }
        return AllocationGroup.allCases.compactMap { group in
            guard let seconds = totals[group], seconds > 0 else { return nil }
            return AllocationBucket(group: group, seconds: seconds)
        }
    }

    var classifiedHomeShare: Double? {
        let classifiable = allocation
            .filter { $0.group != .unclassified }
            .reduce(0.0) { $0 + $1.seconds }
        guard classifiable > 0 else { return nil }
        let home = allocation.first { $0.group == .home }?.seconds ?? 0
        return home / classifiable
    }

    var awayFromHomeShare: Double? {
        classifiedHomeShare.map { max(0, 1 - $0) }
    }

    static func awayDuration(
        for day: RouteReviewDay,
        calendar: Calendar,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> TimeInterval {
        guard let window = calendar.dateInterval(of: .day, for: day.date) else { return 0 }
        var intervals = day.movementIntervals
        for stay in day.stays where stay.duration > 0 && category(stay.coordinate) != .home {
            intervals += stay.accountedCoverage
        }
        return mergedIntervals(intervals, during: window).reduce(0) { $0 + $1.duration }
    }

    static func departureHours(
        in summary: RouteSummary,
        range: ClosedRange<Date>,
        calendar: Calendar,
        now: Date = .now
    ) -> [Int] {
        let start = calendar.startOfDay(for: range.lowerBound)
        let upperEnd = calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? range.upperBound
        let end = min(upperEnd, now)
        var counts = Array(repeating: 0, count: 24)
        for journey in summary.journeys where start <= journey.departedAt && journey.departedAt < end {
            let hour = calendar.component(.hour, from: journey.departedAt)
            if (0..<24).contains(hour) { counts[hour] += 1 }
        }
        return counts
    }

    static func coverageLabel(tracked: TimeInterval, elapsed: TimeInterval, locale: Locale = .current) -> String {
        let share = elapsed > 0 ? tracked / elapsed : 0
        let format = FloatingPointFormatStyle<Double>.Percent(locale: locale).precision(.fractionLength(0...1))
        let rounded = share.formatted(format)
        if share > 0, rounded == 0.0.formatted(format) {
            return "低于 " + 0.001.formatted(format)
        }
        if share < 1, rounded == 1.0.formatted(format) {
            return "高于 " + 0.999.formatted(format)
        }
        return rounded
    }

    init(
        review: RouteReview, range: ClosedRange<Date>, calendar: Calendar,
        now: Date = .now, category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) {
        self.init(summary: RouteSummary(review: review), range: range, calendar: calendar, now: now, category: category)
    }

    init(
        summary: RouteSummary, range: ClosedRange<Date>, calendar: Calendar,
        now: Date = .now, includeRhythm: Bool = false, category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) {
        var rhythm = WeeklyRhythm()
        let summariesByDate = Dictionary(uniqueKeysWithValues: summary.days.map { ($0.date, $0) })
        var sensorSeconds: TimeInterval = 0
        var additionalSeconds: TimeInterval = 0
        var totals: [RouteTimeUse: TimeInterval] = [:]
        var durationByVisit: [RouteVisit.ID: TimeInterval] = [:]
        var days: [Day] = []
        var day = calendar.startOfDay(for: range.lowerBound)
        let lastDay = min(calendar.startOfDay(for: range.upperBound), calendar.startOfDay(for: now))
        while day <= lastDay, day < now, let interval = calendar.dateInterval(of: .day, for: day) {
            let elapsed = DateInterval(start: day, end: min(interval.end, now))
            if let summary = summariesByDate[day] {
                let sensors = summary.sensorIntervals
                let confirmed = summary.stays.compactMap(\.confirmedInterval)
                let measured = Self.mergedIntervals(sensors, during: elapsed).reduce(0) { $0 + $1.duration }
                sensorSeconds += measured
                if !confirmed.isEmpty {
                    let accounted = Self.mergedIntervals(sensors + confirmed, during: elapsed).reduce(0) { $0 + $1.duration }
                    additionalSeconds += max(0, accounted - measured)
                }
            }
            var seconds = Self.coverage(summariesByDate[day], during: elapsed, category: category, onUse: { use, start, end in
                if includeRhythm, let group = use.allocationGroup {
                    rhythm.record(group, from: start, to: end, calendar: calendar)
                }
            }) { visit, duration in
                durationByVisit[visit.visitID, default: 0] += duration
            }
            seconds[.untracked] = max(0, elapsed.duration - seconds.values.reduce(0, +))
            for (use, duration) in seconds { totals[use, default: 0] += duration }
            days.append(Day(date: day, time: Self.buckets(seconds)))
            day = interval.end
        }
        sensorDuration = sensorSeconds
        confirmedAdditionalDuration = additionalSeconds
        self.days = days
        self.rhythm = rhythm
        time = Self.buckets(totals)
        places = summary.places.compactMap { place in
            let visitDurations = place.visits.compactMap { durationByVisit[$0.id] }
            guard !visitDurations.isEmpty else { return nil }
            return PlaceRank(place: place, visits: visitDurations.count, seconds: visitDurations.reduce(0, +))
        }
    }

    // Require evidence across the interval. A few long stops alone should
    // not stand in for a month. Unclassified observations cannot support a share.
    func comparableHomeShare(minimumHours: Int) -> Double? {
        func classified(_ buckets: [TimeBucket]) -> TimeInterval {
            buckets.reduce(0) { sum, bucket in
                bucket.use == .untracked || bucket.use == .observed ? sum : sum + bucket.seconds
            }
        }
        let total = classified(time)
        guard elapsedDuration > 0, total >= Double(minimumHours) * 3600,
              total >= elapsedDuration * 0.25 else { return nil }
        let effective = days.filter { classified($0.time) >= 3600 }.count
        guard effective >= 3, effective * 2 >= days.count else { return nil }
        return classifiedHomeShare
    }

    func topPlaces(by ranking: PlaceRanking) -> [PlaceRank] {
        let sorted = places.sorted { first, second in
            switch ranking {
            case .visits:
                return first.visits != second.visits ? first.visits > second.visits : first.seconds > second.seconds
            case .duration:
                return first.seconds != second.seconds ? first.seconds > second.seconds : first.visits > second.visits
            }
        }
        return Array(sorted.prefix(10))
    }

    private struct Observation {
        let use: RouteTimeUse
        let interval: DateInterval
    }

    private struct Boundary {
        let time: Date
        let observation: Int
        let starts: Bool
    }

    static func latestTrackedDay(in summary: RouteSummary, calendar: Calendar, now: Date) -> Date? {
        var latest: Date?
        for day in summary.days where day.date < now && day.date > (latest ?? .distantPast) {
            guard let interval = calendar.dateInterval(of: .day, for: day.date) else { continue }
            let elapsed = DateInterval(start: interval.start, end: min(now, interval.end))
            let time = coverage(day, during: elapsed, category: { _ in nil }) { _, _ in }
            if !time.isEmpty { latest = day.date }
        }
        return latest
    }

    static func observedIntervals(_ day: DailySummary?, during interval: DateInterval) -> [DateInterval] {
        guard let day else { return [] }
        return mergedIntervals(day.sensorIntervals, during: interval)
    }

    private static func mergedIntervals(_ intervals: [DateInterval], during interval: DateInterval) -> [DateInterval] {
        let clipped = intervals.compactMap { clip($0, to: interval) }.sorted { $0.start < $1.start }
        var merged: [DateInterval] = []
        for span in clipped {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, span.end))
            } else { merged.append(span) }
        }
        return merged
    }

    private static func coverage(_ summary: DailySummary?, during elapsed: DateInterval,
                                 category: (CLLocationCoordinate2D) -> PlaceCategory?,
                                 onUse: (RouteTimeUse, Date, Date) -> Void = { _, _, _ in },
                                 onStay: (StayEvent, TimeInterval) -> Void) -> [RouteTimeUse: TimeInterval] {
        guard let summary else { return [:] }
        var observations = summary.movement.compactMap { item in
            clip(item, to: elapsed).map { Observation(use: .moving, interval: $0) }
        }
        for stay in summary.stays.sorted(by: { $0.startedAt < $1.startedAt }) where stay.duration > 0 {
            let use = RouteTimeUse(category: category(stay.coordinate))
            for span in mergedIntervals(stay.accountedCoverage, during: elapsed) {
                observations.append(Observation(use: use, interval: span))
                onStay(stay, span.duration)
            }
        }
        observations += observedIntervals(summary, during: elapsed).map { Observation(use: .observed, interval: $0) }
        return observedTime(observations, onUse: onUse)
    }

    private static func clip(_ interval: DateInterval, to window: DateInterval) -> DateInterval? {
        let start = max(interval.start, window.start)
        let end = min(interval.end, window.end)
        guard start < end else { return nil }
        return DateInterval(start: start, end: end)
    }

    private static func observedTime(_ observations: [Observation],
                                     onUse: (RouteTimeUse, Date, Date) -> Void) -> [RouteTimeUse: TimeInterval] {
        let boundaries = observations.enumerated().flatMap { index, item in
            [Boundary(time: item.interval.start, observation: index, starts: true),
             Boundary(time: item.interval.end, observation: index, starts: false)]
        }.sorted { $0.time < $1.time }
        var active: Set<Int> = []
        var totals: [RouteTimeUse: TimeInterval] = [:]
        var previous = boundaries.first?.time
        for boundary in boundaries {
            // Movement precedes stays. Overlapping stays prefer the first observation.
            if let previous, previous < boundary.time, let assigned = active.min() {
                let use = observations[assigned].use
                totals[use, default: 0] += boundary.time.timeIntervalSince(previous)
                onUse(use, previous, boundary.time)
            }
            if boundary.starts {
                active.insert(boundary.observation)
            } else {
                active.remove(boundary.observation)
            }
            previous = boundary.time
        }
        return totals
    }

    private static func buckets(_ seconds: [RouteTimeUse: TimeInterval]) -> [TimeBucket] {
        RouteTimeUse.allCases.compactMap { use in
            guard let count = seconds[use], count > 0 else { return nil }
            return TimeBucket(use: use, seconds: count)
        }
    }
}
