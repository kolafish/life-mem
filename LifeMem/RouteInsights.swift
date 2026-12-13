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

    // Midnight can be missing. Count calendar dates even if a day starts at 01:00.
    fileprivate static func dayCount(from start: Date, to end: Date, calendar: Calendar) -> Int {
        if calendar.component(.era, from: start) == calendar.component(.era, from: end),
           let first = calendar.ordinality(of: .day, in: .era, for: start),
           let last = calendar.ordinality(of: .day, in: .era, for: end) {
            return max(0, last - first)
        }
        return max(0, calendar.dateComponents([.day], from: start, to: end).day ?? 0)
    }

    static func previousComparisonWindow(
        for range: ClosedRange<Date>, periodKind: InsightsPeriodKind = .custom,
        end: Date, fullEnd: Date, calendar: Calendar
    ) -> DateInterval? {
        priorComparisonWindows(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, maxCount: 1, calendar: calendar
        ).first
    }

    static func priorComparisonWindows(
        for range: ClosedRange<Date>, periodKind: InsightsPeriodKind = .custom,
        end: Date, fullEnd: Date, maxCount: Int, calendar: Calendar
    ) -> [DateInterval] {
        let start = calendar.startOfDay(for: range.lowerBound)
        guard end > start, maxCount > 0 else { return [] }
        let spanDays = max(1, dayCount(from: start, to: fullEnd, calendar: calendar))
        var windows: [DateInterval] = []
        var nextBoundary = start
        for step in 1...maxCount {
            let shifted: Date
            switch periodKind {
            case .week:
                shifted = calendar.date(byAdding: .weekOfYear, value: -step, to: start) ?? start
            case .month:
                shifted = calendar.date(byAdding: .month, value: -step, to: start) ?? start
            case .threeMonths, .custom:
                shifted = calendar.date(byAdding: .day, value: -step * spanDays, to: start) ?? start
            }
            let windowStart = calendar.startOfDay(for: shifted)
            let windowEnd = end >= fullEnd
                ? nextBoundary
                : min(
                    nextBoundary,
                    alignedPreviousEnd(from: windowStart, currentStart: start, currentEnd: end, calendar: calendar)
                )
            guard windowStart < windowEnd else { break }
            windows.append(DateInterval(start: windowStart, end: windowEnd))
            nextBoundary = windowStart
        }
        return windows
    }

    private static func alignedPreviousEnd(
        from previousStart: Date, currentStart: Date, currentEnd: Date, calendar: Calendar
    ) -> Date {
        let endDay = calendar.startOfDay(for: currentEnd)
        let elapsedDays = dayCount(from: currentStart, to: endDay, calendar: calendar)
        guard let targetDay = calendar.date(byAdding: .day, value: elapsedDays, to: previousStart) else {
            return previousStart.addingTimeInterval(currentEnd.timeIntervalSince(currentStart))
        }
        var components = calendar.dateComponents([.era, .year, .month, .day], from: targetDay)
        let time = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: currentEnd)
        components.hour = time.hour
        components.minute = time.minute
        components.second = time.second
        components.nanosecond = time.nanosecond
        return calendar.date(from: components) ?? targetDay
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
            return min(calendar.startOfDay(for: start), base)...base
        }
    }
}

struct TravelModeBar: Identifiable, Sendable {
    let date: Date
    let mode: TravelMode
    let kilometers: Double

    var id: String { "\(date.timeIntervalSince1970)-\(mode.rawValue)" }

    static func grouped(days: [RouteReviewDay], weekly: Bool, calendar: Calendar) -> [Self] {
        var totals: [Date: [TravelMode: Double]] = [:]
        for day in days {
            let date = calendar.dateInterval(of: weekly ? .weekOfYear : .day, for: day.date)?.start ?? day.date
            for move in day.moves where move.distanceMeters > 0 {
                totals[date, default: [:]][move.mode, default: 0] += move.distanceMeters
            }
        }
        let modes: [TravelMode] = [.walking, .cycling, .automotive, .unknown]
        return totals.keys.sorted().flatMap { date in
            modes.compactMap { mode in
                guard let meters = totals[date]?[mode] else { return nil }
                return Self(date: date, mode: mode, kilometers: meters / 1_000)
            }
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
        let moves = day.moves
        movingDistanceMeters = moves.reduce(0) { $0 + $1.distanceMeters }
        activeTravelMeters = moves
            .filter { $0.mode == .walking || $0.mode == .cycling }
            .reduce(0) { $0 + $1.distanceMeters }
        movingDuration = moves.reduce(0) { $0 + $1.duration }
    }
}

/// Compare completed calendar days only. A stay alone cannot establish zero travel.
struct TravelComparison: Sendable {
    struct Window: Sendable {
        let days: Int
        let movingDays: Int
        let activeMeters: Double
        let meters: Double
        let seconds: TimeInterval

        init(_ metrics: [InsightDayMetric], from start: Date, until end: Date, calendar: Calendar) {
            let entries = metrics.filter { start <= $0.date && $0.date < end && $0.movingDistanceMeters > 0 }
            days = RouteInsights.dayCount(from: start, to: end, calendar: calendar)
            movingDays = Set(entries.map(\.date)).count
            activeMeters = entries.reduce(0) { $0 + $1.activeTravelMeters }
            meters = entries.reduce(0) { $0 + $1.movingDistanceMeters }
            seconds = entries.reduce(0) { $0 + $1.movingDuration }
        }
    }

    let current: Window
    let previous: Window
    let fullPeriod: Bool
    let spanDays: Int

    var comparable: Bool {
        guard current.movingDays >= 2, previous.movingDays >= 2,
              current.movingDays * 2 >= current.days, previous.movingDays * 2 >= previous.days else { return false }
        let lhs = current.movingDays * previous.days
        let rhs = previous.movingDays * current.days
        return min(lhs, rhs) * 5 >= max(lhs, rhs) * 4
    }

    init(metrics: [InsightDayMetric], range: ClosedRange<Date>, kind: InsightsPeriodKind, calendar: Calendar, now: Date) {
        let start = calendar.startOfDay(for: range.lowerBound)
        let end = calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? range.upperBound
        spanDays = max(1, RouteInsights.dayCount(from: start, to: end, calendar: calendar))
        let today = calendar.startOfDay(for: now)
        fullPeriod = end <= today
        // Get the full previous period first. Align whole dates, not the local clock time
        // used by training and journey comparisons.
        let prior = RouteInsights.previousComparisonWindow(
            for: range, periodKind: kind, end: end, fullEnd: end, calendar: calendar
        )?.start ?? start
        let matched = min(RouteInsights.dayCount(from: start, to: today, calendar: calendar),
                          RouteInsights.dayCount(from: prior, to: start, calendar: calendar))
        func boundary(after date: Date) -> Date {
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: matched, to: date) ?? date)
        }
        previous = Window(metrics, from: prior, until: fullPeriod ? start : boundary(after: prior), calendar: calendar)
        current = Window(metrics, from: start, until: fullPeriod ? end : boundary(after: start), calendar: calendar)
    }
}

