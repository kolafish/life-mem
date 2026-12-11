import SwiftUI

struct DailySummaryCard: View {
    let day: RouteReviewDay

    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var placeNames

    private struct DayBand: Identifiable {
        let id: String
        let startFraction: Double
        let widthFraction: Double
        let color: Color
        let isMovement: Bool
    }

    var body: some View {
        let durations = stayDurations
        let categories = PlaceCategory.allCases.filter { (durations[$0] ?? 0) > 0 }
        let bands = dayBands
        let awayDuration = RouteAnalytics.awayDuration(for: day, calendar: calendar, category: placeNames.category(for:))

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("一天的形状")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignSystem.Colors.ink)
                Spacer(minLength: 8)
                if awayDuration > 0 {
                    Text("外出 \(routeDuration(awayDuration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                } else if let start = day.entries.first?.startedAt, let end = day.entries.map(\.endedAt).max() {
                    Text(clockRange(start, end))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.inkSecondary)
                }
            }

            dayShapeBar(bands: bands)
                .accessibilityHidden(true)

            legend(categories: categories, durations: durations)

            DisclosureGroup {
                stayDistribution(categories: categories, durations: durations)
            } label: {
                Text("\(routeDistance(day.movingDistanceMeters)) · 移动 \(routeDuration(day.movingDuration)) · \(day.stopCountLabel)")
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .frame(minHeight: 36, alignment: .leading)
            }
            .tint(DesignSystem.Colors.brand)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("day-metrics")
    }

    private var stayDurations: [PlaceCategory: TimeInterval] {
        day.stays.reduce(into: [PlaceCategory: TimeInterval]()) { result, stay in
            result[placeNames.category(for: stay.coordinate) ?? .other, default: 0] += stay.duration
        }
    }

    private var dayBands: [DayBand] {
        guard let interval = calendar.dateInterval(of: .day, for: day.date) else { return [] }
        let dayStart = interval.start
        let totalSeconds = max(1, interval.duration)
        var result: [DayBand] = []

        for stay in day.stays where stay.duration > 0 {
            let color = placeNames.category(for: stay.coordinate)?.mapColor ?? RouteStyle.stay
            var spans = stay.coverage
            if stay.explicitlyConfirmedTime == true, let confirmed = stay.confirmedInterval {
                spans.append(confirmed)
            }
            for (index, span) in spans.enumerated() {
                let clampedStart = max(span.start, dayStart)
                let clampedEnd = min(span.end, interval.end)
                guard clampedEnd > clampedStart else { continue }
                let startFraction = clampedStart.timeIntervalSince(dayStart) / totalSeconds
                let widthFraction = max(0.008, clampedEnd.timeIntervalSince(clampedStart) / totalSeconds)
                result.append(DayBand(
                    id: "stay-\(stay.id)-\(index)",
                    startFraction: startFraction,
                    widthFraction: min(1 - startFraction, widthFraction),
                    color: color,
                    isMovement: false
                ))
            }
        }

        for move in day.moves {
            let clampedStart = max(move.startedAt, dayStart)
            let clampedEnd = min(move.endedAt, interval.end)
            guard clampedEnd > clampedStart else { continue }
            let startFraction = clampedStart.timeIntervalSince(dayStart) / totalSeconds
            let widthFraction = max(0.008, clampedEnd.timeIntervalSince(clampedStart) / totalSeconds)
            result.append(DayBand(
                id: "move-\(move.id)",
                startFraction: startFraction,
                widthFraction: min(1 - startFraction, widthFraction),
                color: move.mode.mapColor,
                isMovement: true
            ))
        }
        return result
    }

    private func dayShapeBar(bands: [DayBand]) -> some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(DesignSystem.Colors.hairline)
                    ForEach(bands) { band in
                        let barWidth = min(width, max(2.5, width * band.widthFraction))
                        let barHeight = band.isMovement ? height * 0.42 : height
                        let barOffset = min(max(0, width - barWidth), width * band.startFraction)
                        Rectangle()
                            .fill(band.color)
                            .frame(width: barWidth, height: barHeight)
                            .offset(x: barOffset)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .frame(height: 24)

            HStack {
                ForEach(["0", "6", "12", "18", "24"], id: \.self) { hour in
                    Text(hour)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(DesignSystem.Colors.inkTertiary)
                    if hour != "24" { Spacer(minLength: 0) }
                }
            }
        }
    }

    private func legend(categories: [PlaceCategory], durations: [PlaceCategory: TimeInterval]) -> some View {
        let topCategories = categories.sorted { durations[$0, default: 0] > durations[$1, default: 0] }.prefix(3)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { legendItems(topCategories: Array(topCategories), durations: durations) }
            VStack(alignment: .leading, spacing: 4) { legendItems(topCategories: Array(topCategories), durations: durations) }
        }
    }

    @ViewBuilder
    private func legendItems(topCategories: [PlaceCategory], durations: [PlaceCategory: TimeInterval]) -> some View {
        ForEach(topCategories) { category in
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(category.mapColor)
                    .frame(width: 8, height: 8)
                Text("\(category == .other ? "其他" : category.title) \(routeDuration(durations[category, default: 0]))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
        }
        if day.movingDuration > 0 {
            let dominantColor = dominantMoveColor
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(dominantColor)
                    .frame(width: 8, height: 8)
                Text("移动 \(routeDuration(day.movingDuration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            }
        }
    }

    private var dominantMoveColor: Color {
        var totals: [TravelMode: TimeInterval] = [:]
        for move in day.entries.flatMap(\.moves) {
            totals[move.mode, default: 0] += move.duration
        }
        return totals.max { $0.value < $1.value }?.key.mapColor ?? DesignSystem.Colors.drive
    }

    private func stayDistribution(categories: [PlaceCategory], durations: [PlaceCategory: TimeInterval]) -> some View {
        let total = durations.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 8) {
            Text("停留分布")
                .font(.subheadline)
                .foregroundStyle(DesignSystem.Colors.inkSecondary)
            if categories.isEmpty {
                Text(day.stays.isEmpty ? "当天没有观测到持续停留" : "已有停留记录，当天缺少可累计的观测时长")
                    .font(.footnote)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
            } else {
                GeometryReader { geometry in
                    let available = max(0, geometry.size.width - CGFloat(categories.count - 1) * 2)
                    HStack(spacing: 2) {
                        ForEach(categories) { category in
                            Capsule()
                                .fill(category.mapColor)
                                .frame(width: available * (durations[category, default: 0] / total))
                        }
                    }
                }
                .frame(height: 7)
                .accessibilityHidden(true)

                ForEach(categories) { category in
                    HStack(alignment: .firstTextBaseline) {
                        Label {
                            Text(category == .other ? "其他停留" : category.title)
                        } icon: {
                            Image(systemName: category.symbol).foregroundStyle(category.mapColor)
                        }
                        Spacer(minLength: 8)
                        Text(routeDuration(durations[category, default: 0])).monospacedDigit()
                    }
                    .font(.footnote)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, 6)
    }
}
