import Charts
import CoreLocation
import SwiftData
import SwiftUI

struct InsightsTabView: View {
    let review: RouteReview?
    let summary: RouteSummary?
    let archiveFailed: Bool
    let retry: () -> Void
    let openToday: () -> Void

    var body: some View {
        Group {
            if let review {
                AnalyticsView(summary: summary, review: review, openToday: openToday)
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
    var openToday: (() -> Void)? = nil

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
    @State private var selectedPattern: PersistentIdentifier?
    @State private var namingTarget: PlaceNamingTarget?
    @State private var showsNewPlaces = false
    @State private var worker = RouteAnalysisWorker()
    @State private var projected: (id: UUID, metrics: [InsightDayMetric])?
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
        let scope = summary.flatMap { summary -> RouteAnalysisRequest.Scope? in
            guard let projected, projected.id == review.id else { return nil }
            return RouteAnalysisRequest.Scope(
                summaryID: summary.id,
                placesRevision: places.revision,
                calendar: calendar,
                range: range,
                periodKind: period.kind,
                dayMetrics: projected.metrics,
                workouts: workoutSamples(in: range),
                healthConnected: health.isReady
            )
        }
        let isActive = scenePhase == .active
        let request = isActive ? scope.map { RouteAnalysisRequest(scope: $0, now: now) } : nil
        let clock = isActive ? ClockRequest(calendar: calendar, range: range) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                periodSelector
                Text(rangeLabel(range) + (range.contains(calendar.startOfDay(for: now)) ? " · 截至今天" : ""))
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
                        let newPlaces = placesDiscovered(in: range)
                        let hasRoutes = data.trackedDuration > 0 || report.periodInsights.totalMovingMeters > 0
                        let workouts = report.periodInsights.workouts
                        let highlights = highlights(for: report, range: range)
                        if hasRoutes {
                            if !places.hasCategory(.work), !dismissedWorkPrompt,
                               let candidate = report.periodInsights.workPlaceCandidates.first {
                                workPlacePromptBanner(candidate)
                            }
                            summaryStrip(
                                days: days, newPlacesCount: newPlaces.count, analytics: data,
                                periodInsights: report.periodInsights, places: places,
                                showFootprint: !highlights.stories.contains(where: \.includesFootprint)
                            )
                        }
                        findingsSection(highlights)
                        if !hasRoutes && workouts?.hasAnyActivity != true && (!health.connected || health.isReady) {
                            emptyPeriod(range: range, recent: report.periodInsights.recentRecordedDay)
                        } else {
                            travelAndWorkoutSection(
                                days: days, range: range,
                                comparison: report.periodInsights.travelComparison,
                                periodInsights: report.periodInsights
                            )
                            if !hasRoutes && workouts?.hasAnyActivity == true {
                                Text("本期只有训练记录，暂无行程可供分析。")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            rhythmSection(
                                analytics: data,
                                routine: report.behavior?.routine ?? [],
                                routineRegularity: report.periodInsights.routineRegularity,
                                weekdayWeekend: report.periodInsights.weekdayWeekend
                            )
                            advancedAnalysis(report, range: range)
                        }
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
        .sheet(isPresented: $showsNewPlaces) {
            NewPlacesSheet(places: placesDiscovered(in: range), days: review.days)
        }
        .task(id: review.id) {
            let id = review.id
            guard projected?.id != id,
                  let metrics = await worker.metrics(for: review.days), !Task.isCancelled else { return }
            projected = (id, metrics)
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

    private func placesDiscovered(in range: ClosedRange<Date>) -> [RoutePlace] {
        let end = min(now, calendar.dateInterval(of: .day, for: range.upperBound)?.end ?? now)
        return review.places.filter { place in
            guard let start = place.visits.first?.startedAt else { return false }
            return range.lowerBound <= start && start < end
        }
    }

    private func emptyPeriod(range: ClosedRange<Date>, recent: Date?) -> some View {
        return VStack(alignment: .leading, spacing: 8) {
            Label(health.connected ? "这段时间暂无行程或训练记录" : "这段时间暂无行程记录", systemImage: "calendar")
                .font(.headline)
                .accessibilityIdentifier("analytics-empty-state")
            if let recent, !range.contains(calendar.startOfDay(for: recent)),
               let week = calendar.dateInterval(of: .weekOfYear, for: recent) {
                Button("查看最近有记录的一周") {
                    start = week.start
                    end = calendar.startOfDay(for: week.end.addingTimeInterval(-1))
                    period = .custom
                }
                .frame(minHeight: 44)
            } else if let openToday {
                Text("开始记录行程后，这里会展示你的出行变化。")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("前往今天", action: openToday).frame(minHeight: 44)
            } else {
                Text("可以切换统计周期查看其他日期。").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard(padding: 16)
    }

    // MARK: - Work Place Prompt Banner

    private func workPlacePromptBanner(_ candidate: RoutePlace) -> some View {
        let placeName = resolvedPlaceName(for: candidate)
        let labelButton = Button {
            namingTarget = PlaceNamingTarget(
                title: "标注工作地点",
                coordinate: candidate.coordinate,
                suggestedCategory: .work
            )
        } label: {
            Text("标注")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.brand)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(DesignSystem.Colors.brandSoft, in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("insights-work-prompt-label")

        let dismissButton = Button {
            dismissedWorkPrompt = true
        } label: {
            Image(systemName: "xmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.inkTertiary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("暂时关闭工作地点提示")
        .buttonStyle(.plain)
        .accessibilityIdentifier("insights-work-prompt-dismiss")

        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))

        return layout {
            HStack(spacing: 8) {
                Image(systemName: PlaceCategory.work.symbol)
                    .font(.subheadline)
                    .foregroundStyle(DesignSystem.Colors.work)
                    .accessibilityHidden(true)
                Text("常在「\(placeName)」停留，设为工作地点？")
                    .font(.caption)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !textSize.isAccessibilitySize {
                Spacer(minLength: 4)
            }
            HStack(spacing: 4) {
                labelButton
                dismissButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignSystem.Colors.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("insights-work-prompt")
        .modifier(ItineraryPlaceNames(additional: candidate.visitName == nil ? [StoredCoordinate(candidate.coordinate)] : []))
    }

    // MARK: - Summary Strip

    private func summaryStrip(
        days: [RouteReviewDay],
        newPlacesCount: Int,
        analytics: RouteAnalytics,
        periodInsights: PeriodInsights,
        places: RoutePlaceSnapshot,
        showFootprint: Bool
    ) -> some View {
        let totalDistance = days.reduce(0) { $0 + $1.movingDistanceMeters }
        let totalMovingDuration = days.reduce(0) { $0 + $1.movingDuration }
        let columns = textSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

        var footprintUnnamed: [StoredCoordinate] = []
        if showFootprint, let footprint = periodInsights.footprint {
            if footprint.farthestPlace.visitName == nil {
                footprintUnnamed.append(StoredCoordinate(footprint.farthestPlace.coordinate))
            }
            if !footprint.usesHomeAnchor, let anchorPlace = footprint.anchorPlace, anchorPlace.visitName == nil {
                footprintUnnamed.append(StoredCoordinate(anchorPlace.coordinate))
            }
        }

        return VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                if totalDistance > 0 {
                    summaryCell(title: "总里程", value: routeDistance(totalDistance),
                                detail: "有移动记录 \(days.filter { $0.movingDistanceMeters > 0 }.count) 天", showsChevron: false)
                    summaryCell(title: "移动时长", value: routeDuration(totalMovingDuration),
                                detail: "按行程记录", showsChevron: false)
                } else {
                    summaryCell(title: "已记录时长", value: routeDuration(analytics.trackedDuration),
                                detail: "含停留和未分类时段", showsChevron: false)
                }

                Group {
                    if newPlacesCount > 0 {
                        Button {
                            showsNewPlaces = true
                        } label: {
                            summaryCell(title: "首次记录的地点", value: "\(newPlacesCount) 个", detail: "查看清单", showsChevron: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("analytics-new-places-button")
                    } else {
                        summaryCell(title: "首次记录的地点", value: "0 个", detail: "本期暂无", showsChevron: false)
                    }
                }

                if health.connected {
                    workoutSummaryCell(periodInsights.workouts)
                } else if places.hasCategory(.home) {
                    let count = analytics.outingDays
                    let detail = count > 0 && totalDistance > 0
                        ? "外出日均 \(routeDistance(totalDistance / Double(count)))"
                        : "按移动和家外停留统计"
                    summaryCell(title: "外出天数", value: "\(count) 天", detail: detail, showsChevron: false)
                } else if totalDistance > 0 {
                    summaryCell(title: "有记录天数", value: "\(analytics.rhythm.recordedDays.count) 天",
                                detail: "标注家后可看外出天数", showsChevron: false)
                }
                if totalDistance == 0 {
                    summaryCell(title: "有记录天数", value: "\(analytics.rhythm.recordedDays.count) 天",
                                detail: "暂无移动轨迹", showsChevron: false)
                }
            }

            if totalDistance > 0 {
                comparisonDetails(periodInsights.travelComparison)
            }

            if showFootprint, let footprint = periodInsights.footprint {
                Divider().overlay(DesignSystem.Colors.hairline)
                footprintSummaryRow(footprint)
            }
        }
        .surfaceCard(padding: 16)
        .modifier(ItineraryPlaceNames(additional: footprintUnnamed))
    }

    private func footprintSummaryRow(_ footprint: ActivityFootprint) -> some View {
        let radiusText = routeDistance(footprint.p90RadiusMeters)
        let farthestText = routeDistance(footprint.farthestMeters)
        let farthestName = resolvedPlaceName(for: footprint.farthestPlace)
        let center = footprint.usesHomeAnchor
            ? "家"
            : "「\(footprint.anchorPlace.map(resolvedPlaceName(for:)) ?? "主要停留点")」"
        let enoughVisits = footprint.nonAnchorVisitCount >= 3 && footprint.nonAnchorPlaceCount > 1
        let primaryText = enoughVisits
            ? "九成到访在距\(center) \(radiusText) 内"
            : "最远足迹距\(center) \(farthestText)"
        let secondaryText = enoughVisits
            ? "最远到「\(farthestName)」，相距 \(farthestText)"
            : "\(shortDayLabel(footprint.farthestDay))到访「\(farthestName)」"

        return NavigationLink {
            RoutePlaceReviewView(place: footprint.farthestPlace, days: review.days)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "circle.dashed")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.brand)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(primaryText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.ink)
                    Text(secondaryText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.inkTertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(primaryText)，\(secondaryText)")
        .accessibilityIdentifier("analytics-footprint-row")
    }

    @ViewBuilder
    private func workoutSummaryCell(_ workouts: WorkoutPeriodSummary?) -> some View {
        if health.readError != nil {
            summaryCell(title: "运动训练", value: "读取失败", detail: "可在下方重试", showsChevron: false)
        } else if !health.hasLoaded {
            summaryCell(title: "运动训练", value: "读取中…", detail: "正在同步健康数据", showsChevron: false)
        } else if let workouts {
            let detail = workouts.duration > 0
                ? routeDuration(workouts.duration)
                : (workouts.unallocatedBoundaryCount > 0 ? "含跨期训练" : (workouts.activeDays > 0 ? "活跃 \(workouts.activeDays) 天" : "本期暂无"))
            summaryCell(title: "运动训练", value: "\(workouts.count) 次", detail: detail, showsChevron: false)
        } else {
            summaryCell(title: "运动训练", value: "0 次", detail: "本期暂无", showsChevron: false)
        }
    }

    private func summaryCell(title: String, value: String, detail: String, showsChevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.inkTertiary)
                        .accessibilityHidden(true)
                }
            }
            Text(value)
                .font(DesignSystem.Typography.numeric(.title2, weight: .bold))
                .foregroundStyle(DesignSystem.Colors.ink)
            Text(detail)
                .font(.caption.monospacedDigit())
                .foregroundStyle(showsChevron ? DesignSystem.Colors.brand : DesignSystem.Colors.inkSecondary)
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    // MARK: - Findings

    private struct Highlights {
        let memory: WeeklyMemory?
        let activity: String?
        let stories: [InsightStory]
    }

    private func highlights(for report: RouteAnalysisReport, range: ClosedRange<Date>) -> Highlights {
        let memory = period == .week ? summary.flatMap {
            WeeklyMemory.make(anchor: range.lowerBound, days: review.days, places: $0.places,
                              health: health, calendar: calendar, names: names, resolver: resolver, now: now)
        } : nil
        let activity = healthResult.flatMap { $0.0 == healthRequest ? $0.1 : nil }
        let limit = max(0, 4 - (memory == nil ? 0 : 1) - (activity == nil ? 0 : 1))
        let grouped = InsightStory.grouped(report.periodInsights.findings, calendar: calendar)
        return Highlights(memory: memory, activity: activity, stories: Array(grouped.prefix(limit)))
    }

    @ViewBuilder
    private func findingsSection(_ highlights: Highlights) -> some View {
        let memory = highlights.memory
        let activity = highlights.activity
        let findings = highlights.stories
        if memory != nil || activity != nil || !findings.isEmpty {
            let memoryUnnamed = (memory?.place).flatMap { $0.visitName == nil ? StoredCoordinate($0.coordinate) : nil }
            let unnamed = (memoryUnnamed.map { [$0] } ?? []) + findings.flatMap {
                $0.main.unnamedCoordinates + ($0.excursion?.unnamedCoordinates ?? [])
            }
            analyticsCard("本期值得注意") {
                VStack(alignment: .leading, spacing: 0) {
                    if let memory {
                        NavigationLink {
                            RoutePlaceReviewView(place: memory.place, days: review.days)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(memory.title(at: resolvedPlaceName(for: memory.place)))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(DesignSystem.Colors.ink)
                                Text(memory.dates.map { $0.formatted(.dateTime.month().day()) }.joined(separator: " · "))
                                    .font(.footnote)
                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("weekly-memory")
                        if activity != nil || !findings.isEmpty {
                            Divider()
                                .overlay(DesignSystem.Colors.hairline)
                                .padding(.vertical, 8)
                        }
                    }
                    if let activity {
                        Text(activity)
                            .font(.subheadline)
                            .foregroundStyle(DesignSystem.Colors.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("activity-finding")
                        if !findings.isEmpty {
                            Divider()
                                .overlay(DesignSystem.Colors.hairline)
                                .padding(.vertical, 8)
                        }
                    }
                    ForEach(Array(findings.enumerated()), id: \.element.id) { index, finding in
                        findingRow(finding.main, excursion: finding.excursion)
                        if case let .place(place) = finding.excursion?.destination {
                            NavigationLink {
                                RoutePlaceReviewView(place: place, days: review.days)
                            } label: {
                                Label("查看最远地点的到访记录", systemImage: "mappin.and.ellipse")
                                    .font(.footnote.weight(.medium))
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(DesignSystem.Colors.brand)
                            .padding(.leading, 42)
                            .accessibilityIdentifier("analytics-excursion-place")
                        }
                        if index < findings.count - 1 {
                            Divider()
                                .overlay(DesignSystem.Colors.hairline)
                                .padding(.vertical, 8)
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("analytics-findings")
            .modifier(ItineraryPlaceNames(additional: unnamed))
        }
    }

    @ViewBuilder
    private func findingRow(_ finding: InsightFinding, excursion: InsightFinding?) -> some View {
        let copy = formattedFinding(finding)
        let detail = excursion.map { formattedFinding($0).detail + copy.detail } ?? copy.detail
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
                Text(detail)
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
        case let .visitFrequency(place, currentDays, usualDays, periodKind, referencePeriods, isFullPeriod):
            let name = resolvedPlaceName(for: place)
            let usualText = usualDays.formatted(.number.precision(.fractionLength(0...1)))
            let periodLabel = periodKind == .threeMonths ? "近 3 个月" : period.label(hasAnchor: anchor != nil)
            let suffix = isFullPeriod ? "" : "同期"
            let baseline: String
            switch periodKind {
            case .week where referencePeriods == 4:
                baseline = "过去四周同期的中位数"
            case .week:
                baseline = referencePeriods == 2 ? "前两周的平均值" : "上周"
            case .month:
                baseline = referencePeriods == 2 ? "前两个月\(suffix)平均折合" : "上月\(suffix)折合"
            case .threeMonths, .custom:
                baseline = referencePeriods == 2 ? "前两期\(suffix)平均" : "上期\(suffix)"
            }
            let detail = "\(baseline)约 \(usualText) 天。"
            if currentDays == 0 {
                return ("\(periodLabel)没有「\(name)」的到访记录", detail)
            }
            let change = Double(currentDays) > usualDays ? "去了" : "只去了"
            return ("\(periodLabel)\(change) \(currentDays) 天「\(name)」", detail)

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

        case let .lateReturnStreak(startDay, endDay, days, baselineHour):
            let spanText = "\(shortDayLabel(startDay))至\(shortDayLabel(endDay))"
            let baselineText = formattedClockHour(baselineHour)
            return ("连续 \(days) 天较晚到家", "\(spanText)均比近期平时（约 \(baselineText)）晚至少 1 小时。")

        case let .routineRegularity(kind, iqrMinutes, previousIQRMinutes, sampleCount):
            let kindName = kind == .departure ? "出门" : "到家"
            let iqrText = routeDuration(TimeInterval(iqrMinutes * 60))
            if let previous = previousIQRMinutes, previous != iqrMinutes {
                let prevText = routeDuration(TimeInterval(previous * 60))
                if iqrMinutes < previous {
                    return ("本期\(kindName)时刻更规律", "这 \(sampleCount) 天里，中间一半的时刻相差 \(iqrText)，上期为 \(prevText)。")
                } else {
                    return ("本期\(kindName)时刻波动变大", "这 \(sampleCount) 天里，中间一半的时刻相差 \(iqrText)，上期为 \(prevText)。")
                }
            }
            return ("近期\(kindName)时刻很规律", "这 \(sampleCount) 天里，中间一半的时刻相差 \(iqrText)。")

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
            let previous = previousShare.formatted(.percent.precision(.fractionLength(0)))
            let points = (abs(currentShare - previousShare) * 100).formatted(.number.precision(.fractionLength(1)))
            let direction = currentShare > previousShare ? "上升" : "下降"
            return ("本期在家时间占 \(pct)", "前 30 天为 \(previous)，本期\(direction) \(points) 个百分点。按可分类时间计算。")

        case let .activityFootprint(footprint, kind):
            let farthestName = resolvedPlaceName(for: footprint.farthestPlace)
            let radiusText = routeDistance(footprint.p90RadiusMeters)
            let farText = routeDistance(footprint.farthestMeters)
            let dayText = shortDayLabel(footprint.farthestDay)
            let anchorPrefix = footprint.usesHomeAnchor
                ? ""
                : "以「\(footprint.anchorPlace.map(resolvedPlaceName(for:)) ?? "主要停留点")」为中心，"
            switch kind {
            case .excursion:
                let center = footprint.usesHomeAnchor ? "家" : "「\(footprint.anchorPlace.map(resolvedPlaceName(for:)) ?? "主要停留点")」"
                return ("\(dayText)走得比平时远", "本期九成到访在距\(center) \(radiusText) 内，这天去了 \(farText) 外的「\(farthestName)」。")
            case .radiusExpansion:
                let prevText = footprint.previousP90RadiusMeters.map(routeDistance) ?? radiusText
                return ("本期活动半径扩大到 \(radiusText)", "\(anchorPrefix)上期约 \(prevText)，最远到了 \(farText) 外的「\(farthestName)」。")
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

        case let .workoutStreak(weeks, totalWorkouts):
            return ("连续 \(weeks) 周保持运动习惯", "每周至少 2 次训练，累计完成 \(totalWorkouts) 次。")

        case let .distanceRecord(day, meters, movingDuration, _):
            let dayText = shortDayLabel(day)
            return ("\(dayText)是近 3 个月最远的一天", "累计移动 \(routeDistance(meters))，耗时 \(routeDuration(movingDuration))。")

        case let .eventfulDay(day):
            let dayText = shortDayLabel(day.date)
            var parts: [String] = []
            if day.departuresFromHome >= 2 { parts.append("出门 \(day.departuresFromHome) 次") }
            if day.distinctNonHomePlaces > 0 { parts.append("到访 \(day.distinctNonHomePlaces) 处地点") }
            if day.newPlaceCount > 0 { parts.append("首次记录 \(day.newPlaceCount) 处") }
            if day.movingDistanceMeters >= 500 { parts.append("移动 \(routeDistance(day.movingDistanceMeters))") }
            if day.workoutCount > 0 { parts.append("训练 \(day.workoutCount) 次") }
            let detail = parts.isEmpty ? "点按回看当天行程。" : parts.joined(separator: "，") + "。"
            return ("\(dayText)是本期最丰富的一天", detail)

        case let .activeTravelChange(currentMeters, previousMeters, share):
            let diffText = routeDistance(max(0, currentMeters - previousMeters))
            let shareSuffix = share >= 0.2 ? "，占同期总里程 \(share.formatted(.percent.precision(.fractionLength(0))))" : ""
            return ("步行与骑行比上期多 \(diffText)", "可比时段主动出行 \(routeDistance(currentMeters))（上期 \(routeDistance(previousMeters))）\(shareSuffix)。")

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

    // MARK: - Travel & Workouts

    @ViewBuilder
    private func travelAndWorkoutSection(
        days: [RouteReviewDay],
        range: ClosedRange<Date>,
        comparison: TravelComparison,
        periodInsights: PeriodInsights
    ) -> some View {
        let movingDays = days.filter { $0.movingDistanceMeters > 0 }
        let useWeeklyBars = comparison.spanDays > 62
        let stackedBars = TravelModeBar.grouped(days: movingDays, weekly: useWeeklyBars, calendar: calendar)
        let crossMonth = !calendar.isDate(range.lowerBound, equalTo: range.upperBound, toGranularity: .month)
        let maxBarKm = Dictionary(grouping: stackedBars, by: \.date).values
            .map { $0.reduce(0.0) { $0 + $1.kilometers } }
            .max() ?? 0
        let modeTotals = days.flatMap(\.moves).reduce(into: [TravelMode: TimeInterval]()) { $0[$1.mode, default: 0] += $1.duration }
        let activeModes = TravelMode.allCases.filter { $0 != .stationary && modeTotals[$0, default: 0] > 0 }
        let totalModeDuration = activeModes.reduce(0) { $0 + modeTotals[$1, default: 0] }
        let hasTravelChart = !stackedBars.isEmpty || totalModeDuration > 0

        if hasTravelChart || health.connected {
            analyticsCard(health.connected ? "出行与运动" : "出行趋势") {
                if hasTravelChart {
                    if !movingDays.isEmpty && movingDays.count <= 2 {
                        Text("本期有 \(movingDays.count) 天移动记录")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(movingDays) { day in
                            NavigationLink {
                                RouteDayReviewView(day: day)
                            } label: {
                                HStack {
                                    Text(day.date.formatted(.dateTime.month().day()))
                                    Spacer()
                                    Text(routeDistance(day.movingDistanceMeters))
                                        .monospacedDigit()
                                    Image(systemName: "chevron.right").font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .font(.subheadline)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("analytics-travel-day")
                        }
                    } else if !stackedBars.isEmpty {
                        let xUnit: Calendar.Component = useWeeklyBars ? .weekOfYear : .day
                        let strideCount = useWeeklyBars
                            ? max(1, (comparison.spanDays / 7 + 3) / 4)
                            : (period == .week ? 1 : max(1, (comparison.spanDays + 5) / 6))
                        let xFormat: Date.FormatStyle = period == .week
                            ? .dateTime.weekday(.narrow)
                            : (crossMonth || useWeeklyBars ? .dateTime.month().day() : .dateTime.day())
                        let from = calendar.dateInterval(of: xUnit, for: range.lowerBound)?.start ?? range.lowerBound
                        let to = calendar.dateInterval(of: xUnit, for: range.upperBound)?.end ?? range.upperBound
                        Text(useWeeklyBars ? "每周里程" : "每日里程")
                            .font(.subheadline.weight(.semibold))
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
                        .chartXScale(domain: from...to)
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
                        .chartLegend(.hidden)
                        .frame(height: 150)
                        .accessibilityIdentifier("analytics-travel-bars")
                        Text("空白时段没有移动记录").font(.caption).foregroundStyle(.secondary)
                    }
                    if totalModeDuration > 0 {
                        Text("按移动时长").font(.caption).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 180 : 90), alignment: .leading)], alignment: .leading, spacing: 6) {
                            ForEach(activeModes, id: \.self) { mode in
                                let share = (modeTotals[mode, default: 0] / totalModeDuration).formatted(.percent.precision(.fractionLength(0)))
                                Label("\(mode.recordedTitle) \(share)", systemImage: mode.symbol)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(mode.mapColor)
                            }
                        }
                    }
                }

                if health.connected {
                    if hasTravelChart {
                        Divider().overlay(DesignSystem.Colors.hairline)
                    }
                    workoutBlock(periodInsights)
                }
            }
        }
    }

    private func workoutSamples(in range: ClosedRange<Date>) -> [WorkoutInsightSample] {
        guard health.isReady else { return [] }
        let workouts = health.visibleWorkouts
        guard !workouts.isEmpty else { return [] }
        let entries = Dictionary(uniqueKeysWithValues: review.days.compactMap { day in
            range.contains(day.date) ? (day.date, day.entries) : nil
        })
        return workouts.map { workout in
            var sample = workout.insightSample
            if workout.end > range.lowerBound && calendar.startOfDay(for: workout.start) <= range.upperBound {
                sample.matchVenues(motion: workout.motion, choice: health.choices[workout.id],
                                   entries: entries, calendar: calendar) { stay in
                    stay.visitName ?? resolver.label(near: stay.coordinate, names: names)
                }
            }
            return sample
        }
    }

    @ViewBuilder
    private func workoutRoutes(_ routes: WorkoutRouteInsights) -> some View {
        if !routes.venues.isEmpty {
            Divider()
            Text("运动场馆").font(.subheadline.weight(.semibold))
            ForEach(routes.venues) { venue in
                NavigationLink {
                    RoutePlaceReviewView(place: venue.place, days: review.days)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "mappin.and.ellipse")
                            .foregroundStyle(DesignSystem.Colors.exercise)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(resolvedPlaceName(for: venue.place))
                                .font(.subheadline.weight(.medium))
                            Text("\(venue.count) 次训练 · \(routeDuration(venue.duration))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("analytics-workout-venue")
            }
        }
        if let comparison = routes.comparison {
            Divider()
            let active = comparison.withWorkout
            let rest = comparison.withoutWorkout
            Text("运动日对比").font(.subheadline.weight(.semibold))
            Text("有训练记录 \(active.count) 天 · 无训练记录 \(rest.count) 天")
                .font(.caption.monospacedDigit())
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
            if let with = active.away, let without = rest.away {
                trainingDifference("日均离家时长", with, without, format: { routeDuration($0) })
            }
            if let with = active.meters, let without = rest.meters {
                trainingDifference("日均移动里程", with, without, format: routeDistance)
            }
            Text("仅统计已结束、可分类时长至少 2 小时的日期。")
                .font(.caption)
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
        }
    }

    private func trainingDifference(_ title: String, _ active: Double, _ rest: Double,
                                    format: (Double) -> String) -> some View {
        let change = WorkoutRouteInsights.displayDifference(active, rest, format: format).map {
            ($0 > 0 ? "多 " : "少 ") + format(abs($0))
        } ?? "相近"
        return VStack(alignment: .leading, spacing: 3) {
            Text("有训练记录的日子，\(title)\(change)")
                .font(.subheadline.weight(.medium).monospacedDigit())
            Text("有训练记录 \(format(active)) · 无训练记录 \(format(rest))")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func workoutBlock(_ periodInsights: PeriodInsights) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("运动与活跃")
                .accessibilityIdentifier("analytics-workouts")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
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
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if workouts.duration > 0 {
                            Text(routeDuration(workouts.duration))
                                .font(DesignSystem.Typography.numeric(.title3, weight: .bold))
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
                            Text("活跃 \(workouts.activeDays) 天")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        }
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
                                    if workouts.activities.count > 1 && maxDuration > 0 && item.duration > 0 {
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
                    }
                    if let routes = periodInsights.workoutRoutes {
                        workoutRoutes(routes)
                    }
                } else {
                    Text("本期暂无体能训练")
                        .font(.subheadline)
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
            }

            if periodInsights.activeTravelMeters >= 500 {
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

    // MARK: - Rhythm (Time Allocation + Routine + Weekday/Weekend)

    @ViewBuilder
    private func rhythmSection(
        analytics: RouteAnalytics,
        routine: [RouteBehavior.RoutinePoint],
        routineRegularity: RoutineRegularity?,
        weekdayWeekend: WeekdayWeekendComparison?
    ) -> some View {
        let points = routine.filter { $0.time <= now }
        let departure = PeriodInsights.circularMeanHour(points.filter { $0.kind == .departure }.map(\.clockHour))
        let arrival = PeriodInsights.circularMeanHour(points.filter { $0.kind == .arrival }.map(\.clockHour))
        let timing = [
            routineSummary("出门", hour: departure, spread: routineRegularity?.departureIQRMinutes),
            routineSummary("到家", hour: arrival, spread: routineRegularity?.arrivalIQRMinutes)
        ].compactMap { $0 }.joined(separator: "，")
        let contrast = weekdayWeekend.flatMap(weekdaySummary)
        if !analytics.rhythm.recordedDays.isEmpty || !timing.isEmpty || contrast != nil {
            analyticsCard("生活节奏") {
                if !analytics.rhythm.recordedDays.isEmpty {
                    WeeklyRhythmView(rhythm: analytics.rhythm, allocation: analytics.allocation,
                                     awayShare: names.snapshot.hasCategory(.home) ? analytics.awayFromHomeShare : nil)
                }
                if contrast != nil || !timing.isEmpty {
                    Divider()
                    if let contrast {
                        Text(contrast).font(.subheadline.monospacedDigit())
                    }
                    if !timing.isEmpty {
                        Text("平均\(timing)。").font(.subheadline.monospacedDigit())
                    }
                }
            }
        }
    }

    private func weekdaySummary(_ comparison: WeekdayWeekendComparison) -> String? {
        let week = comparison.weekday
        let weekend = comparison.weekend
        if let minutes = comparison.departureGapMinutes {
            let direction = minutes > 0 ? "晚" : "早"
            return "周末平均比工作日\(direction)出门 \(routeDuration(TimeInterval(abs(minutes) * 60)))。"
        }
        if let first = week.averageDepartureHour, let second = weekend.averageDepartureHour {
            return "平均出门 · 工作日 \(formattedClockHour(first))，周末 \(formattedClockHour(second))。"
        }
        if let first = week.averageReturnHour, let second = weekend.averageReturnHour {
            return "平均到家 · 工作日 \(formattedClockHour(first))，周末 \(formattedClockHour(second))。"
        }
        guard week.averageDistanceMeters > 0 || weekend.averageDistanceMeters > 0 else { return nil }
        return "日均移动 · 工作日 \(routeDistance(week.averageDistanceMeters))，周末 \(routeDistance(weekend.averageDistanceMeters))。"
    }

    private func routineSummary(_ title: String, hour: Double?, spread: Int?) -> String? {
        guard let hour else { return nil }
        let caption = spread.map { "（\(regularityCaption(iqrMinutes: $0))）" } ?? ""
        return "\(formattedClockHour(hour)) \(title)\(caption)"
    }

    private func regularityCaption(iqrMinutes: Int) -> String {
        let span = routeDuration(TimeInterval(iqrMinutes * 60))
        if iqrMinutes <= 35 { return "波动 \(span) · 较规律" }
        if iqrMinutes >= 90 { return "波动 \(span) · 变化较大" }
        return "波动 \(span)"
    }

    private func formattedClockHour(_ hours: Double) -> String {
        let normalized = ((hours.truncatingRemainder(dividingBy: 24)) + 24).truncatingRemainder(dividingBy: 24)
        let totalMinutes = Int((normalized * 60).rounded()) % (24 * 60)
        return String(format: "%02d:%02d", totalMinutes / 60, totalMinutes % 60)
    }

    @ViewBuilder
    private func comparisonDetails(_ comparison: TravelComparison) -> some View {
        let current = comparison.current
        let previous = comparison.previous
        if current.days > 0 {
            let scope = comparison.fullPeriod ? "本期与上期" : "本期与上期的前 \(current.days) 天"
            if comparison.comparable {
                VStack(alignment: .leading, spacing: 5) {
                    Text(scope + " · 分别有 \(current.movingDays)、\(previous.movingDays) 天移动记录")
                        .foregroundStyle(.secondary)
                    comparisonLine("里程", current.meters, previous.meters, format: routeDistance)
                    comparisonLine("移动时长", current.seconds, previous.seconds, format: { routeDuration($0) })
                }
                .font(.caption.monospacedDigit())
                .accessibilityIdentifier("analytics-comparison")
            } else {
                Text("\(scope)分别有 \(current.movingDays) 天、\(previous.movingDays) 天移动记录，暂不比较。")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("analytics-sparse-comparison")
            }
        }
    }

    private func comparisonLine(_ title: String, _ current: Double, _ previous: Double,
                                format: (Double) -> String) -> some View {
        let delta = previous > 0 ? ((current / previous - 1) * 100).rounded() : 0
        let change = previous == 0 ? "上期为零" : delta == 0 ? "持平"
            : (delta > 0 ? "增加 " : "减少 ") + (abs(delta) / 100).formatted(.percent.precision(.fractionLength(0)))
        return Text("\(title) \(format(current))，上期 \(format(previous))，\(change)")
    }

    // MARK: - Advanced Analysis

    @ViewBuilder
    private func advancedAnalysis(_ report: RouteAnalysisReport, range: ClosedRange<Date>) -> some View {
        let comparable = report.behavior?.patterns.filter { $0.shorterDepartureWindow != nil } ?? []
        let frequentRoutes = report.insights.routes
        let departureCounts = summary.map { RouteAnalytics.departureHours(in: $0, range: range, calendar: calendar, now: now) } ?? []
        let totalDepartures = departureCounts.reduce(0, +)
        if !frequentRoutes.isEmpty || totalDepartures >= 5 || !comparable.isEmpty {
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
                    if !frequentRoutes.isEmpty { frequentRoutesSection(frequentRoutes) }
                    if totalDepartures >= 5 { departureHeatmapSection(counts: departureCounts) }
                    if !comparable.isEmpty { travelEfficiency(comparable) }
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

    private func clockHour(_ hour: Int) -> String {
        "\(hour.formatted(.number.precision(.integerLength(2)))):00"
    }

    private func patternTitle(_ pattern: RouteBehavior.RoutePattern, index: Int) -> String {
        let start = pattern.startName ?? resolver.label(near: pattern.start, names: names)
        let end = pattern.endName ?? resolver.label(near: pattern.end, names: names)
        if start == nil, end == nil { return "路线 \(index + 1) · \(pattern.mode.recordedTitle)" }
        return "\(start ?? "起点") → \(end ?? "终点") · \(pattern.mode.recordedTitle)"
    }
}

private struct WeeklyRhythmView: View {
    let rhythm: RouteAnalytics.WeeklyRhythm
    let allocation: [RouteAnalytics.AllocationBucket]
    let awayShare: Double?
    @Environment(\.dynamicTypeSize) private var textSize
    private struct Detail: Identifiable {
        let weekday: Int?
        var id: Int { weekday ?? -1 }
    }

    @State private var detail: Detail?

    private static let weekdays = ["一", "二", "三", "四", "五", "六", "日"]

    private var recordedRows: [Int] {
        Self.weekdays.indices.filter { row in
            (0..<24).contains { !rhythm[row, $0].seconds.isEmpty }
        }
    }

    var body: some View {
        let sparse = rhythm.recordedDays.count < 3
        let recorded = recordedRows
        let total = allocation.reduce(0.0) { $0 + $1.seconds }
        VStack(alignment: .leading, spacing: 6) {
            Button {
                detail = Detail(weekday: nil)
            } label: {
                let layout = textSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout())
                layout {
                    Text(sparse ? "有记录的时段" : "每周活动时段")
                        .font(.subheadline.weight(.semibold))
                    if !textSize.isAccessibilitySize { Spacer(minLength: 4) }
                    HStack(spacing: 5) {
                        Text("全部明细").font(.caption)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(DesignSystem.Colors.brand)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("按小时查看生活节奏，\(rhythm.recordedDays.count) 天有记录")
            .accessibilityIdentifier("analytics-weekly-rhythm")
            matrix(rows: sparse ? recorded : Array(Self.weekdays.indices))
            Text("\(rhythm.recordedDays.count) 天有记录 · 每格显示累计最久的活动。颜色越深，记录越久，灰底表示无记录。")
                .font(.caption)
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
        }
        .sheet(item: $detail) { target in
            NavigationStack {
                HourlyList(rhythm: rhythm, rows: recorded, awayShare: awayShare, selectedWeekday: target.weekday)
                    .navigationTitle("各时段活动")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { detail = nil }
                        }
                    }
            }
        }
        let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: textSize.isAccessibilitySize ? 1 : 3)
        LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            ForEach(allocation) { slice in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle().fill(Self.color(slice.group)).frame(width: 8, height: 8)
                        Text(slice.group.rawValue)
                    }
                    .font(.caption)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    let share = total > 0 ? slice.seconds / total : 0
                    Text("\(routeDuration(slice.seconds)) · \(share.formatted(.percent.precision(.fractionLength(0))))")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func matrix(rows: [Int]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("一").hidden().padding(.trailing, 8)
                ForEach([0, 6, 12, 18], id: \.self) { tick in
                    Text("\(tick)时").frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityHidden(true)
            ForEach(rows, id: \.self) { row in
                let recorded = (0..<24).contains { !rhythm[row, $0].seconds.isEmpty }
                Button {
                    detail = Detail(weekday: row)
                } label: {
                    HStack(spacing: 0) {
                        Text(Self.weekdays[row]).padding(.trailing, 8)
                        HStack(spacing: 2) {
                            ForEach(0..<24, id: \.self) { hour in
                                hourCell(rhythm[row, hour])
                            }
                        }
                        .frame(height: 39)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!recorded)
                .accessibilityLabel("周\(Self.weekdays[row])" + (recorded ? "的时段明细" : "无记录"))
                .accessibilityIdentifier("analytics-rhythm-row-\(row)")
            }
        }
        .font(.caption2.monospacedDigit())
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(DesignSystem.Colors.inkSecondary)
    }

    private func hourCell(_ hour: RouteAnalytics.WeeklyRhythm.Hour) -> some View {
        let groups = hour.leaders
        return HStack(spacing: 0) {
            if groups.isEmpty {
                DesignSystem.Colors.hairline
            } else {
                ForEach(groups) { group in Self.color(group).opacity(0.35 + 0.65 * hour.intensity) }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: 3))
    }

    private struct HourlyList: View {
        let rhythm: RouteAnalytics.WeeklyRhythm
        let rows: [Int]
        let awayShare: Double?
        @State var selectedWeekday: Int?

        var body: some View {
            List {
                Section {
                    Picker("星期", selection: $selectedWeekday) {
                        Text("全部").tag(Int?.none)
                        ForEach(rows, id: \.self) { row in
                            Text("周\(WeeklyRhythmView.weekdays[row])").tag(Optional(row))
                        }
                    }
                    .accessibilityLabel("星期")
                    .accessibilityValue(selectedWeekday.map { "周\(WeeklyRhythmView.weekdays[$0])" } ?? "全部")
                    .accessibilityIdentifier("analytics-rhythm-filter")
                    if selectedWeekday == nil, let awayShare {
                        Text("在有明确分类的时间里，\(awayShare.formatted(.percent.precision(.fractionLength(0)))) 不在家。")
                    }
                    Text("同一小时的记录累计到 3 小时后颜色最深。其他停留指家和工作地点以外的停留。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(rows.filter { selectedWeekday == nil || selectedWeekday == $0 }, id: \.self) { row in
                    Section("周\(WeeklyRhythmView.weekdays[row])") {
                        ForEach(0..<24, id: \.self) { hour in
                            let seconds = rhythm[row, hour].seconds
                            if !seconds.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(String(format: "%02d:00 – %02d:00", hour, hour + 1))
                                        .font(.subheadline.weight(.semibold).monospacedDigit())
                                    ForEach(RouteAnalytics.AllocationGroup.allCases) { group in
                                        if let duration = seconds[group] {
                                            Label {
                                                Text("\(group.rawValue) · \(routeDuration(duration))")
                                            } icon: {
                                                Circle().fill(WeeklyRhythmView.color(group)).frame(width: 9, height: 9)
                                            }
                                            .font(.subheadline.monospacedDigit())
                                        }
                                    }
                                }
                                .accessibilityElement(children: .combine)
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func color(_ group: RouteAnalytics.AllocationGroup) -> Color {
        switch group {
        case .home: DesignSystem.Colors.home
        case .work: DesignSystem.Colors.work
        case .away: DesignSystem.Colors.leisure
        case .moving: DesignSystem.Colors.drive
        case .unclassified: DesignSystem.Colors.unknown
        }
    }
}

private struct NewPlacesSheet: View {
    let places: [RoutePlace]
    let days: [RouteReviewDay]

    @Environment(\.dismiss) private var dismiss
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    var body: some View {
        NavigationStack {
            Group {
                if places.isEmpty {
                    ContentUnavailableView("本期没有首次记录的地点", systemImage: "mappin.circle")
                } else {
                    List(places) { place in
                        NavigationLink {
                            RoutePlaceReviewView(place: place, days: days)
                        } label: {
                            let title = place.visitName ?? resolver.label(near: place.coordinate, names: names) ?? "停留地点"
                            let firstDate = place.visits.first?.startedAt.formatted(.dateTime.month().day().hour().minute())
                            ReviewTextRow(title: title, detail: firstDate.map { "首次记录 \($0)" } ?? "")
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("首次记录的地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .modifier(ItineraryPlaceNames(additional: places.filter { $0.visitName == nil }.map { StoredCoordinate($0.coordinate) }))
        }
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
