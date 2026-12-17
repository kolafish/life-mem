import CryptoKit
import CoreLocation
import Foundation
import SwiftData

@Model
final class RecordedRoute {
    var id: UUID
    var startedAt: Date
    var isAutomatic: Bool?
    var automaticPauseAt: Date?
    var pendingDepartureSince: Date?
    var departureRestFixAt: Date?
    var departureProbeAt: Date?
    var automaticSessionStart: Date?
    // Only continuation chunks store the original route ID. Existing routes remain independent.
    var continuationOf: UUID?
    var recordingID: UUID { continuationOf ?? id }

    static func chunks(of recordingID: UUID, in context: ModelContext) throws -> [RecordedRoute] {
        try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate {
            $0.id == recordingID || $0.continuationOf == recordingID
        }, sortBy: [SortDescriptor(\.startedAt)]))
    }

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

    func pointsForRecovery(in context: ModelContext) throws -> [LocationPoint<PersistentIdentifier>] {
        let members = try continuationOf.map { try Self.chunks(of: $0, in: context) } ?? [self]
        return members.flatMap { $0.points.map(\.locationPoint) }
    }

    func belongsToAutomaticSession(_ session: Date) -> Bool {
        isAutomatic == true && (automaticSessionStart == session || (automaticSessionStart == nil && startedAt >= session))
    }

    // A relationship already faulted in the recorder may omit notes saved by a different context on iOS 17.
    @MainActor static func deleteWithMemories(id routeID: UUID, in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let routes = FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == routeID })
        guard let route = try context.fetch(routes).first else { throw VisitCorrection.Failure.sourceUnavailable }
        let members = try chunks(of: route.recordingID, in: context)
        var memories = Set<RouteMemory>()
        for member in members {
            let id = member.id
            let descriptor = FetchDescriptor<RouteMemory>(predicate: #Predicate {
                $0.owner?.id == id || $0.previous?.id == id
            })
            memories.formUnion(try context.fetch(descriptor))
        }
        let keys = memories.map(\.key)
        for memory in memories {
            let key = memory.key
            let photos = FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.memory?.key == key })
            for photo in try context.fetch(photos) { context.delete(photo) }
            context.delete(memory)
        }
        for member in members {
            let id = member.id
            let points = FetchDescriptor<RoutePoint>(predicate: #Predicate { $0.route?.id == id })
            for point in try context.fetch(points) { context.delete(point) }
            context.delete(member)
        }
        try RouteMemoryChange.save(context, including: keys)
    }

    struct StayDecision {
        var confirmsVisit: Bool { value == "confirmed" || value == "confirmedTime" }
        let anchor: MemoryAnchor
        let value: String
        let name: String?
        let previous: UUID?
    }

    func annotations() -> (keys: Set<String>, gaps: [TimelineGap], anchored: [RouteMemoryKey], decisions: [StayDecision]) {
        guard let container = modelContext?.container else { return ([], [], [], []) }
        let reader = ModelContext(container)
        let routeID = id
        let descriptor = FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.owner?.id == routeID })
        let records = (try? reader.fetch(descriptor)) ?? memories ?? []
        let gaps = records.compactMap { memory -> TimelineGap? in
            guard let start = memory.gapStart, let end = memory.gapEnd, start < end else { return nil }
            let key = RouteMemoryKey(gapFrom: memory.previous?.id ?? routeID, to: routeID, resumingAt: end)
            guard key.value == memory.key else { return nil }
            return TimelineGap(key: key, interval: DateInterval(start: start, end: end), endpointDistance: memory.gapDistance, isSaved: true)
        }
        let confirmedPauses = Set(points.filter { $0.pauseVisitDecision == "confirmed" }.map(\.timestamp))
        let decisions = records.compactMap { record -> StayDecision? in
            guard let anchor = record.anchor, let value = record.stayDecision else { return nil }
            let confirmedArrival = arrivalDecision == "confirmed" && record.previous != nil &&
                record.previous?.id == previousAutomaticRouteID
            let confirmedTime = value == "confirmed" && (confirmedArrival || confirmedPauses.contains(anchor.start))
            return StayDecision(anchor: anchor, value: confirmedTime ? "confirmedTime" : value,
                                name: record.customName, previous: record.previous?.id)
        }
        let annotations = records.filter { $0.stayDecision == nil && $0.anchorKind != "gap" && (!$0.isQuickNote || $0.isAnnotated) }
        return (Set(records.filter { !$0.isQuickNote && $0.isAnnotated }.map(\.key)), gaps, annotations.compactMap(\.anchoredKey), decisions)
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
    var excludesPreviousDistance: Bool?
    var route: RecordedRoute?

    init(location: CLLocation, mode: TravelMode, startsNewSegment: Bool, startsRecordingRun: Bool? = nil, route: RecordedRoute? = nil) {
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
            startsRecordingRun: startsRecordingRun, resumedAfterStationaryPause: resumedAfterStationaryPause,
            excludesPreviousDistance: excludesPreviousDistance == true
        )
    }
}

