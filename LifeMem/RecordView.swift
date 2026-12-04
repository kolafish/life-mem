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
    @State private var expandedStays: Set<Date> = []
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
                    if selected != nil { Button("显示全天") { focus(nil) }.buttonStyle(.borderedProminent).padding(8) }
                }
                .frame(minHeight: drawer == .full ? area.size.height * 0.47 : 0)
                .frame(height: drawer == .full ? 0 : nil, alignment: .top)
                .clipped()
                .accessibilityHidden(drawer == .full)
                .allowsHitTesting(drawer != .full)
                VStack(spacing: 0) {
                    drawerHandle
                    recordingControl
                    LocationPermissionHint(recorder: recorder, banner: true)
                    if drawer != .compact {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 10) {
                                    if !entries.isEmpty || stays.contains(where: { !$0.isSystemOnly }) {
                                        Text("\(routeDistance(visibleDay.movingDistanceMeters)) · \(routeDuration(visibleDay.movingDuration)) · \(visibleDay.stopCountLabel)")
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
                .frame(maxHeight: drawer == .compact ? nil : drawer == .half ? area.size.height * (textSize.isAccessibilitySize ? 0.76 : 0.53) : .infinity, alignment: .top)
                .frame(maxWidth: .infinity)
                .background(RouteStyle.page)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let retryFailedArchive { ArchiveRetryBanner(retry: retryFailedArchive) }
        }
        .modifier(DayPhotoPicker())
        .modifier(EntryNotePresentation())
        .sheet(item: $namingTarget) { target in
            PlaceNamingView(target: target, initialName: resolver.label(near: target.coordinate, names: names),
                            category: names.category(for: target.coordinate))
        }
        .environment(\.dayPhotoActions, photoActions)
        .modifier(DayPhotoSource(day: visibleDay, library: library, enabled: matchPhotos && !preparingArchive))
        .modifier(ItineraryPlaceNames(day: day, additional: stays.filter { !$0.isSystemOnly && $0.name == nil }.map { StoredCoordinate($0.center) }))
        .onChange(of: date) { focus(nil); changeDrawer(.half) }
        .navigationTitle("今天")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
            expandedStays.insert(stay.id)
        }
        selection = id
        photoCoordinate = nil
        focusRequest = UUID()
    }

    private func changeDrawer(_ next: Drawer) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { drawer = next }
    }

    private var drawerHandle: some View {
        Button {
            changeDrawer(drawer == .half ? .full : drawer == .full ? .compact : .half)
        } label: {
            Capsule().fill(.secondary.opacity(0.5)).frame(width: 38, height: 5)
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("调整行程面板")
        .accessibilityValue(drawer.title)
        .accessibilityIdentifier("today-drawer")
        .accessibilityAdjustableAction { direction in
            if direction == .increment { changeDrawer(Drawer(rawValue: min(2, drawer.rawValue + 1)) ?? .full) }
            if direction == .decrement { changeDrawer(Drawer(rawValue: max(0, drawer.rawValue - 1)) ?? .compact) }
        }
        .highPriorityGesture(DragGesture(minimumDistance: 12).onEnded { value in
            let delta = value.translation.height
            guard abs(delta) > 20 else { return }
            let next = drawer.rawValue + (delta < 0 ? 1 : -1)
            if let next = Drawer(rawValue: next) { changeDrawer(next) }
        })
    }

    private var recordingControl: some View {
        HStack(spacing: 12) {
            if recorder.automaticEnabled {
                Image(systemName: statusSymbol).font(.title2).foregroundStyle(RouteStyle.accent)
            } else {
                Button(action: primaryAction) {
                    Image(systemName: primarySymbol).frame(width: 46, height: 46)
                        .foregroundStyle(.white).background(RouteStyle.accent, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(primaryTitle)
                .disabled(recorder.state == .requestingPermission || (recorder.isDeletingRoute && recorder.state != .recording))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(status).font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityValue(recorder.automaticEnabled ? "已记录 \(recorder.automaticTrips.route?.pointCount ?? 0) 个定位点" : "")
                Text(statusDetail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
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
