import MapKit
import SwiftData
import SwiftUI

private struct VisitRecallKey: EnvironmentKey {
    static let defaultValue = VisitRecallIndex()
}

extension EnvironmentValues {
    var visitRecall: VisitRecallIndex {
        get { self[VisitRecallKey.self] }
        set { self[VisitRecallKey.self] = newValue }
    }
}

struct ArchiveRequest: Equatable, Sendable {
    let routes: RouteReviewRevision
    let visits: [RouteReviewCache.VisitVersion]
}

private struct ArchiveRequestKey: EnvironmentKey {
    static let defaultValue: ArchiveRequest? = nil
}

extension EnvironmentValues {
    var archiveRequest: ArchiveRequest? {
        get { self[ArchiveRequestKey.self] }
        set { self[ArchiveRequestKey.self] = newValue }
    }
}

struct RecordedVisitDestination: View {
    let visit: RouteVisit
    @Environment(\.calendar) private var calendar
    @Environment(\.archiveRequest) private var request
    @Environment(\.modelContext) private var context
    @State private var day: RouteReviewDay?
    @State private var loaded = false

    var body: some View {
        let date = calendar.startOfDay(for: visit.startedAt)
        Group {
            if let day, let entry = day.entries.first(where: { $0.stay?.visitID == visit.id }) {
                RouteDayReviewView(day: day, focus: entry.id).environment(\.currentRouteReview, nil)
                    .accessibilityIdentifier("memory-source-\(Int(date.timeIntervalSince1970))")
            } else if loaded {
                ContentUnavailableView("这次到访已更新", systemImage: "calendar")
            } else { ProgressView() }
        }
        .task(id: request) {
            guard let request else { return }
            let result = try? await AutomaticArchiveReader.shared.load(request.routes, visits: request.visits,
                                                                       scope: .day(date), in: context.container)
            guard !Task.isCancelled else { return }
            day = result?.days.first { $0.date == date }
            loaded = true
        }
    }
}

struct VisitMemoryLink: View {
    let stay: StayEvent
    @Environment(\.visitRecall) private var recall
    @Environment(\.calendar) private var calendar

    var body: some View {
        if stay.isCandidate != true, let memory = recall[stay.visitID] {
            NavigationLink {
                RecordedVisitDestination(visit: memory.previous ?? memory.visit)
            } label: {
                if let previous = memory.previous {
                    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: previous.startedAt),
                                                       to: calendar.startOfDay(for: memory.visit.startedAt)).day ?? 0
                    let when = previous.startedAt.formatted(.dateTime.month().day().hour().minute())
                    Text(days > 0 ? "上次记录在 \(days) 天前 · \(when)" : "同日上次到访 · \(when)")
                } else { Text("首次记录到这里") }
            }
            .font(.footnote)
            .accessibilityIdentifier("visit-memory")
        }
    }
}

struct RouteDetailView: View {
    let route: RecordedRoute

    @Environment(\.archiveRequest) private var request
    @Environment(\.modelContext) private var context
    @AppStorage("matchDayPhotos") private var matchDayPhotos = false
    @State private var selectedDate: Date?

    @State private var result: (days: [RouteReviewDay], archive: RouteReview)?
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) { content }.task(id: request) {
            guard let request else { return }
            guard route.pointCount > 0 else { result = nil; loaded = true; return }
            let value = try? await AutomaticArchiveReader.shared.detail(route.id, revision: request.routes, visits: request.visits, in: context.container)
            guard !Task.isCancelled else { return }
            result = value
            loaded = true
        }
    }

    @ViewBuilder private var content: some View {
        let days = result?.days ?? []
        if let day = days.first(where: { $0.date == selectedDate }) ?? days.first {
            let fullDay = matchDayPhotos ? result?.archive.days.first { $0.date == day.date } : nil
            RouteDayReviewView(day: day, fullPhotoDay: fullDay)
                .environment(\.currentRouteReview, nil)
                .id(day.id)
                .toolbar {
                    if days.count > 1 {
                        ToolbarItem(placement: .topBarTrailing) {
                            DayPickerHeader(
                                days: days,
                                selection: Binding(get: { day.date }, set: { selectedDate = $0 })
                            )
                        }
                    }
                }
        } else if !loaded { ProgressView() } else {
            ContentUnavailableView("这条路线没有定位记录", systemImage: "map")
                .navigationTitle("路线回看")
        }
    }
}

