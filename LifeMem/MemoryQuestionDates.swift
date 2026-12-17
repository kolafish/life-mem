import Foundation

/// Extract a single calendar range only after protecting quoted text and place names.
enum MemoryQuestionDates {
    enum Invalid: Error { case date }

    private static func token(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    private static func number(_ raw: String) -> Int? {
        if let value = Int(raw) { return value }
        let parts = raw.components(separatedBy: "十")
        if parts.count == 2 {
            guard let high = parts[0].isEmpty ? 1 : number(parts[0]),
                  let low = parts[1].isEmpty ? 0 : number(parts[1]) else { return nil }
            return high * 10 + low
        }
        let digits = raw.compactMap { $0.wholeNumberValue }
        guard digits.count == raw.count, !digits.isEmpty else { return nil }
        return digits.reduce(0) { $0 * 10 + $1 }
    }

    static func take(from text: inout String, now: Date, calendar: Calendar) throws -> DateInterval? {
        let relative: [(String, Calendar.Component, Int)] = [
            ("今天", .day, 0), ("昨天", .day, -1), ("前天", .day, -2),
            ("这周", .weekOfYear, 0), ("本周", .weekOfYear, 0), ("上周", .weekOfYear, -1),
            ("上星期", .weekOfYear, -1), ("上个星期", .weekOfYear, -1),
            ("本月", .month, 0), ("这个月", .month, 0), ("上个月", .month, -1), ("上月", .month, -1),
            ("今年", .year, 0), ("去年", .year, -1)
        ]
        if let (word, unit, delta) = relative.first(where: { text.contains($0.0) }) {
            guard let shifted = calendar.date(byAdding: unit, value: delta, to: now),
                  let range = calendar.dateInterval(of: unit, for: shifted) else { throw Invalid.date }
            text.removeSubrange(text.range(of: word)!)
            if unit == .year && text.contains("月") {
                let year = calendar.component(.year, from: shifted)
                guard let month = token("[0-9一二三四五六七八九十]{1,3}月", in: text).first,
                      let index = text.range(of: month)?.lowerBound else { throw Invalid.date }
                text.insert(contentsOf: "\(year)年", at: index)
            } else {
                return range
            }
        }
        let digits = "[0-9零〇一二三四五六七八九十两]"
        let year = digits + "{4}年"
        let month = digits + "{1,3}月"
        let day = digits + "{1,3}[日号]"
        let dates = token("(?:\(year))?(?:\(month))(?:\(day))?|\(year)|\(day)", in: text)
        guard let first = dates.first else { return nil }
        guard dates.count <= 2 else { throw Invalid.date }
        func resolve(_ stamp: String, reference: Date) throws -> DateInterval {
            func component(_ suffix: String, fallback: Int) throws -> Int {
                guard let part = token(digits + "{1,4}" + suffix, in: stamp).first else { return fallback }
                guard let value = number(String(part.dropLast())) else { throw Invalid.date }
                return value
            }
            let y = try component("年", fallback: calendar.component(.year, from: reference))
            let m = try component("月", fallback: stamp.contains("年") ? 1 : calendar.component(.month, from: reference))
            let d = try component("[日号]", fallback: 1)
            let parts = DateComponents(year: y, month: m, day: d)
            let unit: Calendar.Component = stamp.hasSuffix("年") ? .year : stamp.hasSuffix("月") ? .month : .day
            guard parts.isValidDate(in: calendar), let date = calendar.date(from: parts),
                  let range = calendar.dateInterval(of: unit, for: date) else { throw Invalid.date }
            return range
        }
        let range = try resolve(first, reference: now)
        if dates.count == 1 {
            text.removeSubrange(text.range(of: first)!)
            return range
        }
        let second = dates[1]
        let last = try resolve(second, reference: range.start)
        guard range.start < last.end, let segment = ["到", "至", "–", "-"].compactMap({
            text.range(of: first + $0 + second)
        }).first else { throw Invalid.date }
        text.removeSubrange(segment)
        return DateInterval(start: range.start, end: last.end)
    }
}
