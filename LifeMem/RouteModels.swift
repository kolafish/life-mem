import CoreLocation
import Foundation
import SwiftData

@Model
final class RecordedRoute {
    var id: UUID
    var startedAt: Date
    var isAutomatic: Bool?
    var automaticPauseAt: Date?
    var automaticSessionStart: Date?
    var previousAutomaticRouteID: UUID?
    var endedAtRest: Bool?
    var visitRevision: UUID?
    var arrivalDecision: String?
    var arrivalName: String?
    var isFinished: Bool
    var pointCount: Int
    var distanceMeters: Double

    @Relationship(deleteRule: .cascade, inverse: \RoutePoint.route)
    var points: [RoutePoint]

    @Relationship(deleteRule: .cascade, inverse: \RouteMemory.owner)
    var memories: [RouteMemory]?
    @Relationship(deleteRule: .cascade, inverse: \RouteMemory.previous)
    var arrivalMemories: [RouteMemory]?

    init(startedAt: Date) {
        id = UUID()
        self.startedAt = startedAt
        isFinished = false
        pointCount = 0
        distanceMeters = 0
        points = []
    }

    // A relationship already faulted in the recorder may omit notes saved by a different context on iOS 17.
    @MainActor static func deleteWithMemories(id routeID: UUID, in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let routes = FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == routeID })
        guard let route = try context.fetch(routes).first else { throw VisitCorrection.Failure.sourceUnavailable }
        let descriptor = FetchDescriptor<RouteMemory>(predicate: #Predicate {
            $0.owner?.id == routeID || $0.previous?.id == routeID
        })
        for memory in try context.fetch(descriptor) {
            let key = memory.key
            let photos = FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.memory?.key == key })
            for photo in try context.fetch(photos) { context.delete(photo) }
            context.delete(memory)
        }
        let points = FetchDescriptor<RoutePoint>(predicate: #Predicate { $0.route?.id == routeID })
        for point in try context.fetch(points) { context.delete(point) }
        context.delete(route)
        try context.save()
        NotificationCenter.default.post(name: .routeMemoriesChanged, object: container)
    }

    func annotations() -> (keys: Set<String>, gaps: [TimelineGap]) {
        guard let container = modelContext?.container else { return ([], []) }
        let reader = ModelContext(container)
        let routeID = id
        let descriptor = FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.owner?.id == routeID })
        let records = (try? reader.fetch(descriptor)) ?? memories ?? []
        let gaps = records.compactMap { memory -> TimelineGap? in
            guard let start = memory.gapStart, let end = memory.gapEnd, start < end else { return nil }
            let key = RouteMemoryKey(gapFrom: memory.previous?.id ?? routeID, to: routeID, resumingAt: end)
            guard key.value == memory.key else { return nil }
            return TimelineGap(key: key, interval: DateInterval(start: start, end: end), endpointDistance: memory.gapDistance)
        }
        return (Set(records.filter(\.isAnnotated).map(\.key)), gaps)
    }

}

@Model
final class RoutePoint {
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    var accuracy: Double
    var visitName: String?
    var pauseVisitDecision: String?
    var pauseVisitName: String?
    var choseIntermediatePause: Bool?
    var travelMode: String
    var startsNewSegment: Bool
    var startsRecordingRun: Bool?
    var resumedAfterStationaryPause: Bool?
    var route: RecordedRoute?

    init(location: CLLocation, mode: TravelMode, startsNewSegment: Bool, startsRecordingRun: Bool? = nil, route: RecordedRoute) {
        timestamp = location.timestamp
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        accuracy = location.horizontalAccuracy
        travelMode = mode.rawValue
        self.startsNewSegment = startsNewSegment
        self.startsRecordingRun = startsRecordingRun
        self.route = route
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var mode: TravelMode { TravelMode(rawValue: travelMode) ?? .unknown }

    var locationPoint: LocationPoint<PersistentIdentifier> {
        LocationPoint(
            id: persistentModelID,
            timestamp: timestamp,
            coordinate: coordinate,
            accuracy: accuracy,
            mode: mode,
            startsNewSegment: startsNewSegment,
            startsRecordingRun: startsRecordingRun, resumedAfterStationaryPause: resumedAfterStationaryPause
        )
    }
}

@MainActor
enum VisitCorrection {
    enum Failure: Error { case sourceUnavailable, hasAttachedPhotos }

