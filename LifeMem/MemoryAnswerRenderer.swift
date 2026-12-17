import Foundation

enum MemoryAnswerRenderer {
    static func date(_ value: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: value)
        return "\(parts.year ?? 0)年\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }

    static func range(_ interval: DateInterval?, calendar: Calendar) -> String {
        guard let interval else { return "全部日期" }
        let start = date(interval.start, calendar: calendar)
        let last = date(interval.end.addingTimeInterval(-1), calendar: calendar)
        return start == last ? start : start + "至" + last
    }

    static func summary(_ answer: MemoryAnswer, calendar: Calendar) -> String {
        let plan = answer.plan
        var statements: [String] = []
        if let visits = answer.visits, !plan.metrics.isEmpty {
            let stats = visits.stats
            if plan.metrics.contains(.count) || (stats.count == 0 && stats.duration == 0) {
                statements.append(stats.count == 0 ? "这段时间没有新的到访记录" : "有\(stats.count)次到访记录")
            }
            if plan.metrics.contains(.days) && stats.count > 0 {
                statements.append("共\(stats.days)天")
            }
            if plan.metrics.contains(.duration) && stats.duration > 0 {
                statements.append("累计停留" + duration(stats.duration))
            }
            if plan.metrics.contains(.latest), let last = stats.latest {
                statements.append("最近一次是" + date(last, calendar: calendar))
            }
            if plan.metrics.contains(.latestDuration), let visit = visits.arrivals.first {
                let seconds = MemoryVisitReport.statistics([visit], window: plan.scope.window, calendar: calendar).duration
                statements.append("当次停留" + duration(seconds))
            }
        }
        if let lookup = plan.lookup {
            if answer.records.isEmpty {
                statements.append("没有找到匹配的可见记忆")
            } else if lookup.lastVisitOnly, let last = answer.visits?.stats.latest {
                statements.append("最近一次到访是" + date(last, calendar: calendar))
            } else if let first = answer.records.first {
                statements.append("最近一条匹配记录在" + date(first.day.date, calendar: calendar))
            }
        }
        return statements.isEmpty ? "没有找到匹配记录。" : statements.joined(separator: "，") + "。"
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        guard minutes > 0 else { return "不足1分钟" }
        let hours = minutes / 60
        return (hours > 0 ? "\(hours)小时" : "") + (minutes % 60 == 0 ? "" : "\(minutes % 60)分钟")
    }
}