struct WorkoutInsightSample: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let symbol: String
    let timing: WorkoutTiming
    let distanceMeters: Double?
    var linkedVisits: [Date: RouteVisit.ID] = [:]

    func latestDay(before now: Date, calendar: Calendar) -> Date? {
        guard timing.start < now else { return nil }
        let startDay = calendar.startOfDay(for: timing.start)
        return timing.days(in: calendar).last { date in
            guard date > startDay, date < now,
                  let day = calendar.dateInterval(of: .day, for: date) else { return false }
            let window = DateInterval(start: day.start, end: min(day.end, now))
            return (timing.duration(on: window) ?? timing.duration) > 0
        } ?? startDay
    }

    mutating func matchVenues(
        motion: WorkoutMotion, choice: WorkoutChoice?, entries: [Date: [RouteReviewEntry]],
        calendar: Calendar, placeName: (StayEvent) -> String?
    ) {
        for date in timing.days(in: calendar) {
            guard let rows = entries[date], let day = calendar.dateInterval(of: .day, for: date),
                  let interval = timing.interval(on: day), let seconds = timing.duration(on: day), seconds > 0 else { continue }
            let placement = WorkoutPlacement.resolve(
                timing: timing, day: day, motion: motion, entries: rows,
                choice: choice?.link(during: interval), placeName: placeName
            )
            if let stay = placement?.entry.stay, stay.isCandidate != true {
                linkedVisits[date] = stay.visitID
            }
        }
    }
}

struct WorkoutRouteInsights: Sendable {
    struct Venue: Identifiable, Sendable {
        let place: RoutePlace
        let count: Int
        let duration: TimeInterval
        var id: RoutePlace.ID { place.id }
    }

    struct DailyAverage: Sendable {
        let count: Int
        let meters: Double?
        let away: TimeInterval?
    }

    // Both metrics are measured in base units (metres or seconds). Sub-unit
    // differences can straddle a rounding boundary in the displayed averages.
    static func displayDifference(_ active: Double, _ rest: Double, format: (Double) -> String) -> Double? {
        let difference = active - rest
        guard abs(difference) >= 1, format(active) != format(rest) else { return nil }
        return difference
    }

    let venues: [Venue]
    let comparison: (withWorkout: DailyAverage, withoutWorkout: DailyAverage)?

    init(samples: [WorkoutInsightSample], analytics: RouteAnalytics, metrics: [InsightDayMetric],
         calendar: Calendar, now: Date, places: RoutePlaceSnapshot?) {
        let today = calendar.startOfDay(for: now)
        let dates = Set(analytics.days.map(\.date))
        var seen = Set<UUID>()
        // A duplicate may end just before the selected period, while its twin crosses midnight.
        let completed = samples.filter {
            $0.timing.duration > 0 && $0.timing.end <= now && seen.insert($0.id).inserted
        }.sorted { $0.timing.start < $1.timing.start }

        // Different devices may report the same session. Keep the day, skip both venue claims.
        var overlapping = Set<UUID>()
        var latest: [String: WorkoutInsightSample] = [:]
        for sample in completed {
            if let other = latest[sample.title], sample.timing.start < other.timing.end {
                overlapping.insert(other.id)
                overlapping.insert(sample.id)
                if other.timing.end >= sample.timing.end { continue }
            }
            latest[sample.title] = sample
        }

        var trained = Set<Date>()
        var uncertain = Set<Date>()
        var byVisit: [RouteVisit.ID: [UUID: TimeInterval]] = [:]
        let start = dates.min() ?? now
        let end = dates.max().flatMap { calendar.dateInterval(of: .day, for: $0)?.end } ?? now
        for sample in completed where sample.timing.end > start && sample.timing.start < end {
            for date in sample.timing.days(in: calendar) where dates.contains(date) {
                guard let day = calendar.dateInterval(of: .day, for: date),
                      let seconds = sample.timing.duration(on: day) else {
                    uncertain.insert(date)
                    continue
                }
                guard seconds > 0 else { continue }
                trained.insert(date)
                if !overlapping.contains(sample.id), let visit = sample.linkedVisits[date] {
                    byVisit[visit, default: [:]][sample.id, default: 0] += seconds
                }
            }
        }

        func eligible(_ visit: RouteVisit) -> Bool {
            guard let places else { return true }
            let category = places.category(for: visit.coordinate)
            return category != .work && category != .home && !places.isJournalHome(near: visit.coordinate, visitName: visit.visitName)
        }
        let ranked: [Venue] = analytics.places.compactMap { rank in
            let place = rank.place
            var sessions: [UUID: TimeInterval] = [:]
            for visit in place.visits {
                guard let durations = byVisit[visit.id], eligible(visit) else { continue }
                sessions.merge(durations, uniquingKeysWith: +)
            }
            guard !sessions.isEmpty, eligible(place.visits[0]) else { return nil }
            return Venue(place: place, count: sessions.count, duration: sessions.values.reduce(0, +))
        }
        venues = Array(ranked.sorted {
            $0.count == $1.count ? $0.duration > $1.duration : $0.count > $1.count
        }.prefix(3))

        let distances = Dictionary(metrics.map { ($0.date, $0.movingDistanceMeters) }, uniquingKeysWith: +)
        var groups: [Bool: [(meters: Double, away: TimeInterval)]] = [:]
        for day in analytics.days where day.date < today && !uncertain.contains(day.date) {
            guard let meters = distances[day.date] else { continue }
            let known = day.time.filter { $0.use != .untracked && $0.use != .observed }
            guard known.reduce(0, { $0 + $1.seconds }) >= 2 * 3600 else { continue }
            let away = known.filter { $0.use != .home }.reduce(0) { $0 + $1.seconds }
            groups[trained.contains(day.date), default: []].append((meters, away))
        }
        func average(_ trained: Bool) -> DailyAverage? {
            guard let days = groups[trained], days.count >= 2 else { return nil }
            let count = Double(days.count)
            let meters = days.allSatisfy { $0.meters > 0 } ? days.reduce(0) { $0 + $1.meters } / count : nil
            let away = places?.hasCategory(.home) == true ? days.reduce(0) { $0 + $1.away } / count : nil
            return DailyAverage(count: days.count, meters: meters, away: away)
        }
        if let active = average(true), let rest = average(false),
           active.away != nil || (active.meters != nil && rest.meters != nil) {
            comparison = (active, rest)
        } else {
            comparison = nil
        }
    }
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
    let departureGapMinutes: Int?

    static func departureGap(
        weekdays: [RouteBehavior.RoutinePoint], weekends: [RouteBehavior.RoutinePoint], calendar: Calendar
    ) -> Int? {
        func mean(_ points: [RouteBehavior.RoutinePoint]) -> Double? {
            let departures = points.filter { $0.kind == .departure }
            let dates = Set(departures.map(\.day))
            let weeks = Set(dates.compactMap { calendar.dateInterval(of: .weekOfYear, for: $0)?.start })
            guard dates.count >= 3, weeks.count >= 2,
                  let center = PeriodInsights.circularMeanHour(departures.map(\.clockHour)) else { return nil }
            let close = departures.filter {
                let delta = PeriodInsights.circularDeltaHours(from: center, to: $0.clockHour)
                // Circular means can differ by a few ulps at the inclusive two-hour boundary.
                return abs(delta) <= 2 + 1e-9
            }
            return close.count * 4 >= departures.count * 3 ? center : nil
        }
        guard let weekday = mean(weekdays), let weekend = mean(weekends) else { return nil }
        let hours = PeriodInsights.circularDeltaHours(from: weekday, to: weekend)
        guard abs(hours) >= 0.5 - 1e-9, abs(hours) <= 6 + 1e-9 else { return nil }
        return Int((hours * 60).rounded())
    }
}

