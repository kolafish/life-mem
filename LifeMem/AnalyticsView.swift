import Charts
import SwiftData
import SwiftUI

struct AnalyticsView: View {
    let summary: RouteSummary?
    let review: RouteReview
    var anchor: Date? = nil

    @Environment(\.dynamicTypeSize) private var typeSize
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
                        if !data.places.isEmpty { topPlaces(report) }
                        newPlaces(range)
                        transport(days)
                        if !days.isEmpty {
                            analyticsCard("足迹分布") {
                                FootprintSnapshot(drawing: FootprintDrawing(days: days), wide: true, density: true)
                                    .frame(height: 180).clipShape(.rect(cornerRadius: 12))
                                Text("颜色越深，经过次数越多").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if period == .week, let weekly = report.weekly, !weekly.places.isEmpty { weeklyVisits(weekly) }
                        advancedAnalysis(report, range: range)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(RouteStyle.pageMargin)
        }
        .background(RouteStyle.page)
        .navigationTitle(period == .week ? "周报" : period == .month ? "月报" : "行程报告")
        .navigationBarTitleDisplayMode(.inline)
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
                        .frame(minHeight: 40)
                }
            }
        }
    }

    private func timeAllocation(_ data: RouteAnalytics, range: ClosedRange<Date>) -> some View {
        let elapsed = data.elapsedDuration
        let tracked = data.trackedDuration
        let coverage = RouteAnalytics.coverageLabel(tracked: tracked, elapsed: elapsed)
        let centerFits = typeSize <= .xLarge
        let metric = VStack(spacing: 2) {
            Text("已记录").font(.caption)
            Text(routeDuration(tracked)).font(.headline.monospacedDigit())
            Text("覆盖 \(coverage)").font(.caption.monospacedDigit())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已记录 \(routeDuration(tracked))，覆盖 \(coverage)")
        .accessibilityIdentifier("analytics-coverage")
        return analyticsCard("记录覆盖率") {
            if !centerFits { metric }
            Chart(data.time) { item in
                SectorMark(angle: .value("记录时长", item.seconds),
                           innerRadius: .ratio(0.72), angularInset: 1.5)
                    .foregroundStyle(item.use.color)
                    .accessibilityLabel(item.use.title)
                    .accessibilityValue(routeDuration(item.seconds))
            }
            .frame(height: 176)
            .overlay {
                if centerFits { metric.frame(maxWidth: 104).allowsHitTesting(false) }
            }
            Text("统计时段 · \(routeDuration(elapsed))")
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            ForEach(data.time) { item in
                HStack(alignment: .firstTextBaseline) {
                    Circle().fill(item.use.color).frame(width: 9, height: 9).accessibilityHidden(true)
                    Text(item.use.title)
                    Spacer(minLength: 8)
                    Text(routeDuration(item.seconds)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
            Divider()
            Text("逐日记录").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Chart(data.days) { day in
                ForEach(day.time) { item in
                    BarMark(
                        x: .value("日期", day.date, unit: .day),
                        y: .value("小时", item.seconds / 3_600)
                    )
                    .foregroundStyle(by: .value("分类", item.use.title))
                    .accessibilityLabel("\(day.date.formatted(date: .abbreviated, time: .omitted))，\(item.use.title)")
                    .accessibilityValue(routeDuration(item.seconds))
                }
            }
            .chartForegroundStyleScale(domain: RouteTimeUse.allCases.map(\.title), range: RouteTimeUse.allCases.map(\.color))
            .chartLegend(.hidden)
            .chartYAxisLabel("小时")
            .chartXScale(domain: chartDays(data.days, fallback: range.lowerBound))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.month().day())
                }
            }
            .frame(height: 160)
        }
    }

    private func chartDays(_ days: [RouteAnalytics.Day], fallback: Date) -> ClosedRange<Date> {
        let start = days.first?.date ?? fallback
        let last = days.last?.date ?? start
        return start...(calendar.date(byAdding: .day, value: 1, to: last) ?? last)
    }

    @ViewBuilder
    private func advancedAnalysis(_ report: RouteAnalysisReport, range: ClosedRange<Date>) -> some View {
        let comparable = report.behavior?.patterns.filter { $0.shorterDepartureWindow != nil } ?? []
        let routine = report.behavior?.routine ?? []
        let hasCoverage = report.analytics.trackedDuration > 0 && report.analytics.elapsedDuration > 0
        if hasCoverage || !comparable.isEmpty || !routine.isEmpty {
            DisclosureGroup("更多分析", isExpanded: $advanced) {
                if hasCoverage { timeAllocation(report.analytics, range: range) }
                if !comparable.isEmpty { travelEfficiency(comparable) }
                if !routine.isEmpty { homeRoutine(routine) }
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
        let previous = review.days.filter { previousStart <= $0.date && $0.date < range.lowerBound }
        let priorLabel = period == .week ? "上周全周" : period == .month ? "上月全月" : "上一时段"
        return analyticsCard("里程与移动时长") {
            LabeledContent("本期里程", value: routeDistance(days.reduce(0) { $0 + $1.movingDistanceMeters }))
            LabeledContent("移动时长", value: routeDuration(days.reduce(0) { $0 + $1.movingDuration }))
            if !previous.isEmpty {
                Text(priorLabel + " · " + routeDistance(previous.reduce(0) { $0 + $1.movingDistanceMeters }) + " · " +
                     routeDuration(previous.reduce(0) { $0 + $1.movingDuration }))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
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
                }
            }
        }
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
        return analyticsCard("通行效率") {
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
                        .foregroundStyle(.indigo.opacity(0.5))
                        .accessibilityHidden(true)
                    PointMark(x: .value("出发小时", item.hour), y: .value("中位耗时", item.median / 60))
                        .foregroundStyle(.indigo)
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
        analyticsCard("离家与回家") {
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
                .chartForegroundStyleScale(["首次离家": Color.teal, "末次回家": Color.indigo])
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
            FootprintSnapshot(drawing: FootprintDrawing(places: top.map(\.place)), wide: true)
                .frame(height: 115).clipShape(.rect(cornerRadius: 10))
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
                                Capsule().fill(names.category(for: coordinate)?.mapColor ?? .teal)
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
    }
}

func analyticsCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 12) {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        content()
    }
    .routeCard()
}

private extension RouteTimeUse {
    var color: Color {
        switch self {
        case .home: .teal
        case .work: .indigo
        case .moving: .blue
        case .leisure: .orange
        case .exercise: .green
        case .other: .gray
        case .untracked: Color.secondary.opacity(0.26)
        }
    }
}
