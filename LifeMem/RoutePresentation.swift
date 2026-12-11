import CoreLocation
import SwiftUI

private struct LiveRouteStartKey: EnvironmentKey {
    static let defaultValue: Date? = nil
}

private struct TodayPlaceStaysKey: EnvironmentKey {
    static let defaultValue: [TodayPlaceStay] = []
}

extension EnvironmentValues {
    var todayPlaceStays: [TodayPlaceStay] {
        get { self[TodayPlaceStaysKey.self] }
        set { self[TodayPlaceStaysKey.self] = newValue }
    }

    var liveRouteStart: Date? {
        get { self[LiveRouteStartKey.self] }
        set { self[LiveRouteStartKey.self] = newValue }
    }
}

struct ItineraryPlaceNames: ViewModifier {
    var day: RouteReviewDay?
    var additional: [StoredCoordinate] = []
    var enabled = true
    @Environment(\.calendar) private var calendar
    @Environment(\.liveRouteStart) private var liveRouteStart
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver

    func body(content: Content) -> some View {
        let targets = lookupTargets
        content.task(id: targets) {
            await resolver.resolveAutomatically(near: targets.map(\.coordinate), names: names)
        }
    }

    private var lookupTargets: [StoredCoordinate] {
        guard enabled, scenePhase == .active, resolver.isAutomaticEnabled, names.loadIssue == nil else { return [] }
        let recordingSince = day.map { calendar.isDateInToday($0.date) } == true ? liveRouteStart : nil
        let coordinates = (day?.placeNameCoordinates(recordingSince: recordingSince) ?? []) + additional
        var seen = Set<StoredCoordinate>()
        return coordinates.filter { seen.insert($0).inserted && names.name(for: $0.coordinate) == nil }
    }
}

struct ReviewTextRow: View {
    let title: String
    let detail: String?
    var time: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let time {
                Text(time).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(title).font(.body.weight(.medium))
            if let detail {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

func clockRange(_ start: Date, _ end: Date) -> String {
    if Calendar.current.isDate(start, equalTo: end, toGranularity: .minute) {
        return start.formatted(.dateTime.hour().minute())
    }
    return (start..<end).formatted(.interval.hour().minute())
}

extension PlaceCategory {
    var mapColor: Color {
        switch self {
        case .home: DesignSystem.Colors.home
        case .work: DesignSystem.Colors.work
        case .dining: DesignSystem.Colors.dining
        case .shopping: DesignSystem.Colors.shopping
        case .exercise: DesignSystem.Colors.exercise
        case .leisure: DesignSystem.Colors.leisure
        case .other: DesignSystem.Colors.other
        }
    }
}

func routeDuration(_ seconds: TimeInterval, locale: Locale = .autoupdatingCurrent) -> String {
    if seconds == 0 { return "0 分钟" }
    if seconds < 60 { return "\(Int(seconds.rounded())) 秒" }
    return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(locale))
}

func routeDistance(_ meters: Double) -> String {
    if meters < 1_000 {
        return "\(meters.formatted(.number.precision(.fractionLength(0)))) 米"
    }
    return "\((meters / 1_000).formatted(.number.precision(.fractionLength(2)))) 公里"
}

func routeDistanceParts(_ meters: Double) -> (value: String, unit: String) {
    if meters < 1_000 {
        return (meters.formatted(.number.precision(.fractionLength(0))), "米")
    }
    return ((meters / 1_000).formatted(.number.precision(.fractionLength(1))), "公里")
}

func routeDurationParts(_ seconds: TimeInterval) -> (value: String, unit: String) {
    if seconds <= 0 { return ("0", "分") }
    if seconds < 60 { return ("\(Int(seconds.rounded()))", "秒") }
    let minutes = Int((seconds / 60).rounded())
    if minutes < 60 { return ("\(minutes)", "分") }
    return (String(format: "%d:%02d", minutes / 60, minutes % 60), "小时")
}

extension RecordedRoute {
    var formattedDistance: String { routeDistance(distanceMeters) }
}
