import AVFAudio
import SwiftData
import SwiftUI

private struct EntryNoteTarget: Identifiable {
    let key: RouteMemoryKey
    let title: String
    let time: String
    let initial: String
    var id: String { key.value }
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
            .sheet(item: $target) { item in
                EntryNoteEditor(key: item.key, title: item.title, time: item.time, initial: item.initial)
            }
    }
}

struct EntryMemoryView: View {
    let entry: RouteReviewEntry
    let key: RouteMemoryKey
    let title: String
    let time: String
    let selected: Bool
    @Environment(\.dayMemories) private var memories
    @Environment(\.modelContext) private var context
    @State private var readFailed = false
    @Environment(\.editEntryNote) private var editNote

    var body: some View {
        let memory = memories.notes[key.value]
        let note = memory?.text ?? ""
        EntryPhotosView(entry: entry, key: key, selected: selected)
        if selected || !note.isEmpty || memory?.draft != nil {
            Button(action: openEditor) {
                Label(note.isEmpty ? (memory?.draft == nil ? "留一句话" : "继续编辑草稿") : note,
                      systemImage: note.isEmpty ? "square.and.pencil" : "quote.opening")
                    .font(.subheadline)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("entry-note")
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
            editNote(EntryNoteTarget(key: key, title: title, time: time, initial: saved?.draft ?? saved?.text ?? ""))
        } catch { readFailed = true }
    }
}

private struct EntryNoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    let key: RouteMemoryKey
    let title: String
    let time: String
    @State private var text: String
    @State private var saveError = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var dictation = NoteDictation()
    @State private var voiceStart: Task<Void, Never>?
    @FocusState private var typing: Bool
    @State private var drafts = NoteDraftSaver()
    @State private var storedDraft: String

    init(key: RouteMemoryKey, title: String, time: String, initial: String) {
        self.key = key
        self.title = title
        self.time = time
        _text = State(initialValue: initial)
        _storedDraft = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                Text(time).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .focused($typing)
                    .allowsHitTesting(dictation.phase != .listening && dictation.phase != .finishing)
                    .accessibilityLabel("这次记录的一句话")
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(.background, in: .rect(cornerRadius: 12))
                    .onChange(of: text) { scheduleDraft() }
                if dictation.phase == .listening { CaptureStatus(text: "正在听写") }
                if let message = dictation.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("note-dictation-message")
                }
                Button {
                    if dictation.phase == .idle {
                        voiceStart = Task {
                            var prefix: String?
                            await dictation.start { words in
                                let original = prefix ?? text
                                prefix = original
                                text = NoteTranscript.join(original, words)
                            }
                        }
                    } else { dictation.stop() }
                } label: {
                    Label(voiceButtonTitle, systemImage: dictation.phase == .idle ? "mic" : "stop.circle")
                        .frame(minHeight: 44)
                }
                .disabled(dictation.phase == .finishing)
                .accessibilityIdentifier("note-dictation")
            }
            .padding()
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("留一句话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") {
                    drafts.cancel()
                    endInput()
                    if text == storedDraft { dismiss() } else { persist(text, operation: .close) }
                } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { persist(text, operation: .publish) }
                        .disabled(dictation.phase != .idle)
                }
            }
            .interactiveDismissDisabled(text != storedDraft)
            .alert("未能保存文字", isPresented: $saveError) {
                Button("重试") { if let operation = drafts.retry { persist(text, operation: operation) } }
                Button("继续编辑", role: .cancel) { drafts.clearRetry() }
            } message: { Text("请检查可用空间，文字仍在编辑框中。") }
        }
        .onChange(of: dictation.phase) { _, phase in
            if phase == .listening { typing = false }
        }
        .onDisappear { drafts.cancel(); endInput() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase == .inactive && dictation.phase == .listening) {
                drafts.cancel()
                endInput()
                if text != storedDraft { persist(text, operation: .draft) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               AVAudioSession.InterruptionType(rawValue: raw) == .began { endInput() }
        }
    }

    private func endInput() {
        voiceStart?.cancel()
        voiceStart = nil
        dictation.interrupt()
    }

    private var voiceButtonTitle: String {
        switch dictation.phase {
        case .idle: "语音输入"
        case .authorizing: "取消启动语音"
        case .listening: "停止转写"
        case .finishing: "正在整理文字…"
        }
    }

    private func scheduleDraft() {
        guard text != storedDraft else { drafts.cancel(); return }
        guard scenePhase == .active else {
            persist(text, operation: .draft)
            return
        }
        drafts.schedule {
            guard text != storedDraft else { return }
            persist(text, operation: .draft)
        }
    }

    private func persist(_ value: String, operation: NoteDraftSaver.Write) {
        drafts.cancel()
        do {
            try key.update(in: context.container) { memory, _ in
                if operation != .publish {
                    memory.draft = value == memory.text ? nil : value
                } else {
                    memory.text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    memory.draft = nil
                }
            }
            if drafts.retry == operation { drafts.clearRetry() }
            storedDraft = value
            if operation != .draft { dismiss() }
        } catch {
            drafts.failed(operation)
            saveError = true
        }
    }
}
