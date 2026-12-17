import Foundation

/// Parse only a bounded set of questions. Unknown constraints must survive
/// parsing and cause a clarification instead of broadening the query.
enum ChineseMemoryQuestionParser {
    private static let punctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "“”‘’「」『』\"，。！？、：,!?：:；;"))
    private static func compact(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.components(separatedBy: punctuation).joined().lowercased()
    }

    private static func phrase(in text: inout String) -> String? {
        for (left, right) in [("“", "”"), ("「", "」"), ("\"", "\""), ("‘", "’"), ("『", "』")] {
            guard let start = text.range(of: left),
                  let end = text.range(of: right, range: start.upperBound..<text.endIndex) else { continue }
            let words = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            text.removeSubrange(start.lowerBound..<end.upperBound)
            return words
        }
        if let end = text.range(of: "那次的原话"), text.hasPrefix("读出") {
            let quote = text[..<end.lowerBound].dropFirst(2).trimmingCharacters(in: punctuation)
            text.removeSubrange(text.startIndex..<end.upperBound)
            return quote
        }
        for verb in ["提到过", "提起过", "提过", "说过", "说了", "写过", "写了", "提到"] {
            guard let range = text.range(of: verb) else { continue }
            var words = String(text[range.upperBound...]).trimmingCharacters(in: punctuation)
            if ["什么", "哪些", "啥", "些什么", "过什么"].contains(where: words.hasPrefix) { return nil }
            for suffix in ["的那条留言在哪天", "的那条留言", "的那次", "是在哪儿来着", "是在哪里", "是在哪", "是哪天", "在哪里", "在哪儿", "在哪天", "在哪", "吗", "呢"] {
                if words.hasSuffix(suffix) {
                    words.removeLast(suffix.count)
                    words = words.trimmingCharacters(in: punctuation)
                    break
                }
            }
            if words.isEmpty { return nil }
            text.removeSubrange(range.upperBound..<text.endIndex)
            return words
        }
        return nil
    }

    static func resolve(_ request: MemoryQuestion, places: [MemoryQuestionPlace]) -> MemoryQuestionResolution {
        var text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 256 else { return .clarify("请用一句简短的话提问。") }
        let term = phrase(in: &text)
        if term?.isEmpty == true { return .clarify("请补充要找的原话。") }
        text = compact(text)
        guard !text.contains("§") else { return .clarify("请换一种问法。") }
        // A name such as 五月书店 can contain a calendar expression.
        let label = places.lazy.flatMap(\.labels).map(compact)
            .filter { $0.count >= 2 && text.contains($0) }.max { $0.count < $1.count }
        if let label { text = text.replacingOccurrences(of: label, with: "§") }
        func contains(_ words: [String]) -> Bool { words.contains(where: text.contains) }
        if contains(["谁", "同行", "为什么", "心情", "适合", "每次都", "附近", "这里", "相似", "感觉", "是不是都"]) {
            return .unsupported("目前能查到访次数、日期、停留时间和已保存的内容。请换一种问法。")
        }
        var scope = request.scope
        do {
            if let window = try MemoryQuestionDates.take(from: &text, now: request.now, calendar: request.calendar) {
                if let existing = scope.window, existing != window {
                    return .clarify("问题和已选日期不同。请先清除范围再查询。")
                }
                scope.window = window
            }
        } catch {
            return .clarify("请给出一个有效的日期范围，例如上个月或11月1日到11月20日。")
        }
        let last = contains(["上次", "上一次", "最后一次", "最后一趟", "最近一次", "最近一回", "上回"])
        let photo = contains(["照片", "相片"])
        let voice = contains(["语音", "录音", "原声"]) || (photo && term != nil && contains(["说了", "说过", "提到", "提过"]))
        let content = term != nil || photo || voice || contains(["留言", "写了什么", "说过什么", "说了什么", "写过什么", "原话", "记录了什么"])
        var metrics = Set<MemoryQuestionPlan.Metric>()
        if contains(["几次", "几回", "几趟", "多少次", "多少回", "多少趟", "次数", "去过吗", "有没有去过"]) {
            metrics.insert(.count)
        }
        if contains(["几天", "多少天", "天数"]) { metrics.insert(.days) }
        if contains(["多久", "多长时间", "时长", "几小时", "多少分钟", "多少小时", "次数和时间"]) { metrics.insert(.duration) }
        if !content && (last || contains(["哪天", "几号", "哪一天", "什么时候", "何时"])) { metrics.insert(.latest) }
        if last && contains(["那上次", "那上一次"]) && !content { metrics.insert(.latestDuration) }
        if last && metrics.contains(.duration) && !metrics.contains(.count) {
            metrics.remove(.duration)
            metrics.insert(.latestDuration)
        }
        if content && !metrics.isEmpty && !contains(["那里", "还有哪些", "顺便", "其中哪"]) {
            return .unsupported("请分开查询到访统计和留言或附件。暂不支持按内容统计到访。")
        }
        if !content && metrics.isEmpty && contains(["去过", "到过"]) && request.text.contains("吗") { metrics.insert(.count) }
        if !content && metrics.isEmpty { return .clarify("想知道去过几次、上次是哪天，还是想找一句留言？") }
        var lookup: MemoryQuestionPlan.Lookup?
        if content {
            lookup = .init(term: term ?? "", filter: voice ? .voice : photo ? .photos : .all,
                           notesOnly: !voice && !photo && term == nil,
                           photoVoiceOnly: voice && photo, lastVisitOnly: last)
        }
        var plan = MemoryQuestionPlan(scope: scope, metrics: metrics, lookup: lookup)
        let negators = ["不包括", "别算", "不算", "除去", "排除", "不要算"]
        func extract(_ text: String) -> String {
            let result = subject(text)
            return label.map { result.replacingOccurrences(of: "§", with: $0) } ?? result
        }
        var excluded: String?
        if let found = negators.compactMap({ text.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            excluded = extract(String(text[found.upperBound...]))
            text.removeSubrange(found.lowerBound..<text.endIndex)
        }
        if contains(["分别", "和谁", "不", "没", "之外", "除了", "只算", "以前的", "超过", "至少"]) {
            return .unsupported("没法确认所有限定条件，请改用明确的日期和地点。")
        }
        let target = extract(text)
        func candidates(_ word: String) -> [MemoryQuestionPlace] {
            guard !word.isEmpty else { return [] }
            let exact = places.filter { place in
                place.labels.contains { compact($0) == word }
            }
            if !exact.isEmpty { return exact }
            let fragment = word == "咖啡店" ? "咖啡" : word
            return places.filter { place in place.labels.contains { compact($0).contains(fragment) } }
        }
        var matches = target.isEmpty ? places.filter { scope.places.contains($0.id) } : candidates(target)
        if !scope.places.isEmpty {
            if target.isEmpty && matches.count != scope.places.count { return .clarify("地点已更新，请重新选择。") }
            if !target.isEmpty && Set(matches.map(\.id)) != scope.places {
                return .clarify("问题和已选地点不同。请先清除范围再查询。")
            }
        }
        if let excluded {
            let remove = candidates(excluded)
            guard remove.count == 1, !matches.isEmpty else { return .clarify("请明确要排除哪一个地点。") }
            matches.removeAll { $0.id == remove[0].id }
            if matches.isEmpty { return .clarify("排除后没有选中的地点，请重新选择。") }
        }
        let refersToPlace = contains(["那家", "这家", "那里", "这里", "这几家", "这三家"])
        if target.isEmpty && matches.isEmpty && (last || !metrics.isEmpty || refersToPlace) {
            return .clarify("你想查询哪个地点？请说出地点名称。")
        }
        if !target.isEmpty {
            guard !matches.isEmpty else { return .noPlace }
            let exact = matches.count == 1 && matches[0].labels.contains { compact($0) == target }
            if !exact { return .choose(plan, matches) }
        }
        plan.scope.places = Set(matches.map(\.id))
        return .ready(plan)
    }

    // Strip grammar only at boundaries. Preserve words inside names, including “店”.
    private static func subject(_ phrase: String) -> String {
        let prefixes = [
            "帮我查一下", "帮我查查", "我想知道", "我记得之前", "帮我", "请问", "请", "找找",
            "查一下", "找一下", "能找到", "读出", "我什么时候去过", "我什么时候去", "我哪天去过", "我哪天去",
            "我最后一次去", "我上次去", "最后一趟去", "最后一次到", "最后一次去", "我上一次去", "最近一次去", "我之前在",
            "我之前", "我在什么地方", "我在哪里", "我在哪儿", "我在哪", "我一共去过", "我去过几趟", "去过几趟",
            "我去过", "我去了", "我去", "我在", "我到", "我有没有去过", "上一次去", "上次去",
            "上回去", "我说过", "我提到过", "我提过", "说过", "在哪里", "在哪儿", "我",
            "什么时候去过", "哪天去过", "我最近一次去", "到过", "去了", "去过", "去", "在",
            "到", "从", "那上次", "那上一次"
        ]
        let suffixes = [
            "帮我统计下", "帮我算一下", "能找到原话吗", "那次的原话", "那里哪张照片说了", "时我写了什么", "时我说了什么", "的时候",
            "的照片", "哪张照片", "带语音", "有哪些", "有过", "带", "提到过", "提过",
            "写过什么", "说过什么", "记录了什么", "说了什么", "写了什么", "有什么", "说过", "照片",
            "相片", "语音", "录音", "原声", "留言", "原话", "哪些", "有拍",
            "拍了", "有", "吗", "呢", "来着", "是什么时候", "什么时候", "哪一天",
            "哪天", "几号", "是", "上一次", "上次", "最后一次", "最近一次", "最近一回",
            "上回", "几回", "几次", "几趟", "几天", "多少次", "多少回", "多少天",
            "多少趟", "多久", "多长时间", "多少分钟", "多少小时", "几小时", "次数和时间", "次数",
            "天数", "时长", "时间", "停留了", "停留", "待了", "待", "呆了",
            "呆", "泡了", "加起来", "总共", "一共", "累计", "跑了", "去过",
            "去了", "我", "的", "这几家店", "这三家", "这家店", "那里", "那家店"
        ]
        var result = phrase
        while let prefix = prefixes.first(where: result.hasPrefix) { result.removeFirst(prefix.count) }
        while let suffix = suffixes.first(where: result.hasSuffix) { result.removeLast(suffix.count) }
        return result
    }
}
