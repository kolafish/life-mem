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
}
