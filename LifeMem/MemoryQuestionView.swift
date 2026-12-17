import SwiftData
import SwiftUI

extension EnvironmentValues {
    @Entry var questionReviewID: UUID?
    @Entry var matchedAttachment: UUID?
}

extension MemoryQuestionPlace {
    @MainActor static func catalog(_ review: RouteReview, names: RoutePlaceNames,
                                   resolver: PlaceResolver) -> [Self] {
        review.places.map { place in
            let labels = [place.visitName, names.name(for: place.coordinate),
                          resolver.label(near: place.coordinate, names: names)]
                .compactMap { $0 }.filter { !$0.isEmpty }
            return Self(id: place.id, name: labels.first ?? "停留地点", aliases: Array(labels.dropFirst()))
        }
    }
}

struct MemoryQuestionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @Environment(\.calendar) private var calendar
    @Environment(\.modelContext) private var context
    @Environment(\.currentRouteReview) private var review
    @Environment(\.questionReviewID) private var readyID
    @Environment(\.memoryIndexSnapshot) private var snapshot
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var words = ""
    @State private var session: MemoryQuestionSession
    private var scope: MemoryScope { session.scope }
    @State private var message: String?
    @State private var answer: MemoryAnswer?
    @State private var selection: Choices?
    @State private var running: Task<Void, Never>?
    @State private var requestID: UUID?
    @State private var dictating: Task<Void, Never>?
    @State private var voice = NoteDictation()
    @State private var library = DayPhotoLibrary()
    @State private var limit = 20
    @State private var historyLimit = 10
    @FocusState private var editing: Bool

    private struct Choices {
        let question: MemoryQuestion
        let plan: MemoryQuestionPlan
        let places: [MemoryQuestionPlace]
        var checked: Set<RouteVisit.ID> = []
    }

    init(scope: MemoryScope) {
        _session = State(initialValue: MemoryQuestionSession(scope: scope))
    }

    private var ready: Bool {
        scene == .active && review != nil && readyID == review?.id
    }

    private var validScope: Bool {
        guard let review else { return false }
        return scope.places == Set(scope.selected(in: review).map(\.id))
    }

    private var canSubmit: Bool {
        ready && !session.needsConfirmation && validScope && voice.phase == .idle &&
        !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("例如，上个月去书店几次？", text: $words, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($editing)
                        .disabled(voice.phase != .idle)
                        .accessibilityIdentifier("memory-question-field")
                    HStack {
                        Button {
                            if voice.phase == .listening { voice.stop() }
                            else {
                                editing = false
                                reset(clearScope: false)
                                let initial = words
                                dictating = Task { await voice.start { words = initial + $0 } }
                            }
                        } label: {
                            Label(voice.phase == .idle ? "语音输入" : "停止听写",
                                  systemImage: voice.phase == .idle ? "mic" : "stop.circle")
                        }
                        .disabled(voice.phase == .authorizing || voice.phase == .finishing || running != nil)
                        .accessibilityIdentifier("memory-question-dictate")
                        Spacer()
                        Button("提问") { submit() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("memory-question-submit")
                    }
                    .buttonStyle(.borderless)
                    if let status = voice.message { Text(status).foregroundStyle(.secondary) }
                } footer: {
                    Text("按本机已有记录查询。问题不会保存为留言。")
                }
                if !scope.isEmpty, let review {
                    Section("查询范围") {
                        if let window = scope.window {
                            Text(MemoryAnswerRenderer.range(window, calendar: calendar))
                        }
                        ForEach(scope.selected(in: review)) { place in
                            Text(place.visitName ?? resolver.label(near: place.coordinate, names: names) ?? "停留地点")
                        }
                        if ready && !validScope {
                            Text("已选地点发生变化，请清除范围并重新选择。")
                        } else if ready && session.needsConfirmation {
                            Text("记录或地名已更新，请确认查询范围。")
                            Button("继续使用这个范围") { session.needsConfirmation = false }
                        }
                        Button("清除范围") { reset(clearScope: true) }
                            .accessibilityIdentifier("memory-question-clear")
                    }
                }
                if voice.phase != .idle {
                    Text("听写结束后可修改问题再提交。")
                } else if !ready {
                    Text("记录整理中，请稍后再试。")
                } else if running != nil {
                    ProgressView("正在查找记忆")
                } else if let selection {
                    choices(selection)
                } else if let message {
                    Text(message).accessibilityIdentifier("memory-question-status")
                } else if let answer, answer.reviewID == readyID {
                    results(answer)
                } else {
                    Section("可以这样问") {
                        ForEach(["我上次去书店是哪天？", "这个月去公司几天？", "我在哪里说过“靠窗”？", "上个月有哪些语音留言？"], id: \.self) { text in
                            Button(text) { words = text; editing = true }
                        }
                    }
                }
            }
            .disabled(scene != .active)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("问问记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .navigationDestination(for: MemorySearchResult.self) { MemorySearchDestination(result: $0) }
        }
        .privacySensitive()
        .onChange(of: words) { reset(clearScope: false) }
        .onChange(of: readyID, initial: true) { _, id in
            reset(clearScope: false)
            session.update(id)
        }
        .onChange(of: calendar) { endSession() }
        .onChange(of: names.snapshot.revision) { labelsChanged() }
        .onChange(of: resolver.labelRevision) { labelsChanged() }
        .onChange(of: library.revision) { reset(clearScope: false) }
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
            reset(clearScope: false)
        }
        .onChange(of: scene) { _, phase in
            if phase == .background || (phase == .inactive && voice.phase != .authorizing) {
                endSession()
            }
        }
        .onDisappear { endSession() }
    }

    private func endSession() {
        dictating?.cancel()
        voice.interrupt()
        voice = NoteDictation()
        reset(clearScope: true)
        words = ""
    }

    private func labelsChanged() {
        reset(clearScope: false)
        session.labelsChanged()
    }

    @ViewBuilder private func choices(_ options: Choices) -> some View {
        Section("请选择要查询的地点，可多选") {
            ForEach(options.places) { place in
                Button {
                    if !options.checked.contains(place.id) { selection?.checked.insert(place.id) }
                    else { selection?.checked.remove(place.id) }
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(place.name)
                            if let visit = review?.places.first(where: { $0.id == place.id })?.mostRecentVisit {
                                Text("最近到访 " + visit.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if options.checked.contains(place.id) { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityIdentifier("memory-question-place")
            }
            Button("查询所选地点") {
                var plan = options.plan
                plan.scope.places = options.checked
                execute(options.question, plan)
            }
            .disabled(options.checked.isEmpty)
        }
    }

    @ViewBuilder private func results(_ answer: MemoryAnswer) -> some View {
        Section("根据已保存的记录") {
            Text(MemoryAnswerRenderer.summary(answer, calendar: calendar))
                .font(.headline)
                .accessibilityIdentifier("memory-question-answer")
            if let visits = answer.visits, !answer.plan.metrics.isEmpty {
                DisclosureGroup("查看到访明细") {
                    ForEach(Array(visits.arrivals.prefix(historyLimit))) { visit in
                        if let day = review?.days.first(where: { $0.date == visit.date }) {
                            NavigationLink {
                                RouteDayReviewView(day: day, focus: day.entries.first { $0.stay?.visitID == visit.id }?.id)
                            } label: {
                                Text(visit.startedAt, format: .dateTime.year().month().day().hour().minute())
                            }
                        }
                    }
                    if historyLimit < visits.arrivals.count {
                        Button("更多到访") { historyLimit += 10 }
                    }
                }
            }
        }
        if !answer.records.isEmpty {
            Section("匹配的记录") {
                ForEach(Array(answer.records.prefix(limit))) { result in
                    NavigationLink(value: result) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(result.day.date, format: .dateTime.year().month().day())
                                .font(.caption).foregroundStyle(.secondary)
                            if let entry = result.entry {
                                Text(result.day.title(for: entry) { resolver.label(near: $0, names: names) })
                                    .font(.headline)
                            } else {
                                Text(QuickNoteSource(key: result.storageKey)?.title ?? "轨迹空档补记")
                            }
                            Text(result.snippet).lineLimit(4)
                        }
                    }
                    .accessibilityIdentifier("memory-question-record")
                }
                if answer.records.count > limit {
                    Button("显示更多记忆") { limit += 20 }
                }
            }
        }
    }


    private func reset(clearScope: Bool) {
        running?.cancel()
        running = nil
        requestID = nil
        selection = nil
        message = nil
        answer = nil
        library.observe(false)
        historyLimit = 10
        limit = 20
        if clearScope { session.clear() }
    }

    private func submit() {
        guard canSubmit, let review else { return }
        editing = false
        reset(clearScope: false)
        let question = MemoryQuestion(text: words, now: .now, calendar: calendar, scope: scope)
        let places = MemoryQuestionPlace.catalog(review, names: names, resolver: resolver)
        switch ChineseMemoryQuestionParser.resolve(question, places: places) {
        case .ready(let plan):
            execute(question, plan)
        case .choose(let plan, let candidates):
            selection = Choices(question: question, plan: plan, places: candidates)
        case .clarify(let prompt), .unsupported(let prompt):
            message = prompt
        case .noPlace:
            message = "没有找到匹配的地点。可以使用「地点」里的名称，或先在搜索中选择地点。"
        }
    }

    private func execute(_ question: MemoryQuestion, _ plan: MemoryQuestionPlan) {
        guard canSubmit, let review, words == question.text else { return }
        selection = nil
        requestID = question.id
        let source = MemoryQuestionContext(review: review, coverage: .complete, container: context.container,
                                           snapshot: snapshot)
        running = Task { @MainActor in
            @MainActor func current() -> Bool {
                requestID == question.id && !Task.isCancelled && ready && readyID == review.id && words == question.text
            }
            defer { if requestID == question.id { running = nil } }
            do {
                let outcome = try await MemoryQuestionService().answer(question, plan: plan, in: source, assets: {
                    await MemoryResults.libraryAssets(for: $0, observing: library)
                }, current: { current() })
                guard current() else { return }
                switch outcome {
                case .answer(let value):
                    session.scope = plan.scope
                    answer = value
                case .noMatch:
                    session.scope = plan.scope
                    message = plan.lookup?.lastVisitOnly == true
                        ? "最近一次到访没有匹配的可见记录。"
                        : "在这个范围内没有找到匹配的可见记录。"
                case .blocked, .needsForeground:
                    message = "记录已更新，请重新选择范围后提问。"
                }
            } catch {
                if current() { message = "暂时无法读取记忆，请稍后再试。" }
            }
        }
    }
}

struct MemorySearchDestination: View {
    let result: MemorySearchResult

    var body: some View {
        destination.environment(\.matchedAttachment, result.attachmentID)
    }

    @ViewBuilder private var destination: some View {
        if let gap = result.gap {
            GapAccountEditor(gap: gap)
        } else if let full = result.fullPhotoDay {
            RouteDayReviewView(day: result.day, focus: result.entry?.id, fullPhotoDay: full)
                .environment(\.currentRouteReview, nil)
        } else {
            RouteDayReviewView(day: result.day, focus: result.entry?.id)
        }
    }
}
