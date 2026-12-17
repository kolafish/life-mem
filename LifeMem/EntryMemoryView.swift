import AVFAudio
import AppIntents
import SwiftData
import SwiftUI

// SwiftUI can recreate a presented editor when a system permission alert closes.
@Observable @MainActor
private final class EntryNoteTarget: Identifiable {
    enum Source {
        case entry(RouteMemoryKey)
        case siri(String)

        @MainActor func update(in container: ModelContainer, edit: (RouteMemory) -> Void) throws {
            switch self {
            case .entry(let key): try key.update(in: container) { memory, _ in edit(memory) }
            case .siri(let key): try SiriMemory.update(key, in: container, edit: edit)
            }
        }
    }

    let source: Source
    let title: String
    let time: String
    var text: String
    var storedDraft: String
    var saveError = false
    let drafts = NoteDraftSaver()
    let dictation = NoteDictation()
    var voiceStart: Task<Void, Never>?

    init(source: Source, title: String, time: String, initial: String) {
        self.source = source
        self.title = title
        self.time = time
        text = initial
        storedDraft = initial
    }

    func endInput() {
        voiceStart?.cancel()
        voiceStart = nil
        dictation.interrupt()
    }
}

private struct EditEntryNoteKey: EnvironmentKey {
    static let defaultValue: (EntryNoteTarget) -> Void = { _ in }
}

private extension EnvironmentValues {
    var editEntryNote: (EntryNoteTarget) -> Void {
        get { self[EditEntryNoteKey.self] }
        set { self[EditEntryNoteKey.self] = newValue }
    }
}

struct EntryNotePresentation: ViewModifier {
    @State private var target: EntryNoteTarget?

    func body(content: Content) -> some View {
        content
            .environment(\.editEntryNote, { target = $0 })
            .sheet(item: Binding(get: { target }, set: { next in
                if next == nil {
                    target?.drafts.cancel()
                    target?.endInput()
                }
                target = next
            })) { item in
                EntryNoteEditor(note: item)
            }
    }
}

struct EntryMemoryView: View {
    let entry: RouteReviewEntry
    let key: RouteMemoryKey
    let title: String
    let time: String
    var compact = false
    var moment = false
    @Environment(\.dayMemories) private var memories
    @Environment(\.modelContext) private var context
    @State private var readFailed = false
    @Environment(\.editEntryNote) private var editNote

    var body: some View {
        let memory = memories.notes[key.value]
        let note = memory?.text ?? ""
        if compact || !note.isEmpty || (!moment && memory?.draft != nil) {
            Button(action: openEditor) {
                Label(compact ? "留言" : note.isEmpty ? (memory?.draft == nil ? "留一句话" : "继续编辑草稿") : note,
                      systemImage: note.isEmpty ? "square.and.pencil" : "quote.opening")
                    .font(moment ? DesignSystem.Typography.serif(.title3) : .subheadline)
                    .multilineTextAlignment(.leading)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 44, minHeight: 44, alignment: compact ? .center : .leading)
            }
            .accessibilityLabel(note.isEmpty ? (memory?.draft == nil ? "留一句话" : "继续编辑草稿") : note)
            .accessibilityIdentifier(compact && !note.isEmpty ? "edit-entry-note" : "entry-note")
            .alert("暂时无法读取这段文字", isPresented: $readFailed) {
                Button("重试", action: openEditor)
                Button("关闭", role: .cancel) {}
            }
        }
    }

    private func openEditor() {
        do {
            // A failed attachment read or an older day snapshot must never seed an empty edit.
            let reader = ModelContext(context.container)
            let saved = try key.existingMemory(in: reader)
            MemoPlayback.stopActive()
            let source: EntryNoteTarget.Source = key.isQuickNote ? .siri(key.value) : .entry(key)
            editNote(EntryNoteTarget(source: source, title: title, time: time, initial: saved?.draft ?? saved?.text ?? ""))
        } catch { readFailed = true }
    }
}

extension EnvironmentValues {
    @Entry var siriTimeline: SiriTimeline? = nil
}

/// Standalone saves do not change a route's revision. Refresh independently of GPS updates.
struct SiriTimelineSource: ViewModifier {
    private actor Reader {
        func read(container: ModelContainer, calendar: Calendar) throws -> SiriTimeline {
            let context = ModelContext(container)
            return SiriTimeline(records: try context.fetch(SiriMemory.list), calendar: calendar)
        }
    }

