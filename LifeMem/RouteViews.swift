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

private struct ArchiveRequestKey: EnvironmentKey {
    static let defaultValue: ArchiveRequest? = nil
}

private struct ArchiveSummaryKey: EnvironmentKey {
    static let defaultValue: RouteSummary? = nil
}

extension EnvironmentValues {
    var archiveRequest: ArchiveRequest? {
        get { self[ArchiveRequestKey.self] }
        set { self[ArchiveRequestKey.self] = newValue }
    }

    var archiveSummary: RouteSummary? {
        get { self[ArchiveSummaryKey.self] }
        set { self[ArchiveSummaryKey.self] = newValue }
    }
}

private struct DetailLoadID: Equatable {
    let request: ArchiveRequest?
    let attempt: Int
}

private struct ArchiveDetailContent<Value, Content: View>: View {
    @Environment(\.archiveRequest) private var request
    @State private var attempt = 0
    @State private var phase = ArchiveDetailPhase<Value>.loading
    let fetch: @MainActor (ArchiveRequest) async throws -> Value
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        Group {
            switch phase {
            case .loading: ProgressView()
            case .ready(let value): content(value)
            case .failed:
                ContentUnavailableView {
                    Label("无法读取记录", systemImage: "exclamationmark.circle")
                } actions: {
                    Button("重试") { attempt += 1 }
                }
            }
        }
        .task(id: DetailLoadID(request: request, attempt: attempt)) {
            guard let request else { return }
            if let next = await ArchiveDetailPhase.read({ try await fetch(request) }), !Task.isCancelled {
                phase = next
            }
        }
    }
}

struct RecordedVisitDestination: View {
    let visit: RouteVisit
    @Environment(\.calendar) private var calendar
    @Environment(\.modelContext) private var context

    var body: some View {
        let date = calendar.startOfDay(for: visit.startedAt)
        ArchiveDetailContent { request in
            let result = try await AutomaticArchiveReader.shared.load(request.routes, visits: request.visits,
                                                                       scope: .day(date), in: context.container)
            return result.days.first { $0.date == date }
        } content: { day in
            if let day, let entry = day.entries.first(where: { $0.stay?.visitID == visit.id }) {
                RouteDayReviewView(day: day, focus: entry.id).environment(\.currentRouteReview, nil)
                    .accessibilityIdentifier("memory-source-\(Int(date.timeIntervalSince1970))")
            } else {
                ContentUnavailableView("这次到访已更新", systemImage: "calendar")
            }
        }
    }
}

struct VisitMemoryLink: View {
    let stay: StayEvent
    var includesFirstVisit = false
    var open: ((RouteVisit) -> Void)?
    @Environment(\.visitRecall) private var recall
    @Environment(\.calendar) private var calendar

    var body: some View {
        if stay.isCandidate != true, let memory = recall[stay.visitID], memory.previous != nil || includesFirstVisit {
            if let previous = memory.previous {
                Group {
                    if let open {
                        Button { open(previous) } label: { recallLabel(memory) }
                    } else {
                        NavigationLink {
                            RecordedVisitDestination(visit: previous)
                        } label: { recallLabel(memory) }
                    }
                }
                .buttonStyle(.plain)
                .font(.footnote)
                .foregroundStyle(RouteStyle.accent)
                .accessibilityIdentifier("visit-memory")
            } else {
                Label("首次记录到这里", systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("first-visit-memory")
            }
        }
    }

    private func recallLabel(_ memory: VisitRecallIndex.Memory) -> some View {
        Label(title(for: memory), systemImage: "clock.arrow.circlepath")
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func title(for memory: VisitRecallIndex.Memory) -> String {
        guard let previous = memory.previous else { return "首次记录到这里" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: previous.startedAt),
                                           to: calendar.startOfDay(for: memory.visit.startedAt)).day ?? 0
        let when = previous.startedAt.formatted(.dateTime.month().day().hour().minute())
        return days > 0 ? "上次记录在 \(days) 天前 · \(when)" : "同日上次到访 · \(when)"
    }
}

struct RouteDetailView: View {
    let routeID: UUID

