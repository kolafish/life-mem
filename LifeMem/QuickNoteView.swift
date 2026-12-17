import SwiftUI

/// A temporary editor. Only explicit confirmation creates a searchable note.
struct QuickNoteView: View {
    let recorder: RouteRecorder
    let input: QuickNoteInput
    let showToday: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @FocusState private var typing: Bool
    @State private var text = ""
    @State private var dictation = NoteDictation()
    @State private var listening: Task<Void, Never>?
    @State private var dictated = false
    @State private var saved: String?
    @State private var failed = false
    @State private var opened = false

    private var idle: Bool { dictation.phase == .idle }
    private var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let saved {
                        Label("已记下", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(DesignSystem.Colors.brand).font(.headline)
                        Text(saved).font(DesignSystem.Typography.serif(.title2))
                            .frame(maxWidth: .infinity, alignment: .leading).surfaceCard(padding: 18)
                        Button("回到今天") {
                            dismiss()
                            showToday()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        editor
                    }
                }
                .padding(DesignSystem.Spacing.pageMargin)
            }
            .background(DesignSystem.Colors.canvas)
            .navigationTitle("随记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if saved == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { stop(); dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存", action: save)
                            .disabled(words.isEmpty || !idle)
                            .accessibilityIdentifier("quick-note-save")
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
            }
        }
        .tint(DesignSystem.Colors.brand)
        .interactiveDismissDisabled(saved == nil && (!words.isEmpty || !idle))
        .onAppear {
            guard !opened else { return }
            opened = true
            MemoPlayback.stopActive()
            if input == .speech { start() } else { typing = true }
        }
        .onChange(of: phase) { _, next in if next != .active { stop() } }
        .onDisappear(perform: stop)
        .alert("没有保存，文字已保留", isPresented: $failed) {
            Button("重试", action: save)
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("请确认其他编辑已完成，并检查可用存储空间。")
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextEditor(text: $text)
                .font(DesignSystem.Typography.serif(.title3, weight: .regular))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 142)
                .padding(12)
                .background(DesignSystem.Colors.surface, in: .rect(cornerRadius: 18))
                .focused($typing).disabled(!idle)
                .accessibilityLabel("随记内容").accessibilityIdentifier("quick-note-text")
            HStack {
                Button {
                    if idle { start() } else { dictation.stop() }
                } label: {
                    Label(voiceTitle, systemImage: idle ? "mic.fill" : "stop.fill")
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                .disabled(dictation.phase == .finishing)
                Spacer()
                Button("键盘输入") {
                    stop()
                    typing = true
                }
                .frame(minHeight: 44)
            }
            if let message = dictation.message { Text(message).font(.subheadline) }
            Text("口述只保存文字，不保留录音。关联到路线或停留的随记会随原记录一起删除。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var voiceTitle: String {
        switch dictation.phase {
        case .idle: "说一句"
        case .authorizing: "取消听写"
        case .listening: "停止听写"
        case .finishing: "正在转写…"
        }
    }

    private func start() {
        guard phase == .active, idle, saved == nil else { return }
        typing = false
        listening?.cancel()
        listening = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let prefix = text
            await dictation.start { words in
                dictated = true
                text = NoteTranscript.join(prefix, words)
            }
        }
    }

    private func stop() {
        listening?.cancel()
        dictation.interrupt()
    }

    private func save() {
        guard saved == nil, idle, !words.isEmpty else { return }
        stop()
        do {
            try recorder.saveQuickNote(words, origin: dictated ? .dictation : .keyboard)
            typing = false
            saved = words
        } catch {
            failed = true
        }
    }
}
