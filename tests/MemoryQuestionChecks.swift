import Foundation

enum MemoryQuestionChecks {
    struct Fixture: Decodable {
        struct Stop: Decodable {
            let id: String
            let place: String
            let start: String
            let minutes: Int
        }

        struct Example: Decodable {
            struct Expected: Decodable {
                let status: String
                let places: [String]?
                let month: String?
                let year: Int?
                let visits: Int?
                let minutes: Int?
                let days: Int?
                let last: String?
                let lastMinutes: Int?
            }

            let id: Int
            let question: String
            let expect: Expected
        }

        let places: [String: String]
        let visits: [Stop]
        let cases: [Example]
        let timeZone: String
        let now: String
    }

    @MainActor static func run() async throws {
        try await reader()
        let url = URL(fileURLWithPath: "tests/MemoryQuestions.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: fixture.timeZone)!
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        var grouped = [String: [RouteVisit]]()
        for stop in fixture.visits {
            let date = formatter.date(from: stop.start)!
            let route = RecordedRoute(startedAt: date)
            var visit = RouteVisit(id: route.persistentModelID, date: calendar.startOfDay(for: date),
                                   startedAt: date, endedAt: date.addingTimeInterval(Double(stop.minutes * 60)),
                                   coordinate: .init(latitude: 0, longitude: 0))
            visit.visitName = fixture.places[stop.place]!
            grouped[stop.place, default: []].append(visit)
        }
        let places = grouped.mapValues { RoutePlace(visits: $0) }
        parser(fixture, calendar: calendar, places: places)
        precondition(fixture.cases.map(\.id) == Array(1...28))
        for example in fixture.cases {
            let expected = example.expect
            guard let ids = expected.places else { continue }
            let selected = ids.map { places[$0]! }
            let start = expected.month.map { formatter.date(from: $0 + "-01T00:00")! }
                ?? formatter.date(from: "\(expected.year!)-01-01T00:00")!
            let window = calendar.dateInterval(of: expected.month == nil ? .year : .month, for: start)!
            let scope = MemoryScope(window: window, places: Set(selected.map(\.id)))
            let plan = MemoryQuestionPlan(scope: scope, metrics: [.count, .duration])
            precondition(plan.accepts(selected) && !plan.accepts([]))
            let report = MemoryVisitReport(visits: selected.flatMap(\.visits), window: window, calendar: calendar)
            let stats = report.stats
            if let count = expected.visits { precondition(count == stats.count && count == report.arrivals.count) }
            if let days = expected.days { precondition(days == stats.days) }
            if let minutes = expected.minutes { precondition(stats.duration == Double(minutes * 60)) }
            if let last = expected.last {
                precondition(stats.latest == report.arrivals.first?.startedAt)
                precondition(formatter.string(from: stats.latest!).hasPrefix(last))
            }
        }
        precondition(!MemoryQuestionPlan(scope: .init(), metrics: [.count]).accepts([]))
        precondition(!MemoryQuestionPlan(scope: .init(), lookup: .init(lastVisitOnly: true)).accepts([]))
        precondition(MemoryQuestionPlan(scope: .init(), lookup: .init(term: "靠窗")).accepts([]))
    }

    @MainActor private static func reader() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RouteStore.open(directory: root)
        let calendar = MemoryVisitFixture.calendar
        let provider = MemoryQuestionContextProvider(container: store, calendar: calendar, names: RoutePlaceNames(file: root.appending(path: "names.json")).snapshot)
        let day = MemoryVisitFixture.date(8)
        let key = try SiriMemory.save("靠窗把书看完了", at: day, source: .init(), in: store)
        let review = try await provider.load(provider.revision())
        let complete = MemoryQuestionContext(review: review, coverage: .complete, container: store)
        let partial = MemoryQuestionContext(review: review, coverage: .partial(DateInterval(start: day, duration: 60)), container: store)
        let question = MemoryQuestion(text: "我说过靠窗吗", now: day, calendar: calendar)
        let plan = MemoryQuestionPlan(scope: .init(), lookup: .init(term: "靠窗"))
        let service = MemoryQuestionService()
        func ask(_ context: MemoryQuestionContext, current: () -> Bool = { true }) async throws -> MemoryQuestionOutcome {
            try await service.answer(question, plan: plan, in: context,
                                     assets: { _ in preconditionFailure("no photo access") }, current: current)
        }
        guard case .needsForeground = try await ask(partial),
              case .answer(let answer) = try await ask(complete) else { preconditionFailure() }
        precondition(answer.records.map(\.storageKey) == [key])
        precondition(answer.records.first?.entry == nil && answer.records.first?.spokenAt == day)
        precondition(answer.requestID == question.id && answer.reviewID == review.id)
        var checks = 0
        guard case .blocked = try await ask(complete, current: { checks += 1; return checks == 1 }) else {
            preconditionFailure("Do not release a late result")
        }
        try SiriMemory.setHidden(true, key: key, in: store)
        guard case .noMatch = try await ask(complete) else { preconditionFailure("Hidden note") }
        try SiriMemory.setHidden(false, key: key, in: store)
        guard case .answer = try await ask(complete) else { preconditionFailure("Visible again") }
        precondition(!FileManager.default.fileExists(atPath: root.appending(path: "Recall").path))

        try await siri(provider, key: key)
        let date = calendar.startOfDay(for: day)
        let a = RecordedRoute(startedAt: day)
        let b = RecordedRoute(startedAt: day.addingTimeInterval(3600))
        let first = a.persistentModelID
        let next = b.persistentModelID
        let stay = StayEvent(id: first, visitID: first, coordinate: .init(latitude: 0, longitude: 0),
                             startedAt: day, endedAt: day.addingTimeInterval(600))
        let memory = RouteMemoryKey(owner: a.id, start: day)
        let row = RouteReviewEntry(journalKey: "test", memoryKey: memory, kind: .visit, followsGap: false, segments: [], stay: stay)
        let projected = RouteReviewDay(date: date, entries: [row])
        let photo = UUID(), other = UUID()
        let content = MemorySearchContent(notes: [memory.value: "手写"], photos: [
            .init(key: memory.value, assetID: nil, taken: day, transcript: "靠窗", hasVoice: true,
                  requiresLibraryAsset: false, id: photo),
            .init(key: memory.value, assetID: nil, taken: day, transcript: "小雨", hasVoice: true,
                  requiresLibraryAsset: false, id: other),
            .init(key: memory.value, assetID: "unrelated", taken: day, transcript: "", hasVoice: false,
                  requiresLibraryAsset: true)
        ])
        let page = MemorySearchService.Page(content: content, dates: [date])
        let lookup = MemoryQuestionPlan.Lookup(filter: .voice, photoVoiceOnly: true)
        precondition(page.assetIDs(for: .init(notesOnly: true)).isEmpty)
        precondition(page.assetIDs(for: lookup).isEmpty)
        precondition(page.assetIDs(for: .init(filter: .photos)) == ["unrelated"])
        func photos(_ visits: Set<RouteVisit.ID>, _ term: String = "") -> [MemorySearchResult] {
            var request = lookup
            request.term = term
            return page.matches(request, days: [projected], daysByDate: [date: projected], window: nil,
                         visits: visits, calendar: calendar, assets: [:])
        }
        let results = photos([first])
        precondition(Set(results.map(\.id)).count == 2 && results.map(\.attachmentID) == [photo, other])
        precondition(photos([first], "小雨").map(\.attachmentID) == [other])
        precondition(photos([first], "手写").isEmpty)
        let grouped = page.matches(.init(filter: .voice), days: [projected], daysByDate: [date: projected],
                                   window: nil, visits: [first], calendar: calendar, assets: [:])
        precondition(grouped.count == 1)
        precondition(results.first?.snippet == "靠窗" && results.first?.source == .photoVoice)
        precondition(photos([next]).isEmpty && photos([]).isEmpty)
    }

