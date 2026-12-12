import CoreLocation
import CryptoKit
import EventKit
import SwiftData
import SwiftUI

@MainActor @Observable
final class ActivityCalendar {
    private var store: EKEventStore?
    private let defaults: UserDefaults
    private(set) var enabled: Bool
    private(set) var selected: String
    private(set) var pending = false
    private(set) var sources: [(id: String, name: String)] = []
    private(set) var revision = UUID()

    init(defaults: UserDefaults) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "activityCalendar")
        selected = defaults.string(forKey: "activityCalendarID") ?? ""
    }

    private var synthetic: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return ReviewTestFixture.scenario != nil
        #else
        return false
        #endif
    }

    var authorized: Bool {
        enabled && (synthetic || EKEventStore.authorizationStatus(for: .event) == .fullAccess)
    }

    func connect() async throws {
        guard !enabled, !pending else { return }
        pending = true
        defer { pending = false }
        if !synthetic {
            let source = EKEventStore()
            _ = try await source.requestFullAccessToEvents()
            store = source
        }
        enabled = true
        defaults.set(true, forKey: "activityCalendar")
        refresh()
    }

    func refresh() {
        revision = UUID()
        sources = []
        guard authorized else { store = nil; return }
        if synthetic {
            sources = [("demo", "测试日历")]
        } else {
            if store == nil { store = EKEventStore() }
            sources = store?.calendars(for: .event).map { ($0.calendarIdentifier, $0.title) } ?? []
        }
    }

    func change(to id: String, in container: ModelContainer) throws {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let records = try writer.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.calendarDigest != nil }))
        for record in records {
            record.calendarDigest = nil
            record.privateActivity = nil
        }
        if !records.isEmpty { try RouteMemoryChange.save(writer, including: records.map(\.key)) }
        selected = id
        defaults.set(id, forKey: "activityCalendarID")
        revision = UUID()
    }

    func disconnect(in container: ModelContainer) throws {
        try change(to: "", in: container)
        enabled = false
        defaults.removeObject(forKey: "activityCalendar")
        sources = []
        store = nil
    }

    func suggestion(for stay: StayEvent, window: DateInterval, place: String?) -> CalendarMatch? {
        guard authorized, !selected.isEmpty else { return nil }
        if synthetic {
            return selected == "demo" && place == "测试办公室"
                ? CalendarMatch(identifier: "fixture", title: "合成读书会", time: window, distance: 0, location: "") : nil
        }
        guard let store, let source = store.calendar(withIdentifier: selected) else { return nil }
        let filter = store.predicateForEvents(withStart: window.start, end: window.end, calendars: [source])
        let position = CLLocation(latitude: stay.coordinate.latitude, longitude: stay.coordinate.longitude)
        let candidates = store.events(matching: filter).compactMap { item -> CalendarMatch? in
            guard !item.isAllDay, item.status != .canceled, let id = item.eventIdentifier,
                  let start = item.startDate, let end = item.endDate, start < end,
                  let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.count <= 100 else { return nil }
            let address = item.location?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let text = (title + " " + address).lowercased()
            guard !["http:", "https:", "www.", "zoom", "teams.microsoft", "线上", "视频会议", "腾讯会议", "facetime"]
                .contains(where: { text.contains($0) }) else { return nil }
            return CalendarMatch(identifier: id, title: title, time: DateInterval(start: start, end: end),
                                 distance: item.structuredLocation?.geoLocation?.distance(from: position), location: address)
        }
        return CalendarMatch.suggestion(for: window, place: place, events: candidates)
    }
}

struct CalendarActivitySettings: View {
    @Environment(ActivityCalendar.self) private var source
    @Environment(\.modelContext) private var context
    @Environment(\.openURL) private var openURL
    @State private var consent = false
    @State private var failed = false

