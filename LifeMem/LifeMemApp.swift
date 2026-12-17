import AppIntents
import EventKit
import CoreLocation
import Foundation
import SwiftData
import SwiftUI

@main
struct LifeMemApp: App {
    private static let storageDirectory: URL = {
        #if DEBUG && targetEnvironment(simulator)
        if ReviewTestFixture.scenario != nil {
            return URL.temporaryDirectory.appending(path: ReviewTestFixture.storageID.uuidString, directoryHint: .isDirectory)
        }
        #endif
        return URL.applicationSupportDirectory.appending(path: "LifeMem", directoryHint: .isDirectory)
    }()

    private struct AppStorage {
        let container: ModelContainer
        let recorder: RouteRecorder
        let index: RouteSummaryIndex
    }

    private let storage: Result<AppStorage, Error>
    private let preferences: UserDefaults
    @State private var activityCalendar: ActivityCalendar
    @State private var health: HealthWorkouts
    @State private var placeNames: RoutePlaceNames
    @State private var placeResolver: PlaceResolver

    init() {
        let names = RoutePlaceNames(file: Self.storageDirectory.appending(path: "place-names.json"))
        var preferences = UserDefaults.standard
        #if DEBUG && targetEnvironment(simulator)
        if ReviewTestFixture.scenario != nil,
           let isolated = UserDefaults(suiteName: "LifeMemUITests.\(Self.storageDirectory.lastPathComponent)") {
            preferences = isolated
        }
        #endif
        _activityCalendar = State(initialValue: ActivityCalendar(defaults: preferences))
        let health = HealthWorkouts(defaults: preferences, directory: Self.storageDirectory)
        _health = State(initialValue: health)
        self.preferences = preferences
        _placeNames = State(initialValue: names)
        let lookup: PlaceResolver.Lookup?
        #if DEBUG && targetEnvironment(simulator)
        switch ReviewTestFixture.scenario {
        case "prefetch":
            lookup = { _, _ in
                .init(.ranked(points: [
                    .init(name: "测试咖啡店", distance: 15, isLandmark: false),
                    .init(name: "测试便利店", distance: 22, isLandmark: false)
                ], address: .init(street: "测试街道")))
            }
        case "mapped-visit":
            lookup = { coordinate, _ in
                .init(.ranked(points: [], address: .init(street: coordinate.longitude > 0.01 ? "花园路" : "南门街")))
            }
        case nil: lookup = nil
        default: lookup = { _, _ in .init(nil) }
        }
        #else
        lookup = nil
        #endif
        let resolver = PlaceResolver(
            file: Self.storageDirectory.appending(path: "place-suggestions.json"),
            defaults: preferences,
            lookup: lookup
        )
        _placeResolver = State(initialValue: resolver)
        storage = Result {
            #if DEBUG && targetEnvironment(simulator)
            let shouldSeed = ReviewTestFixture.scenario != nil && !FileManager.default.fileExists(atPath: Self.storageDirectory.path)
            #endif
            let container = try RouteStore.open(directory: Self.storageDirectory)
            #if DEBUG && targetEnvironment(simulator)
            if shouldSeed {
                try ReviewTestFixture.seed(context: container.mainContext, names: names, directory: Self.storageDirectory)
                if ReviewTestFixture.usesReplayStream {
                    preferences.set(true, forKey: "automaticRecordingEnabled")
                    preferences.set(ReviewTestFixture.staySession, forKey: "automaticRecordingSince")
                    if ReviewTestFixture.scenario == "open-system-visit" {
                        preferences.set(ReviewTestFixture.staySession, forKey: "visitMonitoringSince")
                    }
                } else if !ReviewTestFixture.keepsDefaultAutomaticRecording {
                    // Keep seeded static fixtures isolated from live simulator GPS updates.
                    preferences.set(false, forKey: "automaticRecordingEnabled")
                }
            }
            #endif
            let index = RouteSummaryIndex(file: Self.storageDirectory.appending(path: "daily-summary.json"))
            #if DEBUG && targetEnvironment(simulator)
            if ["departure-wakeup", "departure-rest"].contains(ReviewTestFixture.scenario) {
                let recorder = ReviewTestFixture.replayDeparture(context: container.mainContext, index: index, preferences: preferences)
                return AppStorage(container: container, recorder: recorder, index: index)
            }
            if ReviewTestFixture.usesReplayStream {
                // Keep the synthetic recording isolated from live GPS updates.
                let manager = ReviewTestFixture.ReplayLocationManager()
                if ReviewTestFixture.scenario == "open-system-visit" { manager.access = .authorizedAlways }
                let recorder = RouteRecorder(context: container.mainContext, summaryIndex: index, preferences: preferences,
                                             locationManager: manager, liveLocations: { _ in
                    while !Task.isCancelled { try await Task.sleep(for: .seconds(60)) }
                })
                return AppStorage(container: container, recorder: recorder, index: index)
            }
            if ["automatic-permission-needed", "automatic-permission-denied", "automatic-always-default"].contains(ReviewTestFixture.scenario) {
                let manager = ReviewTestFixture.ReplayLocationManager()
                if ReviewTestFixture.scenario == "automatic-always-default" {
                    manager.access = .authorizedAlways
                } else {
                    manager.access = .notDetermined
                    let target: CLAuthorizationStatus = ReviewTestFixture.scenario == "automatic-permission-denied"
                        ? .denied : .authorizedWhenInUse
                    manager.onRequestWhenInUse = { manager in
                        manager.access = target
                        manager.delegate?.locationManagerDidChangeAuthorization?(manager)
                    }
                }
                let recorder = RouteRecorder(context: container.mainContext, summaryIndex: index, preferences: preferences,
                                             locationManager: manager, liveLocations: { _ in
                    while !Task.isCancelled { try await Task.sleep(for: .seconds(60)) }
                })
                if ReviewTestFixture.scenario == "automatic-always-default" {
                    let recordingSince = preferences.object(forKey: "automaticRecordingSince") as? Date
                    let visitSince = preferences.object(forKey: "visitMonitoringSince") as? Date
                    precondition(recordingSince != nil && visitSince != nil && recordingSince! <= visitSince!)
                }
                return AppStorage(container: container, recorder: recorder, index: index)
            }
            if ["automatic-revocation", "damaged-visit-key"].contains(ReviewTestFixture.scenario) {
                let recorder = ReviewTestFixture.replayRecorderFailure(context: container.mainContext, index: index, preferences: preferences)
                return AppStorage(container: container, recorder: recorder, index: index)
            }
            #endif
            let recorder = RouteRecorder(context: container.mainContext, summaryIndex: index, preferences: preferences)
            return AppStorage(container: container, recorder: recorder, index: index)
        }
        let writer = SiriMemoryWriter(recorder: try? storage.get().recorder)
        AppDependencyManager.shared.add(dependency: writer)
        let reader = SiriMemoryReader(container: try? storage.get().container, recorder: writer.recorder,
                                      names: names, resolver: resolver, health: health, preferences: preferences)
        AppDependencyManager.shared.add(dependency: reader)
        #if DEBUG && targetEnvironment(simulator)
        if ReviewTestFixture.scenario == "siri-question", preferences !== UserDefaults.standard {
            let isolated = preferences
            Task { @MainActor in
                let intent = AskMemoryIntent()
                intent.question = "我在哪里说过河边"
                do {
                    let disabled = try await reader.answer(intent.question) { _ in preconditionFailure() }
                    precondition(disabled == SiriMemoryQuery.disabled)
                    let save = SaveMemoryIntent()
                    save.words = "河边的花开了"
                    let _: Void = try await save(donate: false)
                    isolated.set(true, forKey: SiriMemoryQuery.setting)
                    let date = try await reader.answer(intent.question) { _ in preconditionFailure() }
                    precondition(date.contains("最近一条匹配记录在") && !date.contains("河边"))
                    let _: Void = try await intent(donate: false)
                    isolated.set(false, forKey: SiriMemoryQuery.setting)
                    save.words = "合成问答已完成"
                    let _: Void = try await save(donate: false)
                } catch { assertionFailure("Synthetic Siri question failed") }
            }
        }
        if ["siri-trip", "siri-unlocated"].contains(ReviewTestFixture.scenario) {
            Task { @MainActor in
                let intent = SaveMemoryIntent()
                intent.words = "河边的花开了"
                do { let _: Void = try await intent(donate: false) }
                catch { assertionFailure("Synthetic Siri capture failed: \(error)") }
            }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            switch storage {
            case let .success(store):
                RootView(recorder: store.recorder, index: store.index)
                    .modifier(SiriTimelineSource())
                    .modelContainer(store.container)
                    .defaultAppStorage(preferences)
                    .environment(\.journalDirectory, Self.storageDirectory)
                    .environment(health)
                    .environment(activityCalendar)
                    .environment(placeNames)
                    .environment(placeResolver)
            case .failure:
                ContentUnavailableView(
                    "暂时无法打开路线存储",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text("请检查可用存储空间，再重新打开海马卷卷。")
                )
            }
        }
    }
}

