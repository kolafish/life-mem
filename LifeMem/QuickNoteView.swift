import SwiftUI

enum VoiceInputMode: String, Identifiable {
    case speech, keyboard
    var id: String { rawValue }
}

/// Keep the same editor and controls for text dictation and original audio.
/// Each caller owns its capture lifecycle and decides what may be saved.
struct VoiceInputPanel: View {
    @Binding var text: String
    let typing: FocusState<Bool>.Binding
    let phase: NoteDictation.Phase
    let prompt: String
    let fieldID: String
    let buttonID: String
    let message: String?
    var originalAudio = false
    var hasAudio = false
    var voiceDisabled = false
    let toggle: () -> Void
    let keyboard: () -> Void

    private var title: String {
        switch phase {
        case .idle: hasAudio ? "重新录音" : "说一句"
        case .authorizing: "取消启动"
        case .listening: originalAudio ? "停止录音" : "停止听写"
        case .finishing: "正在转写…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextEditor(text: $text)
                .focused(typing)
                .font(DesignSystem.Typography.serif(.title3, weight: .regular))
                .scrollContentBackground(.hidden)
                .frame(height: 142)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(prompt).foregroundStyle(.secondary)
                            .font(DesignSystem.Typography.serif(.title3, weight: .regular))
                            .padding(.horizontal, 5).padding(.vertical, 8)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(12)
                .background(DesignSystem.Colors.surface, in: .rect(cornerRadius: 18))
                .disabled(phase != .idle || (originalAudio && !hasAudio))
                .accessibilityLabel(prompt).accessibilityIdentifier(fieldID)
            HStack {
                Button {
                    typing.wrappedValue = false
                    toggle()
                } label: {
                    Label(title, systemImage: phase == .idle ? "mic.fill" : "stop.fill")
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                .disabled(phase == .finishing || voiceDisabled)
                .accessibilityIdentifier(buttonID)
                Spacer()
                if !originalAudio || hasAudio || phase == .listening {
                    Button {
                        keyboard()
                        // Wait until ending capture has re-enabled the editor.
                        Task { @MainActor in
                            await Task.yield()
                            typing.wrappedValue = true
                        }
                    } label: {
                        Text("键盘输入")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(originalAudio && phase == .authorizing)
                }
            }
            if let message {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("note-dictation-message")
            }
        }
        .tint(DesignSystem.Colors.brand)
    }
}

struct DictationInput: View {
    @Binding var text: String
    let typing: FocusState<Bool>.Binding
    let voice: NoteDictation
    let prompt: String
    let fieldID: String
    let buttonID: String
    var voiceDisabled = false
    var onStart: () -> Void = {}
    var onDictated: () -> Void = {}

    var body: some View {
        VoiceInputPanel(text: $text, typing: typing, phase: voice.phase,
                        prompt: prompt, fieldID: fieldID, buttonID: buttonID,
                        message: voice.message, voiceDisabled: voiceDisabled) {
            if voice.phase == .idle {
                onStart()
                voice.begin(prefix: text) { text = $0; onDictated() }
            } else {
                voice.stop()
            }
        } keyboard: {
            voice.interrupt()
        }
    }
}

/// Only explicit confirmation creates a searchable note.
struct QuickNoteView: View {
    let recorder: RouteRecorder
    let input: VoiceInputMode
    let offersToday: Bool
    let showToday: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @FocusState private var typing: Bool
    @State private var text = ""
    @State private var dictation = NoteDictation()
    @State private var dictated = false
    @State private var saved = false
    @State private var failed = false
    @State private var returnToToday = false
    @State private var opened = false

    private var idle: Bool { dictation.phase == .idle }
    private var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !saved && idle && !words.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    DictationInput(text: $text, typing: $typing, voice: dictation, prompt: "随记内容",
                                   fieldID: "quick-note-text", buttonID: "quick-note-dictate",
                                   onDictated: { dictated = true })
                    Text("口述只保存文字，不保留录音。关联到路线或停留的随记会随原记录一起删除。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if offersToday {
                        Button("保存并回到今天") { returnToToday = true; save() }
                            .disabled(!canSave).frame(minHeight: 44)
                    }
                }
                .padding(DesignSystem.Spacing.pageMargin)
            }
            .background(DesignSystem.Colors.canvas)
            .navigationTitle("随记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dictation.interrupt(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { returnToToday = false; save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("quick-note-save")
                }
            }
        }
        .tint(DesignSystem.Colors.brand)
        .interactiveDismissDisabled(!saved && (!words.isEmpty || !idle))
        .onAppear {
            guard !opened else { return }
            opened = true
            MemoPlayback.stopActive()
            if input == .speech && phase == .active {
                dictation.begin(prefix: text) { text = $0; dictated = true }
            } else { typing = true }
        }
        .onChange(of: phase) { _, next in
            if next == .background || (next == .inactive && dictation.phase != .authorizing) {
                dictation.interrupt()
            }
        }
        .onDisappear { dictation.interrupt() }
        .alert("没有保存，文字已保留", isPresented: $failed) {
            Button("重试", action: save)
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("请确认其他编辑已完成，并检查可用存储空间。")
        }
    }

    private func save() {
        guard canSave else { return }
        dictation.interrupt()
        do {
            try recorder.saveQuickNote(words, origin: dictated ? .dictation : .keyboard)
            saved = true
            dismiss()
            if returnToToday { showToday() }
        } catch {
            failed = true
        }
    }
}
