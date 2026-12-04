import SwiftUI

struct DailySummaryCard: View {
    let day: RouteReviewDay

    @Environment(RoutePlaceNames.self) private var placeNames

    var body: some View {
        DisclosureGroup {
            stayDistribution
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                if let start = day.entries.first?.startedAt, let end = day.entries.map(\.endedAt).max() {
                    Text(clockRange(start, end)).font(.caption).foregroundStyle(.secondary)
                }
                Text("\(routeDistance(day.movingDistanceMeters)) · \(routeDuration(day.movingDuration)) · \(day.stays.count) 处停留")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            .frame(minHeight: 44)
        }
        .accessibilityIdentifier("day-metrics")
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
                Text(day.stays.isEmpty ? "当天没有观测到持续停留" : "已有停留记录，当天缺少可累计的观测时长").font(.footnote).foregroundStyle(.secondary)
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