    @MainActor private static func siri(_ provider: MemoryQuestionContextProvider, key: String) async throws {
        let calendar = provider.calendar
        let day = MemoryVisitFixture.date(8)
        let store = provider.container
        func question(_ text: String) -> MemoryQuestion {
            MemoryQuestion(text: text, now: day, calendar: calendar, channel: .siri)
        }
        let lookup = question("我在哪说过靠窗")
        var allowed = false
        var choices = 0
        var service = SiriMemoryQuery(provider: provider, current: { allowed }, catalog: { review in
            precondition(allowed)
            return review.places.map {
                MemoryQuestionPlace(id: $0.id, name: $0.coordinate.longitude == 0 ? "青禾咖啡东湖店" : "青禾咖啡车站店")
            }
        })
        let denied = try await service.answer(lookup) { _ in preconditionFailure() }
        precondition(denied == SiriMemoryQuery.unavailable)
        allowed = true
        let located = try await service.answer(lookup) { _ in preconditionFailure() }
        precondition(located == "最近一条匹配记录在2026年11月8日。")
        let privateRequest = try await service.answer(question("读出靠窗那次的原话")) { _ in preconditionFailure() }
        precondition(privateRequest == SiriMemoryQuery.foreground)
        try SiriMemory.setHidden(true, key: key, in: store)
        let hidden = try await service.answer(lookup) { _ in preconditionFailure() }
        precondition(hidden == SiriMemoryQuery.noMatch)
        try SiriMemory.setHidden(false, key: key, in: store)
        service.budget = .zero
        let timedOut = try await service.answer(lookup) { _ in preconditionFailure() }
        precondition(timedOut == SiriMemoryQuery.foreground)
        service.budget = .seconds(5)
        for index in 0...1 {
            let start = MemoryVisitFixture.date(9 + index)
            let end = start.addingTimeInterval(3600)
            _ = try RecordedVisit.receive(arrival: start, departure: end,
                                          coordinate: .init(latitude: 0, longitude: Double(index) * 0.02),
                                          accuracy: 10, receivedAt: end, sessionStart: day, in: store.mainContext)
        }
        try store.mainContext.save()
        let exact = try await service.answer(question("青禾咖啡东湖店去过几次")) { _ in preconditionFailure() }
        precondition(exact == "有1次到访记录。")
        let ambiguous = question("青禾咖啡去过几次")
        let both = try await service.answer(ambiguous) { count in
            precondition(count == 2)
            choices += 1
            return .all
        }
        precondition(both == "有2次到访记录。" && choices == 1)
        let recent = try await service.answer(ambiguous) { _ in .latestPlace }
        precondition(recent == exact)
        let withdrawn = try await service.answer(ambiguous) { _ in
            allowed = false
            return .all
        }
        precondition(withdrawn == SiriMemoryQuery.unavailable)
        allowed = true
        let changed = try await service.answer(ambiguous) { _ in
            let start = MemoryVisitFixture.date(12)
            let end = start.addingTimeInterval(3600)
            _ = try RecordedVisit.receive(arrival: start, departure: end, coordinate: .init(latitude: 0, longitude: 0),
                                          accuracy: 10, receivedAt: end, sessionStart: day, in: store.mainContext)
            try store.mainContext.save()
            return .all
        }
        precondition(changed == SiriMemoryQuery.foreground)
    }

