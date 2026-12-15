import CoreLocation
import Foundation
import Observation

enum PlaceCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case home, work, dining, shopping, exercise, leisure, other

    var id: Self { self }

    var title: String {
        switch self {
        case .home: "家"
        case .work: "工作／学习"
        case .dining: "餐饮"
        case .shopping: "购物"
        case .exercise: "运动"
        case .leisure: "休闲"
        case .other: "其他"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .work: "briefcase.fill"
        case .dining: "fork.knife"
        case .shopping: "basket.fill"
        case .exercise: "figure.run"
        case .leisure: "cup.and.saucer.fill"
        case .other: "mappin.circle.fill"
        }
    }

    static func suggestion(for name: String) -> Self? {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if label == "家" { return .home }
        if label == "公司" || label == "学校" { return .work }
        if ["球馆", "健身房", "游泳馆"].contains(where: label.hasSuffix) { return .exercise }
        if ["食堂", "饭店", "餐厅"].contains(where: label.hasSuffix) { return .dining }
        return nil
    }

    var defaultName: String { self == .work ? "公司" : title }
}

struct RoutePlaceSnapshot: Hashable, Sendable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision }
    func hash(into hasher: inout Hasher) { hasher.combine(revision) }

    fileprivate struct SavedPlace: Codable, Sendable {
        var name: String
        var category: PlaceCategory?
        let latitude: Double
        let longitude: Double

        var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
    }

    let revision = UUID()
    fileprivate let places: [SavedPlace]

    func category(for coordinate: CLLocationCoordinate2D) -> PlaceCategory? {
        matchingIndex(for: coordinate).flatMap { places[$0].category }
    }

    func isJournalHome(near coordinate: CLLocationCoordinate2D, visitName: String? = nil) -> Bool {
        guard let index = matchingIndex(for: coordinate) else { return false }
        let place = places[index]
        return place.category == .home && (visitName == nil || visitName == "家" || visitName == place.name)
    }

    func savedPlace(near coordinate: CLLocationCoordinate2D) -> (name: String, center: CLLocationCoordinate2D)? {
        guard let index = matchingIndex(for: coordinate) else { return nil }
        let place = places[index]
        return (place.name, place.location.coordinate)
    }

    func hasOtherHomeName(at coordinate: CLLocationCoordinate2D) -> Bool {
        let current = matchingIndex(for: coordinate)
        return places.indices.contains { $0 != current && places[$0].name == "家" }
    }

    var namedHomes: [StoredCoordinate] {
        places.filter { $0.name == "家" }.map { StoredCoordinate($0.location.coordinate) }
    }

    var hasDuplicateHomeNames: Bool { namedHomes.count > 1 }

    /// Resolve a visit only. Editing an alias and confirming a home/work stay
    /// always use the original, stricter saved-place radius.
    func visitCenter(near coordinate: CLLocationCoordinate2D, accuracy: Double, duration: TimeInterval) -> CLLocationCoordinate2D? {
        let location = coordinate.location
        let radius = SegmentBuilder.stayRadius
        let tolerance = min(radius, max(0, accuracy))
        let nearby = places.compactMap { place -> (place: SavedPlace, distance: Double)? in
            let distance = place.location.distance(from: location)
            return distance <= radius + tolerance ? (place, distance) : nil
        }.sorted { $0.distance < $1.distance }
        guard let closest = nearby.first else { return nil }
        if nearby.count == 1 { return closest.place.location.coordinate }
        guard closest.distance <= radius else { return nil }
        // Only break a genuine tie between a sports venue and a restaurant.
        // Never override an explicit category with a name-based guess.
        if nearby.count == 2, duration >= 90 * 60,
           nearby[1].distance - closest.distance <= tolerance,
           (closest.place.category ?? PlaceCategory.suggestion(for: closest.place.name)) == .dining,
           (nearby[1].place.category ?? PlaceCategory.suggestion(for: nearby[1].place.name)) == .exercise {
            return nearby[1].place.location.coordinate
        }
        return closest.place.location.coordinate
    }

    /// An associated court workout can break a spatial tie even on short visits.
    /// A precise GPS fix can be at the entrance of a large venue. Allow one
    /// extra site radius when the closest alias is itself at least 30 m away.
    func courtCenter(for sport: CourtSport, near coordinate: CLLocationCoordinate2D,
                     accuracy: Double) -> CLLocationCoordinate2D? {
        let radius = SegmentBuilder.stayRadius
        let tolerance = min(radius, max(0, accuracy))
        let location = coordinate.location
        let nearest = places.map { $0.location.distance(from: location) }.min() ?? .infinity
        guard nearest <= radius else { return nil }
        let allowance = nearest >= radius / 2 ? radius : tolerance
        let candidates = places.filter { $0.location.distance(from: location) <= nearest + allowance }
        guard candidates.count >= 2 else { return nil }
        func category(_ place: SavedPlace) -> PlaceCategory? {
            place.category ?? PlaceCategory.suggestion(for: place.name)
        }
        guard candidates.allSatisfy({ category($0) == .exercise || category($0) == .dining }) else { return nil }
        let venues = candidates.filter { place in
            guard category(place) == .exercise else { return false }
            return sport.recognizes(place.name) || !CourtSport.allCases.contains { $0.recognizes(place.name) }
        }
        return sport.uniqueVenue(among: venues, named: { $0.name })?.location.coordinate
    }

    enum RoutePatternPlace {
        case unsaved, ambiguous
        case saved(center: CLLocationCoordinate2D, category: PlaceCategory?)
    }

    func routePatternPlace(near coordinate: CLLocationCoordinate2D, visitName: String?) -> RoutePatternPlace {
        let location = coordinate.location
        let candidates = places.filter { $0.location.distance(from: location) <= SegmentBuilder.stayRadius }
        guard !candidates.isEmpty else { return .unsaved }
        // Where saved places overlap, an observation needs a name to distinguish them.
        let matches = candidates.count > 1 ? candidates.filter { $0.name == visitName } : candidates
        guard matches.count == 1, let match = matches.first else { return .ambiguous }
        return .saved(center: match.location.coordinate, category: match.category)
    }

    var uncategorizedPlaces: [StoredCoordinate] {
        places.filter { $0.category == nil }.map { StoredCoordinate($0.location.coordinate) }
    }

    func hasCategory(_ category: PlaceCategory) -> Bool {
        places.contains { $0.category == category }
    }

    var uniqueHomeCoordinate: CLLocationCoordinate2D? {
        let homes = places.filter { $0.category == .home }
        return homes.count == 1 ? homes[0].location.coordinate : nil
    }

    fileprivate func matchingIndex(for coordinate: CLLocationCoordinate2D) -> Int? {
        let location = coordinate.location
        let nearest = places.indices.lazy
            .map { (index: $0, distance: places[$0].location.distance(from: location)) }
            .min { $0.distance < $1.distance }
        guard let nearest, nearest.distance <= SegmentBuilder.stayRadius else { return nil }
        return nearest.index
    }
}

