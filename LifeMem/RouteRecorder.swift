import CoreLocation
import CoreMotion
import Foundation
import Observation
import SwiftData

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
    private var lastReceiptFailure: RemovedVisitReceipt.ReadFailure?
    private var automaticTask: Task<Void, Never>?
    @ObservationIgnored private var distanceManager: CLLocationManager?
    @ObservationIgnored private var distanceTimeout: Task<Void, Never>?
    @ObservationIgnored private var steadyTravel = SteadyTravel()
    @ObservationIgnored private var latestFixTime = Date.distantPast
    private let automaticNow: @MainActor () -> Date
    private let makeDistanceManager: @MainActor () -> CLLocationManager
    private var backgroundSession: CLBackgroundActivitySession?

    private let context: ModelContext
    private let summaryIndex: RouteSummaryIndex
    typealias LiveLocations = @MainActor (@MainActor (CLLocation?, Bool) throws -> Void) async throws -> Void
    private let locationManager: CLLocationManager
    private let motionManager: CMMotionActivityManager
    private let liveLocations: LiveLocations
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
         automaticNow: @escaping @MainActor () -> Date = { .now },
         makeDistanceManager: @escaping @MainActor () -> CLLocationManager = { CLLocationManager() },
         liveLocations: LiveLocations? = nil) {
        self.locationManager = locationManager
        self.motionManager = motionManager
        self.automaticNow = automaticNow
        self.makeDistanceManager = makeDistanceManager
        self.liveLocations = liveLocations ?? Self.systemLocations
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
            startAutomaticStream()
            if automaticEnabled {
                setVisitMonitoring(RecordedVisit.shouldMonitor(automatic: automaticEnabled, authorization: status))
            }
        case .notDetermined:
            setVisitMonitoring(false)
            if backgroundSession != nil {
                stopAutomatic()
                notice = "自动记录已关闭。允许使用定位后，可以重新开启。"
            } else {
                automaticNeedsPermission = true
                automaticNeedsSettings = false
            }
        case .restricted, .denied:
            setVisitMonitoring(false)
            if backgroundSession != nil {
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
        guard backgroundSession == nil, state == .idle, automaticEnabled else { return }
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
        automaticStreamID = streamID
        if CMMotionActivityManager.isActivityAvailable(), CMMotionActivityManager.authorizationStatus() == .authorized {
            motionManager.startActivityUpdates(to: .main) { [weak self] activity in
                guard let activity else { return }
                MainActor.assumeIsolated {
                    guard let self, self.automaticEnabled, self.automaticStreamID == streamID else { return }
                    let mode = activity.confidence == .low ? TravelMode.unknown : Self.detectedMode(for: activity)
                    self.automaticTrips.receiveMotion(mode, since: activity.startDate)
                    if self.distanceManager != nil, self.automaticTrips.motionActivity?.mode != self.steadyTravel.mode {
                        self.returnToLiveUpdates()
                    }
                }
            }
        }
        // On a background relaunch the first fix may predate this process.
        backgroundSession = CLBackgroundActivitySession()
        startLiveUpdates()
    }

    private func startLiveUpdates() {
        guard automaticTask == nil, backgroundSession != nil else { return }
        let streamID = automaticStreamID
        automaticTask = Task {
            do {
                try await liveLocations { location, stationary in
                    guard !Task.isCancelled, automaticStreamID == streamID, !isDeletingRoute else { return }
                    let now = automaticNow()
                    if let location, !LocationSampling.acceptsSource(location) { return }
                    guard automaticTrips.acceptsUpdate(at: location?.timestamp ?? now, receivedAt: now) else { return }
                    if let location, !stationary, location.timestamp <= latestFixTime { return }
                    let distance = try recordAutomatic(location, stationary: stationary, now: now)
                    if let distance, distanceManager == nil {
                        beginDistanceUpdates(distance)
                    } else if distance == nil, distanceManager != nil {
                        stopDistanceUpdates()
                    }
                }
                guard !Task.isCancelled, automaticStreamID == streamID else { return }
                stopAutomatic()
                notice = "自动定位已结束，请重新开启自动记录。"
            } catch {
                guard !Task.isCancelled, automaticStreamID == streamID else { return }
                automaticFailure()
            }
        }
    }

    private func recordAutomatic(_ location: CLLocation?, stationary: Bool, now: Date) throws -> CLLocationDistance? {
        locationUnavailable = location == nil && !stationary
        try automaticTrips.receive(location, stationary: stationary, receivedAt: now)
        if let location { latestFixTime = max(latestFixTime, location.timestamp) }
        guard let location, !stationary, !needsPreciseLocation else {
            steadyTravel = SteadyTravel()
            return nil
        }
        return steadyTravel.observe(location, mode: automaticTrips.movingMode(at: location.timestamp), receivedAt: now)
    }

    // Keep liveUpdates and its stationary signal until the new source actually delivers.
    // Each handoff gets a distinct delegate sender so late callbacks cannot cross sessions.
    private func beginDistanceUpdates(_ distance: CLLocationDistance) {
        let manager = makeDistanceManager()
        distanceManager = manager
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = distance
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        manager.allowsBackgroundLocationUpdates = true
        armDistanceTimeout(manager)
        manager.startUpdatingLocation()
    }

    private func receiveDistanceUpdates(_ locations: [CLLocation], from manager: CLLocationManager) {
        guard manager === distanceManager, !isDeletingRoute else { return }
        let now = automaticNow()
        var resumeLive = false
        var delivered = false
        do {
            for fix in locations {
                guard LocationSampling.acceptsSource(fix), fix.timestamp >= latestFixTime,
                      automaticTrips.acceptsUpdate(at: fix.timestamp, receivedAt: now) else { continue }
                // The first callback may repeat the fix just delivered by liveUpdates.
                if fix.timestamp == latestFixTime {
                    if automaticTask != nil, (0...5).contains(now.timeIntervalSince(fix.timestamp)) { delivered = true }
                    continue
                }
                delivered = true
                if try recordAutomatic(fix, stationary: false, now: now) == nil { resumeLive = true }
            }
        } catch {
            automaticFailure()
            return
        }
        guard delivered else { return }
        if resumeLive {
            returnToLiveUpdates()
        } else {
            automaticTask?.cancel()
            automaticTask = nil
            armDistanceTimeout(manager)
        }
    }

    // A stop may generate no more distance events. Return to the system's stationary
    // detection well before the recording heartbeat, without inventing a stop or fix.
    private func armDistanceTimeout(_ manager: CLLocationManager) {
        distanceTimeout?.cancel()
        distanceTimeout = Task { [weak self, weak manager] in
            do { try await Task.sleep(for: .seconds(SteadyTravel.timeout)) } catch { return }
            guard !Task.isCancelled, let self, let manager, manager === self.distanceManager else { return }
            self.returnToLiveUpdates()
        }
    }

    private func returnToLiveUpdates() {
        stopDistanceUpdates()
        startLiveUpdates()
    }

    private func stopDistanceUpdates() {
        distanceTimeout?.cancel()
        distanceTimeout = nil
        steadyTravel = SteadyTravel()
        let manager = distanceManager
        distanceManager = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager?.allowsBackgroundLocationUpdates = false
    }

    private static func systemLocations(_ receive: @MainActor (CLLocation?, Bool) throws -> Void) async throws {
        for try await update in CLLocationUpdate.liveUpdates() {
            try Task.checkCancellation()
            try receive(update.location, update.stationary)
        }
    }

    private func cancelAutomaticStream() {
        setVisitMonitoring(false)
        canUpgradeVisitPermission = false
        automaticStreamID = UUID()
        motionManager.stopActivityUpdates()
        automaticTask?.cancel()
        automaticTask = nil
        stopDistanceUpdates()
        latestFixTime = .distantPast
        backgroundSession?.invalidate()
        backgroundSession = nil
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
            if needsPreciseLocation, distanceManager != nil { returnToLiveUpdates() }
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
        guard automaticEnabled, manager.authorizationStatus == .authorizedAlways, let since = visits.since else { return }
        guard !automaticTrips.contradictsVisit(arrival: visit.arrivalDate, departure: visit.departureDate,
                                              coordinate: visit.coordinate, accuracy: visit.horizontalAccuracy) else { return }
        do {
            let saved = try RecordedVisit.receive(arrival: visit.arrivalDate, departure: visit.departureDate,
                                                  coordinate: visit.coordinate, accuracy: visit.horizontalAccuracy,
                                                  receivedAt: .now, sessionStart: since,
                                                  recordingSessionStart: preferences.object(forKey: "automaticRecordingSince") as? Date,
                                                  requiresCurrentArrival: visits.requiresCurrentArrival, didReadReceipts: didReadVisitReceipts, in: context)
            if saved != nil, visit.departureDate != .distantFuture { startAutomaticStream() }
        } catch let failure as RemovedVisitReceipt.ReadFailure {
            if failure == .damaged { visits.markDamagedReceipts(in: preferences) }
            guard lastReceiptFailure != failure else { return }
            lastReceiptFailure = failure
            notice = "路线仍在记录。" + failure.recoveryMessage
        } catch { automaticFailure() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if manager !== locationManager {
            receiveDistanceUpdates(locations, from: manager)
            return
        }
        guard state == .recording, let route = activeRoute, let recordingStartedAt else { return }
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

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if manager !== locationManager {
            if manager === distanceManager { returnToLiveUpdates() }
            return
        }
        guard state == .recording else { return }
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