struct ActivityFootprint: Sendable {
    enum FindingKind: Sendable {
        case excursion
        case radiusExpansion
    }

    let usesHomeAnchor: Bool
    let anchorPlace: RoutePlace?
    let p90RadiusMeters: Double
    let previousP90RadiusMeters: Double?
    let farthestPlace: RoutePlace
    let farthestMeters: Double
    let farthestDay: Date
    let nonAnchorVisitCount: Int
    let nonAnchorPlaceCount: Int
}

struct RoutineRegularity: Equatable, Sendable {
    let departureIQRMinutes: Int?
    let departureSampleCount: Int
    let arrivalIQRMinutes: Int?
    let arrivalSampleCount: Int
    let previousDepartureIQRMinutes: Int?
    let previousArrivalIQRMinutes: Int?
}

struct FeaturedDay: Equatable, Sendable {
    let date: Date
    let distinctNonHomePlaces: Int
    let departuresFromHome: Int
    let newPlaceCount: Int
    let movingDistanceMeters: Double
    let workoutCount: Int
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
        case visitFrequency(
            place: RoutePlace,
            currentDays: Int,
            usualDays: Double,
            periodKind: InsightsPeriodKind = .week,
            referencePeriods: Int = 4,
            isFullPeriod: Bool = false
        )
        case dormantPlace(place: RoutePlace, weeksSinceLast: Int, totalDays: Int, lastVisitedAt: Date)
        case routineShift(day: Date, kind: RouteBehavior.RoutineKind, time: Date, baselineHour: Double, deltaMinutes: Int)
        case lateReturnStreak(startDay: Date, endDay: Date, days: Int, baselineHour: Double)
        case routineRegularity(kind: RouteBehavior.RoutineKind, iqrMinutes: Int, previousIQRMinutes: Int?, sampleCount: Int)
        case commuteChange(RouteInsights.CommuteChange)
        case frequentRouteChange(pattern: RouteBehavior.RoutePattern, average: TimeInterval, previousAverage: TimeInterval,
                                 sampleCount: Int, fastest: TimeInterval)
        case homeShareShift(currentShare: Double, previousShare: Double)
        case activityFootprint(ActivityFootprint, kind: ActivityFootprint.FindingKind)
        case workoutChange(currentCount: Int, previousCount: Int, currentDuration: TimeInterval,
                           hasUnallocatedBoundary: Bool, latestDay: Date?)
        case workoutStreak(weeks: Int, totalWorkouts: Int)
        case workoutDrought(priorFourWeekCount: Int)
        case distanceRecord(day: Date, meters: Double, movingDuration: TimeInterval, lookbackDays: Int)
        case eventfulDay(FeaturedDay)
        case activeTravelChange(currentMeters: Double, previousMeters: Double, share: Double)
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
        case let .visitFrequency(place, _, _, _, _, _), let .dormantPlace(place, _, _, _):
            return place.visitName == nil ? [StoredCoordinate(place.coordinate)] : []
        case let .activityFootprint(footprint, _):
            var result: [StoredCoordinate] = []
            if footprint.farthestPlace.visitName == nil {
                result.append(StoredCoordinate(footprint.farthestPlace.coordinate))
            }
            if !footprint.usesHomeAnchor, let anchor = footprint.anchorPlace, anchor.visitName == nil {
                result.append(StoredCoordinate(anchor.coordinate))
            }
            return result
        case let .commuteChange(change):
            return endpointCoordinates(for: change.pattern)
        case let .frequentRouteChange(pattern, _, _, _, _):
            return endpointCoordinates(for: pattern)
        case .routineShift, .lateReturnStreak, .routineRegularity, .homeShareShift,
             .workoutChange, .workoutStreak, .workoutDrought, .distanceRecord, .eventfulDay,
             .activeTravelChange, .activeTravelShare:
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

/// An excursion can explain a notable day. Keep the higher-ranked slot and both destinations.
struct InsightStory: Identifiable, Sendable {
    let main: InsightFinding
    let excursion: InsightFinding?

    var id: String { main.id }
    var includesFootprint: Bool {
        if case .activityFootprint = main.payload { return true }
        return excursion != nil
    }

    static func grouped(_ ranked: [InsightFinding], calendar: Calendar) -> [Self] {
        let separate = ranked.map { Self(main: $0, excursion: nil) }
        guard let trip = ranked.firstIndex(where: {
            if case .activityFootprint(_, .excursion) = $0.payload { return true }
            return false
        }), case let .activityFootprint(footprint, _) = ranked[trip].payload,
        let day = ranked.firstIndex(where: {
            switch $0.payload {
            case let .eventfulDay(value): calendar.isDate(value.date, inSameDayAs: footprint.farthestDay)
            case let .distanceRecord(date, _, _, _): calendar.isDate(date, inSameDayAs: footprint.farthestDay)
            default: false
            }
        }) else { return separate }
        var result = separate
        result[min(day, trip)] = Self(main: ranked[day], excursion: ranked[trip])
        result.remove(at: max(day, trip))
        return result
    }
}

struct PeriodInsights: Sendable {
    let findings: [InsightFinding]
    let workouts: WorkoutPeriodSummary?
    let workoutRoutes: WorkoutRouteInsights?
    let weekdayWeekend: WeekdayWeekendComparison?
    let footprint: ActivityFootprint?
    let routineRegularity: RoutineRegularity?
    let featuredDay: FeaturedDay?
    let activeTravelMeters: Double
    let totalMovingMeters: Double
    let travelComparison: TravelComparison
    let recentRecordedDay: Date?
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

        travelComparison = TravelComparison(metrics: dayMetrics, range: range, kind: periodKind, calendar: calendar, now: now)
        let periodMetrics = dayMetrics.filter { $0.date >= start && $0.date < end }
        activeTravelMeters = periodMetrics.reduce(0) { $0 + $1.activeTravelMeters }
        totalMovingMeters = periodMetrics.reduce(0) { $0 + $1.movingDistanceMeters }

        let workoutSummary = healthConnected
            ? WorkoutPeriodSummary(samples: workouts, range: range, calendar: calendar, now: now, periodKind: periodKind)
            : nil
        self.workouts = workoutSummary
        if analytics.trackedDuration == 0 && totalMovingMeters == 0 && workoutSummary?.hasAnyActivity != true {
            let tracked = RouteAnalytics.latestTrackedDay(in: summary, calendar: calendar, now: now)
            let moving = dayMetrics.lazy.filter { $0.date < now && $0.movingDistanceMeters > 0 }.map(\.date).max()
            let training = healthConnected ? workouts.compactMap { $0.latestDay(before: now, calendar: calendar) }.max() : nil
            recentRecordedDay = [tracked, moving, training].compactMap { $0 }.max()
        } else {
            recentRecordedDay = nil
        }
        workoutRoutes = workoutSummary?.hasAnyActivity == true && analytics.trackedDuration > 0
            ? WorkoutRouteInsights(samples: workouts, analytics: analytics, metrics: periodMetrics,
                                   calendar: calendar, now: now, places: places)
            : nil

        weekdayWeekend = Self.buildWeekdayWeekend(
            summary: summary, behavior: behavior, dayMetrics: dayMetrics,
            range: range, calendar: calendar, now: now
        )
        workPlaceCandidates = hasWork ? [] : Self.buildWorkPlaceCandidates(
            summary: summary, calendar: calendar, now: now, category: category
        )

