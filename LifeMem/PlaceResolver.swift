import Contacts
import CoreLocation
import Foundation
import MapKit
import Observation

struct MapPlaceSuggestion: Codable {
    struct NearbyPoint {
        let name: String
        let distance: CLLocationDistance
        let isLandmark: Bool
    }

    struct Address {
        var street: String?
        var formattedStreet: String?
        var district: String?
        var city: String?
        var cityContext: String?
        var shortCityContext: String?
        var detailed: String?
        var areasOfInterest: [String] = []
    }

    private struct RankedNames: Codable {
        let label: String?
        let choices: [String]

        init(label: String?, choices: [String]) {
            self.label = label.map(MapPlaceSuggestion.withoutNavigationNote)
            var seen: Set<String> = []
            self.choices = choices.map(MapPlaceSuggestion.withoutNavigationNote).filter { seen.insert($0).inserted }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let choices = try values.decode([String].self, forKey: .choices)
            // Older caches omitted the label when only nearby choices were saved.
            let label = values.contains(.label) ? try values.decodeIfPresent(String.self, forKey: .label)
                : choices.first.map(MapPlaceSuggestion.nearbyLabel)
            self.init(label: label, choices: choices)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(label, forKey: .label)
            try values.encode(choices, forKey: .choices)
        }

        private enum CodingKeys: String, CodingKey { case label, choices }
    }

    static let landmarkRadius: CLLocationDistance = 200
    let pointOfInterestNames: [String]
    let streetOrArea: String?
    let district: String?
    let city: String?
    private var rankedNames: RankedNames?

    init(pointOfInterestNames: [String], streetOrArea: String?, district: String?, city: String?) {
        self.pointOfInterestNames = pointOfInterestNames
        self.streetOrArea = streetOrArea
        self.district = district
        self.city = city
    }

    static func ranked(points: [NearbyPoint], address: Address) -> Self {
        let ordered = points.filter { (0...landmarkRadius).contains($0.distance) && !$0.name.isEmpty }
            .sorted { $0.distance == $1.distance ? $0.name < $1.name : $0.distance < $1.distance }
        var seen: Set<String> = []
        let close = ordered.filter { $0.distance <= 50 && seen.insert($0.name).inserted }
        seen.removeAll()
        let landmarks = ordered.filter { $0.isLandmark && seen.insert($0.name).inserted }
        let trustedPoint: String?
        if let first = close.first, close.count == 1 || close[1].distance - first.distance >= 12 {
            trustedPoint = first.name
        } else {
            trustedPoint = nil
        }
        let city = usableName(address.city)
        func localName(_ raw: String?, formatted: Bool = false) -> String? {
            guard var name = usableName(raw), name != city, name != usableName(address.cityContext),
                  name != usableName(address.shortCityContext) else { return nil }
            guard formatted else { return name }
            if let city, city.hasSuffix("市"), name.hasPrefix(city + " ") {
                name = String(name.dropFirst(city.count)).trimmingCharacters(in: .whitespaces)
            }
            return withoutNavigationNote(name)
        }
        let district = localName(address.district)
        let street = [localName(address.street), localName(address.formattedStreet, formatted: true)]
            .compactMap { $0 }.first { $0 != district }
        var areaNames = Set<String>()
        let areas = address.areasOfInterest.compactMap { localName($0) }.filter { areaNames.insert($0).inserted }
        let area = areas.count == 1 ? areas.first : nil
        let fallback = localName(address.detailed, formatted: true)
            ?? (landmarks.isEmpty ? ordered.first?.name : nil)
        let landmark = landmarks.first.flatMap { nearest in
            landmarks.count == 1 || landmarks[1].distance - nearest.distance >= 12 ? nearest.name : nil
        }
        let place = trustedPoint ?? street ?? landmark ?? area ?? district
        let label = (place ?? fallback).map(nearbyLabel)
            ?? city.map { "\($0)（城市范围）" }
        let detailedChoice = usableName(address.detailed).map(withoutNavigationNote)
        let choices = [label, detailedChoice, street.map(nearbyLabel), district.map(nearbyLabel)].compactMap { $0 } + areas.map(nearbyLabel) +
            close.prefix(5).map(\.name) + landmarks.prefix(3).map { nearbyLabel($0.name) }
        seen.removeAll()
        var result = Self(pointOfInterestNames: [], streetOrArea: nil, district: nil, city: nil)
        result.rankedNames = RankedNames(label: label, choices: choices.filter { seen.insert($0).inserted })
        return result
    }

