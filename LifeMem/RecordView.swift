import CoreLocation
import SwiftUI
import UIKit

struct RecordView: View {
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.retryFailedArchive) private var retryFailedArchive
    let date: Date
    let recorder: RouteRecorder
    let day: RouteReviewDay?
    let showsUserLocation: Bool
    let liveTrack: RouteReviewDay?
    let loading: Bool
    let stays: [TodayPlaceStay]
    let preparingArchive: Bool
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.calendar) private var calendar
    @AppStorage("momentHomeEnabled") private var momentHomeEnabled = false
    @State private var showsMap = false
    @State private var walkID: RouteReviewEntry.ID?
    @State private var selection: RouteReviewEntry.ID?
    @State private var expandedStays: [Date: Bool] = [:]
    @State private var headerHeight: CGFloat = 0
    @State private var topChromeHeight: CGFloat = 60
    @State private var drawerDrag: CGFloat = 0
    @GestureState private var draggingDrawer = false
    @State private var focusRequest = UUID()
    @State private var drawer = Drawer.half
    @State private var namingTarget: PlaceNamingTarget?
    @State private var library = DayPhotoLibrary()
    @AppStorage("matchDayPhotos") private var matchPhotos = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var routeToDiscard: RecordedRoute?
    @State private var discardFailed = false
    @State private var photoCoordinate: CLLocationCoordinate2D?

    private var status: String {
        if recorder.automaticEnabled {
            if recorder.automaticNeedsAuthorization { return "等待定位授权" }
            if recorder.automaticTrips.showsMovement { return "正在自动记录" }
            return "等待出发"
        }
        return switch recorder.state {
        case .idle: "可以开始记录"
        case .requestingPermission: "等待定位权限"
        case .recording: "正在记录"
        case .paused: "已暂停"
        }
    }

    private var statusSymbol: String {
        if recorder.automaticEnabled {
            if recorder.automaticNeedsPermission { return "location.circle" }
            if recorder.automaticNeedsSettings { return "location.slash" }
            return recorder.automaticTrips.showsMovement ? "location.fill" : "clock"
        }
        return switch recorder.state {
        case .idle, .requestingPermission: "location.circle"
        case .recording: "location.fill"
        case .paused: "pause.circle.fill"
        }
    }

    private enum Drawer: Int, CaseIterable {
        case compact, half, full

        var title: String {
            switch self { case .compact: "收起"; case .half: "半屏"; case .full: "全屏" }
        }
    }

    var body: some View {
        let visibleDay = day ?? RouteReviewDay(date: date, entries: [])
        let walks = ReviewWalk.groups(in: visibleDay, health: health, calendar: calendar)
        let focusedWalk = walks.first { $0.id == walkID }
        let entries = ReviewWalk.displayedEntries(in: visibleDay, walks: walks)
        let selected = entries.first { $0.id == selection }
        let hasMetrics = !entries.isEmpty || stays.contains(where: { !$0.isSystemOnly })
        let photoActions = DayPhotoActions(destinations: visibleDay.photoDestinations(at:), name: { entry in
            visibleDay.title(for: entry) { resolver.label(near: $0, names: names) }
        }, showMap: { request in
            showsMap = true
            focus(request.target(in: entries))
            photoCoordinate = request.coordinate
            changeDrawer(.compact)
        })

        Group {
            if momentHomeEnabled && !showsMap {
                MomentHome(day: visibleDay, stays: stays, walks: walks, loading: loading,
                           preview: preparingArchive || loading, recorder: recorder) { id in
                    focus(id)
                    changeDrawer(.half)
                    showsMap = true
                } controls: {
                    momentControls
                }
            } else {
                map(visibleDay: visibleDay, walks: walks, entries: entries, focusedWalk: focusedWalk,
                    selected: selected, hasMetrics: hasMetrics)
            }
        }
        .onChange(of: momentHomeEnabled) { showsMap = false }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let retryFailedArchive { ArchiveRetryBanner(retry: retryFailedArchive) }
        }
        .modifier(DayPhotoPicker())
        .modifier(EntryNotePresentation())
        .modifier(EntryVoicePresentation())
        .sheet(item: $namingTarget) { target in
            PlaceNamingView(
                target: target,
                initialName: resolver.label(near: target.coordinate, names: names),
                category: names.category(for: target.coordinate)
            )
        }
        .environment(\.dayPhotoActions, photoActions)
        .modifier(DayPhotoSource(day: visibleDay, library: library, enabled: matchPhotos && !preparingArchive))
        .modifier(ItineraryPlaceNames(
            day: day,
            additional: stays.filter { !$0.isSystemOnly && $0.name == nil }.map { StoredCoordinate($0.center) }
        ))
        .onChange(of: stays.filter { $0.end == nil }.map(\.id), initial: true) { _, current in
            for id in current where expandedStays[id] == nil { expandedStays[id] = true }
        }
        .onChange(of: draggingDrawer) {
            if !draggingDrawer && drawerDrag != 0 { changeDrawer(drawer) }
        }
        .onChange(of: date) {
            expandedStays = Dictionary(uniqueKeysWithValues: stays.filter { $0.end == nil }.map { ($0.id, true) })
            focus(nil)
            changeDrawer(.half)
        }
        .navigationTitle("今天")
        .toolbar(.hidden, for: .navigationBar)
        .confirmationDialog("丢弃这次记录？", isPresented: Binding(
            get: { routeToDiscard != nil },
            set: { if !$0 { routeToDiscard = nil } }
        ), titleVisibility: .visible, presenting: routeToDiscard) { route in
            Button("丢弃记录", role: .destructive) {
                Task {
                    do { try await recorder.delete(route) }
                    catch { discardFailed = true }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这条记录及其定位点将从手机中删除。")
        }
        .alert("暂时无法丢弃记录", isPresented: $discardFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查设备的可用存储空间后重试。")
        }
    }

    private func map(visibleDay: RouteReviewDay, walks: [ReviewWalk], entries: [RouteReviewEntry],
                     focusedWalk: ReviewWalk?, selected: RouteReviewEntry?, hasMetrics: Bool) -> some View {
        GeometryReader { area in
            let available = area.size.height
            let fullHeight = max(240, available - topChromeHeight)
            let height = max(
                drawerHeight(.compact, available: available, fullHeight: fullHeight),
                min(fullHeight, drawerHeight(drawer, available: available, fullHeight: fullHeight) - drawerDrag)
            )
            let isFullSheet = height >= fullHeight - 2

            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    RouteMapContainer(
                        entries: focusedWalk?.entries ?? entries,
                        selected: selected,
                        focusRequest: focusRequest,
                        overview: drawer == .compact && recorder.state != .recording && liveTrack == nil ? .compact : .automatic,
                        walk: focusedWalk, walkDay: focusedWalk == nil ? nil : visibleDay,
                        liveTrack: focusedWalk == nil ? liveTrack?.entries : nil,
                        photo: photoCoordinate,
                        showsUserLocation: showsUserLocation && !isFullSheet
                    ) { id in
                        focus(id)
                        if drawer == .compact { changeDrawer(.half) }
                    }
                    .ignoresSafeArea(edges: .top)
                    .frame(height: max(0, available - height) + DesignSystem.Radius.sheet)
                    .opacity(isFullSheet ? 0 : 1)
                    .frame(height: max(0, available - height), alignment: .top)
                    .accessibilityHidden(isFullSheet)
                    .allowsHitTesting(!isFullSheet)

                    Spacer(minLength: 0)
                }

                if !isFullSheet {
                    mapOverlays(visibleDay: visibleDay, selected: selected)
                        .padding(.top, topChromeHeight + 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }

                sheet(
                    visibleDay: visibleDay,
                    walks: walks,
                    hasMetrics: hasMetrics,
                    selected: selected,
                    available: available,
                    fullHeight: fullHeight,
                    height: height,
                    isFullSheet: isFullSheet
                )
            }
            .background(DesignSystem.Colors.canvas)
            .overlay(alignment: .top) {
                floatingTopBar
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topChromeHeight = $0 }
            }
        }
    }

    private var floatingTopBar: some View {
        HStack(spacing: 10) {
            NavigationLink {
                SettingsView(recorder: recorder)
            } label: {
                Image(systemName: "person")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay {
                        Circle().strokeBorder(DesignSystem.Colors.hairline, lineWidth: 0.5)
                    }
                    .floatingShadow()
            }
            .buttonStyle(TactilePressButtonStyle())
            .accessibilityLabel("设置")

            Spacer(minLength: 4)

            if momentHomeEnabled {
                Button {
                    showsMap = false
                } label: {
                    Label("回到片段", systemImage: "rectangle.stack")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .accessibilityIdentifier("back-to-moments")
            } else if !textSize.isAccessibilitySize {
                HStack(spacing: 6) {
                    Text(date, format: .dateTime.month().day())
                        .font(DesignSystem.Typography.serif(.subheadline, weight: .semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                    Text(date, format: .dateTime.weekday(.abbreviated))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 40)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(DesignSystem.Colors.hairline, lineWidth: 0.5)
                }
                .floatingShadow()
                .accessibilityElement(children: .combine)
                .allowsHitTesting(false)
            }

            Spacer(minLength: 4)

            JournalLink(day: day, date: date, title: "今日日记", floating: true)
                .disabled(loading)
        }
        .padding(.horizontal, DesignSystem.Spacing.pageMargin)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func mapOverlays(visibleDay: RouteReviewDay, selected: RouteReviewEntry?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if liveStatusVisible(visibleDay: visibleDay) {
                HStack {
                    Spacer(minLength: 0)
                    liveStatusPill(visibleDay: visibleDay)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityHidden(true)
            }
            if selected != nil || walkID != nil {
                MapOverlayButton(title: "显示全天", symbol: "arrow.counterclockwise") { focus(nil) }
                    .padding(.leading, 8)
            }
        }
    }

    private func liveStatusVisible(visibleDay: RouteReviewDay) -> Bool {
        if recorder.automaticEnabled { return true }
        if recorder.state == .recording || recorder.state == .paused { return true }
        return !visibleDay.stays.isEmpty
    }

    @ViewBuilder
    private func liveStatusPill(visibleDay: RouteReviewDay) -> some View {
        if recorder.state == .recording {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let elapsed = max(0, Int(recorder.elapsedRecordingDuration(at: tick.date)))
                let clock = String(format: "%02d:%02d:%02d", elapsed / 3600, (elapsed % 3600) / 60, elapsed % 60)
                HStack(spacing: 7) {
                    Circle()
                        .fill(DesignSystem.Colors.record)
                        .frame(width: 8, height: 8)
                    Text("记录中 · \(recorder.mode.title)")
                        .font(.caption.weight(.semibold))
                    Text(clock)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .opacity(0.82)
                }
                .foregroundStyle(DesignSystem.Colors.surface)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(DesignSystem.Colors.ink.opacity(0.92), in: Capsule())
                .floatingShadow()
                .accessibilityHidden(true)
            }
        } else if recorder.automaticEnabled {
            let moving = !recorder.automaticNeedsAuthorization && recorder.automaticTrips.showsMovement
            HStack(spacing: 7) {
                Circle()
                    .fill(moving ? DesignSystem.Colors.record : DesignSystem.Colors.brand)
                    .frame(width: 8, height: 8)
                Text(status)
                    .font(.caption.weight(.semibold))
                    .accessibilityLabel("")
                    .accessibilityHidden(true)
            }
            .foregroundStyle(moving ? DesignSystem.Colors.surface : DesignSystem.Colors.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background {
                if moving {
                    Capsule().fill(DesignSystem.Colors.ink.opacity(0.92))
                } else {
                    Capsule().fill(.ultraThinMaterial)
                }
            }
            .floatingShadow()
            .accessibilityHidden(true)
        } else if recorder.state == .paused {
            Label("已暂停", systemImage: "pause.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.ink)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .floatingShadow()
                .accessibilityHidden(true)
        } else if !visibleDay.stays.isEmpty {
            Label("今天停留 \(visibleDay.stopCount) 次", systemImage: "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignSystem.Colors.brand)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .floatingShadow()
                .accessibilityHidden(true)
        }
    }

    private func sheet(
        visibleDay: RouteReviewDay,
        walks: [ReviewWalk],
        hasMetrics: Bool,
        selected: RouteReviewEntry?,
        available: CGFloat,
        fullHeight: CGFloat,
        height: CGFloat,
        isFullSheet: Bool
    ) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isFullSheet ? 20 : DesignSystem.Radius.sheet,
            topTrailingRadius: isFullSheet ? 20 : DesignSystem.Radius.sheet,
            style: .continuous
        )
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    drawerHandle(available: available, fullHeight: fullHeight)
                    recordingControl(available: available, fullHeight: fullHeight)
                }
                LocationPermissionHint(recorder: recorder, banner: true)
                if hasMetrics && !textSize.isAccessibilitySize {
                    metricsCard(visibleDay: visibleDay)
                        .padding(.horizontal, DesignSystem.Spacing.pageMargin)
                        .padding(.bottom, 10)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

            if drawer != .compact || drawerDrag < 0 {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if hasMetrics && textSize.isAccessibilitySize {
                                metricsCard(visibleDay: visibleDay)
                                    .padding(.horizontal, DesignSystem.Spacing.pageMargin)
                                    .padding(.bottom, 10)
                            }
                            HStack {
                                Text("时间线")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                                Spacer()
                            }
                            .padding(.horizontal, DesignSystem.Spacing.pageMargin)
                            .padding(.top, 2)
                            .padding(.bottom, 10)

                            DayTimelineList(
                                date: date,
                                day: day,
                                stays: stays,
                                expandedStays: $expandedStays,
                                workoutStays: stays.filter { !$0.isSystemOnly },
                                loading: loading,
                                walks: walks,
                                focusedWalkID: walkID,
                                showWalk: { id in
                                    focus(nil)
                                    walkID = id
                                    if drawer == .full { changeDrawer(.half) }
                                },
                                focusedEntry: selection, focusRequest: focusRequest
                            ) { entry, notes in
                                TimelineSegmentRow(
                                    day: visibleDay,
                                    entry: entry,
                                    selected: selection == entry.id,
                                    siriNotes: notes,
                                    walk: walks.first { $0.entries.contains { $0.id == entry.id } },
                                    photosReady: !preparingArchive,
                                    rowIdentifier: entry.stay == nil ? "today-entry" : "today-stop"
                                ) {
                                    focus(entry.id)
                                    if drawer == .full { changeDrawer(.half) }
                                } nameTarget: { namingTarget = $0 }
                            }
                            .disabled(preparingArchive)
                            .padding(.horizontal, DesignSystem.Spacing.pageMargin)
                        }
                        .padding(.bottom, 20)
                    }
                    .onChange(of: focusRequest, initial: true) {
                        if let selection { proxy.scrollTo(selection, anchor: .top) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .top)
        .background(DesignSystem.Colors.canvas, in: shape)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.14), radius: 14, y: -4)
    }

    private func metricsCard(visibleDay: RouteReviewDay) -> some View {
        let distance = routeDistanceParts(visibleDay.movingDistanceMeters)
        let duration = routeDurationParts(visibleDay.movingDuration)
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let counts = visibleDay.stopDetails(places: names.snapshot)
        let summary = visibleDay.stays.isEmpty ? visibleDay.stopCountLabel : counts
        let spoken = visibleDay.stationarySummary == nil
            ? "\(routeDistance(visibleDay.movingDistanceMeters)) · 移动 \(routeDuration(visibleDay.movingDuration)) · \(summary)"
            : (visibleDay.stays.isEmpty ? visibleDay.stationarySummary ?? summary : counts)
        return VStack(spacing: 8) {
            if visibleDay.stationarySummary == nil {
                HStack(spacing: 0) {
                    MetricView(value: distance.value, unit: distance.unit, label: "里程")
                        .frame(maxWidth: .infinity)
                    Rectangle()
                        .fill(DesignSystem.Colors.hairline)
                        .frame(width: 1, height: 28)
                    MetricView(value: duration.value, unit: duration.unit, label: "移动")
                        .frame(maxWidth: .infinity)
                    Rectangle()
                        .fill(DesignSystem.Colors.hairline)
                        .frame(width: 1, height: 28)
                    MetricView(value: "\(visibleDay.stopCount)", unit: "次", label: "停留")
                        .frame(maxWidth: .infinity)
                }
                if !visibleDay.stays.isEmpty {
                    Text(counts).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(spoken).font(.subheadline.weight(.medium)).frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(DesignSystem.Colors.surface, in: shape)
        .overlay {
            if colorScheme == .dark {
                shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.04), radius: 2, y: 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
        .accessibilityIdentifier("today-metrics")
    }

    private func focus(_ id: RouteReviewEntry.ID?) {
        if let id, let entry = day?.entries.first(where: { $0.id == id }),
           let stay = stays.first(where: { $0.covers(entry) }) {
            expandedStays[stay.id] = true
        }
        withAnimation(reduceMotion ? nil : DesignSystem.Motion.spring) {
            walkID = nil
            selection = id
        }
        photoCoordinate = nil
        focusRequest = UUID()
    }

    private func changeDrawer(_ next: Drawer) {
        withAnimation(reduceMotion ? nil : DesignSystem.Motion.spring) {
            drawer = next
            drawerDrag = 0
        }
    }

    private func cycleDrawer() {
        changeDrawer(drawer == .half ? .full : drawer == .full ? .compact : .half)
    }

    private func drawerHandle(available: CGFloat, fullHeight: CGFloat) -> some View {
        Capsule()
            .fill(DesignSystem.Colors.inkTertiary.opacity(0.65))
            .frame(width: 40, height: 5)
            .frame(maxWidth: .infinity, minHeight: DesignSystem.Spacing.minTapTarget)
            .contentShape(Rectangle())
            .gesture(drawerGesture(available: available, fullHeight: fullHeight).exclusively(before: TapGesture().onEnded { _ in cycleDrawer() }))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { cycleDrawer() }
            .accessibilityLabel("调整行程面板")
            .accessibilityValue(drawer.title)
            .accessibilityIdentifier("today-drawer")
            .accessibilityAdjustableAction { direction in
                if direction == .increment { changeDrawer(Drawer(rawValue: min(2, drawer.rawValue + 1)) ?? .full) }
                if direction == .decrement { changeDrawer(Drawer(rawValue: max(0, drawer.rawValue - 1)) ?? .compact) }
            }
    }

    private func drawerHeight(_ state: Drawer, available: CGFloat, fullHeight: CGFloat) -> CGFloat {
        switch state {
        case .compact: min(fullHeight, max(headerHeight, 112))
        case .half: min(fullHeight, max(headerHeight, available * (textSize.isAccessibilitySize ? 0.76 : 0.56)))
        case .full: fullHeight
        }
    }

    private func drawerGesture(available: CGFloat, fullHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($draggingDrawer) { _, active, _ in active = true }
            .onChanged { drawerDrag = $0.translation.height }
            .onEnded { value in
                guard abs(value.translation.height) > 20 else { changeDrawer(drawer); return }
                let projected = drawerHeight(drawer, available: available, fullHeight: fullHeight) - value.predictedEndTranslation.height
                if let next = Drawer.allCases.min(by: {
                    abs(drawerHeight($0, available: available, fullHeight: fullHeight) - projected)
                        < abs(drawerHeight($1, available: available, fullHeight: fullHeight) - projected)
                }) {
                    changeDrawer(next)
                }
            }
    }

    private func recordingControl(available: CGFloat, fullHeight: CGFloat) -> some View {
        HStack(spacing: 14) {
            if recorder.automaticEnabled {
                let moving = !recorder.automaticNeedsAuthorization && recorder.automaticTrips.showsMovement
                ZStack {
                    if moving && !reduceMotion {
                        PulseRing(color: DesignSystem.Colors.record, lineWidth: 2, maxScale: 1.32)
                    }
                    Circle()
                        .fill(moving ? DesignSystem.Colors.recordSoft : DesignSystem.Colors.brandSoft)
                    Image(systemName: statusSymbol)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(moving ? DesignSystem.Colors.record : DesignSystem.Colors.brand)
                }
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            } else {
                let isRecording = recorder.state == .recording
                Button(action: primaryAction) {
                    ZStack {
                        if isRecording && !reduceMotion {
                            PulseRing(color: DesignSystem.Colors.record, lineWidth: 3, maxScale: 1.35)
                        }
                        Circle()
                            .fill(isRecording ? DesignSystem.Colors.record : DesignSystem.Colors.brandFill)
                            .shadow(
                                color: (isRecording ? DesignSystem.Colors.record : DesignSystem.Colors.brandFill).opacity(0.32),
                                radius: 10,
                                y: 5
                            )
                        Image(systemName: primarySymbol)
                            .font(.title2.weight(.bold))
                            .offset(x: primarySymbol == "play.fill" ? 2 : 0)
                            .foregroundStyle(.white)
                    }
                    .frame(width: 64, height: 64)
                }
                .buttonStyle(RecordControlButtonStyle())
                .accessibilityLabel(primaryTitle)
                .disabled(recorder.state == .requestingPermission || (recorder.isDeletingRoute && recorder.state != .recording))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(status)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityValue(recorder.automaticEnabled ? "已记录 \(recorder.automaticTrips.recordedPointCount) 个定位点" : "")
                Text(statusDetail)
                    .font(.caption)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(drawerGesture(available: available, fullHeight: fullHeight))

            pausedActions
        }
        .padding(.horizontal, DesignSystem.Spacing.pageMargin)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var pausedActions: some View {
        if recorder.state == .paused, let route = recorder.activeRoute {
            HStack(spacing: 4) {
                if !textSize.isAccessibilitySize {
                    PillButton(title: "结束", style: .subtle) { recorder.finish() }
                        .disabled(recorder.isDeletingRoute)
                }
                Menu {
                    if route.pointCount > 0 {
                        NavigationLink("回看当前路线") { RouteDetailView(routeID: route.id) }
                    }
                    Button("结束这次记录", action: recorder.finish).disabled(recorder.isDeletingRoute)
                    Button("丢弃这次记录", role: .destructive) { routeToDiscard = route }
                        .disabled(!recorder.canDelete(route))
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.ink)
                        .frame(width: 36, height: 36)
                        .background(DesignSystem.Colors.surface, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("记录选项")
            }
        }
    }

    private var momentControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                Label(status, systemImage: statusSymbol)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !recorder.automaticEnabled {
                    Button(action: primaryAction) {
                        Label(primaryTitle, systemImage: primarySymbol)
                            .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                    }
                    .disabled(recorder.state == .requestingPermission || (recorder.isDeletingRoute && recorder.state != .recording))
                    pausedActions
                }
            }
            if recorder.locationUnavailable || recorder.state == .paused || recorder.state == .recording {
                Text(statusDetail).font(.caption).foregroundStyle(.secondary)
            }
            LocationPermissionHint(recorder: recorder, banner: true)
        }
    }

    private var statusDetail: String {
        if recorder.automaticEnabled {
            if recorder.automaticNeedsPermission { return "允许使用定位后将自动开始记录。" }
            if recorder.automaticNeedsSettings { return "授权后将自动开始监听。" }
            if recorder.locationUnavailable { return "正在等待定位信号。" }
            if recorder.automaticTrips.showsMovement { return "路线正在保存到这台 iPhone 上。" }
            return "可以锁屏，正在等待出发。"
        }
        return switch recorder.state {
        case .idle: "锁屏后也能继续记录。"
        case .requestingPermission: "允许使用期间访问位置后，记录会自动开始。"
        case .recording:
            if recorder.locationUnavailable { "正在等待定位信号。" }
            else if recorder.activeRoute?.pointCount == 0 { "正在寻找第一个定位点。" }
            else { "当前活动 · \(recorder.mode.title)" }
        case .paused:
            if recorder.recoveredUnfinishedRoute { "这条记录尚未结束，继续可接着记录。" }
            else { "路线已保存，继续可记录新段。" }
        }
    }

    private var primaryTitle: String {
        switch recorder.state {
        case .idle, .requestingPermission: "开始记录"
        case .recording: "暂停记录"
        case .paused: "继续记录"
        }
    }

    private var primarySymbol: String {
        recorder.state == .recording ? "pause.fill" : "play.fill"
    }

    private func primaryAction() {
        if recorder.state == .recording { recorder.pause() } else { recorder.start() }
    }
}

private struct PulseRing: View {
    let color: Color
    let lineWidth: CGFloat
    let maxScale: CGFloat
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(color.opacity(expanded ? 0 : 0.48), lineWidth: lineWidth)
            .scaleEffect(expanded ? maxScale : 1.0)
            .onAppear {
                withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
                    expanded = true
                }
            }
            .allowsHitTesting(false)
    }
}