    static func save(_ stay: StayEvent, name: String?, ignore: Bool = false, removePhotos: Bool = false,
                     in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try apply(stay, name: name, ignore: ignore, removePhotos: removePhotos, in: context)
        if ignore && removePhotos { NotificationCenter.default.post(name: .routeMemoriesChanged, object: container) }
    }

    static func apply(_ stay: StayEvent, name: String?, ignore: Bool = false, removePhotos: Bool = false,
                      in context: ModelContext) throws {
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedName = label?.isEmpty == false ? label : nil
        let route: RecordedRoute
        if stay.isInferred == true, stay.sourceArrivalID != nil {
            let id = stay.visitID
            guard let owner = try context.fetch(FetchDescriptor<RecordedRoute>(
                predicate: #Predicate { $0.persistentModelID == id })).first, owner.isAutomatic == true,
                  owner.previousAutomaticRouteID == stay.sourceArrivalID,
                  let previous = stay.sourceArrivalID,
                  try context.fetchCount(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == previous })) == 1
            else { throw Failure.sourceUnavailable }
            if ignore {
                try releasePhotos(for: RouteMemoryKey(arrival: previous, departure: owner.id), remove: removePhotos, in: context)
            }
            owner.arrivalDecision = ignore ? "ignored" : "confirmed"
            owner.arrivalName = ignore ? nil : savedName
            route = owner
        } else {
            let id = stay.visitID
            guard let point = try context.fetch(FetchDescriptor<RoutePoint>(
                predicate: #Predicate { $0.persistentModelID == id })).first, let owner = point.route
            else { throw Failure.sourceUnavailable }
            if stay.isInferred == true {
                if ignore {
                    try releasePhotos(for: RouteMemoryKey(owner: owner.id, pauseAt: point.timestamp, intermediate: stay.isIntermediatePause ?? (point.choseIntermediatePause == true)), remove: removePhotos, in: context)
                }
                if let intermediate = stay.isIntermediatePause { point.choseIntermediatePause = intermediate }
                point.pauseVisitDecision = ignore ? "ignored" : "confirmed"
                point.pauseVisitName = ignore ? nil : savedName
            } else {
                guard !ignore else { throw Failure.sourceUnavailable }
                point.visitName = savedName
            }
            route = owner
        }
        route.visitRevision = UUID()
        try context.save()
    }

    private static func releasePhotos(for key: RouteMemoryKey, remove: Bool, in context: ModelContext) throws {
        let value = key.value
        let photos = try context.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate {
            !$0.hidden && $0.memory?.key == value
        }))
        guard photos.isEmpty || remove else { throw Failure.hasAttachedPhotos }
        for photo in photos { context.delete(photo) }
    }
}

extension Notification.Name {
    static let routeMemoriesChanged = Self("LifeMem.routeMemoriesChanged")
}

/// Identifies the original observation, even when midnight splits its presentation.
struct RouteMemoryKey: Hashable {
    let owner: UUID
    let value: String
    var previous: UUID?

    init(owner: UUID, start: Date, refined: Bool = false) {
        self.owner = owner
        let kind = refined ? "venue-observation" : "observation"
        value = "\(owner.uuidString)/\(kind)/\(start.timeIntervalSinceReferenceDate.bitPattern)"
    }

    init(owner: UUID, approachStartingAt time: Date) {
        self.owner = owner
        value = "\(owner.uuidString)/approach/\(time.timeIntervalSinceReferenceDate.bitPattern)"
    }

    init(arrival: UUID, departure: UUID) {
        owner = departure
        previous = arrival
        value = "\(arrival.uuidString)/arrival/\(departure.uuidString)"
    }

    init(gapFrom left: UUID, to right: UUID, resumingAt time: Date) {
        owner = right
        previous = left == right ? nil : left
        value = "\(left.uuidString)/gap/\(right.uuidString)/\(time.timeIntervalSinceReferenceDate.bitPattern)"
    }

    init(owner: UUID, pauseAt: Date, intermediate: Bool = false) {
        self.owner = owner
        let kind = intermediate ? "intermediate-pause" : "pause"
        value = "\(owner.uuidString)/\(kind)/\(pauseAt.timeIntervalSinceReferenceDate.bitPattern)"
    }

    @MainActor func update(in container: ModelContainer, _ edit: (RouteMemory, ModelContext) throws -> Void) throws {
        // An unsuccessful insert must never roll back the recorder's context.
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let memory = try memory(in: writer)
        let wasAnnotated = memory.isAnnotated
        try edit(memory, writer)
        if wasAnnotated != memory.isAnnotated { memory.owner?.visitRevision = UUID() }
        try writer.save()
        NotificationCenter.default.post(name: .routeMemoriesChanged, object: container)
    }