    func retainingPartialCandidates(from earlier: Self) -> Self {
        let earlierLabel = earlier.displayName
        let incomingLabel = displayName
        let olderIsCity = earlierLabel?.hasSuffix("（城市范围）") == true
        let incomingIsSpecific = incomingLabel.map { !$0.hasSuffix("（城市范围）") } == true
        let label = olderIsCity && incomingIsSpecific ? incomingLabel : earlierLabel ?? incomingLabel
        var combined = self
        var seen: Set<String> = []
        let choices = (earlier.candidates + candidates).filter { seen.insert($0).inserted }
        combined.rankedNames = RankedNames(label: label, choices: choices)
        return combined
    }

    private static func nearbyLabel(_ name: String) -> String {
        name.hasSuffix("附近") || name.hasSuffix("院内") || name.hasSuffix("园内") ? name : "\(name)附近"
    }

    private static func usableName(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    private static func withoutNavigationNote(_ name: String) -> String {
        let suffix = name.hasSuffix("附近") ? "附近" : ""
        let body = name.dropLast(suffix.count)
        guard let close = body.last, close == "）" || close == ")" else { return name }
        var openings: [Character] = []
        var start: String.Index?
        for index in body.indices.reversed() {
            switch body[index] {
            case "）": openings.append("（")
            case ")": openings.append("(")
            case "（", "(":
                guard openings.last == body[index] else { return name }
                openings.removeLast()
                if openings.isEmpty { start = index }
            default: break
            }
            if start != nil { break }
        }
        guard let marker = start,
              let subject = usableName(String(body[..<marker])) else { return name }
        let note = body[body.index(after: marker)..<body.index(before: body.endIndex)]
        let relative = ["旁", "对面", "附近", "隔壁"].contains { note.hasSuffix($0) }
        let entryDirections = note.hasSuffix("入口说明") ||
            ((note.hasPrefix("从") || note.hasPrefix("由")) && note.contains("入口") &&
             ["步行", "进入", "左转", "右转"].contains { note.contains($0) })
        let walkingDirections = note.contains("步行") && ["米", "公里", "分钟"].contains { note.hasSuffix($0) }
        let directions = entryDirections || walkingDirections
        guard relative || directions else { return name }
        return suffix.isEmpty ? subject : nearbyLabel(subject)
    }

    var candidates: [String] {
        if let rankedNames { return rankedNames.choices }
        var seen: Set<String> = []
        let nearby = (streetOrArea ?? district ?? city).map { Self.nearbyLabel(Self.withoutNavigationNote($0)) }
        return (pointOfInterestNames.map(Self.withoutNavigationNote) + [nearby].compactMap { $0 }).filter { seen.insert($0).inserted }
    }

    var displayName: String? {
        if let rankedNames { return rankedNames.label }
        if let poi = pointOfInterestNames.first { return Self.nearbyLabel(Self.withoutNavigationNote(poi)) }
        return candidates.first
    }
}

@MainActor
@Observable
final class PlaceResolver {
    private static let automaticPreference = "automaticPlaceLookup"
    private static let prefetchPreference = "prefetchPlaceNames"
    private static let introductionPreference = "dismissedAutomaticPlaceIntroduction"
    private static let cacheRadius: CLLocationDistance = 25
    private static let mainlandLookupVersion = 3
    private static let rankingVersion = 1

    private enum AutomaticMode {
        case off, review, prefetch
    }

    typealias DemandCheck = @MainActor () throws -> Void
    typealias Lookup = @MainActor (CLLocationCoordinate2D, DemandCheck) async throws -> LookupResponse

    struct LookupResponse {
        let suggestion: MapPlaceSuggestion?
        let shouldBackOff: Bool
        let isPartial: Bool

        init(_ suggestion: MapPlaceSuggestion?, shouldBackOff: Bool = false, isPartial: Bool = false) {
            self.suggestion = suggestion
            self.shouldBackOff = shouldBackOff
            self.isPartial = isPartial
        }
    }

    private struct AlternateCenter: Codable, Hashable {
        let coordinate: StoredCoordinate
        let partial: Bool
    }

    private struct Entry: Codable {
        let latitude: Double
        let longitude: Double
        let suggestion: MapPlaceSuggestion
        let lookupVersion: Int?
        let rankingVersion: Int?
        let partial: Bool?
        var alternateCenters: [AlternateCenter]?

