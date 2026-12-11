import Charts
import SwiftData
import SwiftUI

struct InsightsTabView: View {
    let review: RouteReview?
    let summary: RouteSummary?
    let archiveFailed: Bool
    let retry: () -> Void

    var body: some View {
        Group {
            if let review {
                AnalyticsView(summary: summary, review: review)
            } else if archiveFailed {
                ContentUnavailableView {
                    Label("暂时无法读取洞察", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("重试", action: retry)
                }
                .navigationTitle("洞察")
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RouteStyle.page)
                    .navigationTitle("洞察")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if archiveFailed && review != nil { ArchiveRetryBanner(retry: retry) }
        }
    }
}

struct AnalyticsView: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let summary: RouteSummary?
    let review: RouteReview
    var anchor: Date? = nil

    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var now = Date.now
    @State private var period = Period.week
    @State private var start = Date.now
    @State private var end = Date.now
    @State private var rank = RouteAnalytics.PlaceRanking.visits
    @State private var selectedPattern: PersistentIdentifier?
    @State private var worker = RouteAnalysisWorker()
    @State private var report: RouteAnalysisReport?
    @State private var advanced = false

    private struct ClockRequest: Hashable {
        let calendar: Calendar
        let range: ClosedRange<Date>
    }

    private enum Period: String, CaseIterable, Identifiable {
        case week = "本周"
        case month = "本月"
        case custom = "自定义"

        var id: Self { self }

        var interval: Calendar.Component? {
            switch self {
            case .week: .weekOfYear
            case .month: .month
            case .custom: nil
            }
        }
    }