private struct RootView: View {
    private enum Tab {
        case record, review, compose, places, insights
    }

    private struct Request: Equatable {
        let tab: Tab
        let day: Date
        let revision: RouteReviewRevision
        let activeSession: Date?
        let monitoringSince: Date?
        let latestFinished: Bool?
        let visitVersions: [RouteReviewCache.VisitVersion]
        let summaryAttempt: Int
    }

    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ActivityCalendar.self) private var activityCalendar
    @Environment(HealthWorkouts.self) private var health
    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @Query(filter: #Predicate<RecordedRoute> { $0.pointCount > 0 }, sort: \RecordedRoute.startedAt, order: .reverse)
    private var routes: [RecordedRoute]
    let recorder: RouteRecorder
    @Query(sort: \RecordedVisit.receivedAt) private var systemVisits: [RecordedVisit]
    @State private var selection = Tab.record
    @State private var quickNote: VoiceInputMode?
    @State private var todayRoot = UUID()

    private var tabSelection: Binding<Tab> {
        Binding(get: { selection }, set: { tab in
            if tab == .compose {
                quickNote = .speech
            } else {
                selection = tab
            }
        })
    }

    @State private var today = Date.now
    @Environment(\.modelContext) private var modelContext
    @State private var historyReader = ArchiveSummaryReader()
    @State private var todayCache = RouteReviewCache()
    @State private var archiveLoader = AutomaticHistoryLoader()
    @State private var previewReader = AutomaticArchiveReader()
    @State private var todayStays: [TodayPlaceStay] = []
    @State private var previewRevision: ArchiveRequest?
    @State private var todayReview: RouteReview?
    @State private var review: RouteReview?
    @State private var reviewCache = RouteReviewCache()
    @State private var summary: RouteSummary?
    @State private var manualReviewRevision: RouteReviewRevision?
    @State private var summaryRevision: RouteReviewRevision?
    @State private var summaryFailed = false
    @State private var summaryAttempt = 0
    let index: RouteSummaryIndex

    var body: some View {
        let midnight = calendar.startOfDay(for: today)
        // Keep recording, but don't enumerate historical versions or rebuild views on background saves.
        let request = scenePhase == .active ? Request(
            tab: selection, day: midnight,
            revision: RouteReviewRevision(calendar: calendar, routes: routes, savedPlaces: placeNames.snapshot,
                                          courtTrainings: health.courtTrainings),
            activeSession: recorder.automaticEnabled && !recorder.automaticNeedsAuthorization ? recorder.automaticTrips.sessionStart : nil,
            monitoringSince: recorder.visitMonitoringSince, latestFinished: routes.first?.isFinished,
            visitVersions: systemVisits.map(RouteReviewCache.VisitVersion.init),
            summaryAttempt: summaryAttempt
        ) : nil
        let archiveRequest = request.map { ArchiveRequest(routes: $0.revision, visits: $0.visitVersions) }
        let retry: () -> Void = {
            if let archiveRequest { archiveLoader.submit(archiveRequest, in: modelContext.container) }
        }
        let liveVisits = TodayPlaceStay.SystemVisits(request?.visitVersions ?? [], session: request?.activeSession,
                                                    monitoring: request?.monitoringSince)
        let currentStays = request == nil ? todayStays : todayStays.filter { $0.isCurrent(session: request?.activeSession, visits: liveVisits) }
        let automatic = !systemVisits.isEmpty || routes.contains(where: { $0.isAutomatic == true })
        let complete = automatic ? archiveLoader.snapshot : nil
        let preparingArchive = automatic && complete == nil
        let displayedReview = automatic ? complete?.review : review
        let currentArchive = automatic ? complete?.request == archiveRequest : manualReviewRevision == request?.revision
        let readyForQuestions = selection == .review && !recorder.isDeletingRoute && request != nil && currentArchive
        let displayedSummary = automatic ? complete?.summary : summary
        let currentDay = (automatic ? (complete?.review ?? todayReview) : todayReview)?.days.first { $0.date == midnight }

        let prefetchRoutes = recentFinishedRoutesForPrefetch
        let prefetch = prefetchRoutes.isEmpty ? nil : RouteReviewRevision(calendar: calendar, routes: prefetchRoutes)
        let manualRetry: () -> Void = { summaryAttempt += 1 }
        let tabs = TabView(selection: tabSelection) {
            NavigationStack {
                RecordView(date: midnight, recorder: recorder, day: currentDay,
                           showsUserLocation: selection == .record && scenePhase == .active && recorder.hasLocationAccess,
                           liveTrack: automatic && archiveRequest != nil && previewRevision == archiveRequest && complete?.request != archiveRequest
                               ? todayReview?.days.first { $0.date == midnight } : nil,
                           loading: complete == nil && todayReview == nil && !routes.isEmpty,
                           stays: currentStays, preparingArchive: preparingArchive)
            }
            .id(todayRoot)
            .tabItem { Label("今天", systemImage: "sun.max") }
            .tag(Tab.record)

            NavigationStack {
                RouteHistoryView(review: displayedReview, summary: displayedSummary,
                                 archiveFailed: automatic && archiveLoader.failed, retry: retry)
            }
            .tabItem { Label("回顾", systemImage: "calendar") }
            .tag(Tab.review)

            Color.clear
                .tabItem {
                    Label("随记", systemImage: "mic.circle.fill")
                        .accessibilityLabel("说一句，存为文字")
                }
                .tag(Tab.compose)

            NavigationStack {
                PlacesTabView(review: displayedReview, archiveFailed: automatic && archiveLoader.failed, retry: retry)
            }
            .tabItem { Label("地点", systemImage: "mappin.and.ellipse") }
            .tag(Tab.places)

            NavigationStack {
                InsightsTabView(review: displayedReview, summary: displayedSummary,
                                archiveFailed: automatic && archiveLoader.failed, retry: retry,
                                openToday: { selection = .record })
            }
            .tabItem { Label("洞察", systemImage: "chart.bar") }
            .tag(Tab.insights)
        }
        .environment(\.quickNoteInput, $quickNote)
        .sheet(item: $quickNote) { input in
            QuickNoteView(recorder: recorder, input: input, offersToday: selection != .record) {
                today = .now
                todayRoot = UUID()
                selection = .record
            }
        }

        tabs.modifier(MemoryIndexCoordinatorView(review: displayedReview,
                                                  active: selection == .review && !recorder.isDeletingRoute))
        .environment(\.archiveRequest, archiveRequest)
        .environment(\.questionReviewID, readyForQuestions ? displayedReview?.id : nil)
        .environment(\.archiveSummary, displayedSummary)
        .environment(\.retryFailedArchive, automatic ? (archiveLoader.failed ? retry : nil) : (summaryFailed ? manualRetry : nil))
        .environment(\.journalArchive, automatic ? (preparingArchive ? .loading : .ready(complete?.review)) : .ready(nil))
        .environment(\.liveRouteStart, liveRouteStart)
        .environment(\.todayPlaceStays, currentStays.filter { !$0.isSystemOnly })
        .environment(\.visitRecall, displayedSummary?.recall ?? VisitRecallIndex())
        .environment(\.currentRouteReview, selection == .record ? (complete?.review ?? todayReview) : displayedReview)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in today = .now }
        .onChange(of: selection) {
            if (selection == .record || selection == .insights) && scenePhase == .active {
                Task { await health.refreshIfNeeded() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            if scenePhase == .active, activityCalendar.enabled { activityCalendar.refresh() }
        }
        .task(id: scenePhase) {
            if scenePhase == .active {
                recorder.resumeForegroundUpdates()
                if activityCalendar.enabled { activityCalendar.refresh() }
                today = .now
                await health.refresh(full: false)
            }
        }
        .onChange(of: archiveRequest, initial: true) { _, visible in
            guard let visible else { archiveLoader.suspend(); return }
            #if DEBUG && targetEnvironment(simulator)
            if ReviewTestFixture.scenario == "moment-preview" { return }
            #endif
            archiveLoader.submit(automatic ? visible : nil, in: modelContext.container)
        }
        #if DEBUG && targetEnvironment(simulator)
        .onChange(of: complete?.request) {
            if ReviewTestFixture.scenario == "midnight-attachment", let complete,
               complete.request.routes.routes.contains(where: { $0.pointCount > 2 }) {
                notify_post("dev.kolafish.lifemem.test." + ReviewTestFixture.storageID.uuidString + ".delivered")
            }
        }
        #endif
        .tint(RouteStyle.accent)
        .task(id: request) {
            guard let request, !Task.isCancelled else { return }
            if !automatic {
                await AutomaticArchiveReader.shared.clear(in: modelContext.container)
                guard !Task.isCancelled else { return }
                await previewReader.clear(in: modelContext.container)
                guard !Task.isCancelled else { return }
                todayReview = todayCache.day(routes: routes, containing: today, calendar: calendar)
                todayStays = []
                if request.tab != .record {
                    review = reviewCache.review(routes: routes, calendar: calendar)
                    manualReviewRevision = request.revision
                }
                if summary == nil || summaryFailed || summaryRevision != request.revision {
                    let value = try? await historyReader.load(request.revision, container: modelContext.container, index: index)
                    guard !Task.isCancelled else { return }
                    if let value {
                        summary = value
                        summaryFailed = false
                        summaryRevision = request.revision
                    } else if request.tab != .record, let review {
                        let fallback = await Task.detached(priority: .utility) { RouteSummary(review: review) }.value
                        guard !Task.isCancelled else { return }
                        summary = fallback
                        summaryFailed = false
                        summaryRevision = request.revision
                    } else {
                        summaryFailed = true
                    }
                }
            } else {
                guard request.tab == .record,
                      let preview = try? await previewReader.load(request.revision, visits: request.visitVersions,
                                                                  scope: .recent(today), in: modelContext.container),
                      !Task.isCancelled else { return }
                previewRevision = archiveRequest
                todayReview = preview
                todayStays = TodayPlaceStay.live(in: preview, routes: routes, now: .now, places: placeNames.snapshot,
                                                 activeSession: request.activeSession, visits: liveVisits)
            }
        }
        .task(id: prefetch) {
            guard prefetch != nil, let snapshot = displayedReview ?? todayReview else { return }
            let oldest = calendar.date(byAdding: .day, value: -7, to: .now) ?? .now
            let visits = snapshot.places.flatMap(\.visits).filter { $0.endedAt >= oldest }.sorted { $0.endedAt > $1.endedAt }
            await placeResolver.prefetch(visits, names: placeNames)
        }
        .alert("海马卷卷", isPresented: Binding(
            get: { recorder.notice != nil },
            set: { if !$0 { recorder.notice = nil } }
        )) {
            Button("好") { recorder.notice = nil }
        } message: {
            Text(recorder.notice ?? "")
        }
    }

    private var liveRouteStart: Date? {
        let current = recorder.state == .recording ? recorder.activeRoute : recorder.automaticTrips.route
        guard let route = current, !route.isFinished else { return nil }
        guard let root = route.continuationOf else { return route.startedAt }
        return routes.first { $0.id == root }?.startedAt ?? route.startedAt
    }

    private var recentFinishedRoutesForPrefetch: [RecordedRoute] {
        guard placeResolver.isPrefetchEnabled, placeNames.loadIssue == nil, scenePhase == .active,
              !recorder.isDeletingRoute, recorder.state == .idle || recorder.state == .paused else { return [] }
        return Array(routes.lazy.filter(\.isFinished).prefix(8))
    }
}

#if DEBUG && targetEnvironment(simulator)
import notify
import AVFoundation

enum ReviewTestFixture {
    static let scenario = ProcessInfo.processInfo.environment["LIFEMEM_UI_TEST_FIXTURE"]
    static let storageID = ProcessInfo.processInfo.environment["LIFEMEM_UI_TEST_STORAGE_ID"].flatMap(UUID.init(uuidString:)) ?? UUID()

    // Opt in only for the dedicated simulator fixture, never for ordinary DEBUG runs.
    static var simulatedDictation: String? {
        guard scenario == "health-moment-journey" else { return nil }
        return ProcessInfo.processInfo.environment["LIFEMEM_UI_TEST_DICTATION"]
    }

    static let staySession = scenario == "health-overnight-court"
        ? Calendar.current.startOfDay(for: .now).addingTimeInterval(-7200)
        : Date.now.addingTimeInterval(-12 * 3600)

    static var usesReplayStream: Bool { ["siri-trip", "home-stay", "continuous-home-live", "health-live-court", "health-overnight-court", "open-system-visit"].contains(scenario) }
    static var keepsDefaultAutomaticRecording: Bool {
        ["automatic-default", "automatic-permission-needed", "automatic-permission-denied", "automatic-always-default", "automatic-revocation", "damaged-visit-key", "unfinished"].contains(scenario)
    }

    fileprivate final class ReplayLocationManager: CLLocationManager {
        var access = CLAuthorizationStatus.authorizedWhenInUse
        var onRequestWhenInUse: ((ReplayLocationManager) -> Void)?
        override var authorizationStatus: CLAuthorizationStatus { access }
        override func requestWhenInUseAuthorization() {
            onRequestWhenInUse?(self)
        }
    }

    private final class SyntheticVisit: CLVisit {
        var start = Date.now
        override var arrivalDate: Date { start }
        var end = Date.distantFuture
        override var departureDate: Date { end }
        override var coordinate: CLLocationCoordinate2D { .init(latitude: 0, longitude: 0) }
        override var horizontalAccuracy: CLLocationAccuracy { 5 }
    }

    private final class SyntheticDepartureManager: CLLocationManager {
        var starts = 0
        var stops = 0
        override func startUpdatingLocation() { starts += 1 }
        override func stopUpdatingLocation() { stops += 1 }
    }

    @MainActor static func replayDeparture(context: ModelContext, index: RouteSummaryIndex, preferences: UserDefaults) -> RouteRecorder {
        let manager = ReplayLocationManager()
        manager.access = .authorizedAlways
        let departure = SyntheticDepartureManager()
        // Point counts reset at local midnight. Keep the entire synthetic trip on one day.
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(-12 * 3600)
        preferences.set(start, forKey: "automaticRecordingSince")
        preferences.set(start, forKey: "visitMonitoringSince")
        preferences.set(true, forKey: "automaticRecordingEnabled")
        let recorder = RouteRecorder(context: context, summaryIndex: index, preferences: preferences,
                                     locationManager: manager, isBackground: { true }, makeDepartureManager: { departure },
                                     liveLocations: { _ in
            while !Task.isCancelled { try await Task.sleep(for: .seconds(60)) }
        })
        let visit = SyntheticVisit()
        visit.start = start
        recorder.locationManager(manager, didVisit: visit)
        precondition(departure.starts == 0)
        visit.end = start.addingTimeInterval(600)
        recorder.locationManager(manager, didVisit: visit)
        recorder.locationManager(manager, didVisit: visit)
        precondition(departure.starts == 1 && departure.allowsBackgroundLocationUpdates)
        if scenario == "departure-rest" {
            func send(_ second: Int, meters: Double = 0) {
                let time = visit.end.addingTimeInterval(Double(second))
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: meters / 111_319.49), altitude: 0,
                                     horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: time)
                recorder.receiveDepartureUpdates(departure, locations: [fix], receivedAt: time)
            }
            recorder.receiveAutomaticMotion(.stationary, since: visit.end)
            for second in stride(from: 0, through: 600, by: 10) { send(second) }
            precondition(departure.distanceFilter == 5 && departure.desiredAccuracy == kCLLocationAccuracyNearestTenMeters)
            precondition(recorder.automaticTrips.recordedPointCount == 13)
            // A movement fix can arrive before Core Motion or a visit departure.
            send(720, meters: 9)
            precondition(departure.distanceFilter == kCLDistanceFilterNone)
            precondition(recorder.automaticTrips.recordedPointCount == 14)
            for second in stride(from: 730, through: 1320, by: 10) { send(second, meters: 9) }
            precondition(departure.distanceFilter == 5)
            let next = SyntheticVisit()
            next.start = visit.end.addingTimeInterval(730)
            next.end = visit.end.addingTimeInterval(1321)
            recorder.locationManager(manager, didVisit: next)
            precondition(departure.distanceFilter == kCLDistanceFilterNone)
            for second in stride(from: 1330, through: 1920, by: 10) { send(second, meters: 9) }
            recorder.locationManager(manager, didVisit: next)
            precondition(departure.distanceFilter == 5)
            recorder.receiveAutomaticMotion(.walking, since: visit.end.addingTimeInterval(1921))
            precondition(departure.distanceFilter == kCLDistanceFilterNone)
            let before = recorder.automaticTrips.recordedPointCount
            send(1925, meters: 12)
            send(1940, meters: 21)
            precondition(recorder.automaticTrips.recordedPointCount == before + 2)
            precondition(departure.starts == 1 && departure.stops == 0)
            recorder.resumeForegroundUpdates()
            precondition(departure.stops == 1 && !departure.allowsBackgroundLocationUpdates)
            send(1955, meters: 30)
            precondition(recorder.automaticTrips.recordedPointCount == before + 2)
            return recorder
        }
        let fixes = [-30, 0, 30, 60].map { offset in
            CLLocation(coordinate: .init(latitude: 0, longitude: Double(offset) / 50_000), altitude: 0,
                       horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: visit.end.addingTimeInterval(Double(offset)))
        }
        recorder.locationManager(departure, didUpdateLocations: Array(fixes.prefix(3)))
        precondition(recorder.automaticTrips.recordedPointCount == 2)
        recorder.resumeForegroundUpdates()
        precondition(departure.stops == 1 && !departure.allowsBackgroundLocationUpdates)
        recorder.locationManager(departure, didUpdateLocations: [fixes[3]])
        precondition(recorder.automaticTrips.recordedPointCount == 2)
        return recorder
    }

    @MainActor static func replayRecorderFailure(context: ModelContext, index: RouteSummaryIndex, preferences: UserDefaults) -> RouteRecorder {
        let manager = ReplayLocationManager()
        let start = Date.now.addingTimeInterval(-60)
        preferences.set(start, forKey: "automaticRecordingSince")
        preferences.set(true, forKey: "automaticRecordingEnabled")
        if scenario == "damaged-visit-key" {
            manager.access = .authorizedAlways
            preferences.set(start, forKey: "visitMonitoringSince")
        }
        return RouteRecorder(context: context, summaryIndex: index, preferences: preferences, locationManager: manager, liveLocations: { receive in
            for step in 0..<2 {
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: Double(step) * 0.0004), altitude: 0,
                                     horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: start.addingTimeInterval(Double(step * 30)))
                try receive(fix, false)
            }
            if scenario == "damaged-visit-key" {
                let event = SyntheticVisit()
                event.start = start
                let saved = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: event.coordinate,
                                                      accuracy: 5, receivedAt: start, sessionStart: start, in: context)!
                // A management deletion may encounter the damaged key before any visit callback.
                let other = try RecordedVisit.receive(arrival: start, departure: .distantFuture,
                                                      coordinate: .init(latitude: 0, longitude: 0.01),
                                                      accuracy: 5, receivedAt: start, sessionStart: start, in: context)
                try RecordedVisit.remove(id: saved.id, monitoringSince: start, from: context.container)
                let keyURL = context.container.configurations.first!.url.appendingPathExtension("visit-period-key")
                let originalKey = try Data(contentsOf: keyURL)
                try FileManager.default.removeItem(at: keyURL)
                guard let recorder = manager.delegate as? RouteRecorder, let other else { preconditionFailure() }
                do { try recorder.deleteVisit(id: other.id); preconditionFailure() }
                catch RemovedVisitReceipt.ReadFailure.damaged {
                    precondition(preferences.object(forKey: "damagedVisitReceiptPeriod") as? Date == start)
                }
                try originalKey.write(to: keyURL)
                try recorder.deleteVisit(id: other.id)
                precondition(preferences.object(forKey: "damagedVisitReceiptPeriod") == nil)
                try FileManager.default.removeItem(at: keyURL)
                manager.delegate?.locationManager?(manager, didVisit: event)
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: 0.001), altitude: 0, horizontalAccuracy: 5,
                                     verticalAccuracy: 5, timestamp: start.addingTimeInterval(50))
                try receive(fix, false)
                while !Task.isCancelled { try await Task.sleep(for: .seconds(60)) }
                return
            }
            manager.access = .denied
            manager.delegate?.locationManagerDidChangeAuthorization?(manager)
            // An already-enqueued callback must not alter the completed recording.
            try receive(nil, true)
        })
    }

    static func sampleRecording(in directory: URL, seconds: Int = 4) throws -> Data {
        let url = directory.appending(path: "test-tone.m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        // Use the same AAC container as an iPhone microphone recording.
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1
            ])
            let frames = AVAudioFrameCount(seconds * 44_100)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                  let samples = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
            buffer.frameLength = frames
            for i in 0..<Int(frames) {
                samples[i] = 0.08 * sin(2 * .pi * 440 * Float(i) / 44_100)
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    // Fixed local time keeps the route, note, photo and Watch sample on the same day.
    static let momentStart = Calendar.current.startOfDay(for: .now).addingTimeInterval(18 * 3600)

    @MainActor
    private static func seedRun(context: ModelContext, names: RoutePlaceNames, directory: URL) throws {
        let route = RecordedRoute(startedAt: momentStart)
        route.isFinished = true
        context.insert(route)
        for i in 0...30 {
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: Double(i) * 0.0008),
                                 altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                 timestamp: momentStart.addingTimeInterval(Double(i * 30)))
            context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0, route: route))
            route.pointCount += 1
        }
        try context.save()
        guard scenario == "health-moment-run" || scenario == "health-moment-journey" else { return }
        let day = RouteReview(routes: [route], calendar: .current).days.first
        guard let key = day?.entries.first(where: { $0.kind == .trip })?.memoryKey else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let memory = try key.memory(in: context)
        memory.text = "今天开始学画画，画了石桥。"
        let photo = MemoryPhoto(memory: memory, assetID: nil)
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 300)).jpegData(withCompressionQuality: 0.9) { frame in
            UIColor(red: 1, green: 0.85, blue: 0.64, alpha: 1).setFill()
            frame.fill(CGRect(x: 0, y: 0, width: 480, height: 300))
            UIColor.systemOrange.setFill()
            frame.cgContext.fillEllipse(in: CGRect(x: 320, y: 38, width: 74, height: 74))
            UIColor(red: 0.18, green: 0.38, blue: 0.37, alpha: 1).setFill()
            frame.fill(CGRect(x: 0, y: 186, width: 480, height: 114))
            UIColor.darkGray.setStroke()
            frame.cgContext.setLineWidth(18)
            frame.cgContext.move(to: CGPoint(x: -20, y: 198))
            frame.cgContext.addQuadCurve(to: CGPoint(x: 500, y: 198), control: CGPoint(x: 240, y: 20))
            frame.cgContext.strokePath()
        }
        photo.image = sample
        photo.thumbnail = sample
        let bridge = CLLocationCoordinate2D(latitude: 0, longitude: 0.0104)
        try names.save("南湖石桥", for: bridge)
        photo.latitude = bridge.latitude
        photo.longitude = bridge.longitude
        photo.taken = momentStart.addingTimeInterval(390)
        if scenario == "health-moment-run" {
            photo.setVoice(audio: try sampleRecording(in: directory), duration: 4, transcript: "桥边的水声")
        }
        context.insert(photo)
        try context.save()
        try SiriMemory.save("晚跑时又看见了那座桥。", at: momentStart.addingTimeInterval(420),
                            source: .init(), in: context.container)
    }

    @MainActor
    static func seed(context: ModelContext, names: RoutePlaceNames, directory: URL) throws {
        if scenario == "damaged-visit-key" { return }
        if scenario == "classification-queue" {
            for i in 1...24 {
                try names.save("合成地点第\(i)处", for: .init(latitude: 0, longitude: Double(i) * 0.01))
            }
            return
        }
        if ["health-moment-run", "health-moment-journey", "moment-route"].contains(scenario) {
            return try seedRun(context: context, names: names, directory: directory)
        }
        if scenario == "moment-note" {
            try SiriMemory.save("想学画画", at: .now, source: .init(), in: context.container)
            return
        }
        if scenario == "memory-pages" {
            let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(-43_200)
            for i in 1...21 {
                try SiriMemory.save("书架第\(i)排", at: start.addingTimeInterval(Double(i * 60)),
                                    source: .init(), in: context.container)
            }
            return
        }
        if scenario == "siri-trip" {
            let route = RecordedRoute(startedAt: Date.now.addingTimeInterval(-65))
            route.isAutomatic = true
            route.automaticSessionStart = staySession
            context.insert(route)
            for i in 0...2 {
                let site = CLLocationCoordinate2D(latitude: 0, longitude: Double(i) * 0.0005)
                let fix = CLLocation(coordinate: site, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                     timestamp: route.startedAt.addingTimeInterval(Double(i * 30)))
                context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0, route: route))
                route.pointCount += 1
                if i == 2 { try names.save("合成河畔", for: site) }
            }
            try context.save()
            return
        }
        if ["fragmented-open-arrival", "continuous-home", "continuous-home-live", "siri-home", "moment-home", "moment-preview"].contains(scenario) {
            let live = scenario == "continuous-home-live"
            let today = ["moment-home", "moment-preview"].contains(scenario)
            let noon = Calendar.current.startOfDay(for: .now).addingTimeInterval(today ? 43_200 : -43_200)
            let start = live ? Date.now.addingTimeInterval(-5_460) : noon
            let session = live ? staySession : start
            let site = CLLocationCoordinate2D(latitude: 0, longitude: 0)
            let route = RecordedRoute(startedAt: start)
            route.isAutomatic = true
            route.automaticSessionStart = session
            if live {
                route.isFinished = true
                route.endedAtRest = true
                route.automaticPauseAt = start.addingTimeInterval(5_400)
            }
            context.insert(route)
            for seconds in [0, 600, 2_400, 3_000, 4_800, 5_400] {
                let fix = CLLocation(coordinate: site, altitude: 0, horizontalAccuracy: 5,
                                     verticalAccuracy: 5, timestamp: start.addingTimeInterval(Double(seconds)))
                context.insert(RoutePoint(location: fix, mode: .stationary, startsNewSegment: true, route: route))
                route.pointCount += 1
            }
            if scenario != "fragmented-open-arrival" {
                try names.save("家", category: .home, for: site)
            } else {
                try names.save("合成停留地点", for: site)
            }
            try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: site,
                                      accuracy: 130, receivedAt: start, sessionStart: session, in: context)
            if scenario == "siri-home" || today {
                try context.save()
                try SiriMemory.save("午后读书", at: start.addingTimeInterval(5_000), source: .init(), in: context.container)
                try SiriMemory.save("阳台浇花", at: start.addingTimeInterval(1_500), source: .init(), in: context.container)
                if today {
                    try SiriMemory.save("泡了一杯茶", at: start.addingTimeInterval(3_000), source: .init(),
                                        origin: .dictation, in: context.container)
                }
            }
            return
        }
        if scenario == "journal-three-trips" {
            let calendar = Calendar.current
            let date = calendar.startOfDay(for: .now)
            let places = ["书店", "球馆", "公园", "咖啡馆"]
            func location(_ step: Double) -> CLLocationCoordinate2D {
                CLLocationCoordinate2D(latitude: 37.32 + sin(step * .pi) * 0.0006, longitude: -122 + step * 0.004)
            }
            for (i, place) in places.enumerated() { try names.save(place, for: location(Double(i))) }
            let audio = try sampleRecording(in: directory)
            for i in 0..<3 {
                let start = date.addingTimeInterval(Double(8 + i) * 3600)
                let route = RecordedRoute(startedAt: start)
                route.isFinished = true
                context.insert(route)
                for j in 0...8 {
                    let point = CLLocation(coordinate: location(Double(i) + Double(j) / 8), altitude: 0,
                                           horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: start.addingTimeInterval(Double(j) * 30))
                    context.insert(RoutePoint(location: point, mode: .walking, startsNewSegment: j == 0, route: route))
                    route.pointCount += 1
                }
                try context.save()
                let entry = RouteReview(routes: [route], calendar: calendar).days.first?.entries.first
                if let key = entry?.memoryKey, i < 2 {
                    let memory = try key.memory(in: context)
                    let photo = MemoryPhoto(memory: memory, assetID: nil)
                    let size = CGSize(width: 210, height: 280)
                    let bytes = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.9) { page in
                        UIColor(red: 0.18, green: 0.42, blue: 0.34, alpha: 1).setFill()
                        page.fill(CGRect(origin: .zero, size: size))
                        UIColor.white.setStroke()
                        for rect in [CGRect(x: 16, y: 12, width: 178, height: 256), CGRect(x: 31, y: 38, width: 148, height: 204)] {
                            UIBezierPath(rect: rect).stroke()
                        }
                        page.cgContext.move(to: CGPoint(x: 16, y: 140))
                        page.cgContext.addLine(to: CGPoint(x: 194, y: 140))
                        page.cgContext.strokePath()
                    }
                    photo.image = bytes
                    photo.taken = start.addingTimeInterval(180)
                    photo.setVoice(audio: audio, duration: 4, transcript: i == 0 ? "到球馆了。" : "只属于中间一程。")
                    context.insert(photo)
                }
            }
            try context.save()
            return
        }
        if scenario == "health-insights-places" {
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: .now)
            let session = calendar.date(byAdding: .day, value: -6, to: today)!
            let home = CLLocationCoordinate2D(latitude: 0, longitude: 0)
            let gym = CLLocationCoordinate2D(latitude: 0, longitude: 0.03)
            try names.save("测试之家", category: .home, for: home)
            try names.save("星河羽毛球馆", category: .exercise, for: gym)
            for offset in 1...6 {
                let day = calendar.date(byAdding: .day, value: -offset, to: today)!
                let start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)!
                let end = start.addingTimeInterval(3 * 3600)
                _ = try RecordedVisit.receive(arrival: start, departure: end, coordinate: offset.isMultiple(of: 2) ? gym : home,
                                              accuracy: 8, receivedAt: end, sessionStart: session,
                                              recordingSessionStart: session, in: context)
            }
            return
        }
        if scenario == "insights-rhythm" || scenario == "insights-rhythm-day" {
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: .now)
            let dayCount = scenario == "insights-rhythm" ? 28 : 1
            let session = calendar.date(byAdding: .day, value: -dayCount, to: today)!
            let home = CLLocationCoordinate2D(latitude: 0, longitude: 0)
            let office = CLLocationCoordinate2D(latitude: 0, longitude: 0.03)
            let park = CLLocationCoordinate2D(latitude: 0, longitude: 0.08)
            try names.save("测试之家", category: .home, for: home)
            try names.save("测试办公室", category: .work, for: office)
            try names.save("测试公园", category: .leisure, for: park)
            for offset in 0..<dayCount {
                let day = calendar.date(byAdding: .day, value: offset, to: session)!
                let weekend = calendar.isDateInWeekend(day)
                let startHour = weekend ? 11 : 9
                let schedule = [(0, startHour - 1, home), (startHour, weekend ? 15 : 17, weekend ? park : office),
                                (18 + offset % 3, 23, home)]
                for (from, to, site) in schedule {
                    let start = calendar.date(bySettingHour: from, minute: 0, second: 0, of: day)!
                    let end = calendar.date(bySettingHour: to, minute: 0, second: 0, of: day)!
                    _ = try RecordedVisit.receive(arrival: start, departure: end, coordinate: site, accuracy: 8,
                                                  receivedAt: end, sessionStart: session, recordingSessionStart: session, in: context)
                }
            }
            return
        }
        if scenario == "insights-discoveries" {
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: .now)
            let session = calendar.date(byAdding: .day, value: -12, to: today)!
            let office = CLLocationCoordinate2D(latitude: 0, longitude: 0.03)
            let park = CLLocationCoordinate2D(latitude: 0, longitude: 0.26)
            let gallery = CLLocationCoordinate2D(latitude: 0, longitude: 0.02)
            try names.save("测试之家", category: .home, for: .init(latitude: 0, longitude: 0))
            try names.save("测试办公室", category: .work, for: office)
            try names.save("远郊公园", category: .leisure, for: park)
            try names.save("街角画廊", category: .leisure, for: gallery)
            for offset in 0..<12 {
                let day = calendar.date(byAdding: .day, value: offset, to: session)!
                let itinerary = offset == 11 ? [office, gallery, park] : [office]
                for (index, site) in itinerary.enumerated() {
                    let start = calendar.date(bySettingHour: 9 + 3 * index, minute: 0, second: 0, of: day)!
                    let end = start.addingTimeInterval(3600)
                    _ = try RecordedVisit.receive(arrival: start, departure: end, coordinate: site, accuracy: 8,
                                                  receivedAt: end, sessionStart: session, recordingSessionStart: session, in: context)
                }
            }
            return
        }
        if scenario == "history-many" {
            let calendar = Calendar.current
            for offset in 0..<60 {
                let start = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: .now))!
                let route = RecordedRoute(startedAt: start)
                route.isFinished = true
                context.insert(route)
                for step in 0...12 {
                    let fix = CLLocation(coordinate: .init(latitude: 0, longitude: step == 0 ? 0.001 : 0),
                                         altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                         timestamp: start.addingTimeInterval(Double(step * 60)))
                    context.insert(RoutePoint(location: fix, mode: step == 0 ? .walking : .stationary,
                                              startsNewSegment: step == 0, startsRecordingRun: step == 0, route: route))
                    route.pointCount += 1
                }
            }
            try names.save("测试办公室", category: .work, for: .init(latitude: 0, longitude: 0))
            try context.save()
            return
        }
        if scenario == "three-day-stay" {
            let midnight = Calendar.current.startOfDay(for: .now)
            let session = Calendar.current.date(byAdding: .day, value: -2, to: midnight)!
            let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: midnight)!
            let site = CLLocationCoordinate2D(latitude: 0, longitude: 0.1)
            for (a, b) in [(session, yesterday.addingTimeInterval(-60)), (yesterday, midnight.addingTimeInterval(-60)),
                           (midnight, midnight.addingTimeInterval(900))] {
                _ = try RecordedVisit.receive(arrival: a, departure: b, coordinate: site, accuracy: 8,
                                              receivedAt: b, sessionStart: session, recordingSessionStart: session, in: context)
            }
            return
        }
        if scenario == "overnight-place-photo" {
            let calendar = Calendar.current
            let midnight = calendar.startOfDay(for: .now)
            let start = midnight.addingTimeInterval(-900)
            let end = midnight.addingTimeInterval(2_700)
            let site = CLLocationCoordinate2D(latitude: 0, longitude: 0.1)
            try names.save("测试过夜地点", category: .leisure, for: site)
            let visit = try RecordedVisit.receive(arrival: start, departure: end, coordinate: site, accuracy: 8,
                                                  receivedAt: end, sessionStart: start, recordingSessionStart: start, in: context)
            let review = RouteReview(archive: [], visits: [visit].compactMap { $0 }, calendar: calendar)
            if let key = review.days.first(where: { $0.date < midnight })?.entries.first?.memoryKey {
                try key.update(in: context.container) { memory, writer in
                    let photo = try memory.attachment(for: nil, in: writer)
                    photo.taken = midnight.addingTimeInterval(600)
                    photo.thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 54, height: 54)).jpegData(withCompressionQuality: 0.8) { frame in
                        UIColor.systemTeal.setFill()
                        frame.fill(CGRect(x: 0, y: 0, width: 54, height: 54))
                    }
                }
            }
            return
        }
        if scenario == "open-system-visit" {
            let arrival = Date.now.addingTimeInterval(-1800)
            let site = CLLocationCoordinate2D(latitude: 0, longitude: 0.01)
            try RecordedVisit.receive(arrival: arrival, departure: .distantFuture, coordinate: site, accuracy: 10,
                                      receivedAt: arrival, sessionStart: staySession, recordingSessionStart: staySession, in: context)
            var token: Int32 = 0
            notify_register_dispatch("dev.kolafish.lifemem.test." + storageID.uuidString + ".depart", &token, .main) { _ in
                let now = Date.now
                _ = try? RecordedVisit.receive(arrival: arrival, departure: now, coordinate: site, accuracy: 10,
                                               receivedAt: now, sessionStart: staySession, recordingSessionStart: staySession, in: context)
            }
            return
        }
        if ["long-walk", "walk-map", "health-hike"].contains(scenario) {
            let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(-12 * 3600)
            let route = RecordedRoute(startedAt: start)
            route.isAutomatic = true
            route.automaticSessionStart = start
            route.isFinished = true
            context.insert(route)
            for i in 0...180 {
                let x = Double(min(i, 180 - i, 80)) * 0.00025
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: x), altitude: 0,
                                     horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: start.addingTimeInterval(Double(i * 30)))
                context.insert(RoutePoint(location: fix, mode: (80...100).contains(i) ? .stationary : .walking,
                                          startsNewSegment: i == 0, startsRecordingRun: i == 0, route: route))
                route.pointCount += 1
            }
            try names.save("合成观景台", for: .init(latitude: 0, longitude: 0.02))
            try context.save()
            if scenario == "walk-map" {
                let rows = RouteReview(archive: [route], visits: [], calendar: .current).days[0].entries
                let key = rows[0].memoryKey!
                let memory = try key.memory(in: context)
                let photo = try memory.attachment(for: nil, in: context)
                photo.taken = start.addingTimeInterval(1200)
                photo.retainLocation(.init(latitude: 0, longitude: 0.01))
                photo.image = UIImage(systemName: "leaf.fill")?.pngData()
                photo.thumbnail = photo.image
                try context.save()
            }
            return
        }
        if scenario == "system-only-visit" {
            let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
            let end = start.addingTimeInterval(2700)
            try RecordedVisit.receive(arrival: start, departure: end, coordinate: .init(latitude: 0, longitude: 0),
                                      accuracy: 10, receivedAt: end, sessionStart: start, in: context)
            return
        }
        if scenario == "legacy-trip-content" {
            let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(2 * 3600)
            let route = RecordedRoute(startedAt: start)
            route.isAutomatic = true
            route.isFinished = true
            route.automaticSessionStart = start
            context.insert(route)
            for i in 0...34 {
                let x = i <= 30 ? Double(i % 3) * 0.000015 : Double(i - 30) * 0.0004
                let mode: TravelMode = i <= 30 && i % 5 != 2 ? .stationary : .walking
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: x), altitude: 0,
                                     horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: start.addingTimeInterval(Double(i * 30)))
                context.insert(RoutePoint(location: fix, mode: mode, startsNewSegment: i == 0, startsRecordingRun: i == 0, route: route))
                route.pointCount += 1
            }
            try context.save()
            let stop = RouteReview(routes: [route], calendar: .current).days[0].entries[0]
            try stop.memoryKey!.update(in: context.container) { memory, _ in memory.text = "新版停留留言" }
            try RouteMemoryKey(owner: route.id, start: start).update(in: context.container) { memory, _ in memory.text = "旧版行程留言" }
            return
        }
        if ["paused-visit", "mapped-visit", "paused-photo", "photo-move-conflict", "intermediate-stop", "legacy-alias", "duplicate-home"].contains(scenario) {
            let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(6 * 3600)
            let route = RecordedRoute(startedAt: start)
            route.isAutomatic = true
            route.automaticSessionStart = start
            route.isFinished = true
            context.insert(route)
            let samples: [(Int, Double, TravelMode)] = scenario == "intermediate-stop" ? [
                (0, 0.018, .walking), (60, 0.0195, .walking), (90, 0.02, .stationary),
                (195, 0.02001, .stationary), (1275, 0.02045, .unknown),
                (1305, 0.02085, .walking), (1335, 0.02145, .walking)
            ] : [
                (0, 0, .automotive), (60, 0.02, .automotive), (90, 0.02, .stationary),
                (3600, 0.0201, .unknown), (3660, 0.01, .automotive), (3720, scenario == "mapped-visit" ? -0.01 : 0, .automotive)
            ]
            for (seconds, x, mode) in samples {
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: x), altitude: 0,
                                     horizontalAccuracy: 5, verticalAccuracy: 5,
                                     timestamp: start.addingTimeInterval(Double(seconds)))
                let restart = seconds == 0 || mode == .unknown
                context.insert(RoutePoint(location: fix, mode: mode, startsNewSegment: restart,
                                          startsRecordingRun: restart, route: route))
            }
            route.pointCount = samples.count
            if scenario == "mapped-visit" {
                try names.save("我的终点", for: .init(latitude: 0, longitude: -0.01))
            } else if scenario == "legacy-alias" || scenario == "duplicate-home" {
                if scenario == "duplicate-home" {
                    try names.save("家", category: .home, for: .init(latitude: 0, longitude: 0))
                }
                try names.save("家", for: .init(latitude: 0, longitude: 0.02))
            } else {
                try names.save("测试花园", for: .init(latitude: 0, longitude: 0.02))
            }
            try context.save()
            if scenario == "paused-photo" || scenario == "photo-move-conflict",
               let day = RouteReview(routes: [route], calendar: .current).days.first {
                let conflict = scenario == "photo-move-conflict"
                let sample = UIImage(systemName: "leaf.fill")?.pngData()
                for entry in day.entries.prefix(conflict ? 2 : 1) {
                    guard let key = entry.memoryKey else { continue }
                    let memory = try key.memory(in: context)
                    let photo = try memory.attachment(for: conflict ? "synthetic-leaf" : nil, in: context)
                    photo.image = sample
                    photo.thumbnail = sample
                    if conflict { photo.setVoice(audio: Data([1]), duration: 1, transcript: entry.journalKey) }
                }
                try context.save()
            }
            return
        }
        if scenario == "auto-chunks" {
            let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(-3600)
            let head = RecordedRoute(startedAt: start)
            let tail = RecordedRoute(startedAt: start.addingTimeInterval(120))
            head.isFinished = true
            tail.continuationOf = head.id
            for route in [head, tail] {
                route.isAutomatic = true
                route.automaticSessionStart = start
                context.insert(route)
            }
            for i in 0...2 {
                let route = i < 2 ? head : tail
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: Double(i) * 0.001),
                                     altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                     timestamp: start.addingTimeInterval(Double(i * 60)))
                context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0,
                                          startsRecordingRun: i == 0, route: route))
                route.pointCount += 1
                if i > 0 { route.distanceMeters += 111 }
            }
            try context.save()
            return
        }
        if ["auto-history-gap", "auto-history-gap-only", "auto-history-unsaved-gap-only"].contains(scenario) {
            let calendar = Calendar.current
            let gapOnly = scenario != "auto-history-gap"
            let today = calendar.startOfDay(for: .now)
            let day = calendar.date(byAdding: .day, value: gapOnly ? -3 : -1, to: today)!
            let lastDay = gapOnly ? calendar.date(byAdding: .day, value: -1, to: today)! : day
            var previous: RecordedRoute?
            var shards: [RecordedRoute] = []
            for (date, x) in [(day.addingTimeInterval(3600), 0.0), (lastDay.addingTimeInterval(7200), 0.003)] {
                let route = RecordedRoute(startedAt: date)
                route.isAutomatic = true
                route.isFinished = true
                route.endedAtRest = true
                route.automaticSessionStart = day
                route.previousAutomaticRouteID = previous?.id
                context.insert(route)
                for i in 0..<2 {
                    let fix = CLLocation(coordinate: .init(latitude: 0, longitude: x + Double(i) * 0.001),
                                         altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                         timestamp: date.addingTimeInterval(Double(i * 60)))
                    context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0, route: route))
                    route.pointCount += 1
                }
                shards.append(route)
                previous = route
            }
            try context.save()
            if scenario == "auto-history-gap-only" {
                let middle = calendar.date(byAdding: .day, value: -2, to: today)!
                let review = RouteReview(archive: shards, visits: [], calendar: calendar)
                if let gap = review.days.first(where: { $0.date == middle })?.gaps.first {
                    try GapAccount(place: "Garden", details: "Walked there and back")
                        .save(for: gap, replacing: GapAccount(), in: context.container)
                }
            }
            return
        }
        if usesReplayStream {
            let end = scenario == "health-overnight-court" ? Calendar.current.startOfDay(for: .now) : Date.now
            let start = end.addingTimeInterval(-30 * 60)
            let home = CLLocationCoordinate2D(latitude: 0, longitude: 0)
            try names.save(scenario == "home-stay" ? "测试之家" : "测试羽毛球馆", for: home)
            for (offset, from, to) in [(0, 0.002, 0.0), (600, 0.0, 0.0003), (1200, 0.0002, 0.0)] {
                let route = RecordedRoute(startedAt: start.addingTimeInterval(Double(offset)))
                route.isAutomatic = true
                route.isFinished = true
                if offset > 0 { route.endedAtRest = true; route.automaticSessionStart = staySession }
                context.insert(route)
                for (i, x) in [from, to].enumerated() {
                    let fix = CLLocation(coordinate: .init(latitude: 0, longitude: x), altitude: 0,
                                         horizontalAccuracy: 5, verticalAccuracy: 5,
                                         timestamp: route.startedAt.addingTimeInterval(Double(i * 60)))
                    context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0, route: route))
                    route.pointCount += 1
                }
                if offset == 1200 {
                    let resumed = CLLocation(coordinate: home, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                             timestamp: route.startedAt.addingTimeInterval(570))
                    let point = RoutePoint(location: resumed, mode: .stationary, startsNewSegment: true, startsRecordingRun: true, route: route)
                    point.resumedAfterStationaryPause = true
                    context.insert(point)
                    route.pointCount += 1
                    route.automaticPauseAt = resumed.timestamp
                }
            }
            try context.save()
            return
        }
        if scenario == "suggestions" || scenario == "prefetch" {
            try seedSuggestions(context: context)
            return
        }
        if scenario == "unfinished" {
            let start = Date.now.addingTimeInterval(-600)
            let older = RecordedRoute(startedAt: start)
            let empty = RecordedRoute(startedAt: start.addingTimeInterval(300))
            context.insert(older)
            context.insert(empty)
            let location = CLLocation(coordinate: .init(latitude: 37.3317, longitude: -122.0307),
                                      altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: start)
            context.insert(RoutePoint(location: location, mode: .walking, startsNewSegment: true, route: older))
            older.pointCount = 1
            try context.save()
            return
        }
        if scenario == "health-neighboring-court" {
            let session = Calendar.current.startOfDay(for: .now).addingTimeInterval(8 * 3600)
            try names.save("合成羽毛球馆", category: .exercise, for: .init(latitude: 0, longitude: 0))
            try names.save("合成食堂", category: .dining, for: .init(latitude: 0, longitude: 96 / 111_320))
            try RecordedVisit.receive(arrival: session, departure: session.addingTimeInterval(3600),
                                      coordinate: .init(latitude: 50 / 111_320, longitude: 80 / 111_320), accuracy: 8,
                                      receivedAt: session.addingTimeInterval(3600), sessionStart: session, in: context)
            return
        }
        if scenario == "health-court" {
            let session = Calendar.current.startOfDay(for: .now).addingTimeInterval(8 * 3600)
            let court = CLLocationCoordinate2D(latitude: 37.33, longitude: -122.03)
            var previous: RecordedRoute?
            for (offset, arrival) in [(0, true), (3600, false)] {
                let start = session.addingTimeInterval(Double(offset))
                let route = RecordedRoute(startedAt: start)
                route.isAutomatic = true
                route.isFinished = true
                route.automaticSessionStart = session
                route.endedAtRest = arrival
                route.previousAutomaticRouteID = previous?.id
                context.insert(route)
                for index in 0...2 {
                    let delta = Double(arrival ? index - 2 : index) * 0.0008
                    let fix = CLLocation(coordinate: .init(latitude: court.latitude, longitude: court.longitude + delta),
                                         altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                         timestamp: start.addingTimeInterval(Double(index * 30)))
                    context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: index == 0,
                                              startsRecordingRun: index == 0, route: route))
                    route.pointCount += 1
                }
                previous = route
            }
            try names.save("测试羽毛球馆", category: .exercise, for: court)
            try context.save()
            return
        }
        if ["midnight", "health-last-route", "midnight-attachment"].contains(scenario) {
            let midnight = Calendar.current.startOfDay(for: scenario == "midnight-attachment" ? .now : .now.addingTimeInterval(-3_600))
            let start = midnight.addingTimeInterval(-20)
            let route = RecordedRoute(startedAt: start)
            if scenario == "midnight-attachment" {
                route.isAutomatic = true
                route.automaticSessionStart = start
            }
            route.isFinished = true
            context.insert(route)
            for index in 0...1 {
                let location = CLLocation(coordinate: .init(latitude: 37.3317, longitude: -122.0307 + Double(index) * 0.001),
                                          altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                          timestamp: start.addingTimeInterval(Double(index) * 40))
                context.insert(RoutePoint(location: location, mode: .walking, startsNewSegment: index == 0, route: route))
                route.pointCount += 1
            }
            try context.save()
            if scenario == "midnight-attachment" {
                let days = RouteReview(archive: [route], visits: [], calendar: .current).days
                let key = days[1].entries[0].memoryKey!
                let photo = MemoryPhoto(memory: try key.memory(in: context), assetID: nil)
                photo.taken = start
                photo.image = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30)).jpegData(withCompressionQuality: 0.8) { frame in
                    UIColor.systemTeal.setFill()
                    frame.fill(CGRect(x: 0, y: 0, width: 30, height: 30))
                }
                photo.thumbnail = photo.image
                photo.setVoice(audio: try sampleRecording(in: directory), duration: 4, transcript: "午夜前的照片留言")
                context.insert(photo)
                try context.save()
                // Test runner and app are separate processes on the same simulator.
                let signal = "dev.kolafish.lifemem.test." + storageID.uuidString
                var token: Int32 = 0
                notify_register_dispatch(signal + ".append", &token, .main) { _ in
                    let fix = CLLocation(coordinate: .init(latitude: 37.3317, longitude: -122.029),
                                         altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                         timestamp: start.addingTimeInterval(Double(route.pointCount * 30)))
                    context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: false, route: route))
                    route.pointCount += 1
                    if (try? context.save()) != nil { notify_post(signal + ".saved") }
                }

            }
            return
        }
        guard ["health-links", "photo-day", "photo-composition", "journal-cover-order", "health-journal-cover", "voice-day", "voice-rebound", "stop-voice-only", "unreadable-stop-voice", "place-visit-previews", "arrival-photo", "journal-large", "journal-home-alias", "long-share-day", "day", "insights-no-work", "insights-past", "mainland-day", "damaged-names", "damaged-journal", "interrupted-day"].contains(scenario) else { return }
        let origin = scenario == "mainland-day"
            ? CLLocationCoordinate2D(latitude: 39.9, longitude: 116.3)
            : CLLocationCoordinate2D(latitude: 37.3317, longitude: -122.0307)
        let officeOffset = 0.0105
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        if scenario == "journal-large" {
            let journal = JournalEditionFile(directory: directory, day: today, calendar: calendar)
            try journal.save(JournalEdition(title: "步行回家的这一天"))
        }
        if scenario == "damaged-journal" {
            let journal = JournalEditionFile(directory: directory, day: today, calendar: calendar)
            try Data([0xff]).write(to: journal.url)
        }
        let offsets: [Int]
        if scenario == "insights-past" {
            let weekStart = calendar.dateInterval(of: .weekOfYear, for: today)!.start
            let first = (calendar.dateComponents([.day], from: weekStart, to: today).day ?? 0) + 8
            offsets = Array(first..<(first + 14))
        } else {
            offsets = [0, 1]
        }
        for offset in offsets {
            let daysAgo = offset % 2
            let day = calendar.date(byAdding: .day, value: -offset, to: today)!
            let start = scenario == "journal-home-alias" && daysAgo == 0
                ? calendar.dateInterval(of: .day, for: day)!.end.addingTimeInterval(-2_400)
                : day.addingTimeInterval(Double(8 * 3_600 + daysAgo * 3_600))
            let route = RecordedRoute(startedAt: start)
            route.isFinished = true
            context.insert(route)

            func add(_ seconds: Int, offset: Double, mode: TravelMode) {
                let pause = scenario == "interrupted-day" && seconds >= 630 ? 600 : 0
                let location = CLLocation(
                    coordinate: .init(latitude: origin.latitude, longitude: origin.longitude + offset),
                    altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                    timestamp: start.addingTimeInterval(Double(seconds + pause))
                )
                let startsRun = seconds == 0 || (scenario == "interrupted-day" && seconds == 630)
                let point = RoutePoint(location: location, mode: mode, startsNewSegment: startsRun,
                                       startsRecordingRun: startsRun, route: route)
                context.insert(point)
                route.pointCount += 1
            }

            for seconds in stride(from: 0, through: 600, by: 30) {
                add(seconds, offset: 0, mode: .stationary)
            }
            for seconds in stride(from: 630, through: 810, by: 30) {
                add(seconds, offset: Double(seconds - 600) / 80_000, mode: .walking)
            }
            for seconds in stride(from: 840, through: 960 + daysAgo * 60, by: 30) {
                add(seconds, offset: 0.003 + Double(seconds - 810) / 20_000, mode: .automotive)
            }
            for seconds in stride(from: 990 + daysAgo * 60, through: 1_890 + daysAgo * 60, by: 30) {
                add(seconds, offset: officeOffset, mode: .stationary)
            }
            for seconds in stride(from: 1_920 + daysAgo * 60, through: 2_100 + daysAgo * 60, by: 30) {
                add(seconds, offset: officeOffset - Double(seconds - 1_890 - daysAgo * 60) / 20_000, mode: .automotive)
            }
            for seconds in stride(from: 2_130 + daysAgo * 60, through: 2_730 + daysAgo * 60, by: 30) {
                add(seconds, offset: 0, mode: .stationary)
            }
        }
        if scenario == "damaged-names" {
            try Data("incomplete".utf8).write(to: directory.appending(path: "place-names.json"))
            names.reload()
        } else {
            try names.save("测试之家", category: .home, for: origin)
            if scenario != "insights-no-work" {
                try names.save("测试办公室", category: .work,
                               for: .init(latitude: origin.latitude, longitude: origin.longitude + officeOffset))
            }
        }
        try context.save()
        if scenario == "journal-home-alias" {
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
            let stays = RouteReview(routes: routes, calendar: calendar).days.first { $0.date == today }?.entries.compactMap(\.stay) ?? []
            if let first = stays.first, let last = stays.last {
                (context.model(for: first.visitID) as? RoutePoint)?.visitName = "楼下咖啡馆"
                (context.model(for: last.visitID) as? RoutePoint)?.visitName = "家"
                try context.save()
            }
        }
        if scenario == "place-visit-previews" {
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
            let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 54, height: 54)).jpegData(withCompressionQuality: 0.8) { frame in
                UIColor.systemTeal.setFill()
                frame.fill(CGRect(x: 0, y: 0, width: 54, height: 54))
            }
            for (index, day) in RouteReview(routes: routes, calendar: calendar).days.prefix(2).enumerated() {
                guard let entry = day.entries.first(where: { $0.stay.map { names.category(for: $0.coordinate) == .work } == true }),
                      let key = entry.memoryKey else { continue }
                let memory = try key.memory(in: context)
                memory.text = index == 0 ? "First office note" : "Second office note"
                let photo = MemoryPhoto(memory: memory, assetID: nil)
                photo.taken = entry.startedAt
                photo.thumbnail = thumbnail
                context.insert(photo)
            }
            try context.save()
        }
        if scenario == "long-share-day" {
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
            let day = RouteReview(routes: routes, calendar: calendar).days.first
            if let key = day?.entries.first(where: { $0.kind == .trip })?.memoryKey {
                let memory = try key.memory(in: context)
                memory.text = (1...580).map { "第\($0)行合成行程记录。" }.joined(separator: "\n")
                try context.save()
            }
        }
        if ["voice-day", "voice-rebound", "stop-voice-only", "unreadable-stop-voice"].contains(scenario) {
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
            let kind: RouteReviewEntry.Kind = scenario == "voice-rebound" ? .trip : .visit
            if let key = RouteReview(routes: routes, calendar: calendar).days.first?.entries.first(where: { $0.kind == kind })?.memoryKey {
                let seconds = scenario == "voice-day" ? 15 : 4
                let unreadable = scenario == "unreadable-stop-voice"
                let audio = unreadable ? nil : try sampleRecording(in: directory, seconds: seconds)
                try key.memory(in: context).setVoice(audio: audio, duration: Double(seconds),
                                                     transcript: unreadable ? nil : "在停留地点录下的原声")
                try context.save()
            }
        }
        if ["photo-day", "photo-composition", "journal-cover-order", "health-journal-cover", "voice-day", "arrival-photo"].contains(scenario) {
            let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
            let entries = RouteReview(routes: routes, calendar: calendar).days.first?.entries ?? []
            let audio = try sampleRecording(in: directory)
            if scenario == "voice-day" {
                for key in entries.compactMap(\.memoryKey).prefix(2) {
                    let memory = try key.memory(in: context)
                    let photo = try memory.attachment(for: "unavailable-test-asset", in: context)
                    photo.setVoice(audio: audio, duration: 4, transcript: "相册不可见时的留言")
                }
                try context.save()
                return
            }
            if let entry = entries.first(where: { $0.kind == .trip }), let key = entry.memoryKey {
                let memory = try key.memory(in: context)
                let sample = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 120)).jpegData(withCompressionQuality: 0.8) { frame in
                    UIColor.systemTeal.setFill()
                    frame.fill(CGRect(x: 0, y: 0, width: 180, height: 120))
                }
                if scenario == "arrival-photo" || scenario == "health-journal-cover" {
                    let photo = MemoryPhoto(memory: memory, assetID: nil)
                    if scenario == "health-journal-cover" {
                        photo.image = UIGraphicsImageRenderer(size: CGSize(width: 90, height: 120)).jpegData(withCompressionQuality: 1) { frame in
                            UIColor.magenta.setFill()
                            frame.fill(CGRect(x: 0, y: 0, width: 90, height: 120))
                        }
                    } else {
                        photo.image = sample
                        photo.thumbnail = sample
                    }
                    photo.taken = entry.endedAt
                    photo.setVoice(audio: audio, duration: 4, transcript: "抵达时的留言")
                    context.insert(photo)
                    try context.save()
                    return
                }
                memory.text = "窗外的树影一路向后退。"
                memory.draft = "未发布的草稿"
                let composition = scenario == "photo-composition"
                let coverOrder = scenario == "journal-cover-order"
                for offset in composition || coverOrder ? [0.0, 5, 10, 15] : [0.0, 5, 10] {
                    let photo = MemoryPhoto(memory: memory, assetID: nil)
                    photo.image = sample
                    photo.thumbnail = sample
                    if composition && offset == 0 {
                        photo.image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 160)).jpegData(withCompressionQuality: 0.9) { frame in
                            UIColor.systemBlue.setFill()
                            frame.fill(CGRect(x: 0, y: 0, width: 120, height: 160))
                            UIColor.systemOrange.setFill()
                            frame.fill(CGRect(x: 0, y: 0, width: 120, height: 12))
                            frame.fill(CGRect(x: 0, y: 148, width: 120, height: 12))
                        }
                        photo.thumbnail = nil
                    } else if composition && offset == 15 {
                        photo.image = nil
                    }
                    photo.taken = entry.startedAt.addingTimeInterval(offset)
                    if offset == 0 {
                        photo.setVoice(audio: audio, duration: 4, transcript: "转过街角的时候，风停了。")
                        photo.latitude = entry.segments.first?.firstCoordinate.latitude
                        photo.longitude = entry.segments.first?.firstCoordinate.longitude
                    }
                    if coverOrder {
                        photo.thumbnail = nil
                        if offset == 0 { photo.image = nil }
                        else {
                            let color: UIColor = offset == 5 ? .green : offset == 10 ? .red : .blue
                            let size = CGSize(width: 180, height: 120)
                            photo.image = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 1) { page in
                                color.setFill()
                                page.fill(CGRect(origin: .zero, size: size))
                            }
                            if offset == 10 {
                                photo.setVoice(audio: audio, duration: 4, transcript: String(repeating: "走到这里才听见掌声。", count: 8))
                            }
                        }
                    }
                    context.insert(photo)
                }
                try context.save()
            }
        }
    }

    private static func seedSuggestions(context: ModelContext) throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        for offset in 1...3 {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let start = date.addingTimeInterval(2 * 3_600)
            let route = RecordedRoute(startedAt: start)
            route.isFinished = true
            context.insert(route)
            for seconds in stride(from: 0, through: 30 * 60, by: 60) {
                let location = CLLocation(coordinate: .init(latitude: 37.3317, longitude: -122.0307),
                                          altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                          timestamp: start.addingTimeInterval(Double(seconds)))
                context.insert(RoutePoint(location: location, mode: .stationary, startsNewSegment: seconds == 0, route: route))
                route.pointCount += 1
            }
        }
        try context.save()
    }
}
#endif