@MainActor
enum VisitCorrection {
    enum Failure: Error { case sourceUnavailable, hasAttachedMedia }

    static func save(_ stay: StayEvent, name: String?, ignore: Bool = false, removeMedia: Bool = false,
                     in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try apply(stay, name: name, ignore: ignore, removeMedia: removeMedia, in: context)
    }

    static func apply(_ stay: StayEvent, name: String?, ignore: Bool = false, removeMedia: Bool = false,
                      in context: ModelContext) throws {
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedName = label?.isEmpty == false ? label : nil
        var affectedKeys = stay.attachedMemoryValues ?? []
        if let id = stay.semanticOwner, let anchor = stay.fullAnchor {
            let route = try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })).first
            let systemVisit = route == nil ? try context.fetch(FetchDescriptor<RecordedVisit>(predicate: #Predicate { $0.id == id })).first : nil
            guard route != nil || systemVisit != nil else { throw Failure.sourceUnavailable }
            if ignore {
                affectedKeys = try releaseMedia(for: RouteMemoryKey(owner: id, start: anchor.start), linked: stay.attachedMemoryValues,
                                                remove: removeMedia, in: context)
            }
            try saveDecision(for: stay, owner: route, systemVisit: systemVisit, previous: nil, name: savedName,
                             decision: ignore ? "ignored" : "confirmed", in: context)
            route?.visitRevision = UUID()
            systemVisit?.editRevision = UUID()
            try RouteMemoryChange.save(context, including: affectedKeys)
            return
        }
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
                affectedKeys = try releaseMedia(for: RouteMemoryKey(arrival: previous, departure: owner.id),
                                                linked: stay.attachedMemoryValues, remove: removeMedia, in: context)
            }
            owner.arrivalDecision = ignore ? "ignored" : "confirmed"
            owner.arrivalName = ignore ? nil : savedName
            route = owner
        } else {
            let id = stay.originalVisitID ?? stay.visitID
            guard let point = try context.fetch(FetchDescriptor<RoutePoint>(
                predicate: #Predicate { $0.persistentModelID == id })).first, let owner = point.route
            else { throw Failure.sourceUnavailable }
            if stay.isInferred == true {
                if ignore {
                    let intermediate = stay.isIntermediatePause ?? (point.choseIntermediatePause == true)
                    affectedKeys = try releaseMedia(for: RouteMemoryKey(owner: owner.id, pauseAt: point.timestamp, intermediate: intermediate),
                                                    linked: stay.attachedMemoryValues, remove: removeMedia, in: context)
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
        try saveDecision(for: stay, owner: route, previous: stay.sourceArrivalID, name: savedName,
                         decision: ignore ? "ignored" : "confirmed", in: context)
        route.visitRevision = UUID()
        try RouteMemoryChange.save(context, including: affectedKeys)
    }

    static func saveDecision(for stay: StayEvent, owner: RecordedRoute?, systemVisit: RecordedVisit? = nil, previous: UUID?, name: String?,
                             decision: String, in context: ModelContext) throws {
        let anchor = stay.decisionAnchor ?? stay.fullAnchor ?? MemoryAnchor(start: stay.startedAt, end: stay.endedAt,
                                                     kind: .stay, coordinate: StoredCoordinate(stay.coordinate))
        guard let ownerID = owner?.id ?? systemVisit?.id else { throw Failure.sourceUnavailable }
        let query = FetchDescriptor<RouteMemory>(predicate: #Predicate {
            ($0.owner?.id == ownerID || $0.systemVisit?.id == ownerID) && $0.stayDecision != nil
        })
        let existing = try context.fetch(query).compactMap { record -> (RouteMemory, Double)? in
            guard let score = record.anchor?.overlap(with: anchor) else { return nil }
            return (record, score)
        }.max { $0.1 < $1.1 }?.0
        let record: RouteMemory
        if let existing { record = existing }
        else {
            let other = try previous.flatMap { id in
                try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })).first
            }
            record = RouteMemory(key: "decision/" + UUID().uuidString, owner: owner, previous: other)
            record.systemVisit = systemVisit
            context.insert(record)
        }
        record.anchor = anchor
        let confirmsTime = stay.isCandidate == true || existing?.stayDecision == "confirmedTime"
        record.stayDecision = decision == "confirmed" && confirmsTime ? "confirmedTime" : decision
        record.customName = name
    }

    private static func releaseMedia(for key: RouteMemoryKey, linked: [String]?, remove: Bool, in context: ModelContext) throws -> [String] {
        // A fallback key can be rebound to another visit when the timeline is refined.
        let values = linked ?? [key.value]
        let photos = try context.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate {
            !$0.hidden && ($0.memory.flatMap { values.contains($0.key) } ?? false)
        }))
        let recordings = try context.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate {
            values.contains($0.key) && $0.voiceDuration != nil
        }))
        guard remove || (photos.isEmpty && recordings.isEmpty) else { throw Failure.hasAttachedMedia }
        for photo in photos { context.delete(photo) }
        for recording in recordings { recording.setVoice(audio: nil, duration: nil, transcript: nil) }
        return values
    }
}