        var location: CLLocation { CLLocation(latitude: latitude, longitude: longitude) }
    }

    private struct Demand {
        let automaticRevision: UUID?
        let location: CLLocation
        let names: RoutePlaceNames?
        let cancellation: DemandCancellation
    }

    private final class DemandCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
        }
    }

    private enum LookupOutcome {
        case completed(MapPlaceSuggestion?)
        case abandoned
    }

    private struct ActiveLookup {
        let id: UUID
        let location: CLLocation
        let lookupVersion: Int?
        let task: Task<LookupOutcome, Never>
        var demands: [UUID: Demand]
    }

    private let file: URL
    private let defaults: UserDefaults
    private let lookup: Lookup
    private let projection: RouteMapProjection
    private let clock = ContinuousClock()
    private let minimumInterval: Duration
    private let initialBackoff: Duration
    private(set) var labelRevision = UUID()
    private var entries: [Entry]
    @ObservationIgnored private var active: ActiveLookup?
    @ObservationIgnored private var cacheRevision = UUID()
    @ObservationIgnored private var automaticRevision = UUID()
    @ObservationIgnored private var nextStart: ContinuousClock.Instant?
    @ObservationIgnored private var retryAfter: ContinuousClock.Instant?
    @ObservationIgnored private var backoff: Duration = .zero
    @ObservationIgnored private var prefetchedVisits: Set<RouteVisit.ID> = []
    private var automaticMode: AutomaticMode

    var isAutomaticEnabled: Bool { automaticMode != .off }
    var isPrefetchEnabled: Bool { automaticMode == .prefetch }

    init(
        file: URL,
        defaults: UserDefaults = .standard,
        minimumInterval: Duration = .seconds(2),
        initialBackoff: Duration = .seconds(15),
        projection: RouteMapProjection = .standard,
        lookup: Lookup? = nil
    ) {
        self.file = file
        self.defaults = defaults
        self.minimumInterval = minimumInterval
        self.initialBackoff = initialBackoff
        self.projection = projection
        self.lookup = lookup ?? Self.systemLookup
        let enabled = defaults.object(forKey: Self.automaticPreference) as? Bool
        let deferred = defaults.bool(forKey: Self.introductionPreference)
        if enabled ?? !deferred {
            automaticMode = defaults.bool(forKey: Self.prefetchPreference) ? .prefetch : .review
        } else {
            automaticMode = .off
        }
        let data = try? Data(contentsOf: file)
        entries = data.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func setAutomaticEnabled(_ enabled: Bool, includesPrefetch: Bool = false) {
        let mode: AutomaticMode = enabled ? (includesPrefetch ? .prefetch : .review) : .off
        guard automaticMode != mode else { return }
        automaticMode = mode
        defaults.set(enabled, forKey: Self.automaticPreference)
        defaults.set(mode == .prefetch, forKey: Self.prefetchPreference)
        automaticRevision = UUID()
        prefetchedVisits.removeAll()
        if let demands = active?.demands {
            active?.demands = demands.filter { $0.value.automaticRevision == nil }
            cancelWithoutDemand()
        }
    }

    func clearCache() throws {
        try Data("[]".utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        entries = []
        labelRevision = UUID()
        cacheRevision = UUID()
        prefetchedVisits.removeAll()
        active?.demands.removeAll()
        cancelWithoutDemand()
    }

    func cached(near coordinate: CLLocationCoordinate2D) -> MapPlaceSuggestion? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let version = Self.lookupVersion(for: coordinate, projection: projection)
        return suggestion(near: location, version: version) ?? suggestion(near: location, version: version, stale: true)
    }

    private func cacheIndex(near location: CLLocation, version: Int?, stale: Bool, partial: Bool = false) -> Int? {
        let entries = entries
        let latitude = location.coordinate.latitude
        // One degree of latitude exceeds 100 km, so this only rejects out-of-range centers.
        let latitudeMargin = Self.cacheRadius / 100_000
        func nearbyDistance(latitude centerLatitude: Double, longitude: Double) -> CLLocationDistance? {
            guard abs(centerLatitude - latitude) <= latitudeMargin else { return nil }
            let coordinate = CLLocationCoordinate2D(latitude: centerLatitude, longitude: longitude)
            let distance = coordinate.location.distance(from: location)
            guard distance <= Self.cacheRadius,
                  Self.lookupVersion(for: coordinate, projection: projection) == version else { return nil }
            return distance
        }

        return entries.enumerated().lazy.compactMap { index, entry -> (index: Int, distance: CLLocationDistance)? in
            let fresh = entry.lookupVersion == version && entry.rankingVersion == Self.rankingVersion
            var distance: CLLocationDistance?
            if fresh != stale, (entry.partial == true) == partial {
                distance = nearbyDistance(latitude: entry.latitude, longitude: entry.longitude)
            }
            // Reuse the result, while preserving the older centers' fallback order.
            if stale, let alternates = entry.alternateCenters {
                for alternate in alternates where alternate.partial == partial {
                    let center = alternate.coordinate
                    if let candidate = nearbyDistance(latitude: center.latitude, longitude: center.longitude),
                       candidate < (distance ?? .infinity) {
                        distance = candidate
                    }
                }
            }
            return distance.map { (index, $0) }
        }.min { $0.distance < $1.distance }?.index
    }

    private func suggestion(near location: CLLocation, version: Int?, stale: Bool = false) -> MapPlaceSuggestion? {
        let index = cacheIndex(near: location, version: version, stale: stale)
            ?? (stale ? cacheIndex(near: location, version: version, stale: true, partial: true) : nil)
        return index.map { entries[$0].suggestion }
    }

    func walkStopLabel(_ stay: StayEvent, names: RoutePlaceNames) -> String {
        if let manual = stay.visitName ?? names.name(for: stay.coordinate) { return manual }
        guard let label = cached(near: stay.coordinate)?.displayName,
              !label.hasSuffix("（城市范围）"),
              !["区附近", "县附近", "市附近", "镇附近", "乡附近"].contains(where: { label.hasSuffix($0) }) ||
              label.hasSuffix("景区附近") || label.hasSuffix("保护区附近") else { return "途中停留" }
        return label
    }

    func label(near coordinate: CLLocationCoordinate2D, names: RoutePlaceNames) -> String? {
        names.name(for: coordinate) ?? cached(near: coordinate)?.displayName
    }

    func resolveAutomatically(near coordinate: CLLocationCoordinate2D, names: RoutePlaceNames) async {
        _ = await resolve(near: coordinate, automatic: true, names: names)
    }

    func resolveAutomatically(near coordinates: [CLLocationCoordinate2D], names: RoutePlaceNames) async {
        let cache = cacheRevision
        let permission = automaticRevision
        var deferred: [CLLocationCoordinate2D] = []
        for coordinate in coordinates {
            guard !Task.isCancelled, cache == cacheRevision, permission == automaticRevision else { return }
            let result = await resolve(near: coordinate, automatic: true, names: names)
            if result == nil, let retryAfter, clock.now < retryAfter { deferred.append(coordinate) }
        }
        // A temporary Maps error should not leave the visible itinerary unnamed until it is reopened.
        guard !deferred.isEmpty else { return }
        if let retryAfter {
            do { try await clock.sleep(until: retryAfter) } catch { return }
        }
        for coordinate in deferred {
            guard !Task.isCancelled, cache == cacheRevision, permission == automaticRevision else { return }
            await resolveAutomatically(near: coordinate, names: names)
        }
    }

    func prefetch(_ visits: [RouteVisit], names: RoutePlaceNames) async {
        let cache = cacheRevision
        let permission = automaticRevision
        var remaining = 4
        for visit in visits {
            guard isPrefetchEnabled, names.loadIssue == nil, remaining > 0, !Task.isCancelled,
                  cache == cacheRevision, permission == automaticRevision else { return }
            if let retryAfter, clock.now < retryAfter { return }
            let version = Self.lookupVersion(for: visit.coordinate, projection: projection)
            guard visit.visitName == nil, !prefetchedVisits.contains(visit.id), names.name(for: visit.coordinate) == nil,
                  suggestion(near: visit.coordinate.location, version: version) == nil else { continue }
            await resolveAutomatically(near: visit.coordinate, names: names)
            guard !Task.isCancelled, cache == cacheRevision, permission == automaticRevision else { return }
            if let retryAfter, clock.now < retryAfter { return }
            prefetchedVisits.insert(visit.id)
            remaining -= 1
        }
    }

    func resolve(near coordinate: CLLocationCoordinate2D, automatic: Bool, names: RoutePlaceNames? = nil) async -> MapPlaceSuggestion? {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        let lookupVersion = Self.lookupVersion(for: coordinate, projection: projection)
        let cancellation = DemandCancellation()
        let demand = Demand(
            automaticRevision: automatic ? automaticRevision : nil,
            location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
            names: names,
            cancellation: cancellation
        )
        let id = UUID()
        let revision = cacheRevision
        return await withTaskCancellationHandler {
            while !Task.isCancelled, revision == cacheRevision, isEligible(demand) {
                if let cached = suggestion(near: demand.location, version: lookupVersion) { return cached }
                if let retryAfter, clock.now < retryAfter {
                    return automatic ? nil : suggestion(near: demand.location, version: lookupVersion, stale: true)
                }
                let task: Task<LookupOutcome, Never>
                if let active {
                    task = active.task
                    guard !task.isCancelled, active.lookupVersion == lookupVersion,
                          active.location.distance(from: demand.location) <= Self.cacheRadius else {
                        _ = await task.value
                        continue
                    }
                    self.active?.demands[id] = demand
                } else {
                    task = Task { await performLookup(id: id, coordinate: coordinate, lookupVersion: lookupVersion) }
                    active = ActiveLookup(id: id, location: demand.location, lookupVersion: lookupVersion, task: task, demands: [id: demand])
                }
                if case let .completed(result) = await task.value {
                    guard !Task.isCancelled, revision == cacheRevision, isEligible(demand) else { return nil }
                    if let fresh = suggestion(near: demand.location, version: lookupVersion) { return fresh }
                    return automatic ? nil : suggestion(near: demand.location, version: lookupVersion, stale: true) ?? result
                }
            }
            return nil
        } onCancel: {
            cancellation.cancel()
            Task { @MainActor [weak self] in
                self?.active?.demands.removeValue(forKey: id)
                self?.cancelWithoutDemand()
            }
        }
    }

    private func isEligible(_ demand: Demand) -> Bool {
        guard !demand.cancellation.isCancelled else { return false }
        guard let revision = demand.automaticRevision else { return true }
        return isAutomaticEnabled && revision == automaticRevision &&
            demand.names?.loadIssue == nil &&
            demand.names?.name(for: demand.location.coordinate) == nil
    }

    private func hasOriginDemand(_ request: ActiveLookup) -> Bool {
        request.demands.values.contains {
            $0.location.coordinate.latitude == request.location.coordinate.latitude &&
            $0.location.coordinate.longitude == request.location.coordinate.longitude && isEligible($0)
        }
    }

    private func hasEligibleDemand(_ request: ActiveLookup) -> Bool {
        request.demands.values.contains(where: isEligible)
    }

    private func cancelWithoutDemand() {
        if let active, !hasEligibleDemand(active) { active.task.cancel() }
    }

    private func performLookup(id: UUID, coordinate: CLLocationCoordinate2D, lookupVersion: Int?) async -> LookupOutcome {
        defer { active = nil }
        if let nextStart, clock.now < nextStart {
            do {
                try await clock.sleep(until: nextStart)
            } catch {
                return .abandoned
            }
        }
        guard !Task.isCancelled, let active, active.id == id, hasOriginDemand(active) else { return .abandoned }
        nextStart = clock.now.advanced(by: minimumInterval)
        let result: LookupResponse
        do {
            // Cache and match demand in route coordinates, even when the map service uses another datum.
            let mapCoordinate = projection.coordinate(for: coordinate)
            result = try await lookup(mapCoordinate) {
                // A new network request at the original coordinate still needs an eligible caller there.
                guard !Task.isCancelled, let current = self.active, current.id == id, self.hasOriginDemand(current) else {
                    throw CancellationError()
                }
            }
        } catch is CancellationError {
            return .abandoned
        } catch {
            guard !Task.isCancelled, let current = self.active, current.id == id, hasEligibleDemand(current) else { return .abandoned }
            backOff()
            return .completed(nil)
        }
        guard !Task.isCancelled, let current = self.active, current.id == id, hasEligibleDemand(current) else { return .abandoned }
        if result.shouldBackOff {
            backOff()
        } else {
            backoff = .zero
            retryAfter = nil
        }
        guard let suggestion = result.suggestion, !suggestion.candidates.isEmpty else { return .completed(nil) }
        // Complete and partial results cover their own query centers. A shared lookup
        // may fill one caller's blank while other callers continue using a complete name.
        let partial = result.isPartial || result.shouldBackOff
        func sameCoordinate(_ entry: Entry) -> Bool {
            entry.latitude == coordinate.latitude && entry.longitude == coordinate.longitude
        }
        let previousPartial = entries.first { sameCoordinate($0) && $0.partial == true }
        let merged = partial ? previousPartial.map { suggestion.retainingPartialCandidates(from: $0.suggestion) } ?? suggestion : suggestion
        var refreshed = Entry(latitude: coordinate.latitude, longitude: coordinate.longitude,
                              suggestion: merged, lookupVersion: lookupVersion,
                              rankingVersion: partial ? nil : Self.rankingVersion,
                              partial: partial ? true : nil)
        let refreshedChoices = merged.candidates
        let center = refreshed.location
        var sharedCenters: Set<AlternateCenter> = []
        var archivedCenters: [Entry] = []
        entries.removeAll { entry in
            let exact = sameCoordinate(entry)
            if partial { return exact && entry.partial == true }
            let equivalent = entry.suggestion.displayName == merged.displayName && entry.suggestion.candidates == refreshedChoices
            if !exact {
                guard equivalent, entry.partial == true || entry.rankingVersion != Self.rankingVersion || entry.lookupVersion != lookupVersion,
                      entry.location.distance(from: center) <= 8,
                      Self.lookupVersion(for: entry.location.coordinate, projection: projection) == lookupVersion else { return false }
            }
            if equivalent {
                sharedCenters.insert(.init(coordinate: StoredCoordinate(entry.location.coordinate), partial: entry.partial == true))
                sharedCenters.formUnion(entry.alternateCenters ?? [])
            } else if let alternatives = entry.alternateCenters, let first = alternatives.first {
                archivedCenters.append(.init(latitude: first.coordinate.latitude, longitude: first.coordinate.longitude, suggestion: entry.suggestion,
                                             lookupVersion: entry.lookupVersion, rankingVersion: nil, partial: first.partial ? true : nil,
                                             alternateCenters: Array(alternatives.dropFirst())))
            }
            return true
        }
        let queryCoordinate = StoredCoordinate(coordinate)
        sharedCenters = sharedCenters.filter { $0.coordinate != queryCoordinate }
        if !sharedCenters.isEmpty {
            refreshed.alternateCenters = sharedCenters.sorted { lhs, rhs in
                let a = lhs.coordinate, b = rhs.coordinate
                if a.latitude != b.latitude { return a.latitude < b.latitude }
                if a.longitude != b.longitude { return a.longitude < b.longitude }
                return !lhs.partial && rhs.partial
            }
        }
        entries += archivedCenters
        entries.append(refreshed)
        labelRevision = UUID()
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return .completed(suggestion)
    }

    private static func lookupVersion(for coordinate: CLLocationCoordinate2D, projection: RouteMapProjection) -> Int? {
        projection.usesAMapCoordinate(for: coordinate) ? mainlandLookupVersion : nil
    }

    private func backOff() {
        backoff = min(.seconds(60), max(initialBackoff, backoff * 2))
        retryAfter = clock.now.advanced(by: backoff)
    }

    private static func systemLookup(
        near coordinate: CLLocationCoordinate2D,
        checkDemand: DemandCheck
    ) async throws -> LookupResponse {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let request = MKLocalPointsOfInterestRequest(center: coordinate, radius: MapPlaceSuggestion.landmarkRadius)
        request.pointOfInterestFilter = .includingAll
        let items: [MKMapItem]
        var lookupError: Error?
        do {
            items = try await MKLocalSearch(request: request).start().mapItems
        } catch let error as MKError where error.code == .loadingThrottled {
            throw error
        } catch let error as MKError where error.code == .placemarkNotFound || error.code == .directionsNotFound {
            // Regional POI searches can also return directionsNotFound while address lookup succeeds.
            items = []
        } catch {
            items = []
            lookupError = error
        }
        let nearby = items.compactMap { item -> MapPlaceSuggestion.NearbyPoint? in
            guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let position: CLLocation?
            if #available(iOS 26.0, macOS 26.0, *) {
                position = item.location
            } else {
                position = item.placemark.location
            }
            guard let position else { return nil }
            return .init(name: name, distance: position.distance(from: location),
                         isLandmark: isLandmark(item.pointOfInterestCategory, name: name))
        }

        let address: MapPlaceSuggestion.Address?
        do {
            try checkDemand()
            address = try await reverseGeocode(location)
        } catch is CancellationError {
            let partial = MapPlaceSuggestion.ranked(points: nearby, address: .init())
            guard !Task.isCancelled, partial.displayName != nil else { throw CancellationError() }
            return LookupResponse(partial, isPartial: true)
        } catch let error as CLError where error.code == .geocodeFoundNoResult {
            address = nil
        } catch let error as MKError where error.code == .placemarkNotFound {
            address = nil
        } catch {
            lookupError = error
            address = nil
        }
        let suggestion = MapPlaceSuggestion.ranked(points: nearby, address: address ?? .init())
        if !suggestion.candidates.isEmpty { return LookupResponse(suggestion, shouldBackOff: lookupError != nil, isPartial: lookupError != nil) }
        if let lookupError { throw lookupError }
        return LookupResponse(nil)
    }

    private static func isLandmark(_ category: MKPointOfInterestCategory?, name: String) -> Bool {
        if let category, [.museum, .nationalPark, .park, .amusementPark, .stadium].contains(category) { return true }
        if #available(iOS 18.0, macOS 15.0, *), let category,
           [.landmark, .nationalMonument, .castle, .fairground].contains(category) { return true }
        // MapKit has no dedicated shopping-center category.
        let normalized = name.lowercased()
        return ["购物中心", "购物广场", "商业中心", "商业广场", "商场", " mall", "shopping center", "shopping centre"]
            .contains { normalized.hasSuffix($0) }
    }

    private static func reverseGeocode(_ location: CLLocation) async throws -> MapPlaceSuggestion.Address? {
        if #available(iOS 26.0, macOS 26.0, *) {
            guard let request = MKReverseGeocodingRequest(location: location),
                  let item = try await request.mapItems.first else { return nil }
            return .init(
                street: item.placemark.thoroughfare,
                formattedStreet: item.address?.shortAddress,
                district: item.placemark.subLocality,
                city: item.addressRepresentations?.cityName,
                cityContext: item.addressRepresentations?.cityWithContext,
                shortCityContext: item.addressRepresentations?.cityWithContext(.short),
                detailed: item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true) ?? item.address?.fullAddress ?? item.name,
                areasOfInterest: item.placemark.areasOfInterest ?? []
            )
        } else {
            guard let place = try await CLGeocoder().reverseGeocodeLocation(location).first else { return nil }
            return .init(
                street: place.thoroughfare,
                district: place.subLocality,
                city: place.locality,
                cityContext: [place.locality, place.administrativeArea].compactMap { $0 }.joined(separator: ", "),
                detailed: [place.postalAddress?.street, place.name].compactMap { $0 }.first { !$0.isEmpty },
                areasOfInterest: place.areasOfInterest ?? []
            )
        }
    }
}