struct RouteArchiveView: View {
    let recorder: RouteRecorder
    private struct Destination: Hashable { let routeID: UUID }

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \RecordedRoute.startedAt, order: .reverse)
    private var routes: [RecordedRoute]
    @Environment(\.modelContext) private var context
    @Query(sort: \RecordedVisit.receivedAt, order: .reverse) private var visits: [RecordedVisit]
    @State private var visitToDelete: RecordedVisit?
    @State private var routeToDelete: RecordedRoute?
    @State private var deleteFailed = false

    var body: some View {
        Group {
            if routes.isEmpty && visits.isEmpty {
                ContentUnavailableView("没有可管理的记录", systemImage: "tray")
            } else {
                List {
                    if !routes.isEmpty {
                        Section("路线") {
                            ForEach(routes) { route in
                                NavigationLink(value: Destination(routeID: route.id)) {
                                    ReviewTextRow(
                                        title: route.startedAt.formatted(date: .abbreviated, time: .shortened),
                                        detail: route.isFinished ? route.formattedDistance : "未结束 · \(route.pointCount == 0 ? "还没有定位点" : route.formattedDistance)"
                                    )
                                }
                                .accessibilityIdentifier("managed-route")
                                .swipeActions(allowsFullSwipe: false) {
                                    if recorder.canDelete(route) {
                                        Button(role: .destructive) { routeToDelete = route } label: {
                                            Label("删除", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if !visits.isEmpty {
                        Section("系统停留") {
                            ForEach(visits) { visit in
                                ReviewTextRow(title: (visit.arrivalDate ?? visit.departureDate ?? visit.receivedAt).formatted(date: .abbreviated, time: .shortened),
                                              detail: visit.departureDate.map { "离开 · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "尚未收到离开时间")
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier("managed-system-visit")
                                    .swipeActions(allowsFullSwipe: false) {
                                        Button(role: .destructive) { visitToDelete = visit } label: { Label("删除", systemImage: "trash") }
                                    }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationDestination(for: Destination.self) { destination in
            if let route = routes.first(where: { $0.id == destination.routeID }) { RouteDetailView(route: route) }
        }
        .navigationTitle("管理记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") { dismiss() }
            }
        }
        .confirmationDialog("删除这条路线？", isPresented: Binding(
            get: { routeToDelete != nil },
            set: { if !$0 { routeToDelete = nil } }
        ), titleVisibility: .visible, presenting: routeToDelete) { route in
            Button("删除路线", role: .destructive) { Task { await delete(route) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这条路线及其所有日期的定位点将从手机中删除。")
        }
        .confirmationDialog("删除这次系统停留？", isPresented: Binding(
            get: { visitToDelete != nil }, set: { if !$0 { visitToDelete = nil } }
        ), titleVisibility: .visible, presenting: visitToDelete) { visit in
            Button("删除系统停留", role: .destructive) {
                do { try recorder.deleteVisit(id: visit.id) }
                catch { deleteFailed = true }
            }
            Button("取消", role: .cancel) {}
        } message: { visit in
            if recorder.isCurrentVisit(visit) {
                Text("同时删除这次停留的笔记、照片和语音。为防止系统重复写入，本机会加密保留到离时间、位置和精度，直到关闭自动记录或结束本轮停留监听。GPS 路线会保留。")
            } else {
                Text("同时删除保存在这次系统停留上的笔记、照片和语音。GPS 路线会保留。")
            }
        }
        .alert("暂时无法删除记录", isPresented: $deleteFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查设备的可用存储空间后重试。")
        }
    }

    private func delete(_ route: RecordedRoute) async {
        do {
            try await recorder.delete(route)
        } catch {
            deleteFailed = true
        }
    }
}