    var body: some View {
        let range = dateRange(at: now)
        let places = names.snapshot
        let scope = summary.map {
            RouteAnalysisRequest.Scope(summaryID: $0.id, placesRevision: places.revision, calendar: calendar, range: range)
        }
        let isActive = scenePhase == .active
        let request = isActive ? scope.map { RouteAnalysisRequest(scope: $0, now: now) } : nil
        let clock = isActive ? ClockRequest(calendar: calendar, range: range) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                periodSelector
                Text(range.lowerBound.formatted(.dateTime.year().month().day()) + " – " + range.upperBound.formatted(.dateTime.month().day()))
                    .font(.subheadline).foregroundStyle(.secondary)
                if let report, report.scope == scope {
                    let data = report.analytics
                    if data.time.isEmpty {
                        ContentUnavailableView(
                            "这段时间尚未开始",
                            systemImage: "calendar",
                            description: Text("可以选择包含今天或过去日期的范围。")
                        )
                    } else {
                        let days = review.days.filter { range.contains($0.date) }
                        comparison(days, range: range)
                        timeAllocationCard(days: days, routine: report.behavior?.routine ?? [])
                        departureHeatmapCard(days: days)
                        if !data.places.isEmpty { topPlaces(report) }
                        newPlaces(range)
                        transport(days)
                        if !days.isEmpty {
                            analyticsCard("足迹分布") {
                                FootprintSnapshot(days: days, reviewID: review.id, wide: true, density: true)
                                    .frame(height: 180).photoFrame(radius: 12)
                                Text("颜色越深，经过次数越多").font(.caption).foregroundStyle(DesignSystem.Colors.inkSecondary)
                            }
                        }
                        if period == .week, let weekly = report.weekly, !weekly.places.isEmpty { weeklyVisits(weekly) }
                        advancedAnalysis(report)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(RouteStyle.pageMargin)
        }
        .background(RouteStyle.page)
        .navigationTitle(anchor == nil ? "洞察" : period == .week ? "周报" : period == .month ? "月报" : "行程报告")
        .navigationBarTitleDisplayMode(anchor == nil ? .large : .inline)
        .onChange(of: range) { advanced = false }
        .task(id: request) {
            guard let request, let summary,
                  let result = await worker.report(for: request, summary: summary, places: places),
                  !Task.isCancelled else { return }
            report = result
        }
        .task(id: clock) {
            guard let clock else { return }
            await updateClock(clock)
        }
    }

    private func updateClock(_ request: ClockRequest) async {
        let current = Date.now
        if !request.calendar.isDate(now, equalTo: current, toGranularity: .minute) { now = current }
        while !Task.isCancelled {
            let time = Date.now
            let today = request.calendar.startOfDay(for: time)
            let component: Calendar.Component = request.range.contains(today) ? .minute : .day
            guard let next = request.calendar.dateInterval(of: component, for: time)?.end else { return }
            do { try await Task.sleep(for: .seconds(next.timeIntervalSince(time))) }
            catch { return }
            guard !Task.isCancelled else { return }
            now = .now
        }
    }

    private func dateRange(at now: Date) -> ClosedRange<Date> {
        if let component = period.interval, let interval = calendar.dateInterval(of: component, for: anchor ?? now) {
            return interval.start...calendar.startOfDay(for: interval.end.addingTimeInterval(-1))
        }
        return calendar.startOfDay(for: start)...calendar.startOfDay(for: max(start, end))
    }

    private var periodSelector: some View {
        VStack(spacing: 8) {
            Picker("统计周期", selection: $period) {
                ForEach(Period.allCases) { item in
                    Text(anchor == nil || item == .custom ? item.rawValue : item == .week ? "该周" : "当月").tag(item)
                }
            }
            .pickerStyle(.segmented)
            if period == .custom {
                DatePicker("开始日期", selection: $start, displayedComponents: .date)
                    .accessibilityIdentifier("analytics-start-date")
                    .onChange(of: start) { _, value in end = max(value, end) }
                DatePicker("结束日期", selection: $end, in: calendar.startOfDay(for: start)..., displayedComponents: .date)
                    .accessibilityIdentifier("analytics-end-date")
            }
        }
    }

    private func weeklyVisits(_ weekly: WeeklyVisits) -> some View {
        analyticsCard("本周到访") {
            ForEach(weekly.places) { item in
                DisclosureGroup {
                    weekDates(item.current)
                    ForEach(item.history) { week in weekDates(week) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        let name = item.place.visitName ?? resolver.label(near: item.place.coordinate, names: names) ?? "未命名地点 \(item.ordinal)"
                        Text("\(name) · 本周 \(item.current.visits.count) 天")
                        if let usual = item.usualDays {
                            Text("过去四周同期通常 \(usual.formatted()) 天")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("weekly-place")
            }
        }
    }

    private func weekDates(_ week: WeeklyVisits.Week) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(week.start.formatted(.dateTime.month().day())) 起 · \(week.visits.count) 天").font(.caption)
            ForEach(week.visits) { visit in
                NavigationLink {
                    RecordedVisitDestination(visit: visit)
                } label: {
                    Text(visit.startedAt.formatted(.dateTime.month().day().weekday(.wide)))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
        }
    }

    private func coverageMetric(_ data: RouteAnalytics) -> some View {
        let share = RouteAnalytics.coverageLabel(tracked: data.sensorDuration, elapsed: data.elapsedDuration)
        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent("已观测时间占比", value: share)
            Text("定位和系统记录覆盖了 " + routeDuration(data.sensorDuration) + "，所选范围已过去 " + routeDuration(data.elapsedDuration) + "。")
                .font(.caption).foregroundStyle(.secondary)
            Text("手机静止或系统未交付定位的时段也计入总时长。")
                .font(.caption).foregroundStyle(.secondary)
            if data.confirmedAdditionalDuration > 0 {
                Text("手动确认补足 " + routeDuration(data.confirmedAdditionalDuration)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("analytics-coverage")
    }

    @ViewBuilder
    private func advancedAnalysis(_ report: RouteAnalysisReport) -> some View {
        let comparable = report.behavior?.patterns.filter { $0.shorterDepartureWindow != nil } ?? []
        let routine = report.behavior?.routine ?? []
        let hasCoverage = (report.analytics.sensorDuration > 0 || report.analytics.trackedDuration > 0) && report.analytics.elapsedDuration > 0
        if hasCoverage || !comparable.isEmpty || !routine.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    advanced.toggle()
                } label: {
                    HStack {
                        Text("更多分析")
                        Spacer()
                        Image(systemName: advanced ? "chevron.up" : "chevron.down")
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityValue(advanced ? "已展开" : "已收起")
                if advanced {
                    if hasCoverage { coverageMetric(report.analytics) }
                    if !comparable.isEmpty { travelEfficiency(comparable) }
                    if !routine.isEmpty { homeRoutine(routine) }
                }
            }
            .routeCard()
        }
    }

    private func comparison(_ days: [RouteReviewDay], range: ClosedRange<Date>) -> some View {
        let previousStart: Date
        switch period {
        case .week: previousStart = calendar.date(byAdding: .weekOfYear, value: -1, to: range.lowerBound) ?? range.lowerBound
        case .month: previousStart = calendar.date(byAdding: .month, value: -1, to: range.lowerBound) ?? range.lowerBound
        case .custom:
            let count = (calendar.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day ?? 0) + 1
            previousStart = calendar.date(byAdding: .day, value: -count, to: range.lowerBound) ?? range.lowerBound
        }
        let today = calendar.startOfDay(for: now)
        let fullEnd = calendar.date(byAdding: .day, value: 1, to: range.upperBound) ?? range.upperBound
        let elapsedEnd = min(today, fullEnd)
        let elapsed = calendar.dateComponents([.day], from: range.lowerBound, to: elapsedEnd).day ?? 0
        let previousLength = calendar.dateComponents([.day], from: previousStart, to: range.lowerBound).day ?? 0
        let matchedDays = max(0, min(elapsed, previousLength))
        let previousEnd = elapsedEnd == fullEnd ? range.lowerBound :
            calendar.date(byAdding: .day, value: matchedDays, to: previousStart) ?? previousStart
        let comparisonEnd = elapsedEnd == fullEnd ? fullEnd :
            calendar.date(byAdding: .day, value: matchedDays, to: range.lowerBound) ?? range.lowerBound
        let previous = review.days.filter { previousStart <= $0.date && $0.date < previousEnd }
        let comparable = days.filter { $0.date < comparisonEnd }
        let showChange = !previous.isEmpty && !comparable.isEmpty
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                                                   : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        let spanDays = max(1, (calendar.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day ?? 0) + 1)
        let stackedBars = spanDays <= 62 ? dailyStackedBars(days: days, range: range) : []
        let crossMonth = !calendar.isDate(range.lowerBound, equalTo: range.upperBound, toGranularity: .month)
        let maxDayKm = Dictionary(grouping: stackedBars, by: \.date).values
            .map { $0.reduce(0.0) { $0 + $1.kilometers } }
            .max() ?? 0
        return analyticsCard("里程与移动时长") {
            layout {
                periodMetric("本期里程", value: routeDistance(days.reduce(0) { $0 + $1.movingDistanceMeters }),
                             current: comparable.reduce(0) { $0 + $1.movingDistanceMeters },
                             previous: previous.reduce(0) { $0 + $1.movingDistanceMeters }, showChange: showChange)
                periodMetric("移动时长", value: routeDuration(days.reduce(0) { $0 + $1.movingDuration }),
                             current: comparable.reduce(0) { $0 + $1.movingDuration },
                             previous: previous.reduce(0) { $0 + $1.movingDuration }, showChange: showChange)
            }
            if !stackedBars.isEmpty {
                let strideDays = period == .week ? 1 : max(1, (spanDays + 5) / 6)
                let xFormat: Date.FormatStyle = period == .week
                    ? .dateTime.weekday(.narrow)
                    : (crossMonth ? .dateTime.month().day() : .dateTime.day())
                Chart(stackedBars) { item in
                    BarMark(
                        x: .value("日期", item.date, unit: .day),
                        y: .value("里程", item.kilometers)
                    )
                    .foregroundStyle(by: .value("方式", item.mode.recordedTitle))
                    .cornerRadius(4)
                }
                .chartForegroundStyleScale([
                    TravelMode.walking.recordedTitle: DesignSystem.Colors.walk,
                    TravelMode.cycling.recordedTitle: DesignSystem.Colors.cycle,
                    TravelMode.automotive.recordedTitle: DesignSystem.Colors.drive,
                    TravelMode.unknown.recordedTitle: DesignSystem.Colors.unknown
                ])
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: strideDays)) { _ in
                        AxisValueLabel(format: xFormat)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let km = value.as(Double.self) {
                                let formatted = km.formatted(.number.precision(.fractionLength(maxDayKm < 2 ? 1 : 0)))
                                Text("\(formatted) km")
                                    .font(.caption2.monospacedDigit())
                            }
                        }
                    }
                }
                .chartLegend(position: .bottom, alignment: .leading, spacing: 12)
                .frame(height: 150)
                .padding(.top, 4)
            }
            if showChange {
                Text(elapsedEnd == fullEnd ? "与上期相比" : "与上期前 \(matchedDays) 天相比")
                    .font(.footnote).foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
        }
    }

    private struct DailyModeBar: Identifiable {
        let id: String
        let date: Date
        let mode: TravelMode
        let kilometers: Double
    }

    private func dailyStackedBars(days: [RouteReviewDay], range: ClosedRange<Date>) -> [DailyModeBar] {
        guard !days.isEmpty else { return [] }
        let byDate = Dictionary(uniqueKeysWithValues: days.map { (calendar.startOfDay(for: $0.date), $0) })
        let modes: [TravelMode] = [.walking, .cycling, .automotive, .unknown]
        var result: [DailyModeBar] = []
        var cursor = calendar.startOfDay(for: range.lowerBound)
        let last = calendar.startOfDay(for: range.upperBound)
        var stepCount = 0
        while cursor <= last && stepCount < 62 {
            stepCount += 1
            if let day = byDate[cursor] {
                let moves = day.entries.flatMap(\.moves)
                for mode in modes {
                    let km = moves.filter { $0.mode == mode }.reduce(0.0) { $0 + $1.distanceMeters } / 1_000
                    if km > 0 {
                        result.append(DailyModeBar(id: "\(cursor.timeIntervalSince1970)-\(mode.rawValue)", date: cursor, mode: mode, kilometers: km))
                    }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        return result
    }

    private struct TimeSlice: Identifiable {
        let id: String
        let title: String
        let seconds: TimeInterval
        let color: Color
    }

    @ViewBuilder
    private func timeAllocationCard(days: [RouteReviewDay], routine: [RouteBehavior.RoutinePoint]) -> some View {
        let slices = timeSlices(in: days)
        let total = slices.reduce(0.0) { $0 + $1.seconds }
        let departures = routine.filter { $0.kind == .departure }.map(\.clockHour)
        let returns = routine.filter { $0.kind == .arrival }.map(\.clockHour)
        let hasRoutine = !departures.isEmpty || !returns.isEmpty

        if total > 0 || hasRoutine {
            let layout = textSize.isAccessibilitySize || !hasRoutine || total == 0
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 12))

            layout {
                if total > 0 {
                    let hasHome = names.snapshot.hasCategory(.home)
                    let homeSeconds = slices.first { $0.id == "home" }?.seconds ?? 0
                    let awayShare = max(0, (total - homeSeconds) / total)
                    let totalParts = routeDurationParts(total)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("时间都去哪了")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)

                        ZStack {
                            Chart(slices) { slice in
                                SectorMark(
                                    angle: .value("时长", slice.seconds),
                                    innerRadius: .ratio(0.62),
                                    angularInset: 1.5
                                )
                                .foregroundStyle(slice.color)
                                .cornerRadius(3)
                            }
                            .frame(height: 120)
                            .accessibilityHidden(true)

                            VStack(spacing: 1) {
                                Text(hasHome ? awayShare.formatted(.percent.precision(.fractionLength(0))) : "\(totalParts.value)\(totalParts.unit)")
                                    .font(DesignSystem.Typography.numeric(.headline, weight: .bold))
                                    .foregroundStyle(DesignSystem.Colors.ink)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Text(hasHome ? "不在家" : "已记录")
                                    .font(.caption2)
                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        }

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                            ForEach(slices) { slice in
                                HStack(spacing: 5) {
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(slice.color)
                                        .frame(width: 8, height: 8)
                                        .accessibilityHidden(true)
                                    Text("\(slice.title) \((slice.seconds / total).formatted(.percent.precision(.fractionLength(0))))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .surfaceCard(padding: 14)
                }

                if hasRoutine {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("离家与回家")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        if let avg = circularMeanHour(departures) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("平均出门")
                                    .font(.caption2)
                                    .foregroundStyle(DesignSystem.Colors.inkTertiary)
                                Text(formattedClockHour(avg))
                                    .font(DesignSystem.Typography.numeric(.title2, weight: .bold))
                                    .foregroundStyle(DesignSystem.Colors.ink)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        if let avg = circularMeanHour(returns) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("平均到家")
                                    .font(.caption2)
                                    .foregroundStyle(DesignSystem.Colors.inkTertiary)
                                Text(formattedClockHour(avg))
                                    .font(DesignSystem.Typography.numeric(.title2, weight: .bold))
                                    .foregroundStyle(DesignSystem.Colors.ink)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .surfaceCard(padding: 14)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func timeSlices(in days: [RouteReviewDay]) -> [TimeSlice] {
        var home: TimeInterval = 0
        var work: TimeInterval = 0
        var otherStay: TimeInterval = 0
        var moving: TimeInterval = 0

        for day in days {
            moving += day.movingDuration
            for stay in day.stays {
                switch names.category(for: stay.coordinate) {
                case .home: home += stay.duration
                case .work: work += stay.duration
                default: otherStay += stay.duration
                }
            }
        }
        return [
            TimeSlice(id: "home", title: "家", seconds: home, color: DesignSystem.Colors.home),
            TimeSlice(id: "work", title: "工作", seconds: work, color: DesignSystem.Colors.work),
            TimeSlice(id: "other", title: "外出", seconds: otherStay, color: DesignSystem.Colors.leisure),
            TimeSlice(id: "move", title: "移动", seconds: moving, color: DesignSystem.Colors.drive)
        ].filter { $0.seconds > 0 }
    }

    private func circularMeanHour(_ hours: [Double]) -> Double? {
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
        let normalized = (angle >= 0 ? angle : angle + 2.0 * .pi) / (2.0 * .pi) * 24.0
        return normalized
    }

    private func formattedClockHour(_ hours: Double) -> String {
        let normalized = ((hours.truncatingRemainder(dividingBy: 24)) + 24).truncatingRemainder(dividingBy: 24)
        let totalMinutes = Int((normalized * 60).rounded()) % (24 * 60)
        return String(format: "%02d:%02d", totalMinutes / 60, totalMinutes % 60)
    }

    private func departureHourCounts(in days: [RouteReviewDay]) -> [Int] {
        var counts = Array(repeating: 0, count: 24)
        for day in days {
            for entry in day.entries where entry.kind == .trip {
                let hour = calendar.component(.hour, from: entry.startedAt)
                if (0..<24).contains(hour) { counts[hour] += 1 }
            }
        }
        return counts
    }

    @ViewBuilder
    private func departureHeatmapCard(days: [RouteReviewDay]) -> some View {
        let counts = departureHourCounts(in: days)
        let maxCount = counts.max() ?? 0
        if maxCount > 0 {
            let peakHour = counts.enumerated().max { $0.element < $1.element }?.offset ?? 0
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("出发时段")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    Spacer()
                    Text("\(clockHour(peakHour)) 最常出发")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.brand)
                }

                HStack(spacing: 3) {
                    ForEach(0..<24, id: \.self) { hour in
                        let value = counts[hour]
                        let intensity = value > 0 ? (0.18 + Double(value) / Double(maxCount) * 0.82) : 0
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(value > 0 ? DesignSystem.Colors.brandFill.opacity(intensity) : DesignSystem.Colors.hairline)
                            .frame(height: 28)
                    }
                }
                .accessibilityHidden(true)

                HStack {
                    ForEach(["0", "6", "12", "18", "23"], id: \.self) { label in
                        Text(label)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(DesignSystem.Colors.inkTertiary)
                        if label != "23" { Spacer(minLength: 0) }
                    }
                }
                .accessibilityHidden(true)
            }
            .surfaceCard(padding: 14)
            .accessibilityElement(children: .combine)
        }
    }

    private func periodMetric(_ title: String, value: String, current: Double, previous: Double, showChange: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(DesignSystem.Colors.inkSecondary)
            Text(value).font(DesignSystem.Typography.numeric(.title2, weight: .bold))
                .foregroundStyle(DesignSystem.Colors.ink)
            if showChange, previous > 0 {
                let change = ((current - previous) / previous * 100).rounded() / 100
                Label(abs(change).formatted(.percent.precision(.fractionLength(0))),
                      systemImage: change == 0 ? "minus" : change > 0 ? "arrow.up" : "arrow.down")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .foregroundStyle(RouteStyle.accent)
                    .background(DesignSystem.Colors.brandSoft, in: .capsule)
                    .accessibilityLabel(change == 0 ? "与上期持平" : (change > 0 ? "增加 " : "减少 ") + abs(change).formatted(.percent.precision(.fractionLength(0))))
            } else if showChange, current > 0 {
                Text("上期为零").font(.caption).foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func newPlaces(_ range: ClosedRange<Date>) -> some View {
        let end = min(now, calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? now)
        let places = review.places.filter { place in
            guard let start = place.visits.first?.startedAt else { return false }
            return range.lowerBound <= start && start < end
        }
        return analyticsCard("新去的地点") {
            if places.isEmpty { Text("本期没有新地点").foregroundStyle(.secondary) }
            ForEach(places) { place in
                NavigationLink {
                    RoutePlaceReviewView(place: place, days: review.days)
                } label: {
                    Label(place.visitName ?? resolver.label(near: place.coordinate, names: names) ?? "停留地点", systemImage: "mappin")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
        }
        .modifier(ItineraryPlaceNames(additional: places.filter { $0.visitName == nil }.map { StoredCoordinate($0.coordinate) }))
    }

    @ViewBuilder
    private func transport(_ days: [RouteReviewDay]) -> some View {
        let totals = days.flatMap(\.moves).reduce(into: [TravelMode: TimeInterval]()) { $0[$1.mode, default: 0] += $1.duration }
        let modes = TravelMode.allCases.filter { $0 != .stationary && totals[$0, default: 0] > 0 }
        let total = modes.reduce(0) { $0 + totals[$1, default: 0] }
        if total > 0 {
            analyticsCard("出行方式 · 按时长") {
                ForEach(modes, id: \.self) { mode in
                    LabeledContent {
                        Text((totals[mode, default: 0] / total).formatted(.percent.precision(.fractionLength(0))))
                    } label: { Label(mode.recordedTitle, systemImage: mode.symbol).foregroundStyle(mode.mapColor) }
                }
            }
        }
    }

    private func travelEfficiency(_ patterns: [RouteBehavior.RoutePattern]) -> some View {
        let pattern = patterns.first { $0.id == selectedPattern } ?? patterns.first
        return analyticsSection("通行效率") {
            if let pattern {
                if patterns.count > 1 {
                    Picker("路线", selection: Binding(get: { pattern.id }, set: { selectedPattern = $0 })) {
                        ForEach(Array(patterns.enumerated()), id: \.element.id) { index, route in
                            Text(patternTitle(route, index: index)).tag(route.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                } else {
                    Text(patternTitle(pattern, index: 0)).font(.subheadline.weight(.medium))
                }
                let hours = pattern.byHour
                Chart(hours) { item in
                    RuleMark(x: .value("出发小时", item.hour),
                             yStart: .value("最短耗时", item.fastest / 60),
                             yEnd: .value("最长耗时", item.slowest / 60))
                        .foregroundStyle(RouteStyle.accent.opacity(0.5))
                        .accessibilityHidden(true)
                    PointMark(x: .value("出发小时", item.hour), y: .value("中位耗时", item.median / 60))
                        .foregroundStyle(RouteStyle.accent)
                        .symbolSize(40)
                        .accessibilityLabel("\(clockHour(item.hour)) 出发，\(item.count) 次")
                        .accessibilityValue(routeDuration(item.median))
                }
                .chartXScale(domain: 0...23)
                .chartXAxis {
                    AxisMarks(values: [0, 6, 12, 18, 23]) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let hour = value.as(Int.self) { Text(clockHour(hour)) }
                        }
                    }
                }
                .chartYAxisLabel("分钟")
                .frame(height: 165)
                Text("\(pattern.samples.count) 次行程 · 圆点为中位耗时，竖线为最快至最慢")
                    .font(.footnote).foregroundStyle(.secondary)
                if let shorter = pattern.shorterDepartureWindow {
                    Text("已记录中，\(clockHour(shorter.hour)) 时段耗时较短，通常约 \(routeDuration(shorter.median))。")
                        .font(.subheadline)
                }
            }
        }
    }

    private func homeRoutine(_ routine: [RouteBehavior.RoutinePoint]) -> some View {
        analyticsSection("离家与回家") {
            Chart(routine) { item in
                PointMark(
                    x: .value("日期", item.day, unit: .day),
                    y: .value("时刻", item.clockHour)
                )
                .foregroundStyle(by: .value("记录", item.kind.rawValue))
                .symbol(by: .value("记录", item.kind.rawValue))
                .accessibilityLabel("\(item.day.formatted(date: .abbreviated, time: .omitted))，\(item.kind.rawValue)")
                .accessibilityValue(item.time.formatted(date: .omitted, time: .shortened))
            }
            .chartForegroundStyleScale(["首次离家": RouteStyle.stay, "末次回家": RouteStyle.accent])
            .chartYScale(domain: 0...24)
            .chartYAxis {
                AxisMarks(values: [0.0, 6.0, 12.0, 18.0, 24.0]) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let hour = value.as(Double.self) { Text(clockHour(Int(hour))) }
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.month().day())
                }
            }
            .frame(height: 200)
        }
    }

    private func clockHour(_ hour: Int) -> String {
        "\(hour.formatted(.number.precision(.integerLength(2)))):00"
    }

    private func patternTitle(_ pattern: RouteBehavior.RoutePattern, index: Int) -> String {
        let start = pattern.startName ?? resolver.label(near: pattern.start, names: names)
        let end = pattern.endName ?? resolver.label(near: pattern.end, names: names)
        if start == nil, end == nil { return "路线 \(index + 1) · \(pattern.mode.recordedTitle)" }
        return "\(start ?? "起点") → \(end ?? "终点") · \(pattern.mode.recordedTitle)"
    }

    private func topPlaces(_ report: RouteAnalysisReport) -> some View {
        let top = Array((rank == .visits ? report.placesByVisits : report.placesByDuration).prefix(5))
        let maximum = top.map { rank == .visits ? Double($0.visits) : $0.seconds }.max() ?? 1
        return analyticsCard("常去地点") {
            FootprintSnapshot(places: top.map(\.place), wide: true)
                .frame(height: 115).photoFrame(radius: 8)
            Picker("排行方式", selection: $rank) {
                ForEach(RouteAnalytics.PlaceRanking.allCases) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("analytics-ranking")
            .frame(minHeight: 44)
            ForEach(top) { item in
                let coordinate = item.place.coordinate
                let title = item.place.visitName ?? resolver.label(near: coordinate, names: names) ?? "停留地点 \(report.placeNumbers[item.id, default: 1])"
                VStack(alignment: .leading, spacing: 5) {
                    let visits = "\(item.visits) 次到访"
                    let duration = routeDuration(item.seconds)
                    let value = rank == .visits ? Double(item.visits) : item.seconds
                    let name = Text(title).font(.subheadline.weight(.medium))
                    let metric = Text(rank == .visits ? visits : duration)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) {
                            name.fixedSize()
                            Spacer(minLength: 8)
                            metric.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            name
                            metric
                        }
                    }
                    GeometryReader { geometry in
                        Capsule().fill(Color.primary.opacity(0.09))
                            .overlay(alignment: .leading) {
                                Capsule().fill(names.category(for: coordinate)?.mapColor ?? RouteStyle.stay)
                                    .frame(width: maximum > 0 ? geometry.size.width * value / maximum : 0)
                            }
                    }
                    .frame(height: 7)
                    .accessibilityHidden(true)
                    Text(rank == .visits ? "累计 \(duration)" : visits)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .modifier(ItineraryPlaceNames(additional: top.filter { $0.place.visitName == nil }.map { StoredCoordinate($0.place.coordinate) }))
    }
}

func analyticsCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    analyticsSection(title, content: content).routeCard(radius: 24)
}

private func analyticsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 12) {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        content()
    }
}
