import SwiftUI

struct SettingsView: View {
    let recorder: RouteRecorder
    @Environment(PlaceResolver.self) private var placeResolver
    @Environment(\.openURL) private var openURL
    @AppStorage("momentHomeEnabled") private var momentHomeEnabled = false
    @AppStorage("memoryIndexEnabled") private var memoryIndexEnabled = false
    @AppStorage(SiriMemoryQuery.setting) private var siriMemoryQuestions = false
    @State private var showsHealth = false
    @State private var showsArchive = false
    @State private var showsSiriMemories = false
    @State private var confirmsAutomaticLookup = false
    @State private var confirmsCacheRemoval = false
    @State private var cacheRemovalFailed = false
    @AppStorage(InsightsDefaultPeriod.storageKey) private var defaultInsightsPeriod = InsightsDefaultPeriod.week.rawValue
    @ScaledMetric(relativeTo: .body) private var badgeSize: CGFloat = 28

    var body: some View {
        Form {
            Section("记录") {
                Toggle("自动记录", isOn: Binding(
                    get: { recorder.automaticEnabled }, set: { recorder.setAutomatic($0) }
                ))
                .disabled(recorder.state != .idle || recorder.isDeletingRoute)
                Text(recorder.state == .idle
                     ? "允许「使用 App 期间」定位后可锁屏自动记录；关闭后可改为手动记录。"
                     : "结束当前手动记录后可以开启。")
                    .font(.subheadline)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)

                if recorder.automaticEnabled && recorder.canUpgradeVisitPermission {
                    Text("允许「始终」定位后，iPhone 也能在后台记录停留和离开。")
                        .font(.subheadline)
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    Button(recorder.requestedVisitPermission ? "在设置中允许始终定位" : "允许始终定位") {
                        if recorder.requestedVisitPermission {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        } else { recorder.requestVisitPermission() }
                    }
                }
                LocationPermissionHint(recorder: recorder)
                Button {
                    showsSiriMemories = true
                } label: {
                    settingsRowLabel(momentHomeEnabled ? "随记与 Siri 留言" : "Siri 留言", symbol: "text.bubble", tint: DesignSystem.Colors.brandFill)
                }
                .accessibilityLabel(momentHomeEnabled ? "随记与 Siri 留言" : "Siri 留言")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section {
                Toggle("允许 Siri 查询记忆", isOn: $siriMemoryQuestions)
                    .accessibilityIdentifier("siri-memory-questions")
            } footer: {
                Text("说「嘿 Siri，生活记忆问一问」，再问「上个月去书店几次」。需要本机认证。Siri 处理问题并决定朗读或显示简短结果。查询不会保存为留言，关闭后仍可用 Siri 留句话。")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section("照片") {
                PhotoAssociationSettings()
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section("地名") {
                Toggle("自动地名", isOn: Binding(get: { placeResolver.isAutomaticEnabled }, set: { enabled in
                    if enabled { confirmsAutomaticLookup = true }
                    else { placeResolver.setAutomaticEnabled(false) }
                }))
                if placeResolver.isAutomaticEnabled {
                    Toggle("提前准备地名", isOn: Binding(get: { placeResolver.isPrefetchEnabled }, set: { enabled in
                        if enabled { confirmsAutomaticLookup = true }
                        else { placeResolver.setAutomaticEnabled(true) }
                    }))
                }
                Button("清除地名建议缓存", role: .destructive) { confirmsCacheRemoval = true }
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section {
                Toggle("使用本机检索索引", isOn: $memoryIndexEnabled)
                    .accessibilityIdentifier("memory-index-enabled")
            } header: {
                Text("记忆检索")
            } footer: {
                Text("在回顾页整理本机的地点、留言和转写。整理期间和关闭后，仍可使用原有搜索。")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            #if DEBUG
            Section("开发测试") {
                NavigationLink("记忆检索实验室") { MemoryIndexDiagnosticsView() }
            }
            .listRowBackground(DesignSystem.Colors.surface)
            #endif

            Section("本机模型") {
                NavigationLink {
                    MiniCPMView()
                } label: {
                    settingsRowLabel("MiniCPM5", symbol: "cpu", tint: DesignSystem.Colors.brandFill, showsChevron: false)
                }
                .accessibilityLabel("MiniCPM5")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section("健康") {
                Button {
                    showsHealth = true
                } label: {
                    settingsRowLabel("健康与运动", symbol: "heart.fill", tint: DesignSystem.Colors.record)
                }
                .accessibilityLabel("健康与运动")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            CalendarActivitySettings()
                .listRowBackground(DesignSystem.Colors.surface)

            Section("洞察") {
                Picker("默认统计周期", selection: $defaultInsightsPeriod) {
                    ForEach(InsightsDefaultPeriod.allCases) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
                .accessibilityIdentifier("settings-insights-period")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section {
                Button {
                    showsArchive = true
                } label: {
                    settingsRowLabel("管理记录", symbol: "internaldrive", tint: DesignSystem.Colors.brandFill)
                }
                .accessibilityLabel("管理记录")

                NavigationLink {
                    RecordCoverageView()
                } label: {
                    settingsRowLabel("记录覆盖", symbol: "chart.pie.fill", tint: DesignSystem.Colors.stay, showsChevron: false)
                }
                .accessibilityLabel("记录覆盖")
            } header: {
                Text("数据与隐私")
            } footer: {
                Text("路线保存在这台 iPhone，不参与 iCloud 备份。")
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
            .listRowBackground(DesignSystem.Colors.surface)

            Section {
                Toggle("今天的片段（试用）", isOn: $momentHomeEnabled)
                    .accessibilityIdentifier("moment-home-toggle")
            } footer: {
                Text("在今天一起看留言、照片、原声和训练，点底部话筒随记。关闭后回到地图首页，已保存的随记仍可查看。")
            }
            .listRowBackground(DesignSystem.Colors.surface)
        }
        .scrollContentBackground(.hidden)
        .background(RouteStyle.page)
        .sheet(isPresented: $showsHealth) { NavigationStack { HealthWorkoutSettings() } }
        .sheet(isPresented: $showsArchive) { RouteArchiveView(recorder: recorder) }
        .sheet(isPresented: $showsSiriMemories) {
            NavigationStack {
                SiriMemoriesView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showsSiriMemories = false }
                        }
                    }
            }
            .modifier(EntryNotePresentation())
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .alert(placeResolver.isAutomaticEnabled ? "提前准备地名？" : "开启自动地名？", isPresented: $confirmsAutomaticLookup) {
            Button("开启") {
                placeResolver.setAutomaticEnabled(true, includesPrefetch: placeResolver.isAutomaticEnabled)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(placeResolver.isAutomaticEnabled
                 ? "App 在前台时，会使用最近停留的坐标提前向 Apple 地图查找地名。"
                 : "查看行程时，会使用起点、终点和停留位置的坐标向 Apple 地图查找地名。可以随时关闭。")
        }
        .alert("清除地名建议缓存？", isPresented: $confirmsCacheRemoval) {
            Button("清除", role: .destructive) {
                do {
                    try placeResolver.clearCache()
                } catch {
                    cacheRemovalFailed = true
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会删除缓存的地图建议及查询坐标。你保存的地名仍可使用。")
        }
        .alert("暂时无法清除缓存", isPresented: $cacheRemovalFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查设备的可用存储空间后重试。")
        }
    }

    private func settingsRowLabel(_ title: String, symbol: String, tint: Color, showsChevron: Bool = true) -> some View {
        let size = min(badgeSize, 40)
        return HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.52, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(tint, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(DesignSystem.Colors.ink)
            if showsChevron {
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.inkTertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

private actor CoverageCalculator {
    func analytics(
        summary: RouteSummary, range: ClosedRange<Date>, calendar: Calendar, now: Date, places: RoutePlaceSnapshot
    ) -> RouteAnalytics? {
        guard !Task.isCancelled else { return nil }
        let result = RouteAnalytics(summary: summary, range: range, calendar: calendar, now: now, category: places.category(for:))
        guard !Task.isCancelled else { return nil }
        return result
    }
}

private struct RecordCoverageView: View {
    private enum Window: String, CaseIterable, Identifiable {
        case sevenDays = "近 7 天"
        case thirtyDays = "近 30 天"
        case all = "全部"

        var id: Self { self }
    }

    @Environment(\.archiveSummary) private var archiveSummary
    @Environment(\.retryFailedArchive) private var retryFailedArchive
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RoutePlaceNames.self) private var names

    @State private var now = Date.now
    @State private var window = Window.sevenDays
    @State private var calculator = CoverageCalculator()
    @State private var computed: ComputedCoverage?

    private struct ComputedCoverage {
        let window: Window
        let analytics: RouteAnalytics
    }

    private struct RequestKey: Equatable {
        let summaryID: UUID
        let placesRevision: UUID
        let window: Window
        let day: Date
    }

    var body: some View {
        Group {
            if let archiveSummary {
                let today = calendar.startOfDay(for: now)
                let places = names.snapshot
                let key = RequestKey(summaryID: archiveSummary.id, placesRevision: places.revision, window: window, day: today)
                List {
                    Section {
                        Picker("统计范围", selection: $window) {
                            ForEach(Window.allCases) { item in
                                Text(item.rawValue).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))

                    if let computed, computed.window == window {
                        let analytics = computed.analytics
                        if analytics.sensorDuration > 0 || analytics.trackedDuration > 0, analytics.elapsedDuration > 0 {
                            let share = RouteAnalytics.coverageLabel(tracked: analytics.sensorDuration, elapsed: analytics.elapsedDuration)
                            Section {
                                VStack(alignment: .leading, spacing: 6) {
                                    LabeledContent("已观测时间占比", value: share)
                                    Text("定位和系统记录覆盖了 " + routeDuration(analytics.sensorDuration) + "，所选范围已过去 " + routeDuration(analytics.elapsedDuration) + "。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text("手机静止或系统未交付定位的时段也计入总时长。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if analytics.confirmedAdditionalDuration > 0 {
                                        Text("手动确认补足 " + routeDuration(analytics.confirmedAdditionalDuration))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .monospacedDigit()
                                .padding(.vertical, 4)
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("settings-coverage")
                            }
                            .listRowBackground(DesignSystem.Colors.surface)
                        } else {
                            Section {
                                ContentUnavailableView(
                                    "暂无记录覆盖数据",
                                    systemImage: "chart.pie",
                                    description: Text("有定位或停留记录后，这里会显示各时段的时间覆盖比例。")
                                )
                            }
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        Section {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        }
                        .listRowBackground(Color.clear)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(RouteStyle.page)
                .task(id: scenePhase == .active ? key : nil) {
                    guard scenePhase == .active else { return }
                    let current = Date.now
                    let currentDay = calendar.startOfDay(for: current)
                    let range = dateRange(for: window, summary: archiveSummary, today: currentDay)
                    let cal = calendar
                    guard let result = await calculator.analytics(
                        summary: archiveSummary, range: range, calendar: cal, now: current, places: places
                    ), !Task.isCancelled else { return }
                    computed = ComputedCoverage(window: window, analytics: result)
                }
            } else if let retryFailedArchive {
                ContentUnavailableView {
                    Label("暂时无法读取记录覆盖", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("重试", action: retryFailedArchive)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RouteStyle.page)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RouteStyle.page)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if archiveSummary != nil, let retryFailedArchive {
                ArchiveRetryBanner(retry: retryFailedArchive)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            now = .now
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await updateDayClock()
        }
        .navigationTitle("记录覆盖")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func updateDayClock() async {
        let current = Date.now
        if !calendar.isDate(now, inSameDayAs: current) { now = current }
        while !Task.isCancelled {
            let time = Date.now
            guard let nextMidnight = calendar.dateInterval(of: .day, for: time)?.end else { return }
            do { try await Task.sleep(for: .seconds(max(1, nextMidnight.timeIntervalSince(time)))) }
            catch { return }
            guard !Task.isCancelled else { return }
            now = .now
        }
    }

    private func dateRange(for window: Window, summary: RouteSummary, today: Date) -> ClosedRange<Date> {
        switch window {
        case .sevenDays:
            let start = calendar.date(byAdding: .day, value: -6, to: today) ?? today
            return start...today
        case .thirtyDays:
            let start = calendar.date(byAdding: .day, value: -29, to: today) ?? today
            return start...today
        case .all:
            let earliest = summary.days.map(\.date).min() ?? today
            return min(earliest, today)...today
        }
    }
}

struct LocationPermissionHint: View {
    let recorder: RouteRecorder
    var banner = false
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    private var prompt: (message: String, symbol: String, actionTitle: String, requestsAuthorization: Bool)? {
        if recorder.automaticNeedsPermission {
            return ("允许「使用 App 期间」定位后即可自动记录。", "location", "允许定位", true)
        }
        if recorder.automaticNeedsSettings || recorder.locationAccessDenied {
            return ("请在定位设置中选择「使用 App 期间」。", "location.slash", "打开系统设置", false)
        }
        if recorder.needsPreciseLocation && (recorder.state == .recording || recorder.automaticEnabled) {
            return ("开启精确位置后才能绘制详细路线。", "location.slash", "打开系统设置", false)
        }
        return nil
    }

    var body: some View {
        if let prompt {
            let message = Label(prompt.message, systemImage: prompt.symbol)
                .font(.subheadline)
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
            let settings = Button(prompt.actionTitle) {
                if prompt.requestsAuthorization {
                    recorder.requestAutomaticAuthorization()
                } else if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            if banner {
                let shape = RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        message.fixedSize()
                        Spacer(minLength: 8)
                        settings.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        message
                        settings
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(DesignSystem.Colors.surface, in: shape)
                .overlay {
                    if colorScheme == .dark {
                        shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, RouteStyle.pageMargin)
                .padding(.bottom, 8)
            } else {
                message
                settings
            }
        }
    }
}
