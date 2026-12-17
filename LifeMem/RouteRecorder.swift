import CoreLocation
import CoreMotion
import Foundation
import Observation
import os
import SwiftData
import UIKit

@MainActor
@Observable
final class RouteRecorder: NSObject, @preconcurrency CLLocationManagerDelegate {
    enum State {
        case idle, requestingPermission, recording, paused
    }

    private(set) var state: State = .idle
    private(set) var mode: TravelMode = .unknown
    private(set) var activeRoute: RecordedRoute?
    private(set) var recoveredUnfinishedRoute = false
    private(set) var isDeletingRoute = false
    private(set) var hasLocationAccess = false
    private(set) var locationAccessDenied = false
    private(set) var needsPreciseLocation = false
    private(set) var locationUnavailable = false
    var notice: String?

    let automaticTrips: AutomaticTrips
    private let preferences: UserDefaults
    private(set) var automaticEnabled: Bool
    private(set) var automaticNeedsPermission = false
    private(set) var automaticNeedsSettings = false
    var automaticNeedsAuthorization: Bool { automaticNeedsPermission || automaticNeedsSettings }
    private(set) var canUpgradeVisitPermission = false
    private(set) var requestedVisitPermission: Bool
    private var visits = VisitMonitoringPeriod()
    private var automaticStreamID = UUID()
    private var liveStreamID = UUID()
    private var lastReceiptFailure: RemovedVisitReceipt.ReadFailure?
    private var automaticFilter: OSAllocatedUnfairLock<AutomaticUpdateFilter>?
    private var departureManager: CLLocationManager?
    private var latestDeparture: Date?
    private var departureUpdatesSince: Date?
    private let isBackground: @MainActor () -> Bool
    private let makeDepartureManager: @MainActor () -> CLLocationManager
    private var automaticTask: Task<Void, Never>?
    private var backgroundSession: CLBackgroundActivitySession?

    private let context: ModelContext
    private let summaryIndex: RouteSummaryIndex
    typealias LiveLocations = @MainActor (@MainActor (CLLocation?, Bool) throws -> Void) async throws -> Void
    private let locationManager: CLLocationManager
    private let motionManager: CMMotionActivityManager
    private let liveLocations: LiveLocations?
    private var recordingStartedAt: Date?
    private var manualClock = ManualRecordingClock()
    private var lastPoint: (location: CLLocation, mode: TravelMode)?
    private var relocation = RelocationCheck()
    private var lastTrustedFix: CLLocation?
    private var sensorMode: TravelMode = .unknown
    private var speedEstimate = SpeedModeEstimate()
    private var recordingID = UUID()