    var body: some View {
        Section {
            Toggle("用日历建议活动名称", isOn: Binding(get: { source.enabled }, set: { enabled in
                if enabled { consent = true }
                else {
                    do { try source.disconnect(in: context.container) }
                    catch { failed = true }
                }
            }))
            .disabled(source.pending)
            if source.enabled {
                if source.authorized {
                    Picker("使用的日历", selection: Binding(get: { source.selected }, set: { id in
                        guard id != source.selected else { return }
                        do { try source.change(to: id, in: context.container) }
                        catch { failed = true }
                    })) {
                        Text("未选择").tag("")
                        ForEach(source.sources, id: \.id) { item in Text(item.name).tag(item.id) }
                        if !source.selected.isEmpty && !source.sources.contains(where: { $0.id == source.selected }) {
                            Text("日历不可用").tag(source.selected)
                        }
                    }
                    .accessibilityIdentifier("calendar-picker")
                } else {
                    Button("在系统设置中允许访问日历") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
        } header: {
            Text("日历")
        } footer: {
            Text("只在选中停留时查找匹配的活动。关闭或更换日历会移除已确认的私人活动名称，保留留言。")
        }
        .alert("允许用日历建议活动名称？", isPresented: $consent) {
            Button("取消", role: .cancel) {}
            Button("继续") {
                Task {
                    do { try await source.connect() }
                    catch { failed = true }
                }
            }
        } message: {
            Text("系统需要日历完全访问权限。Life Mem 只读取你选定的日历，用时间和地点建议名称，不改写日历，也不分享活动名称。")
        }
        .alert("未能更新日历设置", isPresented: $failed) {
            Button("好", role: .cancel) {}
        } message: { Text("请检查权限和本机存储空间后重试。") }
    }
}

struct CalendarActivity: View {
    struct ID: Hashable {
        let key: RouteMemoryKey
        let window: DateInterval
        let place: String?
    }

    let key: RouteMemoryKey
    let stay: StayEvent
    let window: DateInterval
    let place: String?
    @Environment(ActivityCalendar.self) private var source
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var phase
    @Environment(\.dayMemories) private var memories
    @State private var match: CalendarMatch?
    @State private var editing = false
    @State private var originalDigest: String?
    @State private var originalName: String?
    @State private var draft = ""
    @State private var failed = false

    var body: some View {
        Group {
            if let match, phase == .active, source.authorized {
                let saved = memories.notes[key.value]
                let accepted = saved?.calendarDigest == digest(match)
                let name = accepted ? saved?.privateActivity ?? match.title : match.title
                Button {
                    originalDigest = saved?.calendarDigest
                    originalName = saved?.privateActivity
                    draft = name
                    editing = true
                } label: {
                    Label(accepted ? name : "是去参加「\(name)」吗？", systemImage: accepted ? "lock" : "calendar")
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("calendar-activity")
                .alert("私人活动名称", isPresented: $editing) {
                    TextField("活动名称", text: $draft)
                    Button(originalDigest != nil && !accepted ? "替换已有名称" : "保存") {
                        apply(match, remove: false)
                    }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.count > 100)
                    if accepted { Button("移除名称", role: .destructive) { apply(match, remove: true) } }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(originalDigest != nil && !accepted
                         ? "此停留已有其他日程的私人名称。替换后无法恢复原名称。"
                         : "仅用于本机停留详情，不进入日记分享。")
                }
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: phase == .active ? source.revision : nil) {
            editing = false
            draft = ""
            originalDigest = nil
            originalName = nil
            match = phase == .active ? source.suggestion(for: stay, window: window, place: place) : nil
        }
        .alert("活动已变化或保存失败，请重试", isPresented: $failed) { Button("好") {} }
    }

    private func digest(_ event: CalendarMatch) -> String {
        let fields = [source.selected, event.identifier, String(event.time.start.timeIntervalSinceReferenceDate), event.title]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))).base64EncodedString()
    }

    private func apply(_ event: CalendarMatch, remove: Bool) {
        guard phase == .active, event == source.suggestion(for: stay, window: window, place: place) else {
            failed = true
            match = nil
            return
        }
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try key.update(in: context.container) { memory, _ in
                guard memory.calendarDigest == originalDigest, memory.privateActivity == originalName else {
                    throw CocoaError(.fileWriteFileExists)
                }
                memory.calendarDigest = remove ? nil : digest(event)
                memory.privateActivity = remove || name == event.title ? nil : name
            }
        } catch { failed = true }
    }
}