@MainActor
@Observable
final class RoutePlaceNames {
    enum LoadIssue: Error {
        case unreadable, damaged
    }

    private typealias SavedPlace = RoutePlaceSnapshot.SavedPlace
    private let file: URL
    private(set) var snapshot = RoutePlaceSnapshot(places: [])
    private(set) var loadIssue: LoadIssue?

    init(file: URL) {
        self.file = file
        reload()
    }

    func reload() {
        do {
            let places = try JSONDecoder().decode([SavedPlace].self, from: Data(contentsOf: file))
            snapshot = RoutePlaceSnapshot(places: places)
            loadIssue = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            snapshot = RoutePlaceSnapshot(places: [])
            loadIssue = nil
        } catch {
            loadIssue = error is DecodingError ? .damaged : .unreadable
        }
    }

    func rebuildDamagedFile() throws {
        guard loadIssue == .damaged else { return }
        let original = try Data(contentsOf: file)
        if let recovered = try? JSONDecoder().decode([SavedPlace].self, from: original) {
            snapshot = RoutePlaceSnapshot(places: recovered)
            loadIssue = nil
            return
        }

        let stem = file.deletingPathExtension().lastPathComponent
        let backup = file.deletingLastPathComponent().appending(path: "\(stem)-damaged-\(UUID().uuidString).json")
        try original.write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try write([])
        loadIssue = nil
    }

    func name(for coordinate: CLLocationCoordinate2D) -> String? {
        snapshot.matchingIndex(for: coordinate).map { snapshot.places[$0].name }
    }

    func category(for coordinate: CLLocationCoordinate2D) -> PlaceCategory? {
        snapshot.category(for: coordinate)
    }

    func save(_ name: String?, category: PlaceCategory? = nil, for coordinate: CLLocationCoordinate2D) throws {
        if let loadIssue { throw loadIssue }
        var updated = snapshot.places
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let index = snapshot.matchingIndex(for: coordinate) {
            if trimmed.isEmpty {
                updated.remove(at: index)
            } else {
                updated[index].name = trimmed
                updated[index].category = category
            }
        } else if !trimmed.isEmpty {
            updated.append(SavedPlace(name: trimmed, category: category, latitude: coordinate.latitude, longitude: coordinate.longitude))
        } else {
            return
        }
        try write(updated)
    }

    enum HomeResolution { case move, merge }
    enum HomeResolutionError: Error { case changed }

    /// Commit both sides of the change in one atomic replacement of the alias file.
    func resolveHomes(keeping home: StoredCoordinate, revision: UUID, action: HomeResolution) throws {
        if let loadIssue { throw loadIssue }
        guard revision == snapshot.revision, snapshot.hasDuplicateHomeNames,
              snapshot.namedHomes.filter({ $0 == home }).count == 1 else { throw HomeResolutionError.changed }
        var updated: [SavedPlace] = []
        var taken = Set(snapshot.places.map(\.name))
        var suffix = 1
        for var place in snapshot.places {
            if place.name == "家" {
                if StoredCoordinate(place.location.coordinate) == home {
                    place.category = .home
                } else {
                    if action == .merge { continue }
                    var name = "旧家"
                    while taken.contains(name) {
                        suffix += 1
                        name = "旧家 \(suffix)"
                    }
                    place.name = name
                    taken.insert(name)
                    if place.category == .home || place.category == nil { place.category = .other }
                }
            }
            updated.append(place)
        }
        try write(updated)
    }

    private func write(_ updated: [SavedPlace]) throws {
        let data = try JSONEncoder().encode(updated)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        snapshot = RoutePlaceSnapshot(places: updated)
    }
}