extension Notification.Name {
    static let routeMemoriesChanged = Self("LifeMem.routeMemoriesChanged")
}

struct RouteMemoryChange: Sendable {
    let keys: Set<String>
    let assets: Set<String>

    @MainActor static func save(_ context: ModelContext, including keys: [String]) throws {
        let changed = context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray
        let photos = changed.compactMap { $0 as? MemoryPhoto }
        let memoryKeys = changed.compactMap { ($0 as? RouteMemory)?.key }
        let scope = Self(keys: Set(keys + memoryKeys + photos.compactMap { $0.memory?.key }),
                         assets: Set(photos.compactMap(\.assetID)))
        try context.save()
        NotificationCenter.default.post(name: .routeMemoriesChanged, object: context.container, userInfo: ["scope": scope])
    }

    static func scope(of notification: Notification) -> Self? {
        notification.userInfo?["scope"] as? Self
    }
}

/// Stable key namespaces keep the existing Siri records intact without a schema migration.
enum QuickNoteSource: String, CaseIterable, Sendable {
    case siri = "siri/"
    case dictation = "dictation/"
    case keyboard = "keyboard/"

    init?(key: String) {
        guard let source = Self.allCases.first(where: { key.hasPrefix($0.rawValue) }) else { return nil }
        self = source
    }

    var title: String {
        switch self {
        case .siri: "Siri 留言"
        case .dictation: "口述随记"
        case .keyboard: "文字随记"
        }
    }
}

/// Identifies the original observation, even when midnight splits its presentation.
struct RouteMemoryKey: Hashable, Sendable {
    let owner: UUID
    let value: String
    var previous: UUID?
    var anchor: MemoryAnchor?

