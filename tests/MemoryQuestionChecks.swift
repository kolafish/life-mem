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
        let grouped = page.matches(.init(filter: .voice), days: [projected], daysByDate: [date: projected],
                                   window: nil, visits: [first], calendar: calendar, assets: [:])
        precondition(grouped.count == 1)
        precondition(results.first?.snippet == "靠窗" && results.first?.source == .photoVoice)
        precondition(photos([next]).isEmpty && photos([]).isEmpty)
    }
}
