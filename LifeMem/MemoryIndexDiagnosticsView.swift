#if DEBUG
import SwiftUI

struct MemoryIndexDiagnosticsView: View {
    @State private var place = 0
    @State private var late = false
    @State private var result: Result?
    @State private var failed = false
    @State private var words = "靠窗"

    private struct Result {
        let visits: [IndexedVisit]
        let stats: VisitStats
        let elapsed: Duration
        let phrase: String?
        let canIndex: Bool
    }

    var body: some View {
        Form {
            Section("合成记录 · 2026 年 11 月") {
                Picker("地点", selection: $place) {
                    Text("青禾咖啡东湖店").tag(0)
                    Text("青禾咖啡三家分店").tag(1)
                    Text("青禾书屋东湖店").tag(2)
                }
                Toggle("仅下半月", isOn: $late)
            }
            Section("合成照片语音") {
                TextField("输入两个或更多汉字", text: $words)
                    .accessibilityIdentifier("recall-example-query")
                if let result, let phrase = result.phrase {
                    NavigationLink("11 月 8 日 · 青禾咖啡东湖店") {
                        Form {
                            Section("照片语音转写 · 合成示例") { Text(phrase) }
                        }
                        .navigationTitle("11 月 8 日")
                    }
                } else if let result {
                    Text(result.canIndex ? "未找到匹配的照片语音" : "此输入需要使用原搜索")
                }
            }
            if let result {
                Section("到访统计") {
                    LabeledContent("到访", value: "\(result.stats.count) 次 · \(result.stats.days) 天")
                    LabeledContent("累计停留", value: "\(Int(result.stats.duration / 60)) 分钟")
                    LabeledContent("查询耗时", value: result.elapsed.formatted(.units(allowed: [.milliseconds, .microseconds])))
                }
                Section("记录来源") {
                    ForEach(result.visits, id: \.member) { item in
                        let day = MemoryVisitFixture.calendar.component(.day, from: item.visit.arrival)
                        LabeledContent("11 月 \(day) 日", value: "\(Int(item.visit.duration(in: nil) / 60)) 分钟")
                    }
                }
            } else if failed {
                Text("合成索引读取失败。")
            } else {
                ProgressView()
            }
        }
        .navigationTitle("记忆检索实验室")
        .task(id: "\(place)-\(late)-\(words)") {
            failed = false
            result = nil
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                let index = try MemoryIndexStore(directory: directory)
                let batch = try await index.buildVisits(MemoryVisitFixture.places, source: "fixture")
                let phrase = "很安静，靠窗把书看完了。"
                let sample = MemoryDocumentSeed(key: "photo-8", tokens: MemoryDocumentSeed.tokens(phrase),
                                                photos: [UUID()], dates: [MemoryVisitFixture.date(8)])
                try await index.addExample(sample, batch: batch)
                let start = ContinuousClock.now
                let name = ["青禾咖啡东湖店", "青禾咖啡", "青禾书屋东湖店"][place]
                let selected = try await index.findPlaces(name, in: batch)
                let calendar = MemoryVisitFixture.calendar
                let window = DateInterval(start: calendar.startOfDay(for: MemoryVisitFixture.date(late ? 16 : 1)),
                                          end: calendar.startOfDay(for: MemoryVisitFixture.date(31)))
                let query = MemoryQuery(window: window, places: Set(selected.map(\.id)))
                let visits = try await index.visits(query, in: batch)
                try Task.checkCancellation()
                let stats = VisitStats(visits: visits.map(\.visit), query: query, calendar: calendar)
                let matches = try await index.candidates(words, in: batch)
                try Task.checkCancellation()
                let hit = matches?.keys.contains(sample.key) == true && phrase.localizedStandardContains(words)
                    && visits.contains { $0.member == "stop-8" }
                result = Result(visits: visits, stats: stats, elapsed: start.duration(to: .now),
                                phrase: hit ? phrase : nil, canIndex: matches != nil)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private extension MemoryIndexStore {
    func addExample(_ sample: MemoryDocumentSeed, batch: Batch) throws {
        try requireLive(batch)
        try database.transaction { try Self.writeDocuments([sample], to: batch, in: database) }
    }
}
#endif