    private static func parser(_ fixture: Fixture, calendar: Calendar, places: [String: RoutePlace]) {
        let now = ISO8601DateFormatter().date(from: fixture.now)!
        let catalog = places.map { MemoryQuestionPlace(id: $0.value.id, name: fixture.places[$0.key]!) }
        let east = places["E"]!.id
        let cafe = Set(["E", "R", "S"].map { places[$0]!.id })
        func parse(_ text: String, _ scope: MemoryScope = .init()) -> MemoryQuestionResolution {
            let query = MemoryQuestion(text: text, now: now, calendar: calendar, scope: scope)
            return ChineseMemoryQuestionParser.resolve(query, places: catalog)
        }
        let version = UUID()
        let selected = MemoryScope(window: calendar.dateInterval(of: .month, for: now), places: [east])
        var session = MemoryQuestionSession(scope: selected)
        session.update(version)
        session.update(nil)
        session.update(version)
        precondition(!session.needsConfirmation && session.scope == selected)
        session.labelsChanged()
        precondition(session.needsConfirmation && session.scope == selected)
        session.needsConfirmation = false
        session.update(UUID())
        precondition(session.needsConfirmation && session.scope == selected)
        session.clear()
        precondition(!session.needsConfirmation && session.scope.isEmpty)
        var prior = MemoryScope()
        for example in fixture.cases {
            var scope = MemoryScope()
            if [4, 5].contains(example.id) { scope.places = cafe }
            if example.id == 6 { scope = prior }
            let outcome = parse(example.question, scope)
            switch (example.id, outcome) {
            case (3, .choose(let plan, let candidates)):
                precondition(Set(candidates.map(\.id)) == cafe)
                precondition(plan.scope.window == prior.window)
            case (7, .clarify), (13, .noPlace), (22, .unsupported), (24, .unsupported): break
            case (_, .ready(let plan)):
                precondition(![3, 7, 13, 22, 24].contains(example.id))
                if example.id == 1 {
                    prior = plan.scope
                    precondition(plan.metrics == [.count, .duration] && plan.scope.places == [east])
                }
                if let names = example.expect.places {
                    precondition(plan.scope.places == Set(names.map { places[$0]!.id }))
                }
                if let month = example.expect.month {
                    let start = plan.scope.window!.start
                    precondition(calendar.dateInterval(of: .month, for: start) == plan.scope.window)
                    let key = String(format: "%04d-%02d", calendar.component(.year, from: start),
                                     calendar.component(.month, from: start))
                    precondition(key == month)
                }
                if example.id == 11 { precondition(plan.lookup?.term == "靠窗把书看完了") }
                if example.id == 12 { precondition(plan.lookup?.term == "明天打算去" && plan.scope.window == nil) }
                if example.id == 16 { precondition(plan.lookup?.photoVoiceOnly == true) }
                if example.id == 21 { precondition(plan.lookup?.term == "靠窗") }
                if [26, 27].contains(example.id) { precondition(plan.lookup?.lastVisitOnly == true) }
                if example.id == 28 {
                    precondition(plan.lookup?.term == "靠窗" && plan.metrics == [.count])
                    precondition(plan.lookup?.photoVoiceOnly == true && plan.lookup?.filter == .voice)
                }
                if let minutes = example.expect.lastMinutes {
                    let selected = places.values.filter { plan.scope.places.contains($0.id) }
                    let report = MemoryVisitReport(visits: selected.flatMap(\.visits), window: plan.scope.window, calendar: calendar)
                    let value = MemoryAnswer(requestID: UUID(), reviewID: UUID(), plan: plan, visits: report, records: [])
                    let text = MemoryAnswerRenderer.summary(value, calendar: calendar)
                    precondition(text.contains("2026年11月22日") && text.contains("当次停留\(minutes / 60)小时\(minutes % 60)分钟"))
                }
            default: preconditionFailure("Unexpected resolution for synthetic question \(example.id)")
            }
        }
        guard case .ready(let range) = parse("从11月8日到11月22日去青禾咖啡东湖店几回？"),
              case .ready(let quote) = parse("十一月我在什么地方说过“靠窗把书看完了”？"),
              case .ready(let december) = parse("今年12月去青禾咖啡东湖店几次？"),
              case .ready(let latest) = parse("上次去青禾咖啡东湖店待了多久？"),
              case .clarify = parse("今年2月30日去青禾咖啡东湖店几回？"),
              case .clarify = parse("上个月别算青禾咖啡东湖店去了几次？", prior),
              case .clarify = parse("今年去了几次？", prior),
              case .clarify = parse("这几家店有哪些照片？"),
              case .clarify = parse("这三家有哪些语音？"),
              case .choose(_, let stores) = parse("上个月东湖店去了几回？") else { preconditionFailure() }
        precondition(range.scope.window?.duration == 15 * 86400)
        precondition(quote.lookup?.term == "靠窗把书看完了" && quote.scope.window == prior.window)
        precondition(december.scope.window == calendar.dateInterval(of: .month, for: now))
        precondition(latest.metrics.contains(.latestDuration))
        precondition(Set(stores.map(\.id)) == [east, places["B"]!.id])
    }
}