    var isSiri: Bool { QuickNoteSource(key: value) == .siri }
    var isQuickNote: Bool { QuickNoteSource(key: value) != nil }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value }
    func hash(into hasher: inout Hasher) { hasher.combine(value) }

    init(owner: UUID, value: String, previous: UUID?, anchor: MemoryAnchor) {
        self.owner = owner
        self.value = value
        self.previous = previous
        self.anchor = anchor
    }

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

    @MainActor func update(in container: ModelContainer, alsoAffecting: RouteMemoryKey? = nil, _ edit: (RouteMemory, ModelContext) throws -> Void) throws {
        // An unsuccessful insert must never roll back the recorder's context.
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let memory = try memory(in: writer)
        let wasAnnotated = memory.isAnnotated
        try edit(memory, writer)
        if wasAnnotated != memory.isAnnotated {
            memory.owner?.visitRevision = UUID()
            memory.systemVisit?.editRevision = UUID()
        }
        try RouteMemoryChange.save(writer, including: [value, alsoAffecting?.value].compactMap { $0 })
    }

    @MainActor func existingMemory(in context: ModelContext) throws -> RouteMemory? {
        let value = value
        return try context.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == value })).first
    }

    @MainActor func memory(in context: ModelContext) throws -> RouteMemory {
        if let existing = try existingMemory(in: context) {
            if existing.anchor == nil { existing.anchor = anchor }
            return existing
        }
        func route(_ id: UUID) throws -> RecordedRoute {
            guard let result = try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == id })).first
            else { throw VisitCorrection.Failure.sourceUnavailable }
            return result
        }
        let ownerID = self.owner
        let owner = try context.fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == ownerID })).first
        let visit = owner == nil ? try context.fetch(FetchDescriptor<RecordedVisit>(predicate: #Predicate { $0.id == ownerID })).first : nil
        guard owner != nil || visit != nil else { throw VisitCorrection.Failure.sourceUnavailable }
        let previous = try previous.map(route)
        let memory = RouteMemory(key: value, owner: owner, previous: previous)
        memory.systemVisit = visit
        memory.anchor = anchor
        context.insert(memory)
        return memory
    }
}

@Model
final class RouteMemory {
    static let siriPrefix = QuickNoteSource.siri.rawValue
    @Attribute(.unique) var key: String
    var text: String
    var draft: String?
    var siriHiddenAt: Date?
    @Attribute(.externalStorage) var voiceAudio: Data?
    var voiceDuration: Double?
    var voiceTranscript: String?
    var gapPlaceName: String?
    var gapStart: Date?
    var gapEnd: Date?
    var gapDistance: Double?
    var anchorStart: Date?
    var anchorEnd: Date?
    var anchorKind: String?
    var anchorLatitude: Double?
    var anchorLongitude: Double?
    var systemVisit: RecordedVisit?
    var stayDecision: String?
    var customName: String?
    var calendarDigest: String?
    var privateActivity: String?

    var anchor: MemoryAnchor? {
        get {
            guard let anchorStart, let anchorEnd, anchorEnd >= anchorStart,
                  let anchorKind, let kind = MemoryAnchor.Kind(rawValue: anchorKind) else { return nil }
            let coordinate = anchorLatitude.flatMap { lat in anchorLongitude.map { CLLocationCoordinate2D(latitude: lat, longitude: $0) } }
            return .init(start: anchorStart, end: anchorEnd, kind: kind, coordinate: coordinate.map(StoredCoordinate.init))
        }
        set {
            anchorStart = newValue?.start
            anchorEnd = newValue?.end
            anchorKind = newValue?.kind.rawValue
            anchorLatitude = newValue?.coordinate?.latitude
            anchorLongitude = newValue?.coordinate?.longitude
        }
    }

    var anchoredKey: RouteMemoryKey? {
        guard let id = owner?.id ?? systemVisit?.id, let anchor else { return nil }
        return RouteMemoryKey(owner: id, value: key, previous: previous?.id, anchor: anchor)
    }
    @Relationship(deleteRule: .cascade, inverse: \MemoryPhoto.memory)
    var photos: [MemoryPhoto]?
    var owner: RecordedRoute?
    var previous: RecordedRoute?

