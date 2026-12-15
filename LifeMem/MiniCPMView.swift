import SwiftUI
import UniformTypeIdentifiers

struct MiniCPMView: View {
    @Environment(\.scenePhase) private var phase
    @State private var ready = false
    @State private var hasLocalFiles = false
    @State private var prompt = ""
    @State private var answer = ""
    @State private var notice: String?
    @State private var choosingFile = false
    @State private var confirmingRemoval = false
    @State private var operation: Task<Void, Never>?
    @State private var session: UUID?
    @State private var progress: Double?
    @FocusState private var editing: Bool

    private enum Action {
        case prepare(URL?), ask(String), remove
    }

    private var supported: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        ProcessInfo.processInfo.physicalMemory >= 11_000_000_000
        #endif
    }

    var body: some View {
        Form {
            Section {
                Label("MiniCPM5-15B-A2.5B", systemImage: "cpu")
                    .font(.headline)
                LabeledContent("运行模式", value: "最快")
                LabeledContent("模型文件", value: "Q3_gud-LCO · 6.82 GB")
                if !supported {
                    Text("请在配备 12 GB 或更多内存的 iPhone 上试用。")
                        .foregroundStyle(.secondary)
                } else if ready {
                    Label("模型已就绪", systemImage: "checkmark.circle")
                        .foregroundStyle(DesignSystem.Colors.brandFill)
                } else if operation == nil {
                    Button("从文件导入 GGUF 模型") { choosingFile = true }
                }
            } footer: {
                Text("仅处理你在此输入的文字。推理在本机完成，不读取路线、照片或留言，不保存问答。")
            }
            .listRowBackground(DesignSystem.Colors.surface)

            if ready {
                Section {
                    TextField("输入问题，或使用键盘听写", text: $prompt, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($editing)
                        .disabled(operation != nil)
                    if operation == nil {
                        Button("发送") { start(.ask(trimmed)) }
                            .disabled(trimmed.isEmpty || phase != .active)
                    }
                } header: {
                    Text("单次提问")
                } footer: {
                    Text("每次发送时加载模型，生成后释放内存。回答可能有误，请核实重要信息。")
                }
                .listRowBackground(DesignSystem.Colors.surface)
            }

            if operation != nil || notice != nil {
                Section {
                    if let progress {
                        ProgressView(value: progress) { Text("正在校验模型") }
                    } else if operation != nil {
                        HStack {
                            ProgressView()
                            Text(answer.isEmpty ? "正在准备" : "正在生成")
                        }
                    }
                    if let notice { Text(notice).foregroundStyle(.secondary) }
                    if operation != nil {
                        Button("停止") { stop() }
                    }
                }
                .listRowBackground(DesignSystem.Colors.surface)
            }

            if !answer.isEmpty {
                Section("回答") {
                    Text(answer).textSelection(.enabled)
                }
                .listRowBackground(DesignSystem.Colors.surface)
            }

            if hasLocalFiles && operation == nil {
                Section {
                    Button(ready ? "移除模型" : "清理暂存文件", role: .destructive) { confirmingRemoval = true }
                }
                .listRowBackground(DesignSystem.Colors.surface)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .background(RouteStyle.page)
        .navigationTitle("MiniCPM5")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if supported && !ready && operation == nil { start(.prepare(nil)) }
        }
        .onDisappear { stop() }
        .onChange(of: phase) { _, value in
            // Stop Metal work on deactivation. Presenting Files can also make a scene inactive.
            if value == .background || (value == .inactive && ready) { stop() }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { result in
            do { start(.prepare(try result.get())) }
            catch { notice = "无法打开文件，请重新选择。" }
        }
        .confirmationDialog(ready ? "移除 Life Mem 中的模型？" : "清理未导入的模型文件？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button(ready ? "移除模型" : "清理暂存文件", role: .destructive) { start(.remove) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除 Life Mem 内的模型文件，不影响外部源文件、路线和留言。再次使用需要重新导入。")
        }
    }

    private var trimmed: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func stop() {
        guard let operation else { return }
        operation.cancel()
        notice = "正在停止…"
    }

    private func start(_ action: Action) {
        guard operation == nil else { return }
        editing = false
        let id = UUID()
        session = id
        notice = nil
        answer = ""
        operation = Task {
            defer {
                session = nil
                operation = nil
                progress = nil
                if Task.isCancelled { notice = "已停止" }
            }
            let worker = MiniCPMModel.shared
            do {
                switch action {
                case .prepare(let file):
                    progress = 0
                    ready = try await worker.prepare(from: file) { fraction in
                        Task { @MainActor in
                            if session == id { progress = fraction }
                        }
                    }
                case .ask(let text):
                    guard phase == .active else { return }
                    answer = try await worker.answer(text) { text in
                        Task { @MainActor in
                            if session == id { answer = text }
                        }
                    }
                case .remove:
                    try await worker.remove()
                    ready = false
                    prompt = ""
                }
            } catch MiniCPMModel.Failure.notInstalled {
                ready = false
                notice = MiniCPMModel.Failure.notInstalled.localizedDescription
            } catch {
                notice = error.localizedDescription
            }
            hasLocalFiles = await worker.hasLocalFiles()
        }
    }
}