    @MainActor func existingMemory(in context: ModelContext) throws -> RouteMemory? {
        let value = value
        return try context.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == value })).first
    }

    @MainActor func memory(in context: ModelContext) throws -> RouteMemory {
        if let existing = try existingMemory(in: context) {
            return existing
        }
        func route(_ id: UUID) throws -> RecordedRoute {
            guard let result = try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })).first
            else { throw VisitCorrection.Failure.sourceUnavailable }
            return result
        }
        let owner = try route(self.owner)
        let previous = try previous.map(route)
        let memory = RouteMemory(key: value, owner: owner, previous: previous)
        context.insert(memory)
        return memory
    }
}

@Model
final class RouteMemory {
    @Attribute(.unique) var key: String
    var text: String
    var draft: String?
    var gapPlaceName: String?
    var gapStart: Date?
    var gapEnd: Date?
    var gapDistance: Double?
    @Relationship(deleteRule: .cascade, inverse: \MemoryPhoto.memory)
    var photos: [MemoryPhoto]?
    var owner: RecordedRoute?
    var previous: RecordedRoute?

    var isAnnotated: Bool {
        !text.isEmpty || gapPlaceName != nil || draft != nil || photos?.contains { !$0.hidden && $0.memory?.key == key } == true
    }

    func attachment(for assetID: String?, in writer: ModelContext) throws -> MemoryPhoto {
        if let assetID, let photo = try attachedPhoto(for: assetID, in: writer) { return photo }
        let photo = MemoryPhoto(memory: self, assetID: assetID)
        writer.insert(photo)
        return photo
    }

    private func attachedPhoto(for assetID: String, in writer: ModelContext) throws -> MemoryPhoto? {
        let ownerKey = key
        var descriptor = FetchDescriptor<MemoryPhoto>(predicate: #Predicate {
            $0.assetID == assetID && $0.memory?.key == ownerKey
        })
        descriptor.fetchLimit = 1
        return try writer.fetch(descriptor).first
    }

    init(key: String, owner: RecordedRoute, previous: RecordedRoute?) {
        self.key = key
        self.owner = owner
        self.previous = previous
        text = ""
    }
}

@Model
final class MemoryPhoto {
    var id: UUID
    var added: Date
    var taken: Date?
    var latitude: Double?
    var longitude: Double?
    var assetID: String?
    var hidden: Bool
    @Attribute(.externalStorage) var image: Data?
    @Attribute(.externalStorage) var thumbnail: Data?
    @Attribute(.externalStorage) var voiceAudio: Data?
    var voiceDuration: Double?
    var voiceTranscript: String?
    var memory: RouteMemory?

    func setVoice(audio: Data?, duration: Double?, transcript: String?) {
        voiceAudio = audio
        voiceDuration = duration
        voiceTranscript = transcript
    }

    init(memory: RouteMemory, assetID: String?) {
        id = UUID()
        added = .now
        hidden = false
        self.memory = memory
        self.assetID = assetID
    }

    func hide(in writer: ModelContext) {
        hidden = true
        image = nil
        thumbnail = nil
        setVoice(audio: nil, duration: nil, transcript: nil)
        if assetID == nil { writer.delete(self) }
    }

    enum MoveError: Error { case bothHaveVoice }

    func move(to destination: RouteMemory, in writer: ModelContext) throws {
        guard let origin = memory, origin.key != destination.key else { return }
        // On iOS 17 a loaded cascade can delete a reparented row with its former route.
        // Transfer the contents in one transaction so each route owns its own attachment.
        let replacement = try destination.attachment(for: assetID, in: writer)
        if voiceDuration != nil {
            guard replacement.voiceDuration == nil else { throw MoveError.bothHaveVoice }
            replacement.setVoice(audio: voiceAudio, duration: voiceDuration, transcript: voiceTranscript)
        }
        replacement.added = min(replacement.added, added)
        if image != nil || replacement.image == nil {
            replacement.image = image
            replacement.thumbnail = thumbnail
            replacement.taken = taken
            replacement.latitude = latitude
            replacement.longitude = longitude
        }
        replacement.hidden = false
        hidden = true
        writer.delete(self)
        if !origin.isAnnotated { origin.owner?.visitRevision = UUID() }
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        let point = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2DIsValid(point) ? point : nil
    }
}

struct GapAccount: Equatable {
    var place: String
    var details: String

