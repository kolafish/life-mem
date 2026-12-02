import SwiftUI
import UIKit

struct RecordView: View {
    let date: Date
    let recorder: RouteRecorder
    let day: RouteReviewDay?
    let loading: Bool
    let stays: [TodayPlaceStay]
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var focusedEntry: FocusedEntry?
    @State private var routeToDiscard: RecordedRoute?
    @State private var discardFailed = false

    private var status: String {
        if recorder.automaticEnabled {
            if recorder.automaticNeedsSettings { return "等待定位授权" }
            if recorder.automaticTrips.route?.isFinished == false { return "正在自动记录" }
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
            return recorder.automaticTrips.route?.isFinished == false ? "location.circle.fill" : "clock"
        }
        return switch recorder.state {
        case .idle: "location.circle"
        case .requestingPermission: "location.circle"
        case .recording: "location.circle.fill"
        case .paused: "pause.circle.fill"
        }
    }

    private struct FocusedEntry: Identifiable {
        let day: RouteReviewDay
        let id: RouteReviewEntry.ID
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusCard
                VStack(alignment: .leading, spacing: 12) {
                    Text(day?.placeSequence { resolver.label(near: $0, names: names) } ?? "今天的行程")
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("today-title")
                    itinerary
                }
                .routeCard()
                LocationPermissionHint(recorder: recorder)
            }
            .padding(RouteStyle.pageMargin)
        }
        .background(RouteStyle.page)
        .modifier(ItineraryPlaceNames(day: day, additional: stays.filter { $0.name == nil }.map { StoredCoordinate($0.center) }))
        .navigationTitle("今天")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { JournalLink(day: day, date: date).disabled(loading) }
        }
        .sheet(item: $focusedEntry) { entry in
            NavigationStack {
                RouteDayReviewView(day: entry.day, focus: entry.id)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { focusedEntry = nil }
                        }
                    }
            }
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

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(status, systemImage: statusSymbol)
                .font(.title3.weight(.semibold))
                .accessibilityValue(recorder.automaticEnabled ? "已记录 \(recorder.automaticTrips.route?.pointCount ?? 0) 个定位点" : "")
            Text(statusDetail).font(.subheadline).foregroundStyle(.secondary)
            if !recorder.automaticEnabled {
                Button(action: primaryAction) {
                    Label(primaryTitle, systemImage: primarySymbol)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(recorder.state == .requestingPermission || (recorder.isDeletingRoute && recorder.state != .recording))
            }

            if recorder.state == .paused, let route = recorder.activeRoute {
                if route.pointCount > 0 {
                    NavigationLink {
                        RouteDetailView(route: route)
                    } label: {
                        Label("回看当前路线", systemImage: "map")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                Button(action: recorder.finish) {
                    Text("结束这次记录").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .tint(.primary)
                .disabled(recorder.isDeletingRoute)
                Button(role: .destructive) { routeToDiscard = route } label: {
                    Text("丢弃这次记录").frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(!recorder.canDelete(route))
            }
        }
        .routeCard()
    }

    private var itinerary: some View {
        DayTimelineList(date: date, day: day, stays: stays, workoutStays: stays, loading: loading, showsGaps: false) { entry in
            if let day { entryButton(entry, in: day) }
        }
    }

    @ViewBuilder
    private func entryButton(_ entry: RouteReviewEntry, in day: RouteReviewDay) -> some View {
        Button { focusedEntry = FocusedEntry(day: day, id: entry.id) } label: {
            let name = day.title(for: entry) { resolver.label(near: $0, names: names) }
            HStack {
                ReviewTextRow(title: name, detail: nil, time: clockRange(entry.startedAt, entry.endedAt))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(RouteRowButtonStyle())
        .accessibilityIdentifier(entry.stay == nil ? "today-entry" : "today-stop")
        if let stay = entry.stay { VisitMemoryLink(stay: stay) }
    }

    private var statusDetail: String {
        if recorder.automaticEnabled {
            if recorder.automaticNeedsSettings { return "授权后将自动开始监听。" }
            if recorder.locationUnavailable { return "正在等待定位信号。" }
            if recorder.automaticTrips.route?.isFinished == false { return "路线正在保存到这台 iPhone 上。" }
            return "可以锁屏。检测到移动后会保存路线。"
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
