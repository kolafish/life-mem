import Charts
import CoreLocation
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
    @Environment(HealthWorkouts.self) private var health
    @AppStorage(InsightsDefaultPeriod.storageKey) private var defaultPeriodRaw = InsightsDefaultPeriod.week.rawValue
    @AppStorage("dismissedWorkPlacePrompt") private var dismissedWorkPrompt = false
    @State private var now = Date.now
    @State private var period = Period.week
    private struct HealthRequest: Hashable {
        let period: HealthPeriod
        let revision: UUID
    }
    @State private var healthResult: (HealthRequest, String)?

    private var healthRequest: HealthRequest? {
        guard scenePhase == .active, !health.enabledDetails.isDisjoint(with: [.sleep, .daylight]),
              let window = HealthPeriod(range: dateRange(at: now), now: now, calendar: calendar) else { return nil }
        return HealthRequest(period: window, revision: health.detailRevision)
    }
    @State private var hasAppliedDefaultPeriod = false
    @State private var start = Date.now
    @State private var end = Date.now
    @State private var rank = RouteAnalytics.PlaceRanking.visits
    @State private var selectedPattern: PersistentIdentifier?
    @State private var namingTarget: PlaceNamingTarget?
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
        case threeMonths = "近3月"
        case custom = "自定义"

        var id: Self { self }

        init(defaultPeriod: InsightsDefaultPeriod) {
            switch defaultPeriod {
            case .week: self = .week
            case .month: self = .month
            case .threeMonths: self = .threeMonths
            }
        }

        var defaultOption: InsightsDefaultPeriod? {
            switch self {
            case .week: .week
            case .month: .month
            case .threeMonths: .threeMonths
            case .custom: nil
            }
        }

        var kind: InsightsPeriodKind {
            switch self {
            case .week: .week
            case .month: .month
            case .threeMonths: .threeMonths
            case .custom: .custom
            }
        }

        func label(hasAnchor: Bool) -> String {
            guard hasAnchor else { return rawValue }
            switch self {
            case .week: return "该周"
            case .month: return "当月"
            case .threeMonths: return "近3月"
            case .custom: return "自定义"
            }
        }
    }

    var body: some View {
        let range = dateRange(at: now)
        let places = names.snapshot
        let dayMetrics = review.days.map(InsightDayMetric.init(day:))
        let workoutSamples = health.isReady ? health.visibleWorkouts.map(\.insightSample) : []
        let scope = summary.map {
            RouteAnalysisRequest.Scope(
                summaryID: $0.id,
                placesRevision: places.revision,
                calendar: calendar,
                range: range,
                periodKind: period.kind,
                dayMetrics: dayMetrics,
                workouts: workoutSamples,
                healthConnected: health.isReady
            )
        }
        let isActive = scenePhase == .active
        let request = isActive ? scope.map { RouteAnalysisRequest(scope: $0, now: now) } : nil
        let clock = isActive ? ClockRequest(calendar: calendar, range: range) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                periodSelector
                Text(rangeLabel(range))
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
                        findingsSection(report)
                        comparison(days, range: range)
                        workoutSection(report.periodInsights)
                        timeAllocationCard(analytics: data, routine: report.behavior?.routine ?? [])
                        if let ww = report.periodInsights.weekdayWeekend {
                            weekdayWeekendCard(ww)
                        }
                        if !places.hasCategory(.work), !dismissedWorkPrompt, !report.periodInsights.workPlaceCandidates.isEmpty {
                            workPlacePromptCard(report.periodInsights.workPlaceCandidates)
                        }
                        if !data.places.isEmpty { topPlaces(report) }
                        newPlaces(range)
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
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(anchor == nil ? .large : .inline)
        .toolbar {
            if anchor == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("默认统计周期", selection: $defaultPeriodRaw) {
                            ForEach(InsightsDefaultPeriod.allCases) { item in
                                Text(item.title).tag(item.rawValue)
                            }
                        }
                        if dismissedWorkPrompt && !names.snapshot.hasCategory(.work) {
                            Divider()
                            Button("显示工作地点标注提示") {
                                dismissedWorkPrompt = false
                            }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("洞察设置")
                    .accessibilityIdentifier("insights-period-menu")
                }
            }
        }
        .onAppear {
            guard anchor == nil, !hasAppliedDefaultPeriod else { return }
            hasAppliedDefaultPeriod = true
            if let preferred = InsightsDefaultPeriod(rawValue: defaultPeriodRaw) {
                period = Period(defaultPeriod: preferred)
            }
        }
        .onChange(of: defaultPeriodRaw) { _, newValue in
            guard anchor == nil, let preferred = InsightsDefaultPeriod(rawValue: newValue) else { return }
            period = Period(defaultPeriod: preferred)
        }
        .onChange(of: range) { advanced = false }
        .task(id: healthRequest) {
            healthResult = nil
            guard let request = healthRequest,
                  let text = await health.periodFinding(request.period),
                  !Task.isCancelled, request == healthRequest else { return }
            healthResult = (request, text)
        }
        .sheet(item: $namingTarget) { target in
            PlaceNamingView(
                target: target,
                initialName: names.name(for: target.coordinate)
                    ?? resolver.cached(near: target.coordinate)?.displayName
                    ?? target.suggestedCategory?.defaultName,
                category: names.category(for: target.coordinate) ?? target.suggestedCategory
            )
        }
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
        .task(id: health.connected) {
            if health.connected && !health.hasLoaded && !health.busy && health.readError == nil {
                await health.refreshIfNeeded()
            }
        }
    }

    private var navigationTitle: String {
        guard anchor != nil else { return "洞察" }
        switch period {
        case .week: return "周报"
        case .month: return "月报"
        case .threeMonths: return "季度报告"
        case .custom: return "行程报告"
        }
    }

    private func rangeLabel(_ range: ClosedRange<Date>) -> String {
        let sameYear = calendar.isDate(range.lowerBound, equalTo: range.upperBound, toGranularity: .year)
        let startText = range.lowerBound.formatted(.dateTime.year().month().day())
        let endText = sameYear
            ? range.upperBound.formatted(.dateTime.month().day())
            : range.upperBound.formatted(.dateTime.year().month().day())
        return "\(startText) – \(endText)"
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
        if let defaultOption = period.defaultOption {
            return defaultOption.dateRange(anchoredAt: anchor, now: now, calendar: calendar)
        }
        return calendar.startOfDay(for: start)...calendar.startOfDay(for: max(start, end))
    }

    private var periodSelector: some View {
        VStack(spacing: 8) {
            Picker("统计周期", selection: $period) {
                ForEach(Period.allCases) { item in
                    Text(item.label(hasAnchor: anchor != nil)).tag(item)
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

    // MARK: - Findings

    @ViewBuilder
    private func findingsSection(_ report: RouteAnalysisReport) -> some View {
        let memory = period == .week ? summary.flatMap {
            WeeklyMemory.make(anchor: dateRange(at: now).lowerBound, days: review.days, places: $0.places,
                              health: health, calendar: calendar, names: names, resolver: resolver, now: now)
        } : nil
        let activity = healthResult.flatMap { $0.0 == healthRequest ? $0.1 : nil }
        let limit = 4 - (memory == nil ? 0 : 1) - (activity == nil ? 0 : 1)
        let findings = Array(report.periodInsights.findings.prefix(limit))
        let hasData = report.analytics.trackedDuration > 0 || (report.periodInsights.workouts?.hasAnyActivity == true)
        if memory != nil || activity != nil || !findings.isEmpty {
            let unnamed = findings.flatMap(\.unnamedCoordinates)
            analyticsCard("本期发现") {
                VStack(alignment: .leading, spacing: 0) {
                    if let memory {
                        NavigationLink {
                            RoutePlaceReviewView(place: memory.place, days: review.days)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(memory.title(at: resolvedPlaceName(for: memory.place)))
                                    .font(.subheadline.weight(.semibold))
                                Text(memory.dates.map { $0.formatted(.dateTime.month().day()) }.joined(separator: " · "))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("weekly-memory")
                        if activity != nil || !findings.isEmpty { Divider().padding(.vertical, 8) }
                    }
                    if let activity {
                        Text(activity)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("activity-finding")
                        if !findings.isEmpty { Divider().padding(.vertical, 8) }
                    }
                    ForEach(Array(findings.enumerated()), id: \.element.id) { index, finding in
                        findingRow(finding)
                        if index < findings.count - 1 {
                            Divider()
                                .overlay(DesignSystem.Colors.hairline)
                                .padding(.vertical, 8)
                        }
                    }
                }
            }
            .accessibilityIdentifier("analytics-findings")
            .modifier(ItineraryPlaceNames(additional: unnamed))
        } else if hasData {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.brand)
                    .accessibilityHidden(true)
                Text("这段时间节奏平稳，没有明显偏离")
                    .font(.subheadline)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .surfaceCard(padding: 14)
        }
    }

    @ViewBuilder
    private func findingRow(_ finding: InsightFinding) -> some View {
        let copy = formattedFinding(finding)
        let rowContent = HStack(alignment: .top, spacing: 12) {
            Image(systemName: finding.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(findingTint(finding.tone))
                .frame(width: 30, height: 30)
                .background(findingTint(finding.tone).opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(copy.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(copy.detail)
                    .font(.footnote)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if finding.destination != nil {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.inkTertiary)
                    .padding(.top, 4)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())

        switch finding.destination {
        case let .place(place):
            NavigationLink {
                RoutePlaceReviewView(place: place, days: review.days)
            } label: {
                rowContent
            }
            .buttonStyle(.plain)
        case let .day(date):
            let day = review.days.first { calendar.isDate($0.date, inSameDayAs: date) }
                ?? RouteReviewDay(date: date, entries: [])
            NavigationLink {
                RouteDayReviewView(day: day)
            } label: {
                rowContent
            }
            .buttonStyle(.plain)
        case nil:
            rowContent
                .accessibilityElement(children: .combine)
        }
    }

    private func findingTint(_ tone: InsightFinding.Tone) -> Color {
        switch tone {
        case .positive: DesignSystem.Colors.brand
        case .neutral: DesignSystem.Colors.stay
        case .attention: DesignSystem.Colors.home
        }
    }

    private func formattedFinding(_ finding: InsightFinding) -> (title: String, detail: String) {
        switch finding.payload {
        case let .visitFrequency(place, currentDays, usualDays):
            let name = resolvedPlaceName(for: place)
            let usualText = usualDays.formatted(.number.precision(.fractionLength(0...1)))
            if Double(currentDays) > usualDays {
                return ("本周去了 \(currentDays) 天「\(name)」", "过去四周同期通常约 \(usualText) 天。")
            } else if currentDays == 0 {
                return ("本周还没去「\(name)」", "过去四周同期通常约 \(usualText) 天。")
            } else {
                return ("本周只去了 \(currentDays) 天「\(name)」", "比过去四周同期（约 \(usualText) 天）少。")
            }

        case let .dormantPlace(place, weeksSinceLast, totalDays, lastVisitedAt):
            let name = resolvedPlaceName(for: place)
            let lastDate = lastVisitedAt.formatted(.dateTime.month().day())
            return ("已经 \(weeksSinceLast) 周没去「\(name)」", "此前共去过 \(totalDays) 天，上次是 \(lastDate)。")

        case let .routineShift(day, kind, time, baselineHour, deltaMinutes):
            let dayText = shortDayLabel(day)
            let timeText = time.formatted(date: .omitted, time: .shortened)
            let baselineText = formattedClockHour(baselineHour)
            let diffText = routeDuration(TimeInterval(abs(deltaMinutes) * 60))
            switch kind {
            case .arrival:
                return ("\(dayText) \(timeText) 才到家", "比近期平时（约 \(baselineText)）晚了约 \(diffText)。")
            case .departure:
                let relation = deltaMinutes < 0 ? "早" : "晚"
                return ("\(dayText) \(timeText) 出门", "比近期平时（约 \(baselineText)）\(relation)了约 \(diffText)。")
            }

        case let .commuteChange(change):
            let faster = change.average < change.previousAverage
            let diffText = routeDuration(abs(change.average - change.previousAverage))
            let routeText = shortPatternTitle(change.pattern)
            return (
                "通勤\(faster ? "快" : "慢")了 \(diffText)",
                "\(routeText)本期 \(change.sampleCount) 次平均 \(routeDuration(change.average))，上期 \(routeDuration(change.previousAverage))。"
            )

        case let .frequentRouteChange(pattern, average, previousAverage, sampleCount, fastest):
            let faster = average < previousAverage
            let diffText = routeDuration(abs(average - previousAverage))
            let routeText = shortPatternTitle(pattern)
            return (
                "「\(routeText)」变\(faster ? "快" : "慢")了 \(diffText)",
                "本期 \(sampleCount) 次平均 \(routeDuration(average))，上期 \(routeDuration(previousAverage))，最快 \(routeDuration(fastest))。"
            )

        case let .homeShareShift(currentShare, previousShare):
            let pct = currentShare.formatted(.percent.precision(.fractionLength(0)))
            let diff = abs(currentShare - previousShare).formatted(.percent.precision(.fractionLength(0)))
            if currentShare > previousShare {
                return ("本期在家时间占 \(pct)", "比前 30 天多出 \(diff)。")
            } else {
                return ("本期外出时间明显增多", "在家时间占 \(pct)，比前 30 天少了 \(diff)。")
            }

        case let .workoutChange(currentCount, previousCount, currentDuration, hasUnallocatedBoundary, _):
            let delta = currentCount - previousCount
            let durationPrefix: String
            if currentDuration > 0 {
                durationPrefix = hasUnallocatedBoundary
                    ? "已知时长 \(routeDuration(currentDuration))（另含跨期训练），"
                    : "累计 \(routeDuration(currentDuration))，"
            } else if hasUnallocatedBoundary {
                durationPrefix = "含跨期训练（仅提供全程时长），"
            } else {
                durationPrefix = ""
            }
            if delta > 0 {
                let tail = previousCount == 0
                    ? "\(durationPrefix)上期无训练。"
                    : "\(durationPrefix)比上期同期多 \(delta) 次。"
                return ("本期完成 \(currentCount) 次训练", tail)
            } else {
                let tail = currentCount == 0
                    ? "上期同期完成了 \(previousCount) 次训练。"
                    : "\(durationPrefix)比上期同期少 \(abs(delta)) 次。"
                return ("本期训练减少到 \(currentCount) 次", tail)
            }

        case let .workoutDrought(priorFourWeekCount):
            return ("近两周还没有训练记录", "此前四周共完成了 \(priorFourWeekCount) 次训练。")

        case let .distanceRecord(day, meters, movingDuration, _):
            let dayText = shortDayLabel(day)
            return ("\(dayText)是近 3 个月最远的一天", "累计移动 \(routeDistance(meters))，耗时 \(routeDuration(movingDuration))。")

        case let .newPlaces(count, featured):
            let name = resolvedPlaceName(for: featured)
            if count == 1 {
                return ("首次去了「\(name)」", "本期新探索的地点。")
            } else {
                return ("本期去了 \(count) 个新地点", "包括首次到访的「\(name)」等。")
            }

        case let .activeTravelShare(share, activeMeters, totalMeters):
            let pct = share.formatted(.percent.precision(.fractionLength(0)))
            return ("步行与骑行占总里程 \(pct)", "主动出行 \(routeDistance(activeMeters))，总移动 \(routeDistance(totalMeters))。")
        }
    }

    private func shortDayLabel(_ day: Date) -> String {
        let daysAgo = calendar.dateComponents([.day], from: calendar.startOfDay(for: day), to: calendar.startOfDay(for: now)).day ?? 99
        if daysAgo == 0 { return "今天" }
        if daysAgo == 1 { return "昨天" }
        if (0..<7).contains(daysAgo) {
            return day.formatted(.dateTime.weekday(.abbreviated))
        }
        return day.formatted(.dateTime.month().day())
    }

    private func resolvedPlaceName(for place: RoutePlace) -> String {
        place.visitName ?? resolver.label(near: place.coordinate, names: names) ?? "停留地点"
    }

    private func shortPatternTitle(_ pattern: RouteBehavior.RoutePattern) -> String {
        let start = pattern.startName ?? resolver.label(near: pattern.start, names: names) ?? "起点"
        let end = pattern.endName ?? resolver.label(near: pattern.end, names: names) ?? "终点"
        return "\(start) → \(end)"
    }

    // MARK: - Workouts

    @ViewBuilder
    private func workoutSection(_ periodInsights: PeriodInsights) -> some View {
        if health.connected {
            analyticsCard("运动与活跃") {
                if let error = health.readError {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        HStack(spacing: 10) {
                            Button("重试") {
                                Task { await health.refresh() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(health.busy)
                            if health.busy {
                                ProgressView()
                            }
                        }
                    }
                } else if !health.hasLoaded || (health.busy && periodInsights.workouts == nil) {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在读取训练")
                            .font(.subheadline)
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    }
                } else if let workouts = periodInsights.workouts {
                    if workouts.hasAnyActivity {
                        let metricLayout = textSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
                        metricLayout {
                            periodMetric(
                                "训练次数",
                                value: "\(workouts.count) 次",
                                current: Double(workouts.count),
                                previous: Double(workouts.previousCount),
                                showChange: workouts.hasComparablePrevious
                            )
                            VStack(alignment: .leading, spacing: 6) {
                                Text("训练时长").font(.subheadline).foregroundStyle(DesignSystem.Colors.inkSecondary)
                                if workouts.duration > 0 {
                                    Text(routeDuration(workouts.duration))
                                        .font(DesignSystem.Typography.numeric(.title2, weight: .bold))
                                        .foregroundStyle(DesignSystem.Colors.ink)
                                    Text(workouts.unallocatedBoundaryCount > 0
                                         ? "活跃 \(workouts.activeDays) 天 · 另含 \(workouts.unallocatedBoundaryCount) 次跨期训练（仅提供全程时长）"
                                         : "活跃 \(workouts.activeDays) 天")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                } else if workouts.unallocatedBoundaryCount > 0 {
                                    Text("全程 \(routeDuration(workouts.unallocatedBoundaryFullDuration))")
                                        .font(DesignSystem.Typography.numeric(.title3, weight: .bold))
                                        .foregroundStyle(DesignSystem.Colors.ink)
                                    Text("活跃 \(workouts.activeDays) 天 · 跨期训练仅提供全程时长")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                } else {
                                    Text(routeDuration(0))
                                        .font(DesignSystem.Typography.numeric(.title2, weight: .bold))
                                        .foregroundStyle(DesignSystem.Colors.ink)
                                    Text("活跃 \(workouts.activeDays) 天")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if !workouts.activities.isEmpty {
                            let maxDuration = workouts.activities.map(\.duration).max() ?? 0
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(workouts.activities) { item in
                                    let detail = workoutActivityDetail(item)
                                    VStack(alignment: .leading, spacing: 4) {
                                        ViewThatFits(in: .horizontal) {
                                            HStack {
                                                Label(item.title, systemImage: item.symbol)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(DesignSystem.Colors.ink)
                                                Spacer(minLength: 8)
                                                Text(detail)
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                            }
                                            VStack(alignment: .leading, spacing: 2) {
                                                Label(item.title, systemImage: item.symbol)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(DesignSystem.Colors.ink)
                                                Text(detail)
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                            }
                                        }
                                        if maxDuration > 0 && item.duration > 0 {
                                            GeometryReader { geometry in
                                                Capsule().fill(Color.primary.opacity(0.08))
                                                    .overlay(alignment: .leading) {
                                                        Capsule().fill(DesignSystem.Colors.exercise)
                                                            .frame(width: geometry.size.width * item.duration / maxDuration)
                                                    }
                                            }
                                            .frame(height: 6)
                                            .accessibilityHidden(true)
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                            .padding(.top, 2)
                        }
                    } else {
                        Text("本期暂无体能训练")
                            .font(.subheadline)
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    }
                }

                if periodInsights.activeTravelMeters >= 500 {
                    Divider().overlay(DesignSystem.Colors.hairline)
                    HStack(spacing: 8) {
                        Label("步行与骑行", systemImage: "figure.walk")
                            .font(.subheadline)
                            .foregroundStyle(DesignSystem.Colors.walk)
                        Spacer(minLength: 8)
                        let shareText = periodInsights.totalMovingMeters > 0
                            ? "（占 \((periodInsights.activeTravelMeters / periodInsights.totalMovingMeters).formatted(.percent.precision(.fractionLength(0))))）"
                            : ""
                        Text("\(routeDistance(periodInsights.activeTravelMeters))\(shareText)")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(DesignSystem.Colors.ink)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .accessibilityIdentifier("analytics-workouts")
        }
    }

    private func workoutActivityDetail(_ item: WorkoutPeriodSummary.ActivityStat) -> String {
        let prefix = item.count > 0 ? "\(item.count) 次 · " : ""
        if item.duration > 0 && item.unallocatedBoundaryCount > 0 {
            return "\(prefix)\(routeDuration(item.duration)) · 另含跨期全程 \(routeDuration(item.unallocatedBoundaryFullDuration))"
        }
        if item.unallocatedBoundaryCount > 0 {
            return "\(prefix)跨期训练 · 全程 \(routeDuration(item.unallocatedBoundaryFullDuration))"
        }
        return "\(prefix)\(routeDuration(item.duration))"
    }

    // MARK: - Weekday vs Weekend

    private func weekdayWeekendCard(_ comparison: WeekdayWeekendComparison) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return analyticsCard("工作日与周末") {
            layout {
                rhythmColumn(title: "工作日", bucket: comparison.weekday, tint: DesignSystem.Colors.work)
                if !textSize.isAccessibilitySize {
                    Divider().overlay(DesignSystem.Colors.hairline)
                }
                rhythmColumn(title: "周末", bucket: comparison.weekend, tint: DesignSystem.Colors.leisure)
            }
        }
    }

    private func rhythmColumn(title: String, bucket: WeekdayWeekendComparison.Bucket, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
                Text("\(title) · \(bucket.observedDays) 天")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
            Text("日均 \(routeDistance(bucket.averageDistanceMeters))")
                .font(DesignSystem.Typography.numeric(.headline, weight: .bold))
                .foregroundStyle(DesignSystem.Colors.ink)
            Text("移动 \(routeDuration(bucket.averageMovingDuration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
            if let dep = bucket.averageDepartureHour {
                Text("出门约 \(formattedClockHour(dep))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
            if let ret = bucket.averageReturnHour {
                Text("到家约 \(formattedClockHour(ret))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Work Place Labeling Prompt

    private func workPlacePromptCard(_ candidates: [RoutePlace]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Label("标注工作地点", systemImage: PlaceCategory.work.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                    Text("标注后可分析工作时间与通勤变化")
                        .font(.caption)
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
                Spacer(minLength: 8)
                Button {
                    dismissedWorkPrompt = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.inkTertiary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("暂时关闭工作地点提示")
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(candidates) { place in
                    Button {
                        namingTarget = PlaceNamingTarget(
                            title: "标注工作地点",
                            coordinate: place.coordinate,
                            suggestedCategory: .work
                        )
                    } label: {
                        HStack {
                            Text(resolvedPlaceName(for: place))
                                .font(.subheadline)
                                .foregroundStyle(DesignSystem.Colors.ink)
                            Spacer(minLength: 8)
                            Text("设为工作")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.brand)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minHeight: 40)
                        .background(RouteStyle.page, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .surfaceCard(padding: 14)
        .modifier(ItineraryPlaceNames(additional: candidates.filter { $0.visitName == nil }.map { StoredCoordinate($0.coordinate) }))
    }

    // MARK: - Weekly Visits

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

    // MARK: - Advanced Analysis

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
    private func advancedAnalysis(_ report: RouteAnalysisReport, range: ClosedRange<Date>) -> some View {
        let comparable = report.behavior?.patterns.filter { $0.shorterDepartureWindow != nil } ?? []
        let routine = report.behavior?.routine ?? []
        let frequentRoutes = report.insights.routes
        let departureCounts = summary.map { RouteAnalytics.departureHours(in: $0, range: range, calendar: calendar, now: now) } ?? []
        let totalDepartures = departureCounts.reduce(0, +)
        let hasCoverage = (report.analytics.sensorDuration > 0 || report.analytics.trackedDuration > 0) && report.analytics.elapsedDuration > 0
        if hasCoverage || !frequentRoutes.isEmpty || totalDepartures >= 5 || !comparable.isEmpty || !routine.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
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
                    if !frequentRoutes.isEmpty { frequentRoutesSection(frequentRoutes) }
                    if totalDepartures >= 5 { departureHeatmapSection(counts: departureCounts) }
                    if !comparable.isEmpty { travelEfficiency(comparable) }
                    if !routine.isEmpty { homeRoutine(routine) }
                }
            }
            .routeCard()
        }
    }

    private func frequentRoutesSection(_ routes: [RouteInsights.FrequentRoute]) -> some View {
        analyticsSection("常走路线") {
            ForEach(Array(routes.enumerated()), id: \.element.id) { index, item in
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Text(patternTitle(item.pattern, index: index))
                                .font(.subheadline.weight(.medium))
                            Spacer(minLength: 8)
                            Text("\(item.count) 次")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(DesignSystem.Colors.brand)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(patternTitle(item.pattern, index: index))
                                .font(.subheadline.weight(.medium))
                            Text("\(item.count) 次")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(DesignSystem.Colors.brand)
                        }
                    }
                    Text("平均 \(routeDuration(item.average)) · 最快 \(routeDuration(item.fastest)) – 最慢 \(routeDuration(item.slowest))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func departureHeatmapSection(counts: [Int]) -> some View {
        let maxCount = counts.max() ?? 1
        let peakHour = counts.enumerated().max { $0.element < $1.element }?.offset ?? 0
        return analyticsSection("出发时段") {
            HStack {
                Text("\(clockHour(peakHour)) 最常出发")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.brand)
                Spacer()
            }

            HStack(spacing: 3) {
                ForEach(0..<24, id: \.self) { hour in
                    let value = counts[hour]
                    let intensity = value > 0 ? (0.18 + Double(value) / Double(maxCount) * 0.82) : 0
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(value > 0 ? DesignSystem.Colors.brandFill.opacity(intensity) : DesignSystem.Colors.hairline)
                        .frame(height: 24)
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
    }

    // MARK: - Distance & Duration

    private func comparison(_ days: [RouteReviewDay], range: ClosedRange<Date>) -> some View {
        let spanDays = max(1, (calendar.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day ?? 0) + 1)
        let previousStart: Date
        switch period {
        case .week: previousStart = calendar.date(byAdding: .weekOfYear, value: -1, to: range.lowerBound) ?? range.lowerBound
        case .month: previousStart = calendar.date(byAdding: .month, value: -1, to: range.lowerBound) ?? range.lowerBound
        case .threeMonths, .custom:
            previousStart = calendar.date(byAdding: .day, value: -spanDays, to: range.lowerBound) ?? range.lowerBound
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
        let useWeeklyBars = spanDays > 62
        let stackedBars = useWeeklyBars
            ? weeklyStackedBars(days: days, range: range)
            : dailyStackedBars(days: days, range: range)
        let crossMonth = !calendar.isDate(range.lowerBound, equalTo: range.upperBound, toGranularity: .month)
        let maxBarKm = Dictionary(grouping: stackedBars, by: \.date).values
            .map { $0.reduce(0.0) { $0 + $1.kilometers } }
            .max() ?? 0
        let modeTotals = days.flatMap(\.moves).reduce(into: [TravelMode: TimeInterval]()) { $0[$1.mode, default: 0] += $1.duration }
        let activeModes = TravelMode.allCases.filter { $0 != .stationary && modeTotals[$0, default: 0] > 0 }
        let totalModeDuration = activeModes.reduce(0) { $0 + modeTotals[$1, default: 0] }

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
                let xUnit: Calendar.Component = useWeeklyBars ? .weekOfYear : .day
                let strideCount = useWeeklyBars ? max(1, (spanDays / 7 + 3) / 4) : (period == .week ? 1 : max(1, (spanDays + 5) / 6))
                let xFormat: Date.FormatStyle = period == .week
                    ? .dateTime.weekday(.narrow)
                    : (crossMonth || useWeeklyBars ? .dateTime.month().day() : .dateTime.day())
                Chart(stackedBars) { item in
                    BarMark(
                        x: .value("日期", item.date, unit: xUnit),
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
                    AxisMarks(values: .stride(by: xUnit, count: strideCount)) { _ in
                        AxisValueLabel(format: xFormat)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let km = value.as(Double.self) {
                                let formatted = km.formatted(.number.precision(.fractionLength(maxBarKm < 2 ? 1 : 0)))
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
            if totalModeDuration > 0 {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), alignment: .leading)], alignment: .leading, spacing: 6) {
                    ForEach(activeModes, id: \.self) { mode in
                        let share = (modeTotals[mode, default: 0] / totalModeDuration).formatted(.percent.precision(.fractionLength(0)))
                        Label("\(mode.recordedTitle) \(share)", systemImage: mode.symbol)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(mode.mapColor)
                    }
                }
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

    private func weeklyStackedBars(days: [RouteReviewDay], range: ClosedRange<Date>) -> [DailyModeBar] {
        guard !days.isEmpty else { return [] }
        let modes: [TravelMode] = [.walking, .cycling, .automotive, .unknown]
        var totals: [Date: [TravelMode: Double]] = [:]
        for day in days where range.contains(day.date) {
            let weekStart = calendar.dateInterval(of: .weekOfYear, for: day.date)?.start ?? calendar.startOfDay(for: day.date)
            for move in day.entries.flatMap(\.moves) where move.distanceMeters > 0 {
                totals[weekStart, default: [:]][move.mode, default: 0] += move.distanceMeters / 1_000
            }
        }
        var result: [DailyModeBar] = []
        for weekStart in totals.keys.sorted() {
            for mode in modes {
                if let km = totals[weekStart]?[mode], km > 0 {
                    result.append(DailyModeBar(id: "w-\(weekStart.timeIntervalSince1970)-\(mode.rawValue)", date: weekStart, mode: mode, kilometers: km))
                }
            }
        }
        return result
    }

    // MARK: - Time Allocation & Routine

    @ViewBuilder
    private func timeAllocationCard(analytics: RouteAnalytics, routine: [RouteBehavior.RoutinePoint]) -> some View {
        let slices = analytics.allocation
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
                    let awayShare = hasHome ? analytics.awayFromHomeShare : nil
                    let totalParts = routeDurationParts(total)
                    let centerValue = awayShare.map { $0.formatted(.percent.precision(.fractionLength(0))) }
                        ?? "\(totalParts.value)\(totalParts.unit)"
                    let centerCaption = awayShare != nil
                        ? "不在家"
                        : (analytics.awayFromHomeShare == nil ? "已观测" : "已记录")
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
                                .foregroundStyle(allocationColor(for: slice.group))
                                .cornerRadius(3)
                            }
                            .frame(height: 120)
                            .accessibilityHidden(true)

                            VStack(spacing: 1) {
                                Text(centerValue)
                                    .font(DesignSystem.Typography.numeric(.headline, weight: .bold))
                                    .foregroundStyle(DesignSystem.Colors.ink)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Text(centerCaption)
                                    .font(.caption2)
                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        }

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                            ForEach(slices) { slice in
                                HStack(spacing: 5) {
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(allocationColor(for: slice.group))
                                        .frame(width: 8, height: 8)
                                        .accessibilityHidden(true)
                                    Text("\(slice.group.rawValue) \((slice.seconds / total).formatted(.percent.precision(.fractionLength(0))))")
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
                        if let avg = PeriodInsights.circularMeanHour(departures) {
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
                        if let avg = PeriodInsights.circularMeanHour(returns) {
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

    private func allocationColor(for group: RouteAnalytics.AllocationGroup) -> Color {
        switch group {
        case .home: DesignSystem.Colors.home
        case .work: DesignSystem.Colors.work
        case .away: DesignSystem.Colors.leisure
        case .moving: DesignSystem.Colors.drive
        case .unclassified: DesignSystem.Colors.unknown
        }
    }

    private func formattedClockHour(_ hours: Double) -> String {
        let normalized = ((hours.truncatingRemainder(dividingBy: 24)) + 24).truncatingRemainder(dividingBy: 24)
        let totalMinutes = Int((normalized * 60).rounded()) % (24 * 60)
        return String(format: "%02d:%02d", totalMinutes / 60, totalMinutes % 60)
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

    // MARK: - Places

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
            Picker("排行方式", selection: $rank) {
                ForEach(RouteAnalytics.PlaceRanking.allCases) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("analytics-ranking")
            .frame(minHeight: 44)
            ForEach(top) { item in
                let coordinate = item.place.coordinate
                let title = item.place.visitName ?? resolver.label(near: coordinate, names: names) ?? "停留地点 \(report.placeNumbers[item.id, default: 1])"
                NavigationLink {
                    RoutePlaceReviewView(place: item.place, days: review.days)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        let visits = "\(item.visits) 次到访"
                        let duration = routeDuration(item.seconds)
                        let value = rank == .visits ? Double(item.visits) : item.seconds
                        let name = Text(title).font(.subheadline.weight(.medium)).foregroundStyle(DesignSystem.Colors.ink)
                        let metric = Text(rank == .visits ? visits : duration)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(DesignSystem.Colors.ink)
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
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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