    init(place: String = "", details: String = "") {
        self.place = place.trimmingCharacters(in: .whitespacesAndNewlines)
        self.details = details.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(_ memory: RouteMemory?) {
        self.init(place: memory?.gapPlaceName ?? "", details: memory?.text ?? "")
    }

    var isEmpty: Bool { place.isEmpty && details.isEmpty }

    enum Failure: Error { case changed }

    @MainActor func save(for gap: TimelineGap, replacing original: Self, in container: ModelContainer) throws {
        try gap.key.update(in: container) { memory, _ in
            guard GapAccount(memory) == original else { throw Failure.changed }
            memory.gapStart = isEmpty ? nil : gap.interval.start
            memory.gapEnd = isEmpty ? nil : gap.interval.end
            memory.gapDistance = isEmpty ? nil : gap.endpointDistance
            memory.gapPlaceName = place.isEmpty ? nil : place
            memory.text = details
        }
    }
}

/// The visit authorization period can be shorter than the automatic GPS session.
struct VisitMonitoringPeriod {
    private(set) var since: Date?
    private var lastEnabled: Bool?

    mutating func synchronize(enabled: Bool, preferences: UserDefaults, now: Date,
                              start: () -> Void, stop: () -> Void) {
        guard enabled != lastEnabled else { return }
        lastEnabled = enabled
        since = Self.update(enabled: enabled, preferences: preferences, now: now)
        if enabled { start() } else { stop() }
    }

    static func update(enabled: Bool, preferences: UserDefaults, now: Date) -> Date? {
        let key = "visitMonitoringSince"
        guard enabled else {
            preferences.removeObject(forKey: key)
            return nil
        }
        if let existing = preferences.object(forKey: key) as? Date { return existing }
        preferences.set(now, forKey: key)
        return now
    }
}

@Model
final class RecordedVisit {
    var id: UUID
    var arrivalDate: Date?
    var departureDate: Date?
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var receivedAt: Date
    var sessionStart: Date
    var isAutomaticSession: Bool

    private init(arrival: Date?, departure: Date?, coordinate: CLLocationCoordinate2D,
                 accuracy: Double, receivedAt: Date, sessionStart: Date) {
        id = UUID()
        arrivalDate = arrival
        departureDate = departure
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        horizontalAccuracy = accuracy
        self.receivedAt = receivedAt
        self.sessionStart = sessionStart
        isAutomaticSession = true
    }

    static func shouldMonitor(automatic: Bool, authorization: CLAuthorizationStatus) -> Bool {
        automatic && authorization == .authorizedAlways
    }

    // CLVisit uses distantPast / distantFuture for boundaries the system hasn't observed.
    @MainActor @discardableResult
    static func receive(arrival: Date, departure: Date, coordinate: CLLocationCoordinate2D,
                        accuracy: Double, receivedAt: Date, sessionStart: Date,
                        in context: ModelContext) throws -> RecordedVisit? {
        guard CLLocationCoordinate2DIsValid(coordinate), (0...200).contains(accuracy) else { return nil }
        let start = arrival == .distantPast || arrival < sessionStart ? nil : arrival
        let end = departure == .distantFuture ? nil : departure
        guard let latest = end ?? start, latest >= sessionStart, latest <= receivedAt,
              arrival <= departure else { return nil }

        let descriptor = FetchDescriptor<RecordedVisit>(predicate: #Predicate {
            $0.sessionStart == sessionStart && ($0.arrivalDate == start || $0.departureDate == end)
        })
        let nearby = try context.fetch(descriptor).filter { visit in
            let site = CLLocation(latitude: visit.latitude, longitude: visit.longitude)
            return site.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
                <= max(60, accuracy + visit.horizontalAccuracy)
        }
        let existing = nearby.first {
            (start != nil && $0.arrivalDate == start) || (end != nil && $0.departureDate == end)
        }
        let visit: RecordedVisit
        if let existing {
            visit = existing
            if existing.arrivalDate == nil { existing.arrivalDate = start }
            if let end { existing.departureDate = end }
            existing.receivedAt = max(existing.receivedAt, receivedAt)
            if accuracy < existing.horizontalAccuracy {
                existing.latitude = coordinate.latitude
                existing.longitude = coordinate.longitude
                existing.horizontalAccuracy = accuracy
            }
        } else {
            visit = RecordedVisit(arrival: start, departure: end, coordinate: coordinate,
                                  accuracy: accuracy, receivedAt: receivedAt, sessionStart: sessionStart)
            context.insert(visit)
        }
        do { try context.save() }
        catch { context.rollback(); throw error }
        return visit
    }
}