    init(context: ModelContext, summaryIndex: RouteSummaryIndex, preferences: UserDefaults,
         locationManager: CLLocationManager = CLLocationManager(),
         motionManager: CMMotionActivityManager = CMMotionActivityManager(),
         isBackground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .background },
         makeDepartureManager: @escaping @MainActor () -> CLLocationManager = { CLLocationManager() },
         liveLocations: LiveLocations? = nil) {
        self.isBackground = isBackground
        self.makeDepartureManager = makeDepartureManager
        self.locationManager = locationManager
        self.motionManager = motionManager
        self.liveLocations = liveLocations
        self.preferences = preferences
        requestedVisitPermission = preferences.bool(forKey: "requestedVisitPermission")
        automaticEnabled = preferences.object(forKey: "automaticRecordingEnabled") as? Bool ?? true
        automaticTrips = AutomaticTrips(context: context)
        self.context = context
        self.summaryIndex = summaryIndex
        super.init()
        let status = locationManager.authorizationStatus
        hasLocationAccess = status == .authorizedWhenInUse || status == .authorizedAlways
        locationAccessDenied = status == .denied || status == .restricted
        locationManager.delegate = self
        locationManager.showsBackgroundLocationIndicator = true
        locationManager.pausesLocationUpdatesAutomatically = false
        recoverUnfinishedRoute()
        if automaticEnabled && state == .idle {
            updateAutomaticAuthorization()
        } else { setVisitMonitoring(false) }
    }

    func saveSiriMemory(_ words: String) throws {
        try saveQuickNote(words, origin: .siri)
    }

    func saveQuickNote(_ words: String, origin: QuickNoteSource) throws {
        var source = SiriMemory.Source()
        let access = locationManager.authorizationStatus
        if !isDeletingRoute, access == .authorizedAlways || access == .authorizedWhenInUse {
            if state == .recording {
                source = .init(routeID: activeRoute?.id, fix: lastPoint?.location, stationary: lastPoint?.mode == .stationary)
            } else if state == .idle, automaticEnabled, !automaticNeedsAuthorization, automaticFilter != nil {
                source = .init(routeID: automaticTrips.route?.id, fix: automaticTrips.memoryLocation,
                               stationary: !automaticTrips.showsMovement, session: automaticTrips.sessionStart,
                               monitoring: access == .authorizedAlways ? visitMonitoringSince : nil)
            }
        }
        try SiriMemory.save(words, at: .now, source: source, origin: origin, in: context.container)
    }

    func setAutomatic(_ enabled: Bool) {
        guard enabled != automaticEnabled, !isDeletingRoute else { return }
        if enabled {
            guard state == .idle else { return }
            automaticEnabled = true
            preferences.set(Date.now, forKey: "automaticRecordingSince")
            preferences.set(true, forKey: "automaticRecordingEnabled")
            if locationManager.authorizationStatus == .notDetermined {
                locationManager.requestWhenInUseAuthorization()
            }
            updateAutomaticAuthorization()
        } else {
            stopAutomatic()
        }
    }

    func requestAutomaticAuthorization() {
        guard automaticEnabled, !isDeletingRoute, state == .idle,
              locationManager.authorizationStatus == .notDetermined else { return }
        locationManager.requestWhenInUseAuthorization()
    }

    func requestVisitPermission() {
        guard automaticEnabled, locationManager.authorizationStatus == .authorizedWhenInUse else { return }
        requestedVisitPermission = true
        preferences.set(true, forKey: "requestedVisitPermission")
        locationManager.requestAlwaysAuthorization()
    }

    private func setVisitMonitoring(_ enabled: Bool) {
        if !enabled { lastReceiptFailure = nil }
        visits.synchronize(enabled: enabled, preferences: preferences, now: .now,
                          start: locationManager.startMonitoringVisits, stop: locationManager.stopMonitoringVisits)
        do { try RemovedVisitReceipt.expire(except: visits.since, in: context.container) }
        catch { notice = "暂时无法清理系统停留的删除标记。请重新打开 App 重试。" }
    }

    var visitMonitoringSince: Date? { visits.since }

    func isCurrentVisit(_ visit: RecordedVisit) -> Bool { visit.sessionStart == visits.since }

    private func didReadVisitReceipts() {
        lastReceiptFailure = nil
        visits.markReadableReceipts(in: preferences)
    }

    func deleteVisit(id: UUID) throws {
        do {
            if try RecordedVisit.remove(id: id, monitoringSince: visits.since, from: context.container) {
                didReadVisitReceipts()
            }
        }
        catch RemovedVisitReceipt.ReadFailure.damaged {
            visits.markDamagedReceipts(in: preferences)
            throw RemovedVisitReceipt.ReadFailure.damaged
        }
    }

    private func updateAutomaticAuthorization() {
        let status = locationManager.authorizationStatus
        canUpgradeVisitPermission = status == .authorizedWhenInUse
        needsPreciseLocation = locationManager.accuracyAuthorization == .reducedAccuracy
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            if status != .authorizedAlways { stopDepartureUpdates() }
            startAutomaticStream()
            if automaticEnabled {
                setVisitMonitoring(RecordedVisit.shouldMonitor(automatic: automaticEnabled, authorization: status))
            }
        case .notDetermined:
            setVisitMonitoring(false)
            if automaticFilter != nil {
                stopAutomatic()
                notice = "自动记录已关闭。允许使用定位后，可以重新开启。"
            } else {
                automaticNeedsPermission = true
                automaticNeedsSettings = false
            }
        case .restricted, .denied:
            setVisitMonitoring(false)
            if automaticFilter != nil {
                stopAutomatic()
                notice = "自动记录已关闭。允许使用定位后，可以重新开启。"
            } else {
                automaticNeedsPermission = false
                automaticNeedsSettings = true
            }
        @unknown default:
            stopAutomatic()
            notice = "暂时无法读取定位权限。"
        }
    }

    private func startAutomaticStream() {
        guard state == .idle, automaticEnabled else { return }
        if automaticFilter != nil {
            startLiveUpdates()
            return
        }
        automaticNeedsPermission = false
        automaticNeedsSettings = false
        needsPreciseLocation = locationManager.accuracyAuthorization == .reducedAccuracy
        locationUnavailable = false
        let enabledAt: Date
        if let saved = preferences.object(forKey: "automaticRecordingSince") as? Date {
            enabledAt = saved
        } else {
            enabledAt = .now
            preferences.set(enabledAt, forKey: "automaticRecordingSince")
        }
        automaticTrips.sessionStart = enabledAt
        do { try automaticTrips.restore(now: .now) }
        catch {
            automaticFailure()
            return
        }
        let streamID = UUID()
        // Shared only by this session's motion, recording and location callbacks.
        let filter = OSAllocatedUnfairLock(initialState: AutomaticUpdateFilter())
        automaticFilter = filter
        automaticStreamID = streamID
        if CMMotionActivityManager.isActivityAvailable(), CMMotionActivityManager.authorizationStatus() == .authorized {
            motionManager.startActivityUpdates(to: .main) { [weak self] activity in
                guard let activity else { return }
                MainActor.assumeIsolated {
                    guard let self, self.automaticEnabled, self.automaticStreamID == streamID else { return }
                    let mode = activity.confidence == .low ? TravelMode.unknown : Self.detectedMode(for: activity)
                    self.receiveAutomaticMotion(mode, since: activity.startDate)
                }
            }
        }
        startLiveUpdates()
    }

    func receiveAutomaticMotion(_ mode: TravelMode, since time: Date) {
        let previous = automaticTrips.motionActivity?.mode
        automaticTrips.receiveMotion(mode, since: time)
        if automaticTrips.motionActivity?.mode != previous { resetAutomaticSampling() }
    }

    private func resetAutomaticSampling() {
        automaticFilter?.withLock { $0 = AutomaticUpdateFilter() }
        if let manager = departureManager, manager.distanceFilter != kCLDistanceFilterNone {
            manager.distanceFilter = kCLDistanceFilterNone
        }
    }

    private func updateFilter(_ filter: OSAllocatedUnfairLock<AutomaticUpdateFilter>) {
        let movement = automaticTrips.latestMovement
        let restingPoint = automaticTrips.restingPoint
        filter.withLock { $0.update(movement: movement, restingPoint: restingPoint) }
    }

    private func startLiveUpdates() {
        guard let filter = automaticFilter, automaticTask == nil, departureManager == nil else { return }
        let streamID = UUID()
        liveStreamID = streamID
        backgroundSession = CLBackgroundActivitySession()
        automaticTask = Task {
            do {
                let receive: @MainActor @Sendable (CLLocation?, Bool) throws -> Void = { [self] location, stationary in
                    guard !Task.isCancelled, liveStreamID == streamID, !isDeletingRoute else { return }
                    let now = Date.now
                    if let location, !LocationSampling.acceptsSource(location) { return }
                    guard automaticTrips.acceptsUpdate(at: location?.timestamp ?? now, receivedAt: now) else { return }
                    locationUnavailable = location == nil && !stationary
                    do { try automaticTrips.receive(location, stationary: stationary, receivedAt: now) }
                    catch {
                        automaticFailure()
                        throw error
                    }
                    updateFilter(filter)
                }
                if let liveLocations {
                    try await liveLocations(receive)
                } else {
                    try await Self.systemLocations(filter: filter, receive)
                }
                guard !Task.isCancelled, liveStreamID == streamID else { return }
                if waitForVisitInBackground() { return }
                stopAutomatic()
                notice = "自动定位已结束，请重新开启自动记录。"
            } catch {
                guard !Task.isCancelled, liveStreamID == streamID else { return }
                if !waitForVisitInBackground() { automaticFailure() }
            }
        }
    }

    // A standard CLLocationManager alone cannot relaunch a terminated recorder.
    // Filter before crossing to the main actor without giving up liveUpdates.
    @concurrent
    private static func systemLocations(filter: OSAllocatedUnfairLock<AutomaticUpdateFilter>,
                                        _ receive: @MainActor @Sendable (CLLocation?, Bool) throws -> Void) async throws {
        for try await update in CLLocationUpdate.liveUpdates() {
            try Task.checkCancellation()
            let location = update.location
            if let location, !LocationSampling.acceptsSource(location) { continue }
            let stationary = update.stationary
            guard filter.withLock({ !Task.isCancelled && $0.shouldForward(location, stationary: stationary, receivedAt: .now) }) else { continue }
            try await receive(location, stationary)
        }
    }

    private func stopLiveUpdates() {
        liveStreamID = UUID()
        automaticTask?.cancel()
        automaticTask = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
    }

    // A cold launch may not be able to establish a live activity. Keep the
    // authorized visit subscription so a departure can still resume recording.
    private func waitForVisitInBackground() -> Bool {
        guard isBackground(), visits.since != nil, locationManager.authorizationStatus == .authorizedAlways else { return false }
        stopLiveUpdates()
        locationUnavailable = true
        return true
    }

    private func startDepartureUpdates(at departure: Date) {
        guard isBackground(), automaticEnabled, state == .idle, automaticFilter != nil,
              locationManager.authorizationStatus == .authorizedAlways, visits.since != nil,
              departure > (latestDeparture ?? .distantPast) else { return }
        latestDeparture = departure
        if departureManager != nil {
            // Wake the current subscription without discarding fixes still queued
            // from before this visit or acting on a duplicate departure later.
            resetAutomaticSampling()
            return
        }
        stopLiveUpdates()
        resetAutomaticSampling()
        let manager = makeDepartureManager()
        departureManager = manager
        departureUpdatesSince = departure
        manager.delegate = self
        manager.desiredAccuracy = LocationSampling(mode: .unknown).desiredAccuracy
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = true
        manager.showsBackgroundLocationIndicator = true
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    private func stopDepartureUpdates() {
        guard let manager = departureManager else { return }
        departureManager = nil
        departureUpdatesSince = nil
        manager.delegate = nil
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        automaticFilter?.withLock { $0 = AutomaticUpdateFilter() }
    }

    func resumeForegroundUpdates() {
        guard automaticEnabled, state == .idle, automaticFilter != nil else { return }
        stopDepartureUpdates()
        updateAutomaticAuthorization()
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        guard manager === departureManager else { return }
        stopDepartureUpdates()
        guard !isDeletingRoute else { return }
        do { try automaticTrips.receive(nil, stationary: true, receivedAt: .now) }
        catch { automaticFailure() }
    }

    private func cancelAutomaticStream() {
        setVisitMonitoring(false)
        canUpgradeVisitPermission = false
        automaticStreamID = UUID()
        motionManager.stopActivityUpdates()
        stopLiveUpdates()
        stopDepartureUpdates()
        latestDeparture = nil
        automaticFilter = nil
        automaticEnabled = false
        automaticNeedsPermission = false
        automaticNeedsSettings = false
        preferences.set(false, forKey: "automaticRecordingEnabled")
    }

    private func automaticFailure() {
        cancelAutomaticStream()
        automaticTrips.forget()
        recoverUnfinishedRoute()
        notice = "自动记录已中断，之前保存的轨迹仍可回看。请检查定位权限和剩余空间后重试。"
    }

    private func stopAutomatic() {
        cancelAutomaticStream()
        do {
            try automaticTrips.end()
            recoverUnfinishedRoute()
        } catch { automaticFailure() }
    }

    private enum ClockStorageKey {
        static let routeID = "manualRecordingClockRouteID"
        static let accumulated = "manualRecordingClockAccumulated"
        static let runStart = "manualRecordingClockRunStart"
    }

    func elapsedRecordingDuration(at now: Date) -> TimeInterval {
        guard activeRoute != nil else { return 0 }
        return manualClock.elapsed(at: now)
    }

    private func persistManualClock() {
        guard let route = activeRoute else {
            clearManualClockStorage()
            return
        }
        preferences.set(route.id.uuidString, forKey: ClockStorageKey.routeID)
        preferences.set(manualClock.accumulated, forKey: ClockStorageKey.accumulated)
        if let start = manualClock.activeRunStart {
            preferences.set(start, forKey: ClockStorageKey.runStart)
        } else {
            preferences.removeObject(forKey: ClockStorageKey.runStart)
        }
    }

    private func clearManualClockStorage() {
        preferences.removeObject(forKey: ClockStorageKey.routeID)
        preferences.removeObject(forKey: ClockStorageKey.accumulated)
        preferences.removeObject(forKey: ClockStorageKey.runStart)
    }

    func start() {
        guard !automaticEnabled, !isDeletingRoute, state == .idle || state == .paused else { return }
        switch locationManager.authorizationStatus {
        case .notDetermined:
            state = .requestingPermission
            locationManager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            beginRecording()
        case .denied, .restricted:
            notice = "请在系统设置中允许 Life Mem 使用定位，然后重新开始记录。"
        @unknown default:
            notice = "暂时无法读取定位权限。"
        }
    }

    func pause() {
        guard state == .recording else { return }
        stopUpdates()
        state = .paused
    }

    func finish() {
        guard !isDeletingRoute, state == .paused, let route = activeRoute else { return }
        if route.pointCount == 0 {
            context.delete(route)
        } else {
            route.isFinished = true
        }
        do {
            try context.save()
            activeRoute = nil
            manualClock.reset()
            clearManualClockStorage()
            recoveredUnfinishedRoute = false
            state = .idle
        } catch {
            context.rollback()
            notice = "暂时无法结束这条路线。请检查设备的可用存储空间后重试。"
        }
    }

    func canDelete(_ route: RecordedRoute) -> Bool {
        guard !isDeletingRoute, route.modelContext === context, !route.isDeleted else { return false }
        if let current = automaticTrips.route, current.recordingID == route.recordingID && !current.isFinished { return false }
        return activeRoute?.recordingID != route.recordingID || state == .paused
    }

    func delete(_ route: RecordedRoute) async throws {
        guard canDelete(route) else { return }
        isDeletingRoute = true
        defer { isDeletingRoute = false }

        let id = route.id
        let recordingID = route.recordingID
        let wasActive = activeRoute?.recordingID == recordingID
        let ids = Set(try RecordedRoute.chunks(of: recordingID, in: context).map(\.id))
        try await summaryIndex.prepareToDelete(routeIDs: ids)
        let wasAutomatic = automaticTrips.ownsRecordingState(for: recordingID)
        do {
            try RecordedRoute.deleteWithMemories(id: id, in: context.container)
        } catch {
            await summaryIndex.cancelDeletion(routeIDs: ids)
            throw error
        }

        if wasAutomatic {
            // Start a fresh generation so queued fixes and an older paused route cannot
            // recreate the deleted trip, including after a process restart.
            let since = Date.now
            preferences.set(since, forKey: "automaticRecordingSince")
            automaticTrips.forget(deletedAt: since)
            resetAutomaticSampling()
        }
        if wasActive {
            activeRoute = nil
            manualClock.reset()
            clearManualClockStorage()
            recoveredUnfinishedRoute = false
            state = .idle
            recoverUnfinishedRoute()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === locationManager else { return }
        hasLocationAccess = manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways
        locationAccessDenied = manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted
        if automaticEnabled {
            updateAutomaticAuthorization()
            return
        }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            needsPreciseLocation = manager.accuracyAuthorization == .reducedAccuracy
            if state == .requestingPermission { beginRecording() }
        case .denied, .restricted:
            if state == .recording { pause() }
            if state == .requestingPermission { state = activeRoute == nil ? .idle : .paused }
            notice = "记录路线需要定位权限。可以在系统设置中选择「使用 App 期间」。"
        case .notDetermined:
            break
        @unknown default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard manager === locationManager, automaticEnabled, manager.authorizationStatus == .authorizedAlways, let since = visits.since else { return }
        guard !automaticTrips.contradictsVisit(arrival: visit.arrivalDate, departure: visit.departureDate,
                                              coordinate: visit.coordinate, accuracy: visit.horizontalAccuracy) else { return }
        do {
            let saved = try RecordedVisit.receive(arrival: visit.arrivalDate, departure: visit.departureDate,
                                                  coordinate: visit.coordinate, accuracy: visit.horizontalAccuracy,
                                                  receivedAt: .now, sessionStart: since,
                                                  recordingSessionStart: preferences.object(forKey: "automaticRecordingSince") as? Date,
                                                  requiresCurrentArrival: visits.requiresCurrentArrival, didReadReceipts: didReadVisitReceipts, in: context)
            if visit.departureDate != .distantFuture, let departure = saved?.departureDate,
               departure >= (automaticTrips.sessionStart ?? .distantFuture) {
                startDepartureUpdates(at: departure)
            }
        } catch let failure as RemovedVisitReceipt.ReadFailure {
            if failure == .damaged { visits.markDamagedReceipts(in: preferences) }
            guard lastReceiptFailure != failure else { return }
            lastReceiptFailure = failure
            notice = "路线仍在记录。" + failure.recoveryMessage
        } catch { automaticFailure() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if manager === departureManager {
            receiveDepartureUpdates(manager, locations: locations, receivedAt: .now)
            return
        }
        guard manager === locationManager, state == .recording, let route = activeRoute, let recordingStartedAt else { return }
        let latestAllowed = Date().addingTimeInterval(5)
        for location in locations where location.timestamp >= recordingStartedAt && location.timestamp <= latestAllowed {
            guard LocationSampling.acceptsSource(location), CLLocationCoordinate2DIsValid(location.coordinate),
                  (0...LocationSampling(mode: sensorMode == .unknown ? mode : sensorMode).maximumAccuracy).contains(location.horizontalAccuracy) else { continue }
            guard let relocated = relocation.resumes(at: location, after: lastTrustedFix) else { continue }
            if relocated {
                lastPoint = nil
                speedEstimate = SpeedModeEstimate()
                mode = sensorMode
            }
            updateMode(from: location)
            let sampling = LocationSampling(mode: mode)
            guard let step = sampling.assess(location, after: lastPoint?.location, mode: mode, previousMode: lastPoint?.mode) else { continue }
            let point = RoutePoint(
                location: location,
                mode: mode,
                startsNewSegment: step.startsNewSegment,
                startsRecordingRun: lastPoint == nil
            )
            if relocated { point.excludesPreviousDistance = true }
            context.insert(point)
            point.route = route
            route.pointCount += 1
            route.distanceMeters += step.distance
            do {
                try context.save()
                lastPoint = (location, mode)
                lastTrustedFix = location
                locationUnavailable = false
            } catch {
                context.rollback()
                pause()
                notice = "保存失败，已暂停记录。已保存的轨迹仍可回看。请检查存储空间后再继续。"
                return
            }
        }
    }

    func receiveDepartureUpdates(_ manager: CLLocationManager, locations: [CLLocation], receivedAt now: Date) {
        guard manager === departureManager, automaticEnabled, state == .idle, !isDeletingRoute,
              let departureUpdatesSince, locationManager.authorizationStatus == .authorizedAlways,
              let filter = automaticFilter else { return }
        do {
            for fix in locations where fix.timestamp >= departureUpdatesSince && LocationSampling.acceptsSource(fix) {
                guard automaticTrips.acceptsUpdate(at: fix.timestamp, receivedAt: now),
                      filter.withLock({ $0.shouldForward(fix, stationary: false, receivedAt: now) }) else { continue }
                try automaticTrips.receive(fix, stationary: false, receivedAt: now)
                locationUnavailable = false
                updateFilter(filter)
            }
            // Exit unrestricted delivery at a confirmed long rest. Keep the same
            // precise subscription so even a departure without a CLVisit can wake us.
            let distance = filter.withLock { $0.departureDistanceFilter }
            if manager.distanceFilter != distance { manager.distanceFilter = distance }
        } catch { automaticFailure() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if manager === departureManager {
            locationUnavailable = true
            resetAutomaticSampling()
            if (error as? CLError)?.code == .denied {
                stopDepartureUpdates()
                updateAutomaticAuthorization()
            }
            return
        }
        guard manager === locationManager, state == .recording else { return }
        if (error as? CLError)?.code == .denied {
            pause()
            notice = "定位权限已关闭。已保存的路线可以在「回顾」中查看。"
        } else {
            locationUnavailable = true
        }
    }

    private func recoverUnfinishedRoute() {
        var request = FetchDescriptor<RecordedRoute>(
            predicate: #Predicate { !$0.isFinished },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        request.fetchLimit = 1
        do {
            let saved = try context.fetch(request).first
            if automaticEnabled && saved?.isAutomatic == true { return }
            if saved != nil && automaticEnabled { cancelAutomaticStream() }
            if let saved {
                let points = try saved.pointsForRecovery(in: context)
                activeRoute = saved
                let storedID = preferences.string(forKey: ClockStorageKey.routeID).flatMap(UUID.init(uuidString:))
                let storedAccumulated = preferences.double(forKey: ClockStorageKey.accumulated)
                let storedRunStart = preferences.object(forKey: ClockStorageKey.runStart) as? Date
                manualClock = ManualRecordingClock.recover(
                    routeID: saved.id,
                    storedRouteID: storedID,
                    storedAccumulated: storedAccumulated,
                    storedRunStart: storedRunStart,
                    points: points
                )
                persistManualClock()
                state = .paused
                recoveredUnfinishedRoute = true
            } else {
                activeRoute = nil
                manualClock.reset()
                clearManualClockStorage()
            }
        } catch {
            notice = "暂时无法读取未完成的路线。"
        }
    }

    private func beginRecording() {
        if activeRoute == nil {
            let route = RecordedRoute(startedAt: .now)
            context.insert(route)
            do {
                try context.save()
                activeRoute = route
                manualClock.reset()
            } catch {
                context.rollback()
                state = .idle
                notice = "路线无法保存。请检查设备的可用存储空间后重试。"
                return
            }
        }
        // Manual controls can resume an interrupted automatic record. Keep a
        // continuation in its original projection so its earlier run stays intact.
        if let activeRoute, activeRoute.isAutomatic == true, activeRoute.continuationOf == nil {
            activeRoute.isAutomatic = nil
            activeRoute.automaticPauseAt = nil
            do { try context.save() }
            catch {
                context.rollback()
                notice = "暂时无法继续这条记录，请检查可用存储空间。"
                return
            }
        }
        let now = Date.now
        recoveredUnfinishedRoute = false
        state = .recording
        recordingStartedAt = now
        manualClock.begin(at: now)
        persistManualClock()
        recordingID = UUID()
        lastPoint = nil
        relocation = RelocationCheck()
        lastTrustedFix = activeRoute?.points.max { $0.timestamp < $1.timestamp }?.locationPoint.fix
        sensorMode = .unknown
        speedEstimate = SpeedModeEstimate()
        mode = .unknown
        needsPreciseLocation = locationManager.accuracyAuthorization == .reducedAccuracy
        locationUnavailable = false
        configureLocation(for: .unknown)
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.startUpdatingLocation()

        if CMMotionActivityManager.isActivityAvailable() {
            let currentRecordingID = recordingID
            motionManager.startActivityUpdates(to: .main) { [weak self] activity in
                guard let activity, activity.confidence != .low else { return }
                MainActor.assumeIsolated {
                    guard let self, self.state == .recording, self.recordingID == currentRecordingID else { return }
                    self.updateMotionActivity(activity)
                }
            }
        }
    }

    private func stopUpdates() {
        manualClock.pause(at: .now)
        persistManualClock()
        recordingStartedAt = nil
        recordingID = UUID()
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        motionManager.stopActivityUpdates()
    }

    private static func detectedMode(for activity: CMMotionActivity) -> TravelMode {
        // Core Motion can report both automotive and stationary at a traffic light.
        if activity.automotive { return .automotive }
        if activity.walking || activity.running { return .walking }
        if activity.cycling { return .cycling }
        return activity.stationary ? .stationary : .unknown
    }

    private func updateMotionActivity(_ activity: CMMotionActivity) {
        let detected = Self.detectedMode(for: activity)
        guard detected != sensorMode else { return }
        sensorMode = detected
        speedEstimate = SpeedModeEstimate()
        mode = detected
        configureLocation(for: detected)
    }

    private func updateMode(from location: CLLocation) {
        guard sensorMode == .unknown || sensorMode == .stationary,
              let newMode = speedEstimate.observe(location, currentMode: mode), newMode != mode else { return }
        mode = newMode
        configureLocation(for: newMode)
    }

    private func configureLocation(for mode: TravelMode) {
        let sampling = LocationSampling(mode: mode)
        locationManager.desiredAccuracy = sampling.desiredAccuracy
        // Speed-based classification needs samples while slowing down or stopped.
        locationManager.distanceFilter = sensorMode == .unknown || sensorMode == .stationary
            ? kCLDistanceFilterNone : sampling.distanceFilter
        switch mode {
        case .automotive: locationManager.activityType = .automotiveNavigation
        case .walking, .cycling: locationManager.activityType = .fitness
        case .stationary, .unknown: locationManager.activityType = .other
        }
    }
}