    private struct Request: Equatable {
        let calendar: Calendar
        let revision: Int
    }

    @Environment(\.modelContext) private var context
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var phase
    @State private var timeline: SiriTimeline?
    @State private var reader = Reader()
    @State private var revision = 0
    @State private var failed = false

    func body(content: Content) -> some View {
        content
            .environment(\.siriTimeline, timeline)
            .task(id: phase == .active ? Request(calendar: calendar, revision: revision) : nil) {
                guard phase == .active else { return }
                do {
                    let result = try await reader.read(container: context.container, calendar: calendar)
                    if !Task.isCancelled { timeline = result }
                } catch {
                    if !Task.isCancelled {
                        timeline = nil
                        failed = true
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { notice in
                guard phase == .active else { return }
                if let scope = RouteMemoryChange.scope(of: notice),
                   !scope.keys.contains(where: { QuickNoteSource(key: $0) != nil }) { return }
                revision += 1
            }
            .alert("暂时无法读取留言", isPresented: $failed) {
                Button("重试") { revision += 1 }
                Button("关闭", role: .cancel) {}
            }
    }
}

private extension View {
    func confirmSiriDeletion(_ presented: Binding<Bool>, delete: @escaping () -> Void) -> some View {
        alert("删除这条留言？", isPresented: presented) {
            Button("删除", role: .destructive, action: delete)
            Button("取消", role: .cancel) {}
        } message: { Text("删除后无法恢复。行程和其他留言会保留。") }
    }
}

private struct SiriNoteMenu: View {
    let note: SiriTimeline.Note
    var hidden = false
    @Environment(\.modelContext) private var context
    @State private var confirmsDelete = false
    @State private var failed = false

    var body: some View {
        Menu {
            Button {
                do { try SiriMemory.setHidden(!hidden, key: note.id, in: context.container) }
                catch { failed = true }
            } label: {
                Label(hidden ? "恢复显示" : "隐藏留言", systemImage: hidden ? "eye" : "eye.slash")
            }
            Button(role: .destructive) { confirmsDelete = true } label: {
                Label("删除留言", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("留言选项")
        .accessibilityValue(note.time.formatted(date: .abbreviated, time: .shortened))
        .accessibilityIdentifier("siri-note-options")
        .confirmSiriDeletion($confirmsDelete) {
            do { try SiriMemory.delete(note.id, in: context.container) }
            catch { failed = true }
        }
        .alert("未能更改留言", isPresented: $failed) {
            Button("好", role: .cancel) {}
        } message: { Text("请检查可用空间，再试一次。") }
    }
}

struct SiriNoteRows: View {
    let notes: [SiriTimeline.Note]
    var standalone = false
    var moment = false
    @Environment(\.editEntryNote) private var editNote
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    var body: some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(notes) { note in
                    let time = note.time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                    let place = note.site.flatMap { resolver.label(near: $0.coordinate, names: names) }
                    HStack(alignment: .top, spacing: 4) {
                        Button {
                            MemoPlayback.stopActive()
                            editNote(EntryNoteTarget(source: .siri(note.id), title: place ?? note.source.title,
                                                     time: time, initial: note.draft ?? note.text))
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if !moment {
                                    Image(systemName: "text.bubble")
                                        .font(.caption)
                                        .foregroundStyle(DesignSystem.Colors.brand)
                                        .accessibilityHidden(true)
                                    Text(verbatim: time)
                                        .font(.caption.monospacedDigit().weight(.medium))
                                        .foregroundStyle(DesignSystem.Colors.brand)
                                        .fixedSize()
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    if moment || note.source != .siri {
                                        Text(moment ? note.source.title + " · " + time : note.source.title)
                                            .font(.caption.weight(.medium)).foregroundStyle(DesignSystem.Colors.brand)
                                    }
                                    if standalone, let place { Text(place).font(.caption).foregroundStyle(.secondary) }
                                    Text(note.text.isEmpty ? "继续编辑草稿" : note.text)
                                        .font(moment ? DesignSystem.Typography.serif(.title3) : .subheadline)
                                        .foregroundStyle(DesignSystem.Colors.ink)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("entry-note")
                        SiriNoteMenu(note: note)
                    }
                }
            }
        }
    }
}

struct SiriMemoriesView: View {
    @AppStorage("momentHomeEnabled") private var momentHomeEnabled = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text("「嘿 Siri，生活记忆留句话」")
                    .font(.headline)
                Text("等 Siri 问「想记下什么？」后再说内容。只保存文字，优先关联当前地点和行程。没有定位也可以留言。")
                Text("要在锁屏时使用，请在 iPhone 设置中允许锁定时使用 Siri。重启后请先解锁一次。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                DisclosureGroup("Siri 没听懂？") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("点下方按钮，在「快捷指令」里试运行 Life Mem 的「记一句话」。")
                        ShortcutsLink()
                            .accessibilityIdentifier("siri-shortcuts-link")
                        Text("也可以新建一条快捷指令，添加 Life Mem 的「记一句话」操作，在「留言」参数中选择「每次均询问」变量，将快捷指令命名为「沿途随记」。以后说「嘿 Siri，沿途随记」。")
                    }
                    .font(.subheadline)
                    .padding(.top, 8)
                }
                HStack {
                    Text("留言").font(.headline)
                    Spacer()
                    HiddenSiriNotesButton()
                }
                SiriNoteList(hidden: false)
            }
            .padding()
        }
        .background(RouteStyle.page)
        .navigationTitle(momentHomeEnabled ? "随记与 Siri 留言" : "Siri 留言")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct HiddenSiriNotesButton: View {
    var date: Date?
    @Environment(\.scenePhase) private var phase
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("已隐藏的留言", systemImage: "eye.slash")
                .labelStyle(.titleAndIcon)
                .font(.footnote)
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("hidden-siri-notes")
        .sheet(isPresented: $presented) {
            NavigationStack {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        Text("仅在这里查看。恢复显示后，留言会回到时间线和搜索结果，并可按原有关联收录到日记。")
                            .font(.footnote).foregroundStyle(.secondary)
                        SiriNoteList(hidden: true, date: date)
                    }
                    .padding()
                }
                .accessibilityIdentifier("hidden-siri-list")
                .background(RouteStyle.page)
                .navigationTitle(date == nil ? "已隐藏的留言" : "当天隐藏的留言")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { presented = false } }
            }
            .privacySensitive()
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { presented = false }
        }
    }
}