extension ReviewWalk {
    // The archive may already have local names near observations that are no longer stops.
    // Consult only the cache. Do not issue a geocoding request along the route.
    @MainActor
    func locationLabel(names: RoutePlaceNames, resolver: PlaceResolver) -> String? {
        if let explicit = breaks.compactMap(\.visitName).first { return explicit }
        if let endpoint = entries.first?.endpoints?.startName ?? entries.last?.endpoints?.endName { return endpoint }
        let ends = [entries.first?.endpoints?.start, entries.last?.endpoints?.end].compactMap { $0 }
        let sites = breaks.map(\.coordinate) + ends
        if let saved = sites.compactMap({ names.name(for: $0) }).first { return saved }
        let track = entries.flatMap(\.moves).flatMap(\.coordinates)
        let step = max(1, (track.count + 63) / 64)
        let along = stride(from: 0, to: track.count, by: step).map { track[$0] }
        if let saved = along.lazy.compactMap({ names.name(for: $0) }).first { return saved }
        let labels = (sites + along).compactMap { resolver.cached(near: $0)?.displayName }
        return Self.routeLabel(labels)
    }

    static func routeLabel(_ labels: [String]) -> String? {
        let features = ["公园", "步道", "绿道", "景区", "风景区", "自然保护区", "森林", "登山口"]
        let local = labels.filter { !$0.hasSuffix("（城市范围）") }
        return local.first { label in
            features.contains { label.hasSuffix($0 + "附近") || label.hasSuffix($0) }
        } ?? local.first
    }
}
