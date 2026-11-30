import SwiftUI

struct DailySummaryCard: View {
    let day: RouteReviewDay

    @Environment(RoutePlaceNames.self) private var placeNames

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 12) {
                Text("当日概览").font(.headline).accessibilityAddTraits(.isHeader)
                if let start = day.entries.first?.startedAt, let end = day.entries.map(\.endedAt).max() {
                    Label("记录跨度 · \(clockRange(start, end))", systemImage: "clock")
                        .font(.subheadline.weight(.medium).monospacedDigit()).foregroundStyle(.primary)
                }
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        metrics.fixedSize(horizontal: true, vertical: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: 10) { metrics }
                }
            }
            .routeCard()
            stayDistribution
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private var metrics: some View {
        metric("移动里程", routeDistance(day.movingDistanceMeters), symbol: "point.topleft.down.to.point.bottomright.curvepath")
        metric("移动耗时", routeDuration(day.movingDuration), symbol: "timer")
    }

    private func metric(_ title: String, _ value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var stayDistribution: some View {
        let durations = day.stays.reduce(into: [PlaceCategory: TimeInterval]()) { result, stay in
            result[(stay.visitName == nil ? placeNames.category(for: stay.coordinate) : nil) ?? .other, default: 0] += stay.duration
        }
        let categories = PlaceCategory.allCases.filter { (durations[$0] ?? 0) > 0 }
        let total = durations.values.reduce(0, +)
        return VStack(alignment: .leading, spacing: 8) {
            Text("停留分布").font(.subheadline).foregroundStyle(.secondary)
            if categories.isEmpty {
                Text("当天没有观测到持续停留").font(.footnote).foregroundStyle(.secondary)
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
        .routeCard()
    }
}
