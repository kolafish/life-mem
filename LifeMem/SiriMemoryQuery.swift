import Foundation
import SwiftData

/// Siri receives a short factual result, never the search rows or even a list of place names.
@MainActor
struct SiriMemoryQuery {
    enum Choice { case latestPlace, all, openApp }

    static let setting = "siriMemoryQuestions"
    static let disabled = "请先在生活记忆的设置里开启「允许 Siri 查询记忆」。"
    static let unavailable = "暂时无法读取记录，请解锁后打开生活记忆再试。"
    static let foreground = "请打开生活记忆，在「回顾」里点「问问记忆」继续。"
    static let noMatch = "没有找到匹配的可见记录。"

    let provider: MemoryQuestionContextProvider
    let current: @MainActor () -> Bool
    let catalog: @MainActor (RouteReview) -> [MemoryQuestionPlace]
    var budget: Duration = .milliseconds(1500)

    private struct Options: Equatable, Sendable {
        let version: ArchiveRequest
        let places: Set<RouteVisit.ID>
        let latest: RouteVisit.ID
    }

    private enum Step: Sendable {
        case reply(String)
        case choose(Options)
    }

    func answer(_ question: MemoryQuestion, choose: @MainActor (Int) async throws -> Choice) async throws -> String {
        try Task.checkCancellation()
        guard question.channel == .siri, current() else { return Self.unavailable }
        if ["读出", "念出", "朗读", "放一下", "播放"].contains(where: question.text.contains) { return Self.foreground }
        var remaining = budget
        var selection: (Options, Choice)?
        do {
            while remaining > .zero {
                try Task.checkCancellation()
                guard current() else { return Self.unavailable }
                let deadline = ContinuousClock.now.advanced(by: remaining)
                let step = try await timedStep(question, selection: selection, deadline: deadline)
                try Task.checkCancellation()
                guard current() else { return Self.unavailable }
                remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { return Self.foreground }
                switch step {
                case .reply(let result):
                    return result
                case .choose(let options):
                    guard selection == nil else { return Self.foreground }
                    let choice = try await choose(options.places.count)
                    try Task.checkCancellation()
                    guard choice != .openApp else { return Self.foreground }
                    selection = (options, choice)
                }
            }
        } catch {
            try Task.checkCancellation()
            return Self.foreground
        }
        return Self.foreground
    }

    private func timedStep(_ question: MemoryQuestion, selection: (Options, Choice)?,
                           deadline: ContinuousClock.Instant) async throws -> Step {
        try await withThrowingTaskGroup(of: Step.self) { group in
            group.addTask { @MainActor in
                try await read(question, selection: selection, deadline: deadline)
            }
            group.addTask { @MainActor in
                try await Task.sleep(until: deadline, clock: .continuous)
                return .reply(Self.foreground)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? .reply(Self.foreground)
        }
    }

    private func read(_ question: MemoryQuestion, selection: (Options, Choice)?,
                      deadline: ContinuousClock.Instant) async throws -> Step {
        @MainActor func allowed() -> Bool {
            !Task.isCancelled && ContinuousClock.now < deadline && current()
        }
        guard allowed() else { return .reply(Self.foreground) }
        let version = try provider.revision()
        guard allowed(), selection == nil || selection?.0.version == version else { return .reply(Self.foreground) }
        let review = try await provider.load(version)
        guard allowed() else { return .reply(Self.foreground) }
        let plan: MemoryQuestionPlan
        switch ChineseMemoryQuestionParser.resolve(question, places: catalog(review)) {
        case .ready(let resolved) where selection == nil:
            plan = resolved
        case .choose(var resolved, let choices):
            guard (2...3).contains(choices.count), resolved.lookup == nil else { return .reply(Self.foreground) }
            let ids = Set(choices.map(\.id))
            let arrivals = review.places.filter { ids.contains($0.id) }.compactMap { place -> (RouteVisit.ID, Date)? in
                let report = MemoryVisitReport(visits: place.visits, window: resolved.scope.window, calendar: question.calendar)
                return report.stats.latest.map { (place.id, $0) }
            }.sorted { $0.1 > $1.1 }
            guard let first = arrivals.first, arrivals.dropFirst().first?.1 != first.1 else { return .reply(Self.foreground) }
            let options = Options(version: version, places: ids, latest: first.0)
            guard let selection else { return .choose(options) }
            guard options == selection.0 else { return .reply(Self.foreground) }
            resolved.scope.places = selection.1 == .latestPlace ? [options.latest] : ids
            plan = resolved
        case .noPlace where selection == nil:
            return .reply("没有找到匹配的地点，请在回顾里确认名称。")
        default:
            return .reply(Self.foreground)
        }
        if let lookup = plan.lookup {
            guard !lookup.term.isEmpty, lookup.filter == .all, plan.metrics.isEmpty else { return .reply(Self.foreground) }
        }
        let source = MemoryQuestionContext(review: review, coverage: .complete, container: provider.container)
        let outcome = try await MemoryQuestionService().answer(question, plan: plan, in: source,
                                                               assets: { _ in [:] }, current: { allowed() })
        guard allowed(), try provider.revision() == version, allowed() else { return .reply(Self.foreground) }
        switch outcome {
        case .answer(let result):
            return .reply(MemoryAnswerRenderer.summary(result, calendar: question.calendar))
        case .noMatch:
            return .reply(Self.noMatch)
        case .blocked, .needsForeground:
            return .reply(Self.foreground)
        }
    }
}