    @Environment(\.archiveRequest) private var request
    @Environment(\.modelContext) private var context
    @AppStorage("matchDayPhotos") private var matchDayPhotos = false
    @State private var selectedDate: Date?

    private typealias Detail = (days: [RouteReviewDay], archive: RouteReview)

    var body: some View {
        ArchiveDetailContent { request -> Detail? in
            try await AutomaticArchiveReader.shared.detailIfRecorded(routeID, request: request, in: context.container)
        } content: { result in
            content(result)
        }
    }

    @ViewBuilder private func content(_ result: Detail?) -> some View {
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
        } else {
            ContentUnavailableView("这条路线没有定位记录", systemImage: "map")
                .navigationTitle("路线回看")
        }
    }
}

struct RouteArchiveView: View {
    let recorder: RouteRecorder
    @State private var path: [UUID] = []
    var body: some View {
        NavigationStack(path: $path) {
            ManagedRecordList(recorder: recorder)
                .navigationDestination(for: UUID.self) { RouteDetailView(routeID: $0) }
        }
    }
}

private struct ManagedRecordList: View {
    let recorder: RouteRecorder

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \RecordedRoute.startedAt, order: .reverse)
    private var routes: [RecordedRoute]
    @Environment(\.modelContext) private var context
    @Query(sort: \RecordedVisit.receivedAt, order: .reverse) private var visits: [RecordedVisit]
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var visitToDelete: RecordedVisit?
    @State private var routeToDelete: RecordedRoute?
    @State private var deleteFailed = false
    @State private var receiptFailure: RemovedVisitReceipt.ReadFailure?

    var body: some View {
        Group {
            if routes.isEmpty && visits.isEmpty {
                ContentUnavailableView("没有可管理的记录", systemImage: "tray")
            } else {
                List {
                    if !routes.isEmpty {
                        Section("路线") {
                            let groups = Dictionary(grouping: routes, by: \.recordingID)
                            ForEach(routes.filter { $0.continuationOf == nil }) { route in
                                let chunks = groups[route.id] ?? [route]
                                let distance = routeDistance(chunks.reduce(0) { $0 + $1.distanceMeters })
                                NavigationLink(value: route.id) {
                                    ReviewTextRow(
                                        title: route.startedAt.formatted(date: .abbreviated, time: .shortened),
                                        detail: chunks.first?.isFinished == true ? distance : "未结束 · \(route.pointCount == 0 ? "还没有定位点" : distance)"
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
                                let start = visit.arrivalDate ?? visit.departureDate ?? visit.receivedAt
                                let arrival = start.formatted(date: .abbreviated, time: .shortened)
                                let departure = visit.departureDate.map { "离开 " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "尚未收到离开时间"
                                let coordinate = CLLocationCoordinate2D(latitude: visit.latitude, longitude: visit.longitude)
                                let title = resolver.label(near: coordinate, names: names) ?? "未命名地点"
                                ReviewTextRow(title: title, detail: "\(arrival) · \(departure)")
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
        .modifier(ItineraryPlaceNames(additional: visits.map { StoredCoordinate(.init(latitude: $0.latitude, longitude: $0.longitude)) }))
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
                catch {
                    receiptFailure = error as? RemovedVisitReceipt.ReadFailure
                    deleteFailed = true
                }
            }
            Button("取消", role: .cancel) {}
        } message: { visit in
            if recorder.isCurrentVisit(visit) {
                Text("笔记、照片和语音会删除，路线会保留。为防这次停留再次出现，到达与离开的时间、位置和定位精度会暂存在这台 iPhone 上，停止系统停留记录后清除。")
            } else {
                Text("这次停留的笔记、照片和语音也会删除。行程路线会保留。")
            }
        }
        .alert("暂时无法删除记录", isPresented: $deleteFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text(receiptFailure.map { "该停留仍保留在本机。" + $0.recoveryMessage } ?? "请检查设备的可用存储空间后重试。")
        }
    }

    private func delete(_ route: RecordedRoute) async {
        do {
            try await recorder.delete(route)
        } catch {
            receiptFailure = nil
            deleteFailed = true
        }
    }
}