        guard end > start else {
            footprint = nil
            routineRegularity = nil
            featuredDay = nil
            findings = []
            return
        }

        let computedFootprint = Self.buildActivityFootprint(
            summary: summary, analytics: analytics, range: range, periodKind: periodKind,
            start: start, end: end, fullEnd: fullEnd, calendar: calendar,
            places: places, category: category, hasHome: hasHome
        )
        footprint = computedFootprint

        let computedRegularity = hasHome ? Self.buildRoutineRegularity(
            summary: summary, currentRoutine: behavior?.routine ?? [],
            range: range, periodKind: periodKind, start: start, end: end, fullEnd: fullEnd,
            today: today, calendar: calendar, category: category
        ) : nil
        routineRegularity = computedRegularity

        let computedFeaturedDay = Self.findFeaturedDay(
            summary: summary, dayMetrics: dayMetrics, workouts: healthConnected ? workouts : [],
            start: start, end: end, calendar: calendar, category: category
        )
        featuredDay = computedFeaturedDay

        var items: [InsightFinding] = []

        // 1. Place visit frequency spikes or drops (4-week WeeklyVisits for current week, or 1-2 prior windows for month/quarter/past week).
        if let weekly {
            let candidates = weekly.places.compactMap { item -> (WeeklyVisits.Place, Double)? in
                guard let usual = item.usualDays, category(item.place.coordinate) != .home,
                      let first = item.place.visits.first, first.startedAt < start else { return nil }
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
                    payload: .visitFrequency(
                        place: spike.0.place, currentDays: spike.0.current.visits.count,
                        usualDays: spike.0.usualDays ?? 0, periodKind: .week, referencePeriods: 4, isFullPeriod: false
                    ),
                    destination: .place(spike.0.place)
                ))
            }
            if let drop = candidates.filter({ $0.1 < 0 }).min(by: { $0.1 < $1.1 }) {
                items.append(InsightFinding(
                    id: "visit-drop-\(drop.0.id.hashValue)",
                    priority: 83 + min(abs(drop.1) * 4, 10),
                    symbol: "arrow.down.right.circle.fill",
                    tone: .neutral,
                    payload: .visitFrequency(
                        place: drop.0.place, currentDays: drop.0.current.visits.count,
                        usualDays: drop.0.usualDays ?? 0, periodKind: .week, referencePeriods: 4, isFullPeriod: false
                    ),
                    destination: .place(drop.0.place)
                ))
            }
        } else {
            items.append(contentsOf: Self.findCrossPeriodPlaceFrequency(
                summary: summary, range: range, periodKind: periodKind,
                start: start, end: end, fullEnd: fullEnd, calendar: calendar, category: category
            ))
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

        // 3. Multi-day late-return streak or single-day routine shift (vs 8-week baseline).
        if hasHome, let behavior, !behavior.routine.isEmpty,
           let baselineStart = calendar.date(byAdding: .day, value: -55, to: min(range.upperBound, today)) {
            let baseline = RouteBehavior.homeRoutine(
                in: summary.journeys, range: baselineStart...min(range.upperBound, today),
                calendar: calendar, category: category
            ).filter { $0.time <= now }
            let streak = Self.findLateReturnStreak(
                baseline: baseline, currentRoutine: behavior.routine, end: end, calendar: calendar
            )
            if let streak {
                items.append(InsightFinding(
                    id: "late-streak-\(Int(streak.endDay.timeIntervalSince1970))-\(streak.days)",
                    priority: 82.5,
                    symbol: "moon.zzz.fill",
                    tone: .attention,
                    payload: .lateReturnStreak(
                        startDay: streak.startDay, endDay: streak.endDay,
                        days: streak.days, baselineHour: streak.baselineHour
                    ),
                    destination: .day(streak.endDay)
                ))
            }

            if let shift = Self.findRoutineShift(
                baseline: baseline, currentRoutine: behavior.routine,
                end: end, excludeArrival: streak != nil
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
        }

        // 4. Workout change, multi-week streak, or drought (only when HealthKit is connected).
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
            if let streak = Self.findWorkoutWeeklyStreak(
                samples: workouts, start: start, end: end, calendar: calendar
            ) {
                items.append(InsightFinding(
                    id: "workout-streak-\(streak.weeks)",
                    priority: 80,
                    symbol: "medal.fill",
                    tone: .positive,
                    payload: .workoutStreak(weeks: streak.weeks, totalWorkouts: streak.totalWorkouts),
                    destination: .day(streak.latestDay)
                ))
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
        var distanceRecordDay: Date?
        if let record = Self.findDistanceRecord(
            periodMetrics: periodMetrics, allMetrics: dayMetrics, range: range, calendar: calendar, now: now
        ) {
            distanceRecordDay = record.date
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

        // 6. Activity radius expansion or far excursion beyond usual circle.
        if let computedFootprint, let footprintFinding = Self.evaluateFootprintFinding(computedFootprint) {
            items.append(footprintFinding)
        }

        // 7. Home-share shift compared to prior 30 days (classifiable time only, matching donut chart).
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

        // 8. Active travel inflection compared to previous period.
        var hasActiveTravelInflection = false
        if let activeChange = Self.findActiveTravelChange(travelComparison) {
            hasActiveTravelInflection = true
            items.append(InsightFinding(
                id: "active-travel-change-\(Int(activeChange.currentMeters.rounded()))",
                priority: 75,
                symbol: "figure.walk.arrival",
                tone: .positive,
                payload: .activeTravelChange(
                    currentMeters: activeChange.currentMeters,
                    previousMeters: activeChange.previousMeters,
                    share: activeChange.share
                ),
                destination: nil
            ))
        }

        // 9. Routine regularity shift or high consistency.
        if let computedRegularity, let regularityFinding = Self.evaluateRegularityFinding(computedRegularity) {
            items.append(regularityFinding)
        }

        // 10. Most eventful day in the period (when distinct from distance record day).
        if let computedFeaturedDay,
           distanceRecordDay.map({ !calendar.isDate($0, inSameDayAs: computedFeaturedDay.date) }) ?? true {
            items.append(InsightFinding(
                id: "eventful-day-\(Int(computedFeaturedDay.date.timeIntervalSince1970))",
                priority: 73,
                symbol: "star.circle.fill",
                tone: .positive,
                payload: .eventfulDay(computedFeaturedDay),
                destination: .day(computedFeaturedDay.date)
            ))
        }

        // 11. Dormant frequent place (21-180 days since last visit, guarded by recent recording coverage).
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

        // 12. Active travel (walking + cycling) share highlight when no inflection finding already fired.
        if !hasActiveTravelInflection, totalMovingMeters >= 5_000, activeTravelMeters >= 2_000 {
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

        findings = items.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.id < rhs.id
        }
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

        let gap = WeekdayWeekendComparison.departureGap(
            weekdays: weekdayDays.filter { $0 < today }.flatMap { routineByDay[$0] ?? [] },
            weekends: weekendDays.filter { $0 < today }.flatMap { routineByDay[$0] ?? [] },
            calendar: calendar
        )
        return WeekdayWeekendComparison(weekday: bucket(for: weekdayDays), weekend: bucket(for: weekendDays),
                                        departureGapMinutes: gap)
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

    static func circularIQRMinutes(_ hours: [Double]) -> Int? {
        guard hours.count >= 4 else { return nil }
        let normalized = hours.map { (($0.truncatingRemainder(dividingBy: 24)) + 24).truncatingRemainder(dividingBy: 24) }.sorted()
        let count = normalized.count
        var largestGap = -1.0
        var startIndex = 0
        for index in 0..<count {
            let next = normalized[(index + 1) % count] + (index + 1 == count ? 24.0 : 0.0)
            let gap = next - normalized[index]
            if gap > largestGap {
                largestGap = gap
                startIndex = (index + 1) % count
            }
        }
        var unwrapped: [Double] = []
        unwrapped.reserveCapacity(count)
        let origin = normalized[startIndex]
        for offset in 0..<count {
            var value = normalized[(startIndex + offset) % count]
            if value < origin { value += 24.0 }
            unwrapped.append(value)
        }
        func quantile(_ fraction: Double) -> Double {
            let position = fraction * Double(count - 1)
            let lower = Int(floor(position))
            let upper = min(count - 1, lower + 1)
            let weight = position - Double(lower)
            return unwrapped[lower] * (1.0 - weight) + unwrapped[upper] * weight
        }
        let iqrHours = max(0, quantile(0.75) - quantile(0.25))
        return Int((iqrHours * 60).rounded())
    }

    private static func buildActivityFootprint(
        summary: RouteSummary,
        analytics: RouteAnalytics,
        range: ClosedRange<Date>,
        periodKind: InsightsPeriodKind,
        start: Date,
        end: Date,
        fullEnd: Date,
        calendar: Calendar,
        places: RoutePlaceSnapshot?,
        category: (CLLocationCoordinate2D) -> PlaceCategory?,
        hasHome: Bool
    ) -> ActivityFootprint? {
        func anchor(in ranks: [RouteAnalytics.PlaceRank]) -> (place: RoutePlace?, coordinate: CLLocationCoordinate2D)? {
            if hasHome {
                if let home = places?.uniqueHomeCoordinate { return (nil, home) }
                // Separate visit groups can match the same saved home even when their centroids are far apart.
                var totals: [StoredCoordinate: (seconds: TimeInterval, visits: Int)] = [:]
                var best: StoredCoordinate?
                for rank in ranks where category(rank.place.coordinate) == .home {
                    let coordinate = rank.place.coordinate
                    let key = StoredCoordinate(places?.savedPlace(near: coordinate)?.center ?? coordinate)
                    var total = totals[key] ?? (seconds: 0, visits: 0)
                    total.seconds += rank.seconds
                    total.visits += rank.visits
                    totals[key] = total
                    if let best, let leader = totals[best],
                       (leader.seconds, leader.visits) >= (total.seconds, total.visits) { continue }
                    best = key
                }
                return best.map { (nil, $0.coordinate) }
            }
            guard let primary = primaryStayRank(in: ranks) else { return nil }
            return (primary.place, primary.place.coordinate)
        }

        guard let center = anchor(in: analytics.places) else { return nil }
        guard let currentMetrics = radiusMetrics(
            in: analytics.places, anchorCoordinate: center.coordinate,
            usesHomeAnchor: hasHome, category: category
        ) else {
            return nil
        }

        var previousP90: Double?
        if currentMetrics.totalVisits >= 3, let prior = RouteInsights.previousComparisonWindow(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, calendar: calendar
        ) {
            let priorLastDay = max(prior.start, calendar.startOfDay(for: prior.end.addingTimeInterval(-1)))
            let priorAnalytics = RouteAnalytics(
                summary: summary, range: prior.start...priorLastDay,
                calendar: calendar, now: prior.end, category: category
            )
            if let previous = anchor(in: priorAnalytics.places),
               previous.coordinate.location.distance(from: center.coordinate.location) <= SegmentBuilder.stayRadius,
               let metrics = radiusMetrics(
                   in: priorAnalytics.places, anchorCoordinate: previous.coordinate,
                   usesHomeAnchor: hasHome, category: category
               ), metrics.totalVisits >= 3 {
                previousP90 = metrics.p90Meters
            }
        }

        let window = DateInterval(start: start, end: end)
        let matchingVisit = currentMetrics.farthestPlace.visits
            .filter { visit in
                let visitEnd = max(visit.endedAt, visit.startedAt.addingTimeInterval(1))
                return visit.startedAt < window.end && visitEnd > window.start
            }
            .max { lhs, rhs in
                let lhsSpan = DateInterval(start: lhs.startedAt, end: max(lhs.endedAt, lhs.startedAt.addingTimeInterval(1)))
                let rhsSpan = DateInterval(start: rhs.startedAt, end: max(rhs.endedAt, rhs.startedAt.addingTimeInterval(1)))
                let lhsOverlap = lhsSpan.intersection(with: window)?.duration ?? 0
                let rhsOverlap = rhsSpan.intersection(with: window)?.duration ?? 0
                if lhsOverlap != rhsOverlap { return lhsOverlap < rhsOverlap }
                return lhs.startedAt < rhs.startedAt
            }
        let rawTime = matchingVisit.map { max(start, min($0.startedAt, end.addingTimeInterval(-1))) } ?? start
        let farthestDay = calendar.startOfDay(for: rawTime)

        return ActivityFootprint(
            usesHomeAnchor: hasHome,
            anchorPlace: center.place,
            p90RadiusMeters: currentMetrics.p90Meters,
            previousP90RadiusMeters: previousP90,
            farthestPlace: currentMetrics.farthestPlace,
            farthestMeters: currentMetrics.farthestMeters,
            farthestDay: farthestDay,
            nonAnchorVisitCount: currentMetrics.totalVisits,
            nonAnchorPlaceCount: currentMetrics.placeCount
        )
    }

    private static func primaryStayRank(in places: [RouteAnalytics.PlaceRank]) -> RouteAnalytics.PlaceRank? {
        places
            .filter { $0.seconds >= 30 * 60 || $0.visits >= 2 }
            .max { lhs, rhs in
                if lhs.seconds != rhs.seconds { return lhs.seconds < rhs.seconds }
                if lhs.visits != rhs.visits { return lhs.visits < rhs.visits }
                return lhs.place.mostRecentVisit.startedAt < rhs.place.mostRecentVisit.startedAt
            }
    }

    private static func radiusMetrics(
        in places: [RouteAnalytics.PlaceRank],
        anchorCoordinate: CLLocationCoordinate2D,
        usesHomeAnchor: Bool,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> (p90Meters: Double, farthestPlace: RoutePlace, farthestMeters: Double, totalVisits: Int, placeCount: Int)? {
        let anchorLocation = anchorCoordinate.location
        let nonAnchor = places.compactMap { rank -> (rank: RouteAnalytics.PlaceRank, distance: Double)? in
            if usesHomeAnchor && category(rank.place.coordinate) == .home { return nil }
            let distance = anchorLocation.distance(from: rank.place.coordinate.location)
            guard rank.visits > 0, distance > RouteReview.placeRadius else { return nil }
            return (rank, distance)
        }
        guard !nonAnchor.isEmpty else { return nil }

        let sorted = nonAnchor.sorted { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            return lhs.rank.seconds > rhs.rank.seconds
        }
        let totalVisits = sorted.reduce(0) { $0 + $1.rank.visits }
        var cumulative = 0
        var p90 = sorted.last!.distance
        for item in sorted {
            cumulative += item.rank.visits
            if Double(cumulative) / Double(totalVisits) >= 0.9 {
                p90 = item.distance
                break
            }
        }
        let farthest = sorted.max { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            return lhs.rank.seconds < rhs.rank.seconds
        }!
        return (p90, farthest.rank.place, farthest.distance, totalVisits, sorted.count)
    }

    private static func evaluateFootprintFinding(_ footprint: ActivityFootprint) -> InsightFinding? {
        if let previous = footprint.previousP90RadiusMeters,
           footprint.nonAnchorVisitCount >= 3,
           previous >= 1_000,
           footprint.p90RadiusMeters >= 5_000,
           footprint.p90RadiusMeters >= previous * 1.6,
           footprint.p90RadiusMeters - previous >= 2_500 {
            return InsightFinding(
                id: "footprint-expand-\(Int(footprint.p90RadiusMeters.rounded()))",
                priority: 77.5,
                symbol: "arrow.up.left.and.arrow.down.right.circle.fill",
                tone: .positive,
                payload: .activityFootprint(footprint, kind: .radiusExpansion),
                destination: .place(footprint.farthestPlace)
            )
        }
        if footprint.nonAnchorVisitCount >= 3,
           footprint.farthestMeters >= 10_000,
           footprint.farthestMeters >= max(footprint.p90RadiusMeters * 2.5, footprint.p90RadiusMeters + 6_000) {
            return InsightFinding(
                id: "footprint-excursion-\(footprint.farthestPlace.id.hashValue)",
                priority: 76.5,
                symbol: "location.north.line.fill",
                tone: .positive,
                payload: .activityFootprint(footprint, kind: .excursion),
                destination: .place(footprint.farthestPlace)
            )
        }
        return nil
    }

    private static func findCrossPeriodPlaceFrequency(
        summary: RouteSummary,
        range: ClosedRange<Date>,
        periodKind: InsightsPeriodKind,
        start: Date,
        end: Date,
        fullEnd: Date,
        calendar: Calendar,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> [InsightFinding] {
        let isFullPeriod = end >= fullEnd
        let elapsedDays = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        switch periodKind {
        case .week:
            guard isFullPeriod || elapsedDays >= 3 else { return [] }
        case .month:
            guard isFullPeriod || elapsedDays >= 5 else { return [] }
        case .threeMonths:
            guard elapsedDays >= 14 else { return [] }
        case .custom:
            return []
        }

        let currentWindow = DateInterval(start: start, end: end)
        let priorWindows = RouteInsights.priorComparisonWindows(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, maxCount: 2, calendar: calendar
        )
        guard let firstPrior = priorWindows.first else { return [] }

        let daysByDate = Dictionary(uniqueKeysWithValues: summary.days.map { ($0.date, $0) })
        func windowCoverage(_ window: DateInterval) -> (observedDays: Int, totalDays: Int) {
            var total = 0
            var observed = 0
            var day = calendar.startOfDay(for: window.start)
            while day < window.end, let dayInterval = calendar.dateInterval(of: .day, for: day) {
                if let clipped = dayInterval.intersection(with: window), clipped.duration > 0 {
                    total += 1
                    let summaryDay = daysByDate[day]
                    let sensor = RouteAnalytics.observedIntervals(summaryDay, during: clipped)
                        .reduce(0) { $0 + $1.duration }
                    let confirmed = (summaryDay?.stays ?? [])
                        .compactMap(\.confirmedInterval)
                        .reduce(0) { $0 + ($1.intersection(with: clipped)?.duration ?? 0) }
                    let moving = (summaryDay?.movement ?? [])
                        .reduce(0) { $0 + ($1.intersection(with: clipped)?.duration ?? 0) }
                    if max(sensor, confirmed) >= 30 * 60 || moving > 0 {
                        observed += 1
                    }
                }
                day = dayInterval.end
            }
            return (observed, total)
        }

        let minObservedFloor = periodKind == .week ? 2 : 3
        let currentCoverage = windowCoverage(currentWindow)
        guard currentCoverage.totalDays > 0,
              currentCoverage.observedDays >= max(minObservedFloor, Int(ceil(Double(currentCoverage.totalDays) * 0.5))) else {
            return []
        }

        func comparablePrior(_ window: DateInterval) -> (window: DateInterval, scaleToCurrent: Double)? {
            let cov = windowCoverage(window)
            guard cov.totalDays > 0,
                  cov.observedDays >= max(minObservedFloor, Int(ceil(Double(cov.totalDays) * 0.5))) else {
                return nil
            }
            // Compare the two fractions exactly, including the 4/5 boundary.
            let current = currentCoverage.observedDays * cov.totalDays
            let previous = cov.observedDays * currentCoverage.totalDays
            guard min(previous, current) * 5 >= max(previous, current) * 4 else { return nil }
            return (window, Double(currentCoverage.totalDays) / Double(cov.totalDays))
        }

        guard let comparableFirst = comparablePrior(firstPrior) else { return [] }
        var comparablePriors = [comparableFirst]
        if priorWindows.count > 1, let comparableSecond = comparablePrior(priorWindows[1]) {
            comparablePriors.append(comparableSecond)
        }

        func distinctVisitDays(for place: RoutePlace, in window: DateInterval) -> Int {
            var seen: Set<Date> = []
            for visit in place.visits where visit.startedAt >= window.start && visit.startedAt < window.end {
                seen.insert(calendar.startOfDay(for: visit.startedAt))
            }
            return seen.count
        }

        struct FrequencyCandidate {
            let place: RoutePlace
            let currentDays: Int
            let usualDays: Double
            let diff: Double
        }

        let candidates = summary.places.compactMap { place -> FrequencyCandidate? in
            guard category(place.coordinate) != .home,
                  let firstVisit = place.visits.first,
                  firstVisit.startedAt < start else {
                return nil
            }
            let currentDays = distinctVisitDays(for: place, in: currentWindow)
            let normalizedPriorCounts = comparablePriors.map { item in
                Double(distinctVisitDays(for: place, in: item.window)) * item.scaleToCurrent
            }
            let usual = normalizedPriorCounts.reduce(0, +) / Double(normalizedPriorCounts.count)
            let diff = Double(currentDays) - usual

            switch periodKind {
            case .week:
                if diff >= 1.5 && currentDays >= 2 && usual >= 1.0 {
                    return FrequencyCandidate(place: place, currentDays: currentDays, usualDays: usual, diff: diff)
                }
                if diff <= -1.5 && usual >= 2.0 {
                    return FrequencyCandidate(place: place, currentDays: currentDays, usualDays: usual, diff: diff)
                }
            case .month:
                if diff >= 3.0 && currentDays >= 4 && usual >= 1.0 && Double(currentDays) >= usual * 1.4 {
                    return FrequencyCandidate(place: place, currentDays: currentDays, usualDays: usual, diff: diff)
                }
                if diff <= -3.0 && usual >= 4.0 && Double(currentDays) <= usual * 0.6 {
                    return FrequencyCandidate(place: place, currentDays: currentDays, usualDays: usual, diff: diff)
                }
            case .threeMonths:
                if diff >= 5.0 && currentDays >= 7 && usual >= 2.0 && Double(currentDays) >= usual * 1.4 {
                    return FrequencyCandidate(place: place, currentDays: currentDays, usualDays: usual, diff: diff)
                }
                if diff <= -5.0 && usual >= 6.0 && Double(currentDays) <= usual * 0.6 {
                    return FrequencyCandidate(place: place, currentDays: currentDays, usualDays: usual, diff: diff)
                }
            case .custom:
                break
            }
            return nil
        }

        var result: [InsightFinding] = []
        if let spike = candidates.filter({ $0.diff > 0 }).max(by: { $0.diff < $1.diff }) {
            result.append(InsightFinding(
                id: "visit-spike-\(periodKind.rawValue)-\(spike.place.id.hashValue)",
                priority: 84 + min(spike.diff, 10),
                symbol: "arrow.up.right.circle.fill",
                tone: .positive,
                payload: .visitFrequency(
                    place: spike.place, currentDays: spike.currentDays, usualDays: spike.usualDays,
                    periodKind: periodKind, referencePeriods: comparablePriors.count, isFullPeriod: isFullPeriod
                ),
                destination: .place(spike.place)
            ))
        }
        if let drop = candidates.filter({ $0.diff < 0 }).min(by: { $0.diff < $1.diff }) {
            result.append(InsightFinding(
                id: "visit-drop-\(periodKind.rawValue)-\(drop.place.id.hashValue)",
                priority: 81 + min(abs(drop.diff), 8),
                symbol: "arrow.down.right.circle.fill",
                tone: .neutral,
                payload: .visitFrequency(
                    place: drop.place, currentDays: drop.currentDays, usualDays: drop.usualDays,
                    periodKind: periodKind, referencePeriods: comparablePriors.count, isFullPeriod: isFullPeriod
                ),
                destination: .place(drop.place)
            ))
        }
        return result
    }

    private static func buildRoutineRegularity(
        summary: RouteSummary,
        currentRoutine: [RouteBehavior.RoutinePoint],
        range: ClosedRange<Date>,
        periodKind: InsightsPeriodKind,
        start: Date,
        end: Date,
        fullEnd: Date,
        today: Date,
        calendar: Calendar,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> RoutineRegularity? {
        let excludesIncompleteArrivalDay = end < fullEnd && range.contains(today)
        let validCurrent = currentRoutine.filter { point in
            guard point.time >= start && point.time <= end else { return false }
            if point.kind == .arrival && excludesIncompleteArrivalDay && calendar.isDate(point.day, inSameDayAs: today) {
                return false
            }
            return true
        }
        let departures = validCurrent.filter { $0.kind == .departure }.map(\.clockHour)
        let arrivals = validCurrent.filter { $0.kind == .arrival }.map(\.clockHour)
        let depIQR = circularIQRMinutes(departures)
        let arrIQR = circularIQRMinutes(arrivals)
        guard depIQR != nil || arrIQR != nil else { return nil }

        var prevDepIQR: Int?
        var prevArrIQR: Int?
        if let prior = RouteInsights.previousComparisonWindow(
            for: range, periodKind: periodKind, end: end, fullEnd: fullEnd, calendar: calendar
        ) {
            let priorLastDay = max(prior.start, calendar.startOfDay(for: prior.end.addingTimeInterval(-1)))
            let priorRoutine = RouteBehavior.homeRoutine(
                in: summary.journeys, range: prior.start...priorLastDay, calendar: calendar, category: category
            )
            let incompletePrior = calendar.isDate(prior.end, inSameDayAs: priorLastDay)
            let validPrior = priorRoutine.filter { point in
                guard point.time >= prior.start && point.time <= prior.end else { return false }
                if point.kind == .arrival && incompletePrior && calendar.isDate(point.day, inSameDayAs: priorLastDay) {
                    return false
                }
                return true
            }
            prevDepIQR = circularIQRMinutes(validPrior.filter { $0.kind == .departure }.map(\.clockHour))
            prevArrIQR = circularIQRMinutes(validPrior.filter { $0.kind == .arrival }.map(\.clockHour))
        }

        return RoutineRegularity(
            departureIQRMinutes: depIQR,
            departureSampleCount: departures.count,
            arrivalIQRMinutes: arrIQR,
            arrivalSampleCount: arrivals.count,
            previousDepartureIQRMinutes: prevDepIQR,
            previousArrivalIQRMinutes: prevArrIQR
        )
    }

    private static func evaluateRegularityFinding(_ regularity: RoutineRegularity) -> InsightFinding? {
        let pairs: [(RouteBehavior.RoutineKind, Int?, Int?, Int)] = [
            (.departure, regularity.departureIQRMinutes, regularity.previousDepartureIQRMinutes, regularity.departureSampleCount),
            (.arrival, regularity.arrivalIQRMinutes, regularity.previousArrivalIQRMinutes, regularity.arrivalSampleCount)
        ]

        var bestShift: (kind: RouteBehavior.RoutineKind, iqr: Int, prev: Int, count: Int, diff: Int, improved: Bool)?
        for (kind, currentOpt, previousOpt, count) in pairs {
            guard count >= 5, let current = currentOpt, let previous = previousOpt else { continue }
            if current <= 40, previous - current >= 30, Double(previous) >= Double(max(1, current)) * 1.6 {
                let diff = previous - current
                if bestShift == nil || diff > bestShift!.diff {
                    bestShift = (kind, current, previous, count, diff, true)
                }
            } else if current >= 75, current - previous >= 35, Double(current) >= Double(max(1, previous)) * 1.6 {
                let diff = current - previous
                if bestShift == nil || diff > bestShift!.diff {
                    bestShift = (kind, current, previous, count, diff, false)
                }
            }
        }

        if let shift = bestShift {
            return InsightFinding(
                id: "regularity-shift-\(shift.kind.rawValue)-\(shift.iqr)",
                priority: shift.improved ? 74.5 : 73.5,
                symbol: shift.improved ? "metronome.fill" : "waveform.path.ecg",
                tone: shift.improved ? .positive : .neutral,
                payload: .routineRegularity(
                    kind: shift.kind, iqrMinutes: shift.iqr,
                    previousIQRMinutes: shift.prev, sampleCount: shift.count
                ),
                destination: nil
            )
        }

        for (kind, currentOpt, _, count) in pairs {
            if count >= 5, let current = currentOpt, current <= 25 {
                return InsightFinding(
                    id: "regularity-stable-\(kind.rawValue)-\(current)",
                    priority: 65,
                    symbol: "metronome.fill",
                    tone: .positive,
                    payload: .routineRegularity(
                        kind: kind, iqrMinutes: current,
                        previousIQRMinutes: nil, sampleCount: count
                    ),
                    destination: nil
                )
            }
        }
        return nil
    }

    private struct LateReturnStreak {
        let startDay: Date
        let endDay: Date
        let days: Int
        let baselineHour: Double
    }

    private static func findLateReturnStreak(
        baseline: [RouteBehavior.RoutinePoint],
        currentRoutine: [RouteBehavior.RoutinePoint],
        end: Date,
        calendar: Calendar
    ) -> LateReturnStreak? {
        let baselineArrivals = baseline.filter { $0.kind == .arrival }.map(\.clockHour)
        guard let median = circularMedianHour(baselineArrivals) else { return nil }

        let arrivals = currentRoutine
            .filter { $0.kind == .arrival && $0.time <= end }
            .sorted { $0.day < $1.day }
        guard arrivals.count >= 3 else { return nil }

        var bestRun: [RouteBehavior.RoutinePoint] = []
        var currentRun: [RouteBehavior.RoutinePoint] = []
        for point in arrivals {
            // The median of minute-resolution readings can fall on a half-minute.
            let seconds = (circularDeltaHours(from: median, to: point.clockHour) * 3600).rounded()
            guard seconds >= 3600 else {
                currentRun = []
                continue
            }
            if let last = currentRun.last,
               let expectedNext = calendar.date(byAdding: .day, value: 1, to: last.day),
               calendar.isDate(expectedNext, inSameDayAs: point.day) {
                currentRun.append(point)
            } else {
                currentRun = [point]
            }
            if currentRun.count >= 3 && currentRun.count >= bestRun.count {
                bestRun = currentRun
            }
        }
        guard bestRun.count >= 3, let first = bestRun.first, let last = bestRun.last else { return nil }
        return LateReturnStreak(startDay: first.day, endDay: last.day, days: bestRun.count, baselineHour: median)
    }

    private static func findWorkoutWeeklyStreak(
        samples: [WorkoutInsightSample], start: Date, end: Date, calendar: Calendar
    ) -> (weeks: Int, totalWorkouts: Int, latestDay: Date)? {
        guard let lastWeek = calendar.dateInterval(of: .weekOfYear, for: end.addingTimeInterval(-1)) else { return nil }
        var counts: [Date: Int] = [:]
        var latest: [Date: Date] = [:]
        for sample in samples where sample.timing.start < end {
            let time = sample.timing.start
            guard let week = calendar.dateInterval(of: .weekOfYear, for: time)?.start else { continue }
            counts[week, default: 0] += 1
            latest[week] = max(latest[week] ?? time, time)
        }
        var week = lastWeek.start
        if counts[week, default: 0] < 2, end < lastWeek.end, week > start,
           let previous = calendar.date(byAdding: .weekOfYear, value: -1, to: week) {
            week = previous
        }
        guard let last = latest[week], last >= start else { return nil }

        var weeks = 0
        var total = 0
        while let count = counts[week], count >= 2 {
            weeks += 1
            total += count
            guard let previous = calendar.date(byAdding: .weekOfYear, value: -1, to: week), previous < week else { break }
            week = previous
        }
        guard weeks >= 3 else { return nil }
        return (weeks, total, calendar.startOfDay(for: last))
    }

    private static func findActiveTravelChange(
        _ comparison: TravelComparison
    ) -> (currentMeters: Double, previousMeters: Double, share: Double)? {
        guard comparison.comparable else { return nil }
        let priorScale = Double(comparison.current.days) / Double(comparison.previous.days)
        let currentActive = comparison.current.activeMeters
        let previousActive = comparison.previous.activeMeters * priorScale
        guard currentActive >= 3_000,
              previousActive >= 500,
              currentActive - previousActive >= 2_000,
              currentActive >= previousActive * 1.4 else {
            return nil
        }
        let moving = comparison.current.meters
        let share = moving > 0 ? min(1, currentActive / moving) : 0
        return (currentActive, previousActive, share)
    }

    private static func findFeaturedDay(
        summary: RouteSummary,
        dayMetrics: [InsightDayMetric],
        workouts: [WorkoutInsightSample],
        start: Date,
        end: Date,
        calendar: Calendar,
        category: (CLLocationCoordinate2D) -> PlaceCategory?
    ) -> FeaturedDay? {
        struct Counts {
            var distance = 0.0
            var newPlaces = 0
            var visited = 0
            var departures = 0
            var workouts = 0
        }

        // Index the selected dates once, including workout-only days. A stay is credited to its arrival day.
        var days: [Date: Counts] = [:]
        for metric in dayMetrics where start <= metric.date && metric.date < end {
            days[calendar.startOfDay(for: metric.date), default: Counts()].distance += metric.movingDistanceMeters
        }
        for workout in workouts where start <= workout.timing.start && workout.timing.start < end {
            days[calendar.startOfDay(for: workout.timing.start), default: Counts()].workouts += 1
        }
        for journey in summary.journeys {
            guard let departure = journey.departureStay, start <= departure.time, departure.time < end,
                  category(departure.coordinate) == .home else { continue }
            days[calendar.startOfDay(for: departure.time), default: Counts()].departures += 1
        }
        for place in summary.places {
            guard !Task.isCancelled else { return nil }
            guard place.mostRecentVisit.startedAt >= start, let first = place.visits.first, first.startedAt < end,
                  category(place.coordinate) != .home else { continue }
            if first.startedAt >= start {
                days[calendar.startOfDay(for: first.startedAt), default: Counts()].newPlaces += 1
            }
            var lastDay: Date?
            for visit in place.visits where start <= visit.startedAt && visit.startedAt < end {
                let day = calendar.startOfDay(for: visit.startedAt)
                if lastDay != day { days[day, default: Counts()].visited += 1 }
                lastDay = day
            }
        }

        struct DayScore {
            let candidate: FeaturedDay
            let signals: Int
            let score: Double
        }
        var scoredDays: [DayScore] = []
        for (date, value) in days {
            guard value.distance > 0 || value.visited > 0 || value.workouts > 0 else { continue }
            let signals = [value.newPlaces > 0, value.visited >= 3, value.departures >= 2,
                           value.distance >= 5_000, value.workouts > 0].filter { $0 }.count
            let score = Double(value.newPlaces * 28 + min(value.visited, 8) * 12 + value.workouts * 18)
                + min(value.distance / 1_000, 30) * 1.5 + Double(min(value.departures, 4) * 6)
            let candidate = FeaturedDay(date: date, distinctNonHomePlaces: value.visited,
                                        departuresFromHome: value.departures, newPlaceCount: value.newPlaces,
                                        movingDistanceMeters: value.distance, workoutCount: value.workouts)
            scoredDays.append(DayScore(candidate: candidate, signals: signals, score: score))
        }

        guard scoredDays.count >= 3 else { return nil }
        let sortedScores = scoredDays.map(\.score).sorted()
        let medianScore = (sortedScores[sortedScores.count / 2] + sortedScores[(sortedScores.count - 1) / 2]) / 2.0

        let eligible = scoredDays.filter { item in
            (item.signals >= 2 || item.candidate.distinctNonHomePlaces >= 4)
                && item.score >= 45.0
                && item.score >= medianScore * 1.25 + 10.0
        }
        return eligible.max { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.candidate.newPlaceCount != rhs.candidate.newPlaceCount {
                return lhs.candidate.newPlaceCount < rhs.candidate.newPlaceCount
            }
            if lhs.candidate.distinctNonHomePlaces != rhs.candidate.distinctNonHomePlaces {
                return lhs.candidate.distinctNonHomePlaces < rhs.candidate.distinctNonHomePlaces
            }
            return lhs.candidate.date < rhs.candidate.date
        }?.candidate
    }

    private struct RoutineDeviation {
        let day: Date
        let kind: RouteBehavior.RoutineKind
        let time: Date
        let baselineHour: Double
        let deltaMinutes: Int
    }

    private static func findRoutineShift(
        baseline: [RouteBehavior.RoutinePoint],
        currentRoutine: [RouteBehavior.RoutinePoint],
        end: Date,
        excludeArrival: Bool
    ) -> RoutineDeviation? {
        var best: RoutineDeviation?
        for kind in RouteBehavior.RoutineKind.allCases {
            if excludeArrival && kind == .arrival { continue }
            let baselinePoints = baseline.filter { $0.kind == kind }
            for point in currentRoutine where point.kind == kind && point.time <= end {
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