private struct SiriNoteList: View {
    @AppStorage("momentHomeEnabled") private var momentHomeEnabled = false
    let hidden: Bool
    var date: Date?
    @Environment(\.siriTimeline) private var timeline
    @Environment(\.calendar) private var calendar
    @State private var notes: [SiriTimeline.Note] = []
    @State private var readFailed = false
    @Environment(\.modelContext) private var context
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(\.editEntryNote) private var editNote

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if readFailed {
                Button("未能读取留言，点按重试") { reload() }
            } else if notes.isEmpty {
                let none = momentHomeEnabled ? "还没有留言" : "还没有 Siri 留言"
                let emptyMessage = timeline?.hiddenDates.isEmpty == false ? "所有留言都已隐藏" : none
                Text(hidden ? "没有隐藏的留言" : emptyMessage).foregroundStyle(.secondary)
            }
            ForEach(notes) { note in
                let time = note.time.formatted(date: .abbreviated, time: .shortened)
                let location = place(for: note)
                HStack(alignment: .top, spacing: 4) {
                    let contents = VStack(alignment: .leading, spacing: 6) {
                        Text(note.source.title + " · " + time + " · " + location).font(.caption).foregroundStyle(.secondary)
                        Text(note.text.isEmpty ? "继续编辑草稿" : note.text).foregroundStyle(.primary)
                            .lineLimit(hidden ? nil : 4).multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if hidden {
                        contents
                    } else {
                        Button {
                            MemoPlayback.stopActive()
                            editNote(EntryNoteTarget(source: .siri(note.id), title: location, time: time, initial: note.draft ?? note.text))
                        } label: { contents.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("siri-memory")
                    }
                    SiriNoteMenu(note: note, hidden: hidden)
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
                .padding(.vertical, 12)
                .background(DesignSystem.Colors.surface, in: .rect(cornerRadius: 14))
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
            reload()
        }
    }

    private func reload() {
        do {
            let reader = ModelContext(context.container)
            notes = try reader.fetch(SiriMemory.list).compactMap { memory in
                guard (memory.siriHiddenAt != nil) == hidden, let note = SiriTimeline.Note(memory) else { return nil }
                if let date, !calendar.isDate(note.time, inSameDayAs: date) { return nil }
                return note
            }
            readFailed = false
        } catch {
            notes = []
            readFailed = true
        }
    }

    private func place(for note: SiriTimeline.Note) -> String {
        guard let coordinate = note.site?.coordinate else { return "未记录位置" }
        return resolver.label(near: coordinate, names: names) ?? "已记录位置"
    }
}

private struct EntryNoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var note: EntryNoteTarget
    @FocusState private var typing: Bool
    @State private var confirmsDelete = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(note.title).font(.headline)
                HStack {
                    Text(note.time).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    if case .siri = note.source {
                        Spacer()
                        Button("清空", role: .destructive) { note.text = "" }
                            .disabled(note.dictation.phase != .idle || note.text.isEmpty)
                    }
                }
                TextEditor(text: $note.text)
                    .focused($typing)
                    .allowsHitTesting(note.dictation.phase != .listening && note.dictation.phase != .finishing)
                    .accessibilityLabel("这次记录的一句话")
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(.background, in: .rect(cornerRadius: 12))
                    .onChange(of: note.text) { scheduleDraft() }
                if note.dictation.phase == .listening { CaptureStatus(text: "正在听写") }
                if let message = note.dictation.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("note-dictation-message")
                }
                Button {
                    if note.dictation.phase == .idle {
                        note.voiceStart = Task {
                            var prefix: String?
                            await note.dictation.start { words in
                                let original = prefix ?? note.text
                                prefix = original
                                note.text = NoteTranscript.join(original, words)
                            }
                        }
                    } else { note.dictation.stop() }
                } label: {
                    Label(voiceButtonTitle, systemImage: note.dictation.phase == .idle ? "mic" : "stop.circle")
                        .frame(minHeight: 44)
                }
                .disabled(note.dictation.phase == .finishing)
                .accessibilityIdentifier("note-dictation")
            }
            .padding()
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("留一句话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") {
                    note.drafts.cancel()
                    note.endInput()
                    if note.text == note.storedDraft { dismiss() } else { persist(note.text, operation: .close) }
                } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if case .siri = note.source, note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            confirmsDelete = true
                        } else { persist(note.text, operation: .publish) }
                    }
                        .disabled(note.dictation.phase != .idle)
                }
            }
            .interactiveDismissDisabled(note.text != note.storedDraft)
            .confirmSiriDeletion($confirmsDelete) { persist("", operation: .publish) }
            .alert("未能保存文字", isPresented: $note.saveError) {
                Button("重试") { if let operation = note.drafts.retry { persist(note.text, operation: operation) } }
                Button("继续编辑", role: .cancel) { note.drafts.clearRetry() }
            } message: { Text("请检查可用空间，文字仍在编辑框中。") }
        }
        .onChange(of: note.dictation.phase) { _, phase in
            if phase == .listening { typing = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            flushDraft()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase == .inactive && note.dictation.phase == .listening) {
                note.endInput()
                flushDraft()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               AVAudioSession.InterruptionType(rawValue: raw) == .began { note.endInput() }
        }
    }

    private var voiceButtonTitle: String {
        switch note.dictation.phase {
        case .idle: "语音输入"
        case .authorizing: "取消启动语音"
        case .listening: "停止转写"
        case .finishing: "正在整理文字…"
        }
    }

    private func flushDraft() {
        note.drafts.cancel()
        if note.text != note.storedDraft { persist(note.text, operation: .draft) }
    }

    private func scheduleDraft() {
        guard note.text != note.storedDraft else { note.drafts.cancel(); return }
        guard scenePhase == .active else {
            persist(note.text, operation: .draft)
            return
        }
        note.drafts.schedule {
            guard note.text != note.storedDraft else { return }
            persist(note.text, operation: .draft)
        }
    }

    private func persist(_ value: String, operation: NoteDraftSaver.Write) {
        note.drafts.cancel()
        do {
            try note.source.update(in: context.container) { memory in
                if operation != .publish {
                    memory.draft = value == memory.text ? nil : value
                } else {
                    memory.text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    memory.draft = nil
                }
            }
            if note.drafts.retry == operation { note.drafts.clearRetry() }
            note.storedDraft = value
            if operation != .draft { dismiss() }
        } catch {
            note.drafts.failed(operation)
            note.saveError = true
        }
    }
}
