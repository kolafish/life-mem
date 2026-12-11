import SwiftUI
import UIKit
import CoreLocation

struct RecordView: View {
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.retryFailedArchive) private var retryFailedArchive
    let date: Date
    let recorder: RouteRecorder
    let day: RouteReviewDay?
    let liveTrack: RouteReviewDay?
    let loading: Bool
    let stays: [TodayPlaceStay]
    let preparingArchive: Bool
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var selection: RouteReviewEntry.ID?
    @State private var expandedStays: [Date: Bool] = [:]
    @State private var headerHeight: CGFloat = 0
    @State private var drawerDrag: CGFloat = 0
    @GestureState private var draggingDrawer = false
    @State private var focusRequest = UUID()
    @State private var drawer = Drawer.half
    @State private var namingTarget: PlaceNamingTarget?
    @State private var library = DayPhotoLibrary()
    @AppStorage("matchDayPhotos") private var matchPhotos = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var routeToDiscard: RecordedRoute?
    @State private var discardFailed = false

    private var status: String {
        if recorder.automaticEnabled {
            if recorder.automaticNeedsSettings { return "等待定位授权" }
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
            if recorder.automaticNeedsSettings { return "location.slash" }
            return recorder.automaticTrips.showsMovement ? "location.circle.fill" : "clock"
        }
        return switch recorder.state {
        case .idle: "location.circle"
        case .requestingPermission: "location.circle"
        case .recording: "location.circle.fill"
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
        let entries = visibleDay.entries
        let selected = entries.first { $0.id == selection }
        let photoActions = DayPhotoActions(destinations: visibleDay.photoDestinations(at:), name: { entry in
            visibleDay.title(for: entry) { resolver.label(near: $0, names: names) }
        }, showMap: { request in
            focus(request.entryID)
            photoCoordinate = request.coordinate
            changeDrawer(.compact)
        })
        GeometryReader { area in
            let available = area.size.height
            let height = max(drawerHeight(.compact, available: available),
                             min(available, drawerHeight(drawer, available: available) - drawerDrag))
            VStack(spacing: 0) {
                RouteMapContainer(entries: entries, selected: selected, focusRequest: focusRequest,
                                  overview: drawer == .compact && recorder.state != .recording && liveTrack == nil ? .compact : .automatic,
                                  liveTrack: liveTrack?.entries,
                                  photo: photoCoordinate, showsUserLocation: recorder.hasLocationAccess) { id in
                    focus(id)
                    if drawer == .compact { changeDrawer(.half) }
                }
                .frame(maxHeight: .infinity)
                .overlay(alignment: .topLeading) {
                    if selected != nil {
                        MapOverlayButton(title: "显示全天", symbol: "arrow.counterclockwise") { focus(nil) }
                    }
                }
                .frame(height: max(0, available - height) + 20)
                .opacity(height < available ? 1 : 0)
                .frame(height: max(0, available - height), alignment: .top)
                .accessibilityHidden(height >= available)
                .allowsHitTesting(height < available)
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        VStack(spacing: 0) {
                            drawerHandle(available: available)
                            recordingControl(available: available)
                        }
                        LocationPermissionHint(recorder: recorder, banner: true)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                    if drawer != .compact || drawerDrag < 0 {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 10) {
                                    if !entries.isEmpty || stays.contains(where: { !$0.isSystemOnly }) {
                                        Text("\(routeDistance(visibleDay.movingDistanceMeters)) · 移动 \(routeDuration(visibleDay.movingDuration)) · \(visibleDay.stopCountLabel)")
                                            .font(.subheadline.weight(.medium)).monospacedDigit()
                                            .accessibilityIdentifier("today-metrics")
                                    }
                                    DayTimelineList(date: date, day: day, stays: stays, expandedStays: $expandedStays,
                                                    workoutStays: stays.filter { !$0.isSystemOnly }, loading: loading, focusedEntry: selection) { entry in
                                        TimelineSegmentRow(day: visibleDay, entry: entry, selected: selection == entry.id,
                                                           photosReady: !preparingArchive, rowIdentifier: entry.stay == nil ? "today-entry" : "today-stop") {
                                            focus(entry.id)
                                            if drawer == .full { changeDrawer(.half) }
                                        } nameTarget: { namingTarget = $0 }
                                    }
                                    .disabled(preparingArchive)
                                }
                                .padding(.horizontal, RouteStyle.pageMargin)
                                .padding(.bottom, 12)
                            }
                            .onChange(of: focusRequest, initial: true) {
                                if let selection { proxy.scrollTo(selection, anchor: .top) }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: height, alignment: .top)
                .background(RouteStyle.page, in: UnevenRoundedRectangle(
                    topLeadingRadius: height < available ? 20 : 0,
                    topTrailingRadius: height < available ? 20 : 0
                ))
                .clipped()
                .shadow(color: .black.opacity(0.12), radius: 6, y: -3)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let retryFailedArchive { ArchiveRetryBanner(retry: retryFailedArchive) }
        }
        .modifier(DayPhotoPicker())
        .modifier(EntryNotePresentation())
        .modifier(EntryVoicePresentation())
        .sheet(item: $namingTarget) { target in
            PlaceNamingView(target: target, initialName: resolver.label(near: target.coordinate, names: names),
                            category: names.category(for: target.coordinate))
        }
        .environment(\.dayPhotoActions, photoActions)
        .modifier(DayPhotoSource(day: visibleDay, library: library, enabled: matchPhotos && !preparingArchive))
        .modifier(ItineraryPlaceNames(day: day, additional: stays.filter { !$0.isSystemOnly && $0.name == nil }.map { StoredCoordinate($0.center) }))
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
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink { SettingsView(recorder: recorder) } label: { Label("设置", systemImage: "person.circle").labelStyle(.iconOnly) }
            }
            ToolbarItem(placement: .topBarTrailing) { JournalLink(day: day, date: date, title: "今日日记").disabled(loading) }
        }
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

    @State private var photoCoordinate: CLLocationCoordinate2D?

    private func focus(_ id: RouteReviewEntry.ID?) {
        if let id, let entry = day?.entries.first(where: { $0.id == id }),
           let stay = stays.first(where: { $0.covers(entry) }) {
            expandedStays[stay.id] = true
        }
        selection = id
        photoCoordinate = nil
        focusRequest = UUID()
    }

    private func changeDrawer(_ next: Drawer) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            drawer = next
            drawerDrag = 0
        }
    }

    private func cycleDrawer() {
        changeDrawer(drawer == .half ? .full : drawer == .full ? .compact : .half)
    }

    private func drawerHandle(available: CGFloat) -> some View {
        Capsule().fill(.secondary.opacity(0.5)).frame(width: 38, height: 5)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(drawerGesture(available: available).exclusively(before: TapGesture().onEnded { _ in cycleDrawer() }))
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

    private func drawerHeight(_ state: Drawer, available: CGFloat) -> CGFloat {
        switch state {
        case .compact: min(available, max(headerHeight, 96))
        case .half: min(available, max(headerHeight, available * (textSize.isAccessibilitySize ? 0.76 : 0.53)))
        case .full: available
        }
    }

    private func drawerGesture(available: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($draggingDrawer) { _, active, _ in active = true }
            .onChanged { drawerDrag = $0.translation.height }
            .onEnded { value in
                guard abs(value.translation.height) > 20 else { changeDrawer(drawer); return }
                let projected = drawerHeight(drawer, available: available) - value.predictedEndTranslation.height
                if let next = Drawer.allCases.min(by: {
                    abs(drawerHeight($0, available: available) - projected) < abs(drawerHeight($1, available: available) - projected)
                }) {
                    changeDrawer(next)
                }
            }
    }

    private func recordingControl(available: CGFloat) -> some View {
        HStack(spacing: 12) {
            if recorder.automaticEnabled {
                Image(systemName: statusSymbol).font(.title2).foregroundStyle(RouteStyle.accent)
            } else {
                Button(action: primaryAction) {
                    Image(systemName: primarySymbol)
                        .offset(x: primarySymbol == "play.fill" ? 1.5 : 0)
                        .frame(width: 46, height: 46)
                        .foregroundStyle(.white).background(RouteStyle.accentFill, in: .circle)
                }
                .buttonStyle(RecordControlButtonStyle())
                .accessibilityLabel(primaryTitle)
                .disabled(recorder.state == .requestingPermission || (recorder.isDeletingRoute && recorder.state != .recording))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(status).font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityValue(recorder.automaticEnabled ? "已记录 \(recorder.automaticTrips.route?.pointCount ?? 0) 个定位点" : "")
                Text(statusDetail).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(drawerGesture(available: available))
            if recorder.state == .paused, let route = recorder.activeRoute {
                Menu {
                    if route.pointCount > 0 {
                        NavigationLink("回看当前路线") { RouteDetailView(routeID: route.id) }
                    }
                    Button("结束这次记录", action: recorder.finish).disabled(recorder.isDeletingRoute)
                    Button("丢弃这次记录", role: .destructive) { routeToDiscard = route }
                        .disabled(!recorder.canDelete(route))
                } label: { Label("记录选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly).frame(width: 44, height: 44) }
            }
        }
        .padding(.horizontal, RouteStyle.pageMargin)
        .padding(.bottom, 10)
    }

    private var statusDetail: String {
        if recorder.automaticEnabled {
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
