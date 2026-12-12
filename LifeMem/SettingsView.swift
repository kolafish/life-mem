import SwiftUI

struct SettingsView: View {
    let recorder: RouteRecorder
    @Environment(PlaceResolver.self) private var placeResolver
    @Environment(\.openURL) private var openURL
    @State private var showsHealth = false
    @State private var showsArchive = false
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
            } header: {
                Text("数据与隐私")
            } footer: {
                Text("路线保存在这台 iPhone，不参与 iCloud 备份。")
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
            .listRowBackground(DesignSystem.Colors.surface)
        }
        .scrollContentBackground(.hidden)
        .background(RouteStyle.page)
        .sheet(isPresented: $showsHealth) { NavigationStack { HealthWorkoutSettings() } }
        .sheet(isPresented: $showsArchive) { RouteArchiveView(recorder: recorder) }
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

    private func settingsRowLabel(_ title: String, symbol: String, tint: Color) -> some View {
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
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.inkTertiary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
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