    var isQuickNote: Bool { QuickNoteSource(key: key) != nil }

    var isAnnotated: Bool {
        !text.isEmpty || gapPlaceName != nil || draft != nil || voiceDuration != nil || photos?.contains { !$0.hidden && $0.memory?.key == key } == true
    }

    func setVoice(audio: Data?, duration: Double?, transcript: String?) {
        voiceAudio = audio
        voiceDuration = duration
        voiceTranscript = transcript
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

    init(key: String, owner: RecordedRoute?, previous: RecordedRoute?) {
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
        if !origin.isAnnotated {
            origin.owner?.visitRevision = UUID()
            origin.systemVisit?.editRevision = UUID()
        }
    }

    func retainLocation(_ coordinate: CLLocationCoordinate2D?) {
        guard self.coordinate == nil, let coordinate, CLLocationCoordinate2DIsValid(coordinate) else { return }
        latitude = coordinate.latitude
        longitude = coordinate.longitude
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
            memory.anchor = isEmpty ? nil : MemoryAnchor(start: gap.interval.start, end: gap.interval.end, kind: .gap)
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
    private(set) var requiresCurrentArrival = false

    func markDamagedReceipts(in preferences: UserDefaults) {
        if let since { preferences.set(since, forKey: "damagedVisitReceiptPeriod") }
    }

    func markReadableReceipts(in preferences: UserDefaults) {
        if let since, preferences.object(forKey: "damagedVisitReceiptPeriod") as? Date == since {
            preferences.removeObject(forKey: "damagedVisitReceiptPeriod")
        }
    }

    mutating func synchronize(enabled: Bool, preferences: UserDefaults, now: Date,
                              start: () -> Void, stop: () -> Void) {
        guard enabled != lastEnabled else { return }
        lastEnabled = enabled
        since = Self.update(enabled: enabled, preferences: preferences, now: now)
        requiresCurrentArrival = since != nil && preferences.object(forKey: "visitRecoveryPeriod") as? Date == since
        if enabled { start() } else { stop() }
    }

    static func update(enabled: Bool, preferences: UserDefaults, now: Date) -> Date? {
        let key = "visitMonitoringSince"
        guard enabled else {
            preferences.removeObject(forKey: key)
            return nil
        }
        if let existing = preferences.object(forKey: key) as? Date { return existing }
        if preferences.object(forKey: "damagedVisitReceiptPeriod") != nil {
            preferences.set(now, forKey: "visitRecoveryPeriod")
            preferences.removeObject(forKey: "damagedVisitReceiptPeriod")
        } else {
            preferences.removeObject(forKey: "visitRecoveryPeriod")
        }
        preferences.set(now, forKey: key)
        return now
    }
}

// Keep redelivery evidence only for the current monitoring period.
@Model
final class RemovedVisitReceipt {
    var sessionStart: Date
    private var sealed: Data

    private struct Evidence: Codable {
        var arrival: Date?
        var departure: Date?
        var fixes: [Fix]
    }

    private struct Fix: Codable {
        let latitude: Double
        let longitude: Double
        let accuracy: Double

        func matches(_ location: CLLocation, accuracy incoming: Double) -> Bool {
            location.distance(from: CLLocation(latitude: latitude, longitude: longitude)) <= max(60, accuracy + incoming)
        }
    }

    @MainActor private static let memoryKey = SymmetricKey(size: .bits256)

    enum ReadFailure: Error {
        case unavailable, damaged

        var recoveryMessage: String {
            switch self {
            case .unavailable: "暂时无法读取系统停留的删除标记，请解锁 iPhone 后重试。"
            case .damaged: "系统停留的删除标记无法读取。关闭再开启自动记录，可从新的到达记录恢复。"
            }
        }
    }

    private static func keyURL(_ container: ModelContainer) -> URL? {
        guard let config = container.configurations.first, !config.isStoredInMemoryOnly else { return nil }
        return config.url.appendingPathExtension("visit-period-key")
    }

    @MainActor private static func key(_ container: ModelContainer, create: Bool) throws -> SymmetricKey {
        guard let url = keyURL(container) else { return memoryKey }
        let bytes: Data
        do {
            bytes = try Data(contentsOf: url)
        } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
            guard create else { throw ReadFailure.damaged }
            return try newKey(at: url)
        } catch { throw ReadFailure.unavailable }
        guard bytes.count == 32 else { throw ReadFailure.damaged }
        return SymmetricKey(data: bytes)
    }

    private static func newKey(at url: URL) throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        try key.withUnsafeBytes { try Data($0).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        return key
    }

    private static func seal(_ evidence: Evidence, key: SymmetricKey) throws -> Data {
        try AES.GCM.seal(JSONEncoder().encode(evidence), using: key).combined!
    }

    private func evidence(using key: SymmetricKey) throws -> Evidence {
        do {
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
            return try JSONDecoder().decode(Evidence.self, from: data)
        } catch { throw ReadFailure.damaged }
    }

    @MainActor init(_ visit: RecordedVisit, container: ModelContainer) throws {
        let period = visit.sessionStart
        sessionStart = period
        let query = FetchDescriptor<RemovedVisitReceipt>(predicate: #Predicate { $0.sessionStart == period })
        let existing = try ModelContext(container).fetch(query)
        let key = try Self.key(container, create: existing.isEmpty)
        for receipt in existing { _ = try receipt.evidence(using: key) }
        sealed = try Self.seal(Evidence(arrival: visit.arrivalDate, departure: visit.departureDate,
                                       fixes: [Fix(latitude: visit.latitude, longitude: visit.longitude, accuracy: visit.horizontalAccuracy)]),
                               key: key)
    }

    @MainActor static func expire(except period: Date?, in container: ModelContainer) throws {
        let writer = ModelContext(container)
        let receipts = try writer.fetch(FetchDescriptor<RemovedVisitReceipt>())
        let expired = receipts.filter { $0.sessionStart != period }
        for receipt in expired { writer.delete(receipt) }
        if !expired.isEmpty { try writer.save() }
        if receipts.count == expired.count, let url = keyURL(container), FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    @MainActor static func suppresses(start: Date?, end: Date?, coordinate: CLLocationCoordinate2D, accuracy: Double,
                                      sessionStart: Date, in context: ModelContext) throws -> Bool {
        let rows = try context.fetch(FetchDescriptor<RemovedVisitReceipt>(predicate: #Predicate { $0.sessionStart == sessionStart }))
        guard !rows.isEmpty else { return false }
        let key = try key(context.container, create: false)
        var matches: [(RemovedVisitReceipt, Evidence)] = []
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        for row in rows {
            let evidence = try row.evidence(using: key)
            guard evidence.fixes.contains(where: { $0.matches(location, accuracy: accuracy) }) else { continue }
            let a = start.flatMap { incoming in evidence.arrival.map { abs($0.timeIntervalSince(incoming)) <= 5 } }
            let d = end.flatMap { incoming in evidence.departure.map { $0 == incoming } }
            if a != false && d != false && (a == true || d == true) { matches.append((row, evidence)) }
        }
        if matches.count == 1, let (row, old) = matches.first {
            let improved = old.fixes.allSatisfy { accuracy < $0.accuracy }
            guard improved || old.arrival == nil && start != nil || old.departure == nil && end != nil else { return true }
            var updated = old
            if improved { updated.fixes.append(Fix(latitude: coordinate.latitude, longitude: coordinate.longitude, accuracy: accuracy)) }
            updated.arrival = old.arrival ?? start
            updated.departure = old.departure ?? end
            row.sealed = try seal(updated, key: key)
            do { try context.save() } catch { context.rollback(); throw error }
        }
        return !matches.isEmpty
    }
}

@Model
final class RecordedVisit {
    var editRevision: UUID?
    @Relationship(deleteRule: .cascade, inverse: \RouteMemory.systemVisit)
    var memories: [RouteMemory]?
    var id: UUID
    var arrivalDate: Date?
    var departureDate: Date?
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var receivedAt: Date
    var sessionStart: Date
    var recordingSessionStart: Date?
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

    @MainActor @discardableResult
    static func remove(id: UUID, monitoringSince: Date?, from container: ModelContainer) throws -> Bool {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        guard let visit = try writer.fetch(FetchDescriptor<RecordedVisit>(predicate: #Predicate { $0.id == id })).first else { return false }
        let savedReceipt = monitoringSince == visit.sessionStart
        if savedReceipt { writer.insert(try RemovedVisitReceipt(visit, container: container)) }
        let memories = try writer.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.systemVisit?.id == id }))
        let keys = memories.map(\.key)
        if !keys.isEmpty {
            let photos = try writer.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate {
                $0.memory.flatMap { keys.contains($0.key) } ?? false
            }))
            for photo in photos { writer.delete(photo) }
            for memory in memories { writer.delete(memory) }
        }
        writer.delete(visit)
        try RouteMemoryChange.save(writer, including: keys)
        return savedReceipt
    }

    // CLVisit uses distantPast / distantFuture for boundaries the system hasn't observed.
    @MainActor @discardableResult
    static func receive(arrival: Date, departure: Date, coordinate: CLLocationCoordinate2D,
                        accuracy: Double, receivedAt: Date, sessionStart: Date, recordingSessionStart: Date? = nil,
                        requiresCurrentArrival: Bool = false, didReadReceipts: () -> Void = {},
                        in context: ModelContext) throws -> RecordedVisit? {
        guard CLLocationCoordinate2DIsValid(coordinate), (0...200).contains(accuracy) else { return nil }
        let start = arrival == .distantPast || arrival < sessionStart ? nil : arrival
        let end = departure == .distantFuture ? nil : departure
        guard let latest = end ?? start, latest >= sessionStart, latest <= receivedAt.addingTimeInterval(5),
              arrival <= departure else { return nil }

        let lower = start?.addingTimeInterval(-5) ?? .distantFuture
        let upper = start?.addingTimeInterval(5) ?? .distantFuture
        let descriptor = FetchDescriptor<RecordedVisit>(predicate: #Predicate { row in
            row.sessionStart == sessionStart &&
                ((row.arrivalDate.flatMap { lower <= $0 && $0 <= upper } ?? false) || (end != nil && row.departureDate == end))
        })
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let nearby = try context.fetch(descriptor).filter {
            location.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) <= max(60, accuracy + $0.horizontalAccuracy)
        }
        func compatibleArrival(_ row: RecordedVisit) -> Bool {
            guard let start, let original = row.arrivalDate else { return true }
            return abs(original.timeIntervalSince(start)) <= 5
        }
        let exact = nearby.filter { row in
            if let end, row.departureDate == end { return compatibleArrival(row) }
            return start != nil && row.arrivalDate == start && (end == nil || row.departureDate == nil)
        }
        let approximate = nearby.filter { row in
            guard let start, row.arrivalDate != nil, compatibleArrival(row) else { return false }
            if end != nil { return row.departureDate == nil }
            return row.departureDate.map { start < $0 } ?? false
        }
        let complete = exact.filter { start != nil && end != nil && $0.arrivalDate == start && $0.departureDate == end }
        if complete.count > 1 || (complete.isEmpty && exact.count > 1) { return nil }
        let existing = complete.first ?? exact.first
        if requiresCurrentArrival, start == nil, existing == nil { return nil }
        if existing == nil {
            let suppressed = try RemovedVisitReceipt.suppresses(start: start, end: end, coordinate: coordinate,
                                                                accuracy: accuracy, sessionStart: sessionStart, in: context)
            didReadReceipts()
            if suppressed { return nil }
        }
        let match = existing ?? (approximate.count == 1 ? approximate.first : nil)
        let visit: RecordedVisit
        if let existing = match {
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
        if let recordingSessionStart { visit.recordingSessionStart = recordingSessionStart }
        do { try context.save() }
        catch { context.rollback(); throw error }
        return visit
    }
}
