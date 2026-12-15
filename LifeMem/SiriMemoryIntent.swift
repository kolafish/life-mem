import AppIntents
import Foundation

struct SiriMemoryWriter: Sendable {
    let recorder: RouteRecorder?
}

struct SaveMemoryIntent: AppIntent {
    static let title: LocalizedStringResource = "记一句话"
    static let description = IntentDescription("把说的话保存为文字，自动关联当时的地点和行程。")
    static var supportedModes: IntentModes { .background }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    @Parameter(title: "留言", requestValueDialog: "想记下什么？")
    var words: String

    @Dependency private var writer: SiriMemoryWriter

    static var parameterSummary: some ParameterSummary {
        Summary("记下\(\.$words)")
    }

    @MainActor
    func perform() async throws -> IntentResultContainer<Never, Never, Never, IntentDialog> {
        try Task.checkCancellation()
        do {
            guard let recorder = writer.recorder else { throw SaveError.unavailable }
            try recorder.saveSiriMemory(words)
        } catch SiriMemory.Failure.empty {
            throw $words.needsValueError("想记下什么？")
        } catch {
            throw SaveError.unavailable
        }
        return .result(dialog: "已记下。")
    }

    private enum SaveError: LocalizedError {
        case unavailable
        var errorDescription: String? { "没有保存成功。请解锁后打开 Life Mem，检查存储空间再试。" }
    }
}

struct LifeMemShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveMemoryIntent(),
            phrases: [
                "\(.applicationName) take a note",
                "\(.applicationName) save a memory",
                "Save a memory in \(.applicationName)",
                "Take a note with \(.applicationName)",
                "Add a note to \(.applicationName)",
                "Record a memory with \(.applicationName)"
            ],
            shortTitle: "记一句话",
            systemImageName: "text.bubble"
        )
    }
}
