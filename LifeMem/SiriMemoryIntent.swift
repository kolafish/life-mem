import AppIntents
import Foundation
import SwiftData
import UIKit

struct SiriMemoryWriter: Sendable {
    let recorder: RouteRecorder?
}

struct SaveMemoryIntent: AppIntent {
    static let title: LocalizedStringResource = "海马卷卷记录"
    static let description = IntentDescription("把说的话保存为文字，自动关联当时的地点和行程。")
    static var supportedModes: IntentModes { .background }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    @Parameter(title: "留言", requestValueDialog: "想记下什么？")
    var words: String

    @Dependency private var writer: SiriMemoryWriter

    static var parameterSummary: some ParameterSummary {
        Summary("海马卷卷记录 \(\.$words)")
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
        var errorDescription: String? { "没有保存成功。请解锁后打开海马卷卷，检查存储空间再试。" }
    }
}

@MainActor
final class SiriMemoryReader {
    private let container: ModelContainer?
    private let recorder: RouteRecorder?
    private let names: RoutePlaceNames
    private let resolver: PlaceResolver
    private let health: HealthWorkouts
    private let preferences: UserDefaults

    init(container: ModelContainer?, recorder: RouteRecorder?, names: RoutePlaceNames,
         resolver: PlaceResolver, health: HealthWorkouts, preferences: UserDefaults) {
        self.container = container
        self.recorder = recorder
        self.names = names
        self.resolver = resolver
        self.health = health
        self.preferences = preferences
    }

    private var authorized: Bool {
        preferences.bool(forKey: SiriMemoryQuery.setting) && UIApplication.shared.isProtectedDataAvailable
    }

    private var ready: Bool {
        authorized && recorder?.isDeletingRoute == false && (!health.connected || health.isReady)
    }

    func answer(_ words: String, choose: @MainActor (Int) async throws -> SiriMemoryQuery.Choice) async throws -> String {
        try Task.checkCancellation()
        guard preferences.bool(forKey: SiriMemoryQuery.setting) else { return SiriMemoryQuery.disabled }
        guard authorized, let container else { return SiriMemoryQuery.unavailable }
        guard ready else { return SiriMemoryQuery.foreground }
        let calendar = Calendar.current
        let labels = resolver.labelRevision
        let provider = MemoryQuestionContextProvider(container: container, calendar: calendar,
                                                     names: names.snapshot, trainings: health.courtTrainings)
        let ticket = Ticket()
        let center = NotificationCenter.default
        let changes = center.addObserver(forName: .routeMemoriesChanged, object: container, queue: .main) { _ in
            MainActor.assumeIsolated { ticket.invalidated = true }
        }
        let lock = center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
                                      object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ticket.invalidated = true }
        }
        defer {
            center.removeObserver(changes)
            center.removeObserver(lock)
        }
        let query = SiriMemoryQuery(provider: provider, current: { [self] in
            !ticket.invalidated && ready && labels == resolver.labelRevision &&
            provider.names.revision == names.snapshot.revision && calendar == Calendar.current &&
            provider.trainings == health.courtTrainings
        }, catalog: { [self] review in
            MemoryQuestionPlace.catalog(review, names: names, resolver: resolver)
        })
        let question = MemoryQuestion(text: words, now: .now, calendar: calendar, channel: .siri)
        let reply = try await query.answer(question, choose: choose)
        try Task.checkCancellation()
        return query.current() ? reply : SiriMemoryQuery.unavailable
    }

    @MainActor private final class Ticket {
        var invalidated = false
    }
}

struct AskMemoryIntent: AppIntent {
    static let title: LocalizedStringResource = "海马卷卷提问"
    static let description = IntentDescription("查询已保存的到访记录或查找留言日期。需要先在海马卷卷中开启查询。")
    static var supportedModes: IntentModes { .background }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @Parameter(title: "问题", requestValueDialog: "想问哪段记忆？")
    var question: String

    @Dependency private var reader: SiriMemoryReader

    static var parameterSummary: some ParameterSummary {
        Summary("海马卷卷提问 \(\.$question)")
    }

    @MainActor
    func perform() async throws -> IntentResultContainer<Never, Never, Never, IntentDialog> {
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw $question.needsValueError("想问哪段记忆？")
        }
        let reply = try await reader.answer(question) { count in
            let latest = IntentChoiceOption(title: "最近去过的那个")
            let all = IntentChoiceOption(title: "所有匹配的地点")
            let open = IntentChoiceOption(title: "到回顾里选择")
            let choice = try await requestChoice(between: [latest, all, open],
                                                 dialog: "有\(count)个匹配的地点，想查哪个范围？")
            if choice == latest { return .latestPlace }
            if choice == all { return .all }
            return .openApp
        }
        try Task.checkCancellation()
        return .result(dialog: IntentDialog("\(reply)"))
    }
}

struct LifeMemShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveMemoryIntent(),
            phrases: [
                "\(.applicationName) record",
                "\(.applicationName) take a note",
                "\(.applicationName) save a memory",
                "Save a memory in \(.applicationName)",
                "Take a note with \(.applicationName)",
                "Add a note to \(.applicationName)",
                "Record a memory with \(.applicationName)"
            ],
            shortTitle: "海马卷卷记录",
            systemImageName: "text.bubble"
        )
        AppShortcut(
            intent: AskMemoryIntent(),
            phrases: [
                "\(.applicationName) ask",
                "\(.applicationName) ask my memories",
                "Ask \(.applicationName) about a memory",
                "Search my memories with \(.applicationName)"
            ],
            shortTitle: "海马卷卷提问",
            systemImageName: "text.bubble.fill"
        )
    }
}
