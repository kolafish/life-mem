import notify
import CoreLocation
import HealthKit
import XCTest

final class ReviewUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func openSettings(_ app: XCUIApplication) {
        app.tabBars.buttons["今天"].tap()
        if !app.navigationBars["设置"].exists { app.buttons["设置"].tap() }
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8))
    }

    private func openHealth(_ app: XCUIApplication) {
        openSettings(app)
        scrollTo(app.buttons["健康与运动"], in: app)
        app.buttons["健康与运动"].tap()
    }

    @MainActor
    func testWorkoutHistoryReadsOnlyChanges() async throws {
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func workout(_ offset: Int) -> HealthWorkout {
            let date = start.addingTimeInterval(Double(offset))
            return HealthWorkout(id: UUID(), activity: .hiking, start: date, end: date.addingTimeInterval(60),
                                 duration: 60, meters: 85, source: "合成手表", indoor: false,
                                 distances: [.distanceWalkingRunning: 85])
        }
        let original = (0..<1000).map(workout)
        let first = HKQueryAnchor(fromValue: 1)
        let second = HKQueryAnchor(fromValue: 2)
        let initial = try await WorkoutHistory().updating(limits: [:]) { anchor in
            XCTAssertNil(anchor)
            return .init(anchor: first, added: original, deleted: [])
        } verify: { _ in
            XCTFail("首次读取无需抽查")
            return []
        }
        let unchanged = try await initial.history.updating(limits: [:]) { anchor in
            XCTAssertTrue(anchor === first)
            return .init(anchor: second, added: [], deleted: [])
        } verify: { ids in
            XCTAssertEqual(ids, [original[0].id])
            return [original[0]]
        }
        XCTAssertFalse(unchanged.changed)
        XCTAssertEqual(unchanged.history.workouts.count, 1000)

        let late = workout(-600)
        let deleted = original[50]
        let next = try await unchanged.history.updating(limits: [:]) { anchor in
            XCTAssertTrue(anchor === second)
            return .init(anchor: HKQueryAnchor(fromValue: 3), added: [late, late, deleted], deleted: [deleted.id])
        } verify: { ids in
            XCTAssertEqual(ids, [original[1].id])
            return [original[1]]
        }
        XCTAssertEqual(next.deleted, [deleted.id])
        let kept = original.reversed().filter { $0.id != deleted.id }.map(\.id)
        XCTAssertEqual(next.history.workouts.map(\.id), kept + [late.id])

        // A deleted check sample must not let an inaccessible remainder leak through.
        let revoked = try await next.history.updating(limits: [:]) { anchor in
            .init(anchor: first, added: [], deleted: anchor == nil ? [] : [late.id])
        } verify: { ids in
            XCTAssertEqual(ids, [original[2].id])
            return []
        }
        XCTAssertEqual(revoked.deleted, [late.id])
        XCTAssertTrue(revoked.history.workouts.isEmpty)
    }

    @MainActor
    func testWorkoutHistoryRechecksVisibilityAndRecovers() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let row = HealthWorkout(id: UUID(), activity: .cycling, start: date, end: date.addingTimeInterval(60),
                                duration: 60, meters: 300, source: "合成手表", indoor: false,
                                distances: [.distanceCycling: 300])
        let first = HKQueryAnchor(fromValue: 1)
        let initial = try await WorkoutHistory().updating(limits: [:]) { _ in
            .init(anchor: first, added: [row], deleted: [])
        } verify: { _ in [] }
        var calls = 0
        let hidden = try await initial.history.updating(limits: [:]) { anchor in
            calls += 1
            XCTAssertEqual(anchor == nil, calls == 2)
            return .init(anchor: first, added: [], deleted: [])
        } verify: { _ in [] }
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(hidden.history.workouts.isEmpty)
        XCTAssertTrue(hidden.deleted.isEmpty)
        let restored = try await hidden.history.updating(limits: [:]) { anchor in
            XCTAssertNil(anchor)
            return .init(anchor: first, added: [row], deleted: [])
        } verify: { _ in [] }
        XCTAssertEqual(restored.history.workouts.first?.id, row.id)
        let limited = try await restored.history.updating(limits: [HKObjectType.workoutType(): date]) { anchor in
            XCTAssertNil(anchor)
            return .init(anchor: first, added: [], deleted: [])
        } verify: { _ in [] }
        XCTAssertTrue(limited.history.workouts.isEmpty)
        var redacted = row
        redacted.distances = [:]
        let reduced = try await initial.history.updating(limits: [:]) { anchor in
            .init(anchor: first, added: anchor == nil ? [redacted] : [], deleted: [])
        } verify: { _ in [redacted] }
        XCTAssertTrue(reduced.history.workouts[0].distances.isEmpty)
        let recovered = try await initial.history.updating(limits: [:]) { anchor in
            if anchor != nil { throw HKError(.errorInvalidArgument) }
            return .init(anchor: first, added: [], deleted: [])
        } verify: { _ in [] }
        XCTAssertTrue(recovered.history.workouts.isEmpty)
    }

    @MainActor
    func testWorkoutHistoryRestoresNewlyReadableDistances() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func row(_ activity: HKWorkoutActivityType, _ offset: Double, meters: Double?) -> HealthWorkout {
            let start = date.addingTimeInterval(offset)
            return HealthWorkout(id: UUID(), activity: activity, start: start, end: start.addingTimeInterval(60),
                                 duration: 60, meters: meters, source: "合成手表", indoor: false)
        }
        var walk = row(.walking, 0, meters: 85)
        walk.distances = [.distanceWalkingRunning: 85]
        let indoor = row(.cycling, 90, meters: nil)
        let missing = row(.cycling, 120, meters: nil)
        let legacy = row(.cycling, 240, meters: 230)
        let anchor = HKQueryAnchor(fromValue: 1)
        let original = try await WorkoutHistory().updating(limits: [:]) { _ in
            .init(anchor: anchor, added: [walk, indoor, missing, legacy], deleted: [])
        } verify: { _ in [] }
        let unchanged = try await original.history.updating(limits: [:]) { previous in
            XCTAssertTrue(previous === anchor)
            return .init(anchor: anchor, added: [], deleted: [])
        } verify: { ids in
            XCTAssertEqual(ids, [walk.id, indoor.id, legacy.id])
            return [walk, indoor, legacy]
        }
        XCTAssertFalse(unchanged.changed)
        let ride = HealthWorkout(id: missing.id, activity: .cycling, start: missing.start, end: missing.end,
                                 duration: 60, meters: 280, source: "合成手表", indoor: false, distances: [.distanceCycling: 280])
        let restored = try await unchanged.history.updating(limits: [:]) { previous in
            .init(anchor: anchor, added: previous == nil ? [walk, indoor, ride, legacy] : [], deleted: [])
        } verify: { ids in
            XCTAssertEqual(ids, [walk.id, ride.id, legacy.id])
            return [walk, ride, legacy]
        }
        XCTAssertEqual(restored.history.workouts.compactMap(\.meters), [230, 280, 85])
    }

    func testHealthConnectRefreshAndDisconnect() {
        let app = launch(fixture: "health-training")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        let running = app.staticTexts["户外跑步"]
        XCTAssertTrue(running.waitForExistence(timeout: 5))
        app.buttons["刷新训练"].tap()
        XCTAssertEqual(app.staticTexts.matching(identifier: "户外跑步").count, 1)
        app.buttons["断开并清除运动数据"].tap()
        app.buttons["断开并清除"].tap()
        XCTAssertTrue(app.buttons["关联 Apple 健康"].waitForExistence(timeout: 5))
        XCTAssertFalse(running.exists)
        app.terminate()
        app.launch()
        openHealth(app)
        XCTAssertTrue(app.buttons["关联 Apple 健康"].exists)
    }

    func testHealthRowingDistance() {
        let app = launch(fixture: "health-rowing")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["划船"].waitForExistence(timeout: 5))
        let distance = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "1.00 公里")).firstMatch
        XCTAssertTrue(distance.exists)
    }

    func testHealthReadErrorAndForegroundRecovery() {
        let app = launch(fixture: "health-retry")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
        app.buttons["刷新训练"].tap()
        XCTAssertTrue(app.staticTexts["暂时无法读取训练，请稍后再刷新。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["户外跑步"].exists)
        XCTAssertFalse(app.staticTexts["暂无可读取的训练"].exists)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
    }

    func testWorkoutHistoryAfterDeletingLastRouteInPlaces() {
        let app = launch(fixture: "health-last-route")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["地点"].tap()
        openSettings(app)
        scrollTo(app.buttons["管理记录"], in: app)
        app.buttons["管理记录"].tap()
        let route = app.buttons.matching(identifier: "managed-route").firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 8))
        route.swipeLeft()
        app.buttons["删除"].tap()
        app.buttons["删除路线"].tap()
        XCTAssertTrue(app.staticTexts["没有可管理的记录"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        day.tap()
        XCTAssertTrue(app.buttons["workout-card"].exists)
    }

    func testCourtWorkoutResolvesNeighboringPlaces() {
        let app = launch(fixture: "health-neighboring-court")
        func checkPlace(_ name: String) {
            app.tabBars.buttons["地点"].tap()
            let place = app.buttons.matching(identifier: "recent-place")
                .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            XCTAssertTrue(place.waitForExistence(timeout: 8), app.debugDescription)
            app.tabBars.buttons["今天"].tap()
        }
        checkPlace("合成食堂")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["羽毛球"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        checkPlace("合成羽毛球馆")
        openHealth(app)
        app.buttons["断开并清除运动数据"].tap()
        app.buttons["断开并清除"].tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        checkPlace("合成食堂")
    }

    func testCourtWorkoutInferredStopAndJournal() {
        let app = launch(fixture: "health-court")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["羽毛球"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        let card = app.buttons["workout-card"].firstMatch
        scrollTo(card, in: app)
        card.tap()
        let venue = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "已关联", "测试羽毛球馆")).firstMatch
        XCTAssertTrue(venue.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["open-journal"].tap()
        let highlight = app.buttons["journal-highlight"]
        XCTAssertTrue(highlight.waitForExistence(timeout: 5))
        XCTAssertTrue(highlight.label.contains("羽毛球"), highlight.label)
        XCTAssertTrue(highlight.label.contains("35"), highlight.label)
        highlight.tap()
        let workout = app.descendants(matching: .any).matching(identifier: "journal-workout").firstMatch
        XCTAssertTrue(workout.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        XCTAssertTrue(workout.label.contains("羽毛球"), app.debugDescription)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Synthetic court journal"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["编辑日记"].tap()
        app.buttons["清空选择"].tap()
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["日记里还没有行程"].waitForExistence(timeout: 5))
        XCTAssertFalse(workout.exists)
        XCTAssertFalse(app.buttons["journal-highlight"].exists)
    }

    func testWorkoutAtOngoingCourtStay() {
        let app = launch(fixture: "health-live-court")
        openTodayMap(app)
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.buttons["today-drawer"].tap()
        let card = app.buttons["workout-card"].firstMatch
        scrollTo(card, in: app)
        card.tap()
        let venue = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "可能停留", "测试羽毛球馆")).firstMatch
        XCTAssertTrue(venue.waitForExistence(timeout: 5), app.debugDescription)
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        app.buttons["open-journal"].tap()
        let workout = app.descendants(matching: .any).matching(identifier: "journal-workout").firstMatch
        scrollTo(workout, in: app)
        XCTAssertTrue(workout.label.contains("羽毛球"), app.debugDescription)
        let venueTitle = app.staticTexts.matching(identifier: "journal-entry-title")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "测试羽毛球馆")).firstMatch
        XCTAssertTrue(venueTitle.exists)
        XCTAssertLessThanOrEqual(venueTitle.frame.maxY, workout.frame.minY)
    }

    func testOvernightCourtInWorkoutOnlyHistory() {
        let app = launch(fixture: "health-overnight-court")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let card = app.buttons["workout-card"].firstMatch
        card.tap()
        let venue = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "可能停留", "测试羽毛球馆")).firstMatch
        XCTAssertTrue(venue.waitForExistence(timeout: 5), app.debugDescription)
        let change = app.buttons["更改关联"]
        XCTAssertTrue(revealTimelineControl(change, in: app))
        change.tap()
        app.buttons["解除关联"].tap()
        XCTAssertFalse(venue.exists)
        if !app.buttons["关联到…"].exists { card.tap() }
        app.buttons["关联到…"].tap()
        app.buttons["恢复自动匹配"].tap()
        if !venue.exists { card.tap() }
        XCTAssertTrue(venue.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["open-journal"].tap()
        let workout = app.descendants(matching: .any).matching(identifier: "journal-workout").firstMatch
        XCTAssertTrue(workout.waitForExistence(timeout: 5) && workout.label.contains("测试羽毛球馆"), app.debugDescription)
    }

    func testWorkoutOnlyJournal() {
        let app = launch(fixture: "health-midnight", locale: "en_US")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        day.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        let journal = app.navigationBars.buttons["open-journal"]
        XCTAssertTrue(journal.waitForExistence(timeout: 5), app.debugDescription)
        journal.tap()
        let highlight = app.buttons["journal-highlight"]
        XCTAssertTrue(highlight.waitForExistence(timeout: 5))
        XCTAssertTrue(highlight.label.contains("户外跑步") && highlight.label.contains("当天"), highlight.label)
        let item = app.descendants(matching: .any).matching(identifier: "journal-workout").firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5) && item.label.contains("户外跑步"), app.debugDescription)
        XCTAssertTrue(item.label.contains("分钟"), item.label)
        let training = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "运动训练")).firstMatch
        XCTAssertTrue(training.exists)
        XCTAssertFalse(app.buttons["分享日记"].exists)
    }

    func testStepsOnSelectedStay() {
        let app = launch(fixture: "health-links")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        let toggle = app.switches["时段步数"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let yesterday = app.buttons.matching(identifier: "review-day").element(boundBy: 1)
        XCTAssertTrue(yesterday.waitForExistence(timeout: 5))
        yesterday.tap()
        let office = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND NOT (label CONTAINS %@)", "测试办公室", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(office, in: app))
        office.tap()
        let steps = app.staticTexts["interval-steps"].firstMatch
        XCTAssertTrue(steps.waitForExistence(timeout: 5))
        XCTAssertTrue(steps.label.contains("376"), steps.debugDescription)
    }

    func testStepDetailPreference() {
        let app = launch(fixture: "health-links")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        let toggle = app.switches["时段步数"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertEqual(app.switches["训练路线"].value as? String, "0")
        app.buttons["断开并清除运动数据"].tap()
        app.buttons["断开并清除"].tap()
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
    }

    func testTrainingDetailPermissionsAreIndependent() {
        let app = launch(fixture: "health-links")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        let rate = app.switches["训练心率"]
        let energy = app.switches["训练活动能量"]
        XCTAssertTrue(rate.waitForExistence(timeout: 5))
        XCTAssertEqual(rate.value as? String, "0")
        rate.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(rate.value as? String, "1")
        XCTAssertEqual(energy.value as? String, "0")
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        let card = app.buttons["workout-card"].firstMatch
        scrollTo(card, in: app)
        card.tap()
        let detail = app.staticTexts["workout-details"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.label.contains("138"))
        XCTAssertFalse(detail.label.contains("千卡"))
    }

    func testHealthDetailReadTypes() {
        XCTAssertEqual(HealthDetail.routes.readTypes, [HKObjectType.workoutType(), HKSeriesType.workoutRoute()])
        XCTAssertEqual(HealthDetail.steps.readTypes, [HKQuantityType(.stepCount)])
        XCTAssertEqual(HealthDetail.heartRate.readTypes, [HKQuantityType(.heartRate)])
        XCTAssertEqual(HealthDetail.energy.readTypes, [HKQuantityType(.activeEnergyBurned)])
        XCTAssertEqual(HealthDetail.sleep.readTypes, [HKCategoryType(.sleepAnalysis)])
        XCTAssertEqual(HealthDetail.daylight.readTypes, [HKQuantityType(.timeInDaylight)])
    }

    func testWorkoutRouteOptIn() {
        let app = launch(fixture: "health-links")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        let toggle = app.switches["训练路线"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        let card = app.buttons["workout-card"].firstMatch
        scrollTo(card, in: app)
        card.tap()
        XCTAssertTrue(app.staticTexts["全程训练路线"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openHealth(app)
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        scrollTo(card, in: app)
        card.tap()
        XCTAssertTrue(app.staticTexts["全程训练路线"].waitForNonExistence(timeout: 3))
    }

    func testWorkoutAssociationAndManualOverride() {
        let app = launch(fixture: "health-links")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        let card = app.buttons["workout-card"].firstMatch
        scrollTo(card, in: app)
        card.tap()
        let change = app.buttons["更改关联"]
        scrollTo(change, in: app)
        XCTAssertTrue(change.exists, app.debugDescription)
        change.tap()
        app.buttons["解除关联"].tap()
        app.terminate()
        app.launch()
        scrollTo(card, in: app)
        card.tap()
        let link = app.buttons["关联到…"]
        scrollTo(link, in: app)
        link.tap()
        app.buttons.matching(identifier: "workout-target").firstMatch.tap()
        scrollTo(card, in: app)
        if !change.exists { card.tap() }
        XCTAssertTrue(change.exists, app.debugDescription)
        change.tap()
        app.buttons["恢复自动匹配"].tap()
        scrollTo(card, in: app)
        if !change.exists { card.tap() }
        XCTAssertTrue(change.exists, app.debugDescription)
    }

    func testHiddenWorkoutSurvivesTemporaryHealthVisibilityLoss() {
        let app = launch(fixture: "health-visibility")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        app.buttons["从时间线隐藏"].tap()
        XCTAssertTrue(app.buttons["在时间线显示"].waitForExistence(timeout: 5))
        // Scrolling to the hide button can leave refresh under the translucent navigation bar.
        let refresh = app.buttons["刷新训练"]
        let bar = app.navigationBars["健康与运动"]
        if refresh.frame.midY <= bar.frame.maxY {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.46))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.60))
            start.press(forDuration: 0.15, thenDragTo: end)
        }
        XCTAssertGreaterThan(refresh.frame.midY, bar.frame.maxY)
        refresh.tap()
        XCTAssertTrue(app.staticTexts["暂无可读取的训练"].waitForExistence(timeout: 5))
        refresh.tap()
        XCTAssertTrue(app.buttons["在时间线显示"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        XCTAssertFalse(app.buttons.matching(identifier: "review-day").firstMatch.exists)
    }

    func testHideWorkoutAndClearChoiceOnDisconnect() {
        let app = launch(fixture: "health-training")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        app.buttons["从时间线隐藏"].tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        XCTAssertFalse(app.buttons.matching(identifier: "review-day").firstMatch.exists)
        openSettings(app)
        scrollTo(app.buttons["健康与运动"], in: app)
        app.buttons["健康与运动"].tap()
        XCTAssertTrue(app.buttons["在时间线显示"].exists)
        app.buttons["断开并清除运动数据"].tap()
        app.buttons["断开并清除"].tap()
        app.buttons["关联 Apple 健康"].tap()
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.buttons.matching(identifier: "review-day").firstMatch.exists)
    }

    func testWatchOnlyWorkoutAcrossMidnight() {
        let app = launch(fixture: "health-midnight")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let days = app.buttons.matching(identifier: "review-day")
        XCTAssertEqual(days.count, 2)
        for index in 0..<2 {
            days.element(boundBy: index).tap()
            let card = app.buttons["workout-card"].firstMatch
            XCTAssertTrue(card.waitForExistence(timeout: 5), app.debugDescription)
            let label = card.label.filter { !$0.isWhitespace }
            XCTAssertTrue(label.contains(index == 0 ? "当天训练·10" : "当天训练·4"), card.label)
            card.tap()
            XCTAssertTrue(app.staticTexts["来源 · 测试手表"].exists)
            XCTAssertFalse(app.buttons["展开地图"].exists)
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        app.tabBars.buttons["今天"].tap()
        XCTAssertTrue(app.buttons["workout-card"].firstMatch.waitForExistence(timeout: 5))
    }

    func testHealthEmptyAccess() {
        let app = launch(fixture: "health-empty")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["暂无可读取的训练"].waitForExistence(timeout: 5))
    }

    func testMomentSourcesAndReturnFromMap() {
        let app = launch(fixture: "health-moment-run")
        let cover = app.buttons["moment-cover"]
        XCTAssertTrue(cover.waitForExistence(timeout: 15))
        let notes = app.buttons.matching(identifier: "entry-note")
        XCTAssertTrue(notes.element(boundBy: 1).waitForExistence(timeout: 8))
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes.element(boundBy: 0).label.contains("晚跑时又看见了那座桥"))
        XCTAssertTrue(notes.element(boundBy: 1).label.contains("今天开始学画画"))
        let play = app.buttons["memo-play"]
        XCTAssertTrue(play.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "memo-play").count, 1)
        let workout = app.buttons["workout-card"]
        XCTAssertTrue(workout.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "workout-card").count, 1)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Synthetic run, voice, notes and photo"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        play.tap()
        XCTAssertTrue(play.label.contains("停止播放"), play.label)
        play.tap()
        workout.tap()
        XCTAssertEqual(workout.value as? String, "已展开")
        workout.tap()
        cover.tap()
        XCTAssertTrue(app.buttons["查看语音留言"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        let detail = app.buttons["moment-detail"]
        scrollTo(detail, in: app)
        detail.tap()
        XCTAssertTrue(app.buttons["moment-photo"].waitForExistence(timeout: 5))
        let map = app.buttons["moment-source-map"]
        scrollTo(map, in: app)
        map.tap()
        let back = app.buttons["back-to-moments"]
        XCTAssertTrue(back.waitForExistence(timeout: 8))
        back.tap()
        XCTAssertTrue(cover.waitForExistence(timeout: 8))
    }

    func testMomentHomeGroupsSources() {
        let app = launch(fixture: "moment-home")
        let notes = app.buttons.matching(identifier: "entry-note")
        XCTAssertTrue(notes.element(boundBy: 2).waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["moment-source-map"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "moment-source-map").count, 1)
        XCTAssertEqual(notes.count, 3)
        XCTAssertTrue(notes.element(boundBy: 0).label.contains("阳台浇花"))
        XCTAssertTrue(notes.element(boundBy: 1).label.contains("口述随记"))
        XCTAssertTrue(notes.element(boundBy: 2).label.contains("午后读书"))
        XCTAssertFalse(app.buttons["memo-play"].exists)
    }

    func testMomentReadOnlyArchivePreview() {
        let app = launch(fixture: "moment-preview")
        XCTAssertTrue(app.staticTexts["moment-preview"].waitForExistence(timeout: 8))
        let detail = app.buttons["moment-detail"]
        XCTAssertTrue(detail.waitForExistence(timeout: 15))
        XCTAssertFalse(detail.isEnabled)
        XCTAssertFalse(app.buttons["moment-date"].isEnabled)
        XCTAssertFalse(app.buttons["moment-timeline"].isEnabled)
        XCTAssertTrue(app.buttons["moment-map"].isEnabled)
        XCTAssertTrue(app.buttons["设置"].isEnabled)
        XCTAssertTrue(app.tabBars.buttons.element(boundBy: 2).isEnabled)
        app.buttons["moment-map"].tap()
        XCTAssertTrue(app.buttons["back-to-moments"].waitForExistence(timeout: 8))
    }

    func testMomentFullHistoryFromDate() {
        let app = launch(fixture: "history-many")
        XCTAssertTrue(app.buttons["moment-route"].waitForExistence(timeout: 15))
        app.buttons["moment-date"].tap()
        let previous = app.buttons["前一天"]
        XCTAssertTrue(previous.waitForExistence(timeout: 10))
        for _ in 0..<3 { previous.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["day-metrics"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["这一天没有行程"].exists)
    }

    func testMomentSingleSources() {
        let note = launch(fixture: "moment-note")
        let text = note.buttons["entry-note"]
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        XCTAssertTrue(text.label.contains("想学画画"))
        XCTAssertFalse(note.buttons["memo-play"].exists)
        XCTAssertFalse(note.buttons["moment-route"].exists)
        note.terminate()
        let watch = launch(fixture: "health-moment-watch")
        XCTAssertTrue(watch.buttons["workout-card"].waitForExistence(timeout: 10))
        XCTAssertFalse(watch.buttons["moment-route"].exists)
        watch.terminate()
        let route = launch(fixture: "moment-route")
        XCTAssertTrue(route.buttons["moment-route"].waitForExistence(timeout: 10))
        XCTAssertFalse(route.buttons["entry-note"].exists)
        route.buttons["moment-route"].tap()
        XCTAssertTrue(route.buttons["back-to-moments"].waitForExistence(timeout: 5))
    }

    func testMomentRecordingControls() {
        let app = launch(fixture: "empty")
        XCTAssertTrue(app.buttons["写下来"].waitForExistence(timeout: 10))
        app.buttons["开始记录"].tap()
        let pause = app.buttons["暂停记录"]
        XCTAssertTrue(pause.waitForExistence(timeout: 8))
        let pauseFrame = pause.frame
        pause.tap()
        let resume = app.buttons["继续记录"]
        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        XCTAssertTrue(resume.frame.contains(CGPoint(x: pauseFrame.midX, y: pauseFrame.midY)))
        app.buttons["记录选项"].tap()
        app.buttons["结束这次记录"].tap()
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
    }

    func testMomentIndexedKeyboardNote() {
        let app = launch(fixture: "empty")
        app.buttons["写下来"].tap()
        let text = app.textViews["quick-note-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        text.tap()
        text.typeText("桥边的花开了")
        app.buttons["quick-note-save"].tap()
        XCTAssertTrue(app.buttons["quick-note-save"].waitForNonExistence(timeout: 5))
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("桥边")
        let result = app.buttons.matching(identifier: "memory-search-result")
            .matching(NSPredicate(format: "value == %@", "索引")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 12))
        XCTAssertEqual(app.staticTexts["memory-search-method"].label, "记忆搜索 · 本机索引")
        XCTAssertTrue(result.label.contains("文字随记") && result.label.contains("桥边的花开了"), result.label)
        result.tap()
        let note = app.buttons["entry-note"]
        XCTAssertTrue(revealTimelineControl(note, in: app))
        XCTAssertTrue(note.label.contains("桥边的花开了"))
    }

    func testMomentQuickNote() {
        let app = launch(fixture: "empty")
        app.buttons["写下来"].tap()
        let text = app.textViews["quick-note-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        let save = app.buttons["quick-note-save"]
        XCTAssertFalse(save.isEnabled)
        text.tap()
        text.typeText("Painting day")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 5))
        let note = app.buttons["entry-note"]
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        XCTAssertTrue(note.label.contains("文字随记") && note.label.contains("Painting day"), note.label)
        XCTAssertFalse(app.buttons["memo-play"].exists)
        app.tabBars.buttons["回顾"].tap()
        let review = app.buttons["review-day"]
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        let mic = app.tabBars.buttons.element(boundBy: 2)
        mic.tap()
        XCTAssertTrue(app.buttons["键盘输入"].waitForExistence(timeout: 8))
        app.buttons["键盘输入"].tap()
        text.tap()
        text.typeText("Unsaved")
        app.buttons["取消"].tap()
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        XCTAssertTrue(app.tabBars.buttons["回顾"].isSelected)
        app.tabBars.buttons["今天"].tap()
        XCTAssertEqual(app.buttons.matching(identifier: "entry-note").count, 1)
        app.buttons["siri-note-options"].tap()
        app.buttons["隐藏留言"].tap()
        XCTAssertTrue(app.buttons["hidden-siri-notes"].waitForExistence(timeout: 8))
        XCTAssertFalse(note.exists)
    }

    func testMomentRepeatedNotesAcrossTabs() {
        let app = launch(fixture: "moment-note")
        XCTAssertTrue(app.buttons["moment-map"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.tabBars.buttons.count, 5)
        app.tabBars.buttons["地点"].tap()
        app.tabBars.buttons.element(boundBy: 2).tap()
        XCTAssertTrue(app.buttons["键盘输入"].waitForExistence(timeout: 8))
        app.buttons["键盘输入"].tap()
        let text = app.textViews["quick-note-text"]
        text.tap()
        text.typeText("New drawing")
        app.buttons["保存并回到今天"].tap()
        let notes = app.buttons.matching(identifier: "entry-note")
        XCTAssertTrue(notes.element(boundBy: 1).waitForExistence(timeout: 8))
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes.firstMatch.label.contains("New drawing"), notes.firstMatch.label)
        app.buttons["moment-map"].tap()
        app.buttons["back-to-moments"].tap()
        XCTAssertTrue(notes.element(boundBy: 1).waitForExistence(timeout: 8))
    }

    private func openTodayMap(_ app: XCUIApplication) {
        let map = app.buttons["moment-map"]
        XCTAssertTrue(map.waitForExistence(timeout: 10))
        map.tap()
    }

    func testManualRecordingControlsOnTodayMap() {
        let app = launch(fixture: "empty")
        openTodayMap(app)
        app.buttons["开始记录"].tap()
        let pause = app.buttons["暂停记录"]
        XCTAssertTrue(pause.waitForExistence(timeout: 8))
        pause.tap()
        app.buttons["继续记录"].tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        app.buttons["记录选项"].tap()
        app.buttons["结束这次记录"].tap()
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
    }

    func testAutomaticRecordingSwitchAndRestore() {
        let app = launch(fixture: "automatic-default")
        openTodayMap(app)
        let toggle = app.switches["自动记录"]
        // Core Location may deliver the first raw fix immediately after launch or relaunch.
        let automatic = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["等待出发", "正在自动记录"])).firstMatch
        XCTAssertTrue(automatic.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["开始记录"].exists)
        openSettings(app)
        scrollTo(toggle, in: app)
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertEqual(toggle.value as? String, "1")
        app.navigationBars.buttons["今天"].tap()
        app.terminate()
        app.launch()
        openTodayMap(app)
        XCTAssertTrue(automatic.waitForExistence(timeout: 8))
        #if targetEnvironment(simulator)
        defer { XCUIDevice.shared.location = nil }
        func pointCount(_ status: XCUIElement) -> Int {
            let text = status.value as? String ?? ""
            return Int(text.filter(\.isNumber)) ?? -1
        }
        let beforeBackground = pointCount(automatic)
        XCTAssertGreaterThanOrEqual(beforeBackground, 0)
        let recording = app.staticTexts["正在自动记录"]
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        for step in 0..<8 {
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: Double(step) * 0.00015),
                                 altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: .now)
            XCUIDevice.shared.location = XCUILocation(location: fix)
            Thread.sleep(forTimeInterval: 2)
        }
        app.activate()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertGreaterThan(pointCount(recording), beforeBackground + 1)
        #endif
        openSettings(app)
        scrollTo(toggle, in: app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.navigationBars.buttons["今天"].tap()
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openTodayMap(app)
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
        openSettings(app)
        scrollTo(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.navigationBars.buttons["今天"].tap()
        XCTAssertTrue(automatic.waitForExistence(timeout: 8), app.debugDescription)
        #if targetEnvironment(simulator)
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "review-day").firstMatch.waitForExistence(timeout: 8))
        #endif
    }

    func testDefaultAutomaticRecordingRequestsPermissionFromToday() {
        let app = launch(fixture: "automatic-permission-needed")
        XCTAssertTrue(app.staticTexts["等待定位授权"].waitForExistence(timeout: 5), app.debugDescription)
        let allow = app.buttons["允许定位"]
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["打开系统设置"].exists)
        allow.tap()
        XCTAssertTrue(app.staticTexts["等待出发"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(allow.exists)
        app.terminate()

        let denied = launch(fixture: "automatic-permission-denied")
        XCTAssertTrue(denied.staticTexts["等待定位授权"].waitForExistence(timeout: 5), denied.debugDescription)
        let deniedAllow = denied.buttons["允许定位"]
        XCTAssertTrue(deniedAllow.waitForExistence(timeout: 5))
        deniedAllow.tap()
        XCTAssertTrue(denied.buttons["打开系统设置"].waitForExistence(timeout: 5), denied.debugDescription)
        XCTAssertFalse(deniedAllow.exists)
        denied.terminate()

        let always = launch(fixture: "automatic-always-default")
        XCTAssertTrue(always.staticTexts["等待出发"].waitForExistence(timeout: 5), always.debugDescription)
    }

    func testBackgroundDepartureHandsBackToLiveUpdates() {
        let app = launch(fixture: "departure-wakeup")
        openTodayMap(app)
        let recording = app.staticTexts["正在自动记录"]
        XCTAssertTrue(recording.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual((recording.value as? String)?.filter(\.isNumber), "2")
    }

    func testBackgroundDepartureResumesAfterLongRest() {
        let app = launch(fixture: "departure-rest")
        openTodayMap(app)
        let recording = app.staticTexts["正在自动记录"]
        XCTAssertTrue(recording.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual((recording.value as? String)?.filter(\.isNumber), "40")
    }

    func testDamagedVisitKeyKeepsSavingGPS() {
        let app = launch(fixture: "damaged-visit-key")
        let alert = app.alerts["海马卷卷"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "删除标记无法读取")).firstMatch.exists)
        alert.buttons["好"].tap()
        openTodayMap(app)
        let recording = app.staticTexts["正在自动记录"]
        XCTAssertTrue(recording.waitForExistence(timeout: 8))
        XCTAssertEqual((recording.value as? String)?.filter(\.isNumber), "3")
    }

    func testRevokingAutomaticLocationStopsRecordingAndKeepsHistory() {
        let app = launch(fixture: "automatic-revocation")
        let alert = app.alerts["海马卷卷"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(alert.staticTexts["自动记录已关闭。允许使用定位后，可以重新开启。"].exists)
        alert.buttons["好"].tap()
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.buttons.matching(identifier: "review-day").firstMatch.waitForExistence(timeout: 8))
    }

    func testLaterDayExplainsWhereUndatedPhotosAppear() {
        let app = launch(fixture: "midnight-attachment")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let entry = app.buttons.matching(identifier: "timeline-entry").firstMatch
        XCTAssertTrue(revealTimelineControl(entry, in: app))
        entry.tap()
        let hint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "没有拍摄日期的照片会显示在")).firstMatch
        XCTAssertTrue(revealTimelineControl(hint, in: app))
    }

    func testMovingPhotoWithTwoVoiceMemosShowsErrorOnDestination() {
        let app = launch(fixture: "photo-move-conflict")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let photo = app.buttons["查看照片"].firstMatch
        XCTAssertTrue(revealTimelineControl(photo, in: app))
        photo.tap()
        selectPhotoOption("移到其他记录", in: app)
        let stop = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "可能停留")).firstMatch
        stop.tap()
        let error = app.alerts["未能更新照片"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(error.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "各有一条留言")).firstMatch.exists)
        error.buttons["好"].tap()
        XCTAssertTrue(app.navigationBars["移到哪段记录"].exists)
        stop.tap()
        XCTAssertTrue(error.waitForExistence(timeout: 5))
    }

    func testPhotoRecordingShortcutAndCancel() {
        let app = launch(fixture: "paused-photo")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let record = app.buttons["给照片录音"].firstMatch
        XCTAssertTrue(revealTimelineControl(record, in: app))
        record.tap()
        let voice = app.buttons["photo-voice-dictate"]
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.firstMatch.waitForExistence(timeout: 2) {
            springboard.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label == %@", "Don", "不允许")).firstMatch.tap()
        }
        let error = app.staticTexts["note-dictation-message"]
        XCTAssertTrue(voice.label == "停止录音" || error.waitForExistence(timeout: 4))
        app.buttons["取消"].tap()
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["播放照片原声"].exists)
    }

    func testMoveTripPhotoToPossibleStopAndBack() throws {
        let app = launch(fixture: "paused-photo")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        day.tap()
        let photo = app.buttons["查看照片"].firstMatch
        func movePhoto(to name: String) {
            XCTAssertTrue(revealTimelineControl(photo, in: app), app.debugDescription)
            XCTAssertLessThanOrEqual(photo.frame.width, 85)
            XCTAssertEqual(photo.frame.width, photo.frame.height, accuracy: 1)
            photo.tap()
            selectPhotoOption("移到其他记录", in: app)
            let target = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 5), app.debugDescription)
            target.tap()
        }
        movePhoto(to: "可能停留")
        app.terminate()
        app.launch()
        app.tabBars.buttons["回顾"].tap()
        day.tap()
        XCTAssertTrue(revealTimelineControl(photo, in: app), app.debugDescription)
        photo.tap()
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS %@", "可能停留"))
            .firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        try photoViewerRecordButton(app).tap()
        XCTAssertTrue(app.buttons["photo-voice-dictate"].waitForExistence(timeout: 5))
        app.buttons["取消"].tap()
        app.buttons["关闭"].tap()

        app.buttons["open-journal"].tap()
        let journalPhoto = app.buttons["查看照片和语音留言"].firstMatch
        if journalPhoto.exists && journalPhoto.frame.maxY > app.frame.maxY { app.swipeUp() }
        scrollTo(journalPhoto, in: app)
        XCTAssertTrue(journalPhoto.isEnabled && journalPhoto.isHittable)
        journalPhoto.tap()
        XCTAssertTrue(app.buttons["photo-voice-dictate"].waitForExistence(timeout: 5))
        app.buttons["取消"].tap()
        app.buttons["完成"].tap()
        movePhoto(to: "→")
        XCTAssertTrue(revealTimelineControl(photo, in: app), app.debugDescription)
        photo.tap()
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS %@", "→"))
            .firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testOutdoorWalkEligibility() {
        let start = Date(timeIntervalSinceReferenceDate: 200000)
        func groups(_ activity: HKWorkoutActivityType, indoor: Bool?) -> Bool {
            HealthWorkout(id: UUID(), activity: activity, start: start, end: start.addingTimeInterval(600),
                          duration: 600, meters: 720, source: "合成手表", indoor: indoor).groupsOutdoorWalk
        }
        XCTAssertTrue(groups(.walking, indoor: false))
        XCTAssertTrue(groups(.hiking, indoor: nil))
        XCTAssertFalse(groups(.walking, indoor: nil))
        XCTAssertFalse(groups(.walking, indoor: true))
        XCTAssertFalse(groups(.hiking, indoor: true))
        XCTAssertFalse(groups(.running, indoor: false))
    }

    func testWalkWorkoutSpansTwoLegsAndCanBeDetached() {
        let app = launch(fixture: "health-hike")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["徒步"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        XCTAssertTrue(day.label.contains("徒步"), day.label)
        day.tap()
        let walk = app.buttons["review-walk"]
        XCTAssertTrue(revealTimelineControl(walk, in: app), app.debugDescription)
        XCTAssertTrue(walk.label.contains("徒步") && walk.label.contains("4.60 公里"), walk.label)
        XCTAssertFalse(walk.label.contains("4.45 公里"))
        XCTAssertTrue(walk.label.contains("经过") && walk.label.contains("暂停"), walk.label)
        XCTAssertEqual(app.buttons.matching(identifier: "workout-card").count, 0)
        walk.tap()
        let details = app.buttons["workout-card"].firstMatch
        XCTAssertTrue(revealTimelineControl(details, in: app), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "workout-card").count, 1)
        details.tap()
        let match = app.staticTexts["walk-workout-link"]
        XCTAssertTrue(match.waitForExistence(timeout: 5))
        XCTAssertTrue(match.label.contains("2 段步行"))
        let change = app.buttons["更改关联"].firstMatch
        XCTAssertTrue(revealTimelineControl(change, in: app))
        change.tap()
        app.buttons["解除关联"].tap()
        XCTAssertTrue(revealTimelineControl(walk, in: app))
        XCTAssertTrue(walk.label.contains("长距离步行") && walk.label.contains("4.45 公里"), walk.label)
    }

    func testWalkMapShowsRealBreakAndLinkedPhoto() {
        let app = launch(fixture: "walk-map")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let walk = app.buttons["review-walk"]
        XCTAssertTrue(revealTimelineControl(walk, in: app), app.debugDescription)
        XCTAssertTrue(walk.label.contains("合成观景台"), walk.label)
        walk.tap()
        XCTAssertTrue(app.buttons["显示全天"].waitForExistence(timeout: 5))
        let pin = app.buttons["walk-photo"].firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["stay-marker"].firstMatch.label.contains("合成观景台"))
        app.buttons["显示全天"].tap()
        let refocus = app.buttons["显示整段步行"]
        XCTAssertTrue(revealTimelineControl(refocus, in: app))
        refocus.tap()
        XCTAssertTrue(pin.waitForExistence(timeout: 8))
        app.buttons["展开地图"].tap()
        XCTAssertTrue(app.navigationBars["当天地图"].waitForExistence(timeout: 8))
        XCTAssertTrue(pin.waitForExistence(timeout: 8))
        pin.tap()
        XCTAssertTrue(app.buttons["在地图上看拍摄位置"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testLongWalkKeepsStopsAndEditing() {
        let app = launch(fixture: "long-walk")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let walk = app.buttons["review-walk"]
        XCTAssertTrue(revealTimelineControl(walk, in: app), app.debugDescription)
        XCTAssertTrue(walk.label.contains("回到起点附近") && walk.label.contains("停留 1 次"), walk.label)
        XCTAssertEqual(app.buttons.matching(identifier: "timeline-entry").count, 0)
        walk.tap()
        let stop = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@", "合成观景台")).firstMatch
        XCTAssertTrue(revealTimelineControl(stop, in: app), app.debugDescription)
        stop.tap()
        XCTAssertTrue(app.buttons["entry-more-actions"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(revealTimelineControl(walk, in: app))
        walk.tap()
        XCTAssertFalse(stop.exists)
    }

    func testIntermediateStopAcrossTodayReviewAndJournal() {
        let app = launch(fixture: "intermediate-stop")
        openTodayMap(app)
        let garden = NSPredicate(format: "label CONTAINS %@", "测试花园")
        let today = app.buttons.matching(identifier: "today-stop").matching(garden).firstMatch
        XCTAssertTrue(today.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "today-entry").count, 2)
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let stop = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "测试花园", "待确认")).firstMatch
        XCTAssertTrue(revealTimelineControl(stop, in: app), app.debugDescription)
        app.buttons["open-journal"].tap()
        let title = app.staticTexts.matching(identifier: "journal-entry-title").matching(garden)
            .matching(NSPredicate(format: "label == %@", "测试花园")).firstMatch
        scrollTo(title, in: app)
        XCTAssertTrue(title.exists, app.debugDescription)
    }

    func testThreeDayStayUsesTheSameMapAndTimelineSelection() {
        let app = launch(fixture: "three-day-stay")
        openTodayMap(app)
        app.buttons["open-journal"].tap()
        XCTAssertTrue(app.buttons["编辑日记"].waitForExistence(timeout: 8))
        app.buttons["完成"].tap()
        let marker = app.buttons.matching(identifier: "stay-marker").firstMatch
        let row = app.buttons.matching(identifier: "today-stop").firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 8))
        marker.tap()
        XCTAssertTrue(row.isSelected)
        app.buttons["显示全天"].tap()
        XCTAssertTrue(revealTimelineControl(row, in: app))
        row.tap()
        XCTAssertTrue(marker.isSelected)
    }

    func testBackgroundSaveDefersArchiveUntilForeground() throws {
        let app = launch(fixture: "midnight-attachment")
        XCTAssertTrue(app.buttons.matching(identifier: "open-journal").firstMatch.waitForExistence(timeout: 8))
        let signal = "dev.kolafish.lifemem.test." + (try XCTUnwrap(app.launchEnvironment["LIFEMEM_UI_TEST_STORAGE_ID"]))
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))

        let saved = expectation(description: "后台定位点已保存")
        let background = expectation(description: "后台不重建归档")
        background.isInverted = true
        let foreground = expectation(description: "回到前台后归档已更新")
        var saveToken: Int32 = 0
        var deliveryToken: Int32 = 0
        XCTAssertEqual(notify_register_dispatch(signal + ".saved", &saveToken, .main) { _ in saved.fulfill() },
                       UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(saveToken) }
        XCTAssertEqual(notify_register_dispatch(signal + ".delivered", &deliveryToken, .main) { _ in
            if app.state == .runningBackground { background.fulfill() }
            else { foreground.fulfill() }
        }, UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(deliveryToken) }
        notify_post(signal + ".append")
        wait(for: [saved], timeout: 3)
        wait(for: [background], timeout: 1)
        app.activate()
        wait(for: [foreground], timeout: 8)
    }

    func testNewLocationPreservesOpenJournalDraft() throws {
        for history in [false, true] {
            let app = launch(fixture: "midnight-attachment")
            if history { app.tabBars.buttons["回顾"].tap() }
            let journal = app.buttons.matching(identifier: "open-journal").firstMatch
            XCTAssertTrue(journal.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            journal.tap()
            app.buttons["编辑日记"].tap()
            let title = app.descendants(matching: .any).matching(identifier: "journal-title-field").firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 8))
            title.tap()
            title.typeText("Keep")
            app.buttons["清空选择"].tap()
            let signal = "dev.kolafish.lifemem.test." + (try XCTUnwrap(app.launchEnvironment["LIFEMEM_UI_TEST_STORAGE_ID"]))
            func appendPoint() {
                let delivered = expectation(description: "完整归档已显示")
                var token: Int32 = 0
                XCTAssertEqual(notify_register_dispatch(signal + ".delivered", &token, .main) { _ in delivered.fulfill() },
                               UInt32(NOTIFY_STATUS_OK))
                defer { notify_cancel(token) }
                notify_post(signal + ".append")
                wait(for: [delivered], timeout: 12)
            }
            appendPoint()
            XCTAssertTrue(title.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertEqual(title.value as? String, "Keep")
            app.buttons["保存"].tap()
            XCTAssertTrue(app.staticTexts["日记里还没有行程"].waitForExistence(timeout: 5))
            app.buttons["选择行程"].tap()
            XCTAssertEqual(title.value as? String, "Keep")
            app.buttons["全选"].tap()
            app.buttons["保存"].tap()
            app.buttons["分享日记"].tap()
            let share = app.buttons["journal-system-share"]
            expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: share)
            waitForExpectations(timeout: 20)
            appendPoint()
            XCTAssertTrue(share.isEnabled)
            XCTAssertTrue(app.buttons["视频"].exists)
            XCTAssertFalse(app.staticTexts["journal-voice-hint"].exists)
            app.terminate()
        }
    }

    func testMidnightAttachmentStaysOnYesterdayInJournalAndShare() {
        // Today and History both open the current page. Yesterday is the positive control.
        for historyIndex in [nil, 0, 1] as [Int?] {
            let app = launch(fixture: "midnight-attachment")
            if let historyIndex {
                app.tabBars.buttons["回顾"].tap()
                let day = app.buttons.matching(identifier: "review-day").element(boundBy: historyIndex)
                XCTAssertTrue(day.waitForExistence(timeout: 8))
                day.tap()
                XCTAssertTrue(revealTimelineControl(app.buttons.matching(identifier: "timeline-entry").firstMatch, in: app))
                let thumbnail = app.buttons["查看照片"].firstMatch
                if historyIndex == 1 {
                    XCTAssertTrue(revealTimelineControl(thumbnail, in: app))
                } else {
                    XCTAssertFalse(thumbnail.exists)
                }
            }
            let journal = app.buttons["open-journal"]
            expectation(for: NSPredicate(format: "exists == true AND enabled == true"), evaluatedWith: journal)
            waitForExpectations(timeout: 15)
            journal.tap()
            let share = app.buttons["分享日记"]
            XCTAssertTrue(share.waitForExistence(timeout: 12), app.debugDescription)
            let paper = app.scrollViews["journal-paper"]
            let transcript = paper.staticTexts["语音转写，午夜前的照片留言"]
            if historyIndex == 1 {
                // Scroll the page rather than long-pressing the interactive photo.
                XCTAssertTrue(paper.buttons["查看照片和语音留言"].firstMatch.waitForExistence(timeout: 5))
                paper.swipeUp()
                XCTAssertFalse(app.buttons["photo-voice-dictate"].exists)
                XCTAssertTrue(transcript.waitForExistence(timeout: 5))
                XCTAssertLessThan(transcript.frame.maxY, share.frame.minY, app.debugDescription)
            } else {
                XCTAssertFalse(transcript.exists)
            }
            XCTAssertTrue(share.isHittable)
            share.tap()
            let card = app.buttons["journal-system-share"]
            expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: card)
            waitForExpectations(timeout: 20)
            XCTAssertTrue(app.buttons["视频"].exists)
            XCTAssertEqual(app.staticTexts["journal-voice-hint"].exists, historyIndex == 1)
            app.terminate()
        }
    }

    func testManagedChunksDeleteAsOneRoute() {
        let app = launch(fixture: "auto-chunks")
        openTodayMap(app)
        let resume = app.buttons["继续记录"]
        XCTAssertTrue(resume.waitForExistence(timeout: 8))
        resume.tap()
        XCTAssertTrue(app.buttons["暂停记录"].waitForExistence(timeout: 5))
        let rows = app.buttons.matching(identifier: "managed-route")
        func openManagement() {
            openSettings(app)
            scrollTo(app.buttons["管理记录"], in: app)
            app.buttons["管理记录"].tap()
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 8))
        }
        openManagement()
        rows.firstMatch.swipeLeft()
        XCTAssertFalse(app.buttons["删除"].exists)
        app.terminate()
        app.launch()
        openTodayMap(app)
        XCTAssertTrue(resume.waitForExistence(timeout: 8))
        openManagement()
        XCTAssertEqual(rows.count, 1)
        rows.firstMatch.swipeLeft()
        app.buttons["删除"].tap()
        app.buttons["删除路线"].tap()
        XCTAssertTrue(app.staticTexts["没有可管理的记录"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
    }

    func testManagedRouteLoadsScopedHistory() {
        let app = launch(fixture: "auto-history-gap")
        openSettings(app)
        scrollTo(app.buttons["管理记录"], in: app)
        app.buttons["管理记录"].tap()
        let route = app.buttons.matching(identifier: "managed-route").firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 8))
        route.tap()
        XCTAssertTrue(app.buttons["当天选项"].waitForExistence(timeout: 8), app.debugDescription)
        // This sheet covers the tab bar. The last row can extend below the underlying tab bar's frame.
        let entry = app.buttons.matching(identifier: "timeline-entry").firstMatch
        scrollTo(entry, in: app)
        entry.tap()
        XCTAssertTrue(app.buttons["显示全天"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testDeleteSystemVisitFromManagement() {
        let app = launch(fixture: "system-only-visit")
        openSettings(app)
        scrollTo(app.buttons["管理记录"], in: app)
        app.buttons["管理记录"].tap()
        let visit = app.descendants(matching: .any).matching(identifier: "managed-system-visit").firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 8), app.debugDescription)
        visit.swipeLeft()
        app.buttons["删除"].tap()
        app.buttons["删除系统停留"].tap()
        XCTAssertTrue(app.staticTexts["没有可管理的记录"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["洞察"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["analytics-empty-state"].waitForExistence(timeout: 8), app.debugDescription)
        app.terminate()
        app.launch()
        app.tabBars.buttons["回顾"].tap()
        XCTAssertFalse(app.buttons.matching(identifier: "review-day").firstMatch.exists)
    }

    func testOpenSystemArrivalWithoutGPSClosesOnToday() throws {
        let app = launch(fixture: "open-system-visit")
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        let live = app.descendants(matching: .any).matching(identifier: "today-open-system-visit").firstMatch
        XCTAssertTrue(live.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.staticTexts["today-metrics"].exists)
        app.tabBars.buttons["回顾"].tap()
        XCTAssertFalse(app.buttons.matching(identifier: "review-day").firstMatch.exists)
        app.tabBars.buttons["今天"].tap()
        let id = try XCTUnwrap(app.launchEnvironment["LIFEMEM_UI_TEST_STORAGE_ID"])
        notify_post("dev.kolafish.lifemem.test." + id + ".depart")
        XCTAssertTrue(app.buttons.matching(identifier: "today-stop").firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(live.exists)
    }

    func testSystemVisitWithoutGPSCanBeNamedAndReopened() {
        let app = launch(fixture: "system-only-visit")
        func openDay() {
            app.tabBars.buttons["回顾"].tap()
            let day = app.buttons.matching(identifier: "review-day").firstMatch
            XCTAssertTrue(day.waitForExistence(timeout: 8))
            day.tap()
        }
        openDay()
        let row = app.buttons.matching(identifier: "timeline-entry").firstMatch
        XCTAssertTrue(revealTimelineControl(row, in: app))
        row.tap()
        app.buttons["更多"].tap()
        let rename = app.buttons["只改这次地点"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5))
        rename.tap()
        let alert = app.alerts["只改这次地点"]
        alert.textFields.firstMatch.tap()
        alert.textFields.firstMatch.typeText("Test venue")
        XCTAssertEqual(alert.textFields.firstMatch.value as? String, "Test venue", app.debugDescription)
        let save = alert.buttons["保存"]
        save.tap()
        // Simulator keyboard transitions can swallow the first tap. Only retry in the same alert.
        if !alert.waitForNonExistence(timeout: 2), save.isHittable {
            save.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        let named = app.buttons.matching(identifier: "timeline-entry").matching(NSPredicate(format: "label CONTAINS %@", "Test venue")).firstMatch
        XCTAssertTrue(named.waitForExistence(timeout: 8), app.debugDescription)
        app.terminate()
        app.launch()
        openDay()
        XCTAssertTrue(revealTimelineControl(named, in: app))
    }

    func testContinuousHomeKeepsOneLiveRow() throws {
        try XCTSkipUnless(Calendar.current.isDateInToday(Date.now.addingTimeInterval(-5_460)))
        let app = launch(fixture: "continuous-home-live")
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        let group = app.buttons["continuous-home-stay"]
        scrollTo(group, in: app)
        XCTAssertTrue(group.waitForExistence(timeout: 8))
        XCTAssertTrue(group.label.contains("可能仍在停留"), group.label)
        XCTAssertFalse(app.buttons["today-place-stay"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "可能仍在停留")).count, 1)
        group.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "today-stop").firstMatch.waitForExistence(timeout: 5))
    }

    func testContinuousHomeHasOneExpandableVisit() {
        let app = launch(fixture: "continuous-home")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let group = app.buttons["continuous-home-stay"]
        XCTAssertTrue(revealTimelineControl(group, in: app))
        XCTAssertTrue(group.label.contains("家"))
        XCTAssertFalse(group.label.contains("空档"))
        XCTAssertEqual(group.value as? String, "已收起")
        let parts = app.buttons.matching(identifier: "timeline-entry")
        XCTAssertEqual(parts.count, 0)
        group.tap()
        XCTAssertTrue(parts.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(group.value as? String, "已展开")
        XCTAssertFalse(app.buttons["确认到访"].firstMatch.exists)
        group.tap()
        XCTAssertTrue(parts.firstMatch.waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let journal = app.buttons.matching(identifier: "open-journal").firstMatch
        XCTAssertTrue(journal.waitForExistence(timeout: 5))
        journal.tap()
        let titles = app.staticTexts.matching(identifier: "journal-entry-title")
        XCTAssertTrue(titles.firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(titles.firstMatch.label.contains("家"))
        XCTAssertEqual(titles.count, 1)
    }

    func testOpenArrivalGroupsCandidatesAndShowsUnrecordedTime() {
        let app = launch(fixture: "fragmented-open-arrival")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let group = app.buttons["candidate-stay-group"]
        XCTAssertTrue(revealTimelineControl(group, in: app))
        XCTAssertTrue(group.label.contains("合成停留地点"))
        XCTAssertTrue(group.label.contains("含定位空档"))
        XCTAssertFalse(app.buttons["确认到访"].firstMatch.exists)
        group.tap()
        XCTAssertEqual(group.value as? String, "已展开")
        let firstCandidate = app.buttons.matching(identifier: "timeline-entry").firstMatch
        XCTAssertTrue(revealTimelineControl(firstCandidate, in: app))
        XCTAssertFalse(firstCandidate.isSelected)
        XCTAssertTrue(revealTimelineControl(app.buttons["确认到访"].firstMatch, in: app))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let shortcut = app.buttons["查看待确认"].firstMatch
        XCTAssertTrue(shortcut.waitForExistence(timeout: 8))
        shortcut.tap()
        XCTAssertTrue(revealTimelineControl(app.buttons["确认到访"].firstMatch, in: app))
    }

    func testPendingStopShortcutReturnsDirectlyToHistory() {
        let app = launch(fixture: "paused-visit")
        app.tabBars.buttons["回顾"].tap()
        let shortcut = app.buttons["查看待确认"].firstMatch
        XCTAssertTrue(shortcut.waitForExistence(timeout: 8))
        shortcut.tap()
        XCTAssertTrue(revealTimelineControl(app.buttons["确认到访"], in: app))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(shortcut.waitForExistence(timeout: 5))
    }

    func testMoveHomeKeepsOldAddress() {
        checkHomeOrganizer(merge: false)
    }

    func testMergeDuplicateHomeAliases() {
        checkHomeOrganizer(merge: true)
    }

    private func checkHomeOrganizer(merge: Bool) {
        let app = launch(fixture: "duplicate-home")
        app.tabBars.buttons["地点"].tap()
        let organize = app.buttons["organize-homes"]
        XCTAssertTrue(organize.waitForExistence(timeout: 8))
        organize.tap()
        let action = app.buttons[merge ? "merge-homes" : "move-home"]
        let chosen = app.buttons["home-address-1"]
        XCTAssertTrue(chosen.waitForExistence(timeout: 5))
        XCTAssertFalse(action.isEnabled)
        chosen.tap()
        scrollTo(action, in: app)
        action.tap()
        let alert = app.alerts["确认整理住址？"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["取消"].tap()
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
        alert.buttons[merge ? "确认合并" : "确认迁移"].tap()
        XCTAssertTrue(app.navigationBars["地点"].waitForExistence(timeout: 8))
        XCTAssertTrue(organize.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.alerts["暂时无法整理住址"].exists)
    }

    func testDuplicateHomeWarnsBeforeSaving() {
        let app = launch(fixture: "duplicate-home")
        app.tabBars.buttons["地点"].tap()
        let organizer = app.buttons["organize-places"]
        scrollTo(organizer, in: app)
        organizer.tap()
        let home = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "家")).firstMatch
        scrollTo(home, in: app)
        home.tap()
        let save = app.buttons["保存"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let alert = app.alerts["另一个地址也叫「家」"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["返回修改"].tap()
        XCTAssertTrue(app.textFields["地点名称"].waitForExistence(timeout: 5))
        save.tap()
        alert.buttons["继续保存"].tap()
        XCTAssertTrue(app.navigationBars["待分类与建议"].waitForExistence(timeout: 8))
    }

    func testChangingSuggestedCategoryPreservesSavedAlias() {
        let app = launch(fixture: "legacy-alias")
        app.tabBars.buttons["地点"].tap()
        let organizer = app.buttons["organize-places"]
        scrollTo(organizer, in: app)
        organizer.tap()
        let home = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "家")).firstMatch
        scrollTo(home, in: app)
        home.tap()
        let name = app.textFields["地点名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(name.value as? String, "家")
        let category = app.buttons["place-category"]
        XCTAssertTrue(category.staticTexts["家"].exists || category.value as? String == "家", app.debugDescription)
        app.buttons["取消"].tap()
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        home.tap()
        category.tap()
        let other = app.buttons["其他"]
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        other.tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "家")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.navigationBars["待分类与建议"].waitForExistence(timeout: 5))
        XCTAssertTrue(home.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["地点已整理完"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["地点"].waitForExistence(timeout: 5))
    }

    func testConfirmLastPossibleStopFromShortcutKeepsDayOpen() {
        let app = launch(fixture: "paused-visit")
        app.tabBars.buttons["回顾"].tap()
        let shortcut = app.buttons["查看待确认"].firstMatch
        XCTAssertTrue(shortcut.waitForExistence(timeout: 8))
        shortcut.tap()
        let confirm = app.buttons["确认到访"]
        XCTAssertTrue(revealTimelineControl(confirm, in: app))
        confirm.tap()
        let confirmedStop = app.buttons.matching(identifier: "timeline-entry").matching(
            NSPredicate(format: "label CONTAINS %@ AND NOT (label CONTAINS %@)", "测试花园", "待确认")).firstMatch
        XCTAssertTrue(revealTimelineControl(confirmedStop, in: app))
        XCTAssertTrue(app.buttons["open-journal"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons.matching(identifier: "review-day").firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(shortcut.exists)
    }

    func testConfirmPossibleStopFromReview() {
        let app = launch(fixture: "paused-visit")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let stop = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "测试花园", "待确认")).firstMatch
        XCTAssertTrue(revealTimelineControl(stop, in: app), app.debugDescription)
        app.buttons["open-journal"].tap()
        let metric = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "收录地点")).firstMatch
        XCTAssertTrue(metric.waitForExistence(timeout: 5), app.debugDescription)
        let narrative = app.staticTexts["在测试花园留下足迹。"]
        XCTAssertFalse(narrative.exists)
        app.buttons["完成"].tap()
        stop.tap()
        XCTAssertTrue(revealTimelineControl(app.buttons["添加照片"], in: app), app.debugDescription)
        let confirm = app.buttons["确认到访"]
        XCTAssertTrue(revealTimelineControl(confirm, in: app), app.debugDescription)
        confirm.tap()
        XCTAssertTrue(revealTimelineControl(app.buttons["添加照片"], in: app), app.debugDescription)
        XCTAssertFalse(stop.exists)
        app.buttons["open-journal"].tap()
        XCTAssertTrue(narrative.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "外出地点")).firstMatch.exists)
    }

    func testTodayGroupsNearbyRunsAtHome() {
        let app = launch(fixture: "home-stay")
        openTodayMap(app)
        let groups = app.buttons.matching(identifier: "today-place-stay")
        let stay = groups.matching(NSPredicate(format: "label CONTAINS %@", "测试之家 · 可能仍在停留")).firstMatch
        app.buttons["today-drawer"].tap()
        scrollTo(stay, in: app)
        XCTAssertTrue(stay.isHittable, app.debugDescription)
        XCTAssertEqual(stay.value as? String, "已展开")
        stay.tap()
        XCTAssertEqual(stay.value as? String, "已收起")
        stay.tap()
        XCTAssertEqual(stay.value as? String, "已展开")
        let groupedStop = app.buttons.matching(identifier: "today-stop").allElementsBoundByIndex.last
        guard let groupedStop else { return XCTFail("展开后应显示停留行") }
        scrollTo(groupedStop, in: app)
        groupedStop.tap()
        XCTAssertTrue(app.buttons["显示全天"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        scrollTo(stay, in: app)
        XCTAssertTrue(stay.isHittable)
        let toggle = app.switches["自动记录"]
        openSettings(app)
        scrollTo(toggle, in: app)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.navigationBars.buttons["今天"].tap()
        XCTAssertFalse(stay.exists)
        XCTAssertTrue(app.buttons.matching(identifier: "today-stop").matching(NSPredicate(format: "label CONTAINS %@", "测试之家")).firstMatch.exists)
    }

    func testPagingHistoryWeekKeepsCalendarVisible() {
        let app = launch(fixture: "history-many")
        app.tabBars.buttons["回顾"].tap()
        let previous = app.buttons["上一月"]
        let next = app.buttons["下一月"]
        XCTAssertTrue(previous.waitForExistence(timeout: 8))
        previous.tap()
        XCTAssertTrue(previous.isHittable)
        previous.tap()
        XCTAssertTrue(next.isHittable)
        next.tap()
        XCTAssertTrue(previous.isHittable)
    }

    func testHistoryPhotoCountUpdatesAfterHidingAnAttachment() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        let cards = app.buttons.matching(identifier: "review-day")
        let before = cards.matching(NSPredicate(format: "label CONTAINS %@", "3 张照片")).firstMatch
        XCTAssertTrue(before.waitForExistence(timeout: 8), app.debugDescription)
        before.tap()
        let photos = app.buttons.matching(identifier: "查看照片")
        XCTAssertTrue(revealTimelineControl(photos.firstMatch, in: app))
        photos.firstMatch.tap()
        selectPhotoOption("从记录中隐藏", in: app)
        let confirm = app.alerts["隐藏照片并移除留言？"].buttons["隐藏并移除留言"]
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        let back = app.navigationBars.buttons["回顾"]
        let remaining = app.buttons["photo-selection-toggle"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            back.isHittable && remaining.exists && remaining.label.contains("2 张照片")
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        back.tap()
        let after = cards.matching(NSPredicate(format: "label CONTAINS %@", "2 张照片")).firstMatch
        XCTAssertTrue(after.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testHistoryFeedScrollAndSearchPlace() {
        let app = launch(fixture: "history-many")
        app.tabBars.buttons["回顾"].tap()
        let days = app.buttons.matching(identifier: "review-day")
        XCTAssertTrue(days.firstMatch.waitForExistence(timeout: 8))
        let visible = days.firstMatch.label
        for _ in 0..<4 { app.swipeUp() }
        XCTAssertTrue(days.allElementsBoundByIndex.contains { $0.isHittable && $0.label != visible })
        app.tabBars.buttons["回顾"].tap()
        if !app.searchFields.firstMatch.isHittable { app.swipeDown(velocity: .fast) }
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("测试办公室")
        let place = app.buttons["search-place"].firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 8))
        place.tap()
        XCTAssertTrue(app.staticTexts["到访记录"].waitForExistence(timeout: 5))
    }

    func testRecentPlaceOpensDayAtLargeType() {
        let app = launch(fixture: "day", largeType: true)
        app.tabBars.buttons["地点"].tap()
        let recent = app.buttons.matching(identifier: "recent-place").firstMatch
        scrollTo(recent, in: app)
        XCTAssertTrue(recent.isHittable, app.debugDescription)
        XCTAssertLessThanOrEqual(app.buttons.matching(identifier: "recent-place").count, 5)
        recent.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "day-map-preview").firstMatch
            .waitForExistence(timeout: 8), app.debugDescription)
    }

    func testSearchPlaceAndRecallVisit() {
        let app = launch(fixture: "day")
        app.tabBars.buttons["地点"].tap()
        let overview = app.buttons["展开地点地图"]
        XCTAssertTrue(overview.waitForExistence(timeout: 5))
        overview.tap()
        XCTAssertTrue(app.navigationBars["地点地图"].waitForExistence(timeout: 5), app.debugDescription)
        let pin = app.buttons.matching(identifier: "overview-place").matching(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 5), app.debugDescription)
        pin.tap()
        XCTAssertTrue(app.staticTexts["到访记录"].waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars.buttons["地点地图"].tap()
        app.navigationBars.buttons["地点"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("测试办公室")
        let office = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(office.waitForExistence(timeout: 5))
        office.tap()
        XCTAssertTrue(app.staticTexts["到访记录"].waitForExistence(timeout: 5))
        let preview = app.buttons["place-map-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.28)).tap()
        XCTAssertTrue(app.buttons["返回地点"].waitForExistence(timeout: 5))
        app.buttons["返回地点"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testPlaceVisitShowsOriginalVoiceWithoutTranscript() {
        let app = launch(fixture: "unreadable-stop-voice")
        app.tabBars.buttons["地点"].tap()
        app.buttons["all-place-visits"].tap()
        let home = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "测试之家")).firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 5), app.debugDescription)
        home.tap()
        XCTAssertTrue(app.staticTexts["停留原声"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testPlaceVisitShowsPhotoTakenAfterMidnight() {
        let app = launch(fixture: "overnight-place-photo")
        app.tabBars.buttons["地点"].tap()
        app.buttons["all-place-visits"].tap()
        let place = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "测试过夜地点")).firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 5), app.debugDescription)
        place.tap()
        XCTAssertTrue(app.navigationBars["测试过夜地点"].waitForExistence(timeout: 5), app.debugDescription)
        let row = app.buttons.matching(identifier: "place-visit")
            .matching(NSPredicate(format: "label CONTAINS %@", "到访照片")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testEditingPlaceVisitKeepsOtherDaysPhotoPreview() {
        let app = launch(fixture: "place-visit-previews")
        app.tabBars.buttons["地点"].tap()
        app.buttons["all-place-visits"].tap()
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch.tap()
        let rows = app.buttons.matching(identifier: "place-visit")
        func visit(_ note: String) -> XCUIElement {
            rows.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", note, "到访照片")).firstMatch
        }
        let unchanged = visit("First office note")
        let editable = visit("Second office note")
        XCTAssertTrue(unchanged.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(editable.waitForExistence(timeout: 5), app.debugDescription)
        editable.tap()
        let note = app.buttons.matching(identifier: "entry-note").firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app), app.debugDescription)
        note.tap()
        let input = app.textViews["这次记录的一句话"]
        input.tap()
        input.typeText(" updated ")
        app.buttons["保存"].tap()
        app.navigationBars.buttons["测试办公室"].tap()
        XCTAssertTrue(unchanged.exists, app.debugDescription)
        XCTAssertTrue(visit("updated").waitForExistence(timeout: 5), app.debugDescription)
    }

    func testPreviousVisitOpensSourceFromToday() {
        let app = launch(fixture: "day")
        openTodayMap(app)
        let office = app.buttons.matching(identifier: "today-stop")
            .matching(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        scrollTo(office, in: app)
        XCTAssertFalse(office.isSelected)
        let last = app.buttons.matching(identifier: "visit-memory")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "上次", "09:17")).firstMatch
        XCTAssertTrue(revealTimelineControl(last, in: app), app.debugDescription)
        last.tap()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date()))!
        let id = "memory-source-\(Int(yesterday.timeIntervalSince1970))"
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: id).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        let selected = app.buttons.matching(identifier: "timeline-entry").matching(NSPredicate(format: "isSelected == true")).firstMatch
        XCTAssertTrue(selected.label.contains("测试办公室"))
    }

    func testFirstVisitIsShownWithoutOpeningAnotherCopyOfTheDay() {
        let app = launch(fixture: "day")
        app.tabBars.buttons["回顾"].tap()
        let yesterdayRow = app.buttons.matching(identifier: "review-day").element(boundBy: 1)
        XCTAssertTrue(yesterdayRow.waitForExistence(timeout: 5))
        yesterdayRow.tap()
        let office = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND NOT (label CONTAINS %@)", "测试办公室", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(office, in: app), app.debugDescription)
        office.tap()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date()))!
        let source = app.descendants(matching: .any).matching(identifier: "memory-source-\(Int(yesterday.timeIntervalSince1970))").firstMatch
        XCTAssertFalse(source.exists)
        let first = app.descendants(matching: .any).matching(identifier: "first-visit-memory").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["first-visit-memory"].exists)
        XCTAssertFalse(source.exists)
        XCTAssertTrue(office.isSelected)
    }

    func testShortDrawerDragDoesNotCountAsTap() {
        let app = launch(fixture: "day")
        openTodayMap(app)
        let drawer = app.buttons["today-drawer"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 5))
        let handle = drawer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        handle.press(forDuration: 0.1, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: -16)))
        XCTAssertEqual(drawer.value as? String, "半屏")
        drawer.tap()
        XCTAssertEqual(drawer.value as? String, "全屏")
    }

    func testTodayDrawerCanDragFromRecordingStatus() {
        let app = launch(fixture: "day")
        openTodayMap(app)
        let drawer = app.buttons["today-drawer"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 5))
        let status = app.staticTexts["可以开始记录"]
        XCTAssertTrue(status.isHittable)
        let start = status.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: -235))
        start.press(forDuration: 0.15, thenDragTo: end)
        XCTAssertEqual(drawer.value as? String, "全屏", app.debugDescription)
    }

    func testTodayShowsStopsAndOpensSelectedEntry() {
        let app = launch(fixture: "day")
        openTodayMap(app)
        let drawer = app.buttons["today-drawer"]
        XCTAssertEqual(drawer.value as? String, "半屏")
        drawer.tap()
        XCTAssertEqual(drawer.value as? String, "全屏")
        let leg = app.buttons.matching(identifier: "today-entry").firstMatch
        // The drawer reports its target before the spring and photo rows settle.
        var previousFrame = CGRect.zero
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard leg.isHittable else { return false }
            let frame = leg.frame
            defer { previousFrame = frame }
            return !frame.isEmpty && previousFrame == frame
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 8), .completed)
        leg.tap()
        XCTAssertTrue(app.buttons["显示全天"].waitForExistence(timeout: 5))
        XCTAssertEqual(drawer.value as? String, "半屏")
        app.buttons["显示全天"].tap()
        drawer.tap()
        drawer.tap()
        XCTAssertEqual(drawer.value as? String, "收起")
        XCTAssertTrue(app.buttons["开始记录"].isHittable)
        let homePin = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "测试之家", "次停留")).firstMatch
        XCTAssertTrue(homePin.waitForExistence(timeout: 5))
        homePin.tap()
        let choice = app.buttons.matching(identifier: "map-visit-option").firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
        // Some system presentations dismiss on a tap outside the options.
        if app.buttons["取消"].exists {
            app.buttons["取消"].tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.18)).tap()
        }
        XCTAssertTrue(choice.waitForNonExistence(timeout: 5))
        XCTAssertEqual(drawer.value as? String, "收起")
        let officePin = app.buttons.matching(identifier: "stay-marker").matching(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(officePin.waitForExistence(timeout: 5))
        officePin.tap()
        XCTAssertEqual(drawer.value as? String, "半屏")
        XCTAssertFalse(choice.exists)
        let selectedStop = app.buttons.matching(identifier: "today-stop")
            .matching(NSPredicate(format: "isSelected == true AND label CONTAINS %@", "测试办公室")).firstMatch
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in selectedStop.isHittable }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)

    }

    func testTimelineDisplaysRecordingBreak() {
        let app = launch(fixture: "interrupted-day")
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        expandGap(in: app)
        XCTAssertTrue(revealTimelineControl(app.buttons["edit-timeline-gap"].firstMatch, in: app))
    }

    func testHistoricalGapAccountSurvivesRelaunch() {
        let app = launch(fixture: "auto-history-gap")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let edit = app.buttons["edit-timeline-gap"].firstMatch
        expandGap(in: app)
        XCTAssertTrue(revealTimelineControl(edit, in: app))
        edit.tap()
        let place = app.textFields["地点名称"]
        XCTAssertTrue(place.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["保存"].isEnabled)
        place.tap()
        place.typeText("Garden")
        let detail = app.descendants(matching: .any).matching(identifier: "gap-details").firstMatch
        detail.tap()
        detail.typeText("Walked there and back")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["Garden"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("Garden")
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        result.tap()
        XCTAssertTrue(place.waitForExistence(timeout: 5))
        XCTAssertEqual(place.value as? String, "Garden")
        XCTAssertEqual(detail.value as? String, "Walked there and back")
        place.tap()
        place.typeText(" Gate")
        app.buttons["保存"].tap()
        let edited = app.buttons.matching(identifier: "memory-search-result")
            .matching(NSPredicate(format: "label CONTAINS %@", "Garden Gate")).firstMatch
        XCTAssertTrue(edited.waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "open-journal").firstMatch.tap()
        let gapNote = app.staticTexts["Garden Gate · Walked there and back"]
        XCTAssertTrue(gapNote.waitForExistence(timeout: 8))
        let firstTrip = app.staticTexts.matching(identifier: "journal-entry-title").firstMatch
        XCTAssertTrue(firstTrip.exists)
        XCTAssertLessThan(firstTrip.frame.maxY, gapNote.frame.minY)
        app.buttons["编辑日记"].tap()
        let clear = app.buttons["清空选择"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        let hint = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "轨迹空档中的手动补记")).firstMatch
        XCTAssertTrue(hint.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["取消"].tap()
        app.buttons["完成"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        expandGap(in: app)
        XCTAssertTrue(revealTimelineControl(edit, in: app))
        edit.tap()
        XCTAssertEqual(place.value as? String, "Garden Gate")
        XCTAssertEqual(detail.value as? String, "Walked there and back")
        app.buttons["移除补记"].tap()
        app.buttons["确认移除"].tap()
        XCTAssertTrue(app.buttons.matching(identifier: "timeline-gap").firstMatch.waitForExistence(timeout: 5))
    }

    func testGapOnlyDayCanShareJournal() {
        let app = launch(fixture: "auto-history-gap-only")
        app.tabBars.buttons["回顾"].tap()
        let gapDay = app.buttons.matching(identifier: "review-day")
            .matching(NSPredicate(format: "label CONTAINS %@", "手动补记")).firstMatch
        scrollTo(gapDay, in: app)
        XCTAssertTrue(gapDay.isHittable, app.debugDescription)
        gapDay.tap()
        let journal = app.buttons["open-journal"].firstMatch
        XCTAssertTrue(journal.waitForExistence(timeout: 5))
        journal.tap()
        XCTAssertTrue(app.staticTexts["Garden · Walked there and back"].waitForExistence(timeout: 8))
        let share = app.buttons["分享日记"]
        XCTAssertTrue(share.isEnabled)
        share.tap()
        XCTAssertTrue(app.images["日记长图"].waitForExistence(timeout: 15))
    }

    func testGapOnlyDayOpensEditorDirectly() {
        let app = launch(fixture: "auto-history-unsaved-gap-only", largeType: true)
        app.tabBars.buttons["回顾"].tap()
        let edit = app.buttons["history-gap-edit"].firstMatch
        scrollTo(edit, in: app)
        XCTAssertTrue(edit.isHittable, app.debugDescription)
        edit.tap()
        XCTAssertTrue(app.textFields["地点名称"].waitForExistence(timeout: 8))
    }

    func testHistoryJournalTreatsUnsavedGapAsEmpty() {
        let app = launch(fixture: "auto-history-unsaved-gap-only", locale: "en_US")
        app.tabBars.buttons["回顾"].tap()
        let calendar = Calendar.current
        let date = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: .now))!
        let label = date.formatted(.dateTime.year().month().day().locale(Locale(identifier: "en_US")))
        let journal = app.buttons.matching(identifier: "open-journal")
            .matching(NSPredicate(format: "value == %@", label)).firstMatch
        scrollTo(journal, in: app)
        XCTAssertTrue(journal.isHittable, app.debugDescription)
        journal.tap()
        XCTAssertTrue(app.staticTexts["这一天的日记还是空白"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["分享日记"].exists)
    }

    func testJournalKeepsCoffeeAliasAndRecognizesHomeName() {
        let app = launch(fixture: "journal-home-alias")
        openTodayJournal(app)
        let titles = app.staticTexts.matching(identifier: "journal-entry-title")
        let cafe = titles.matching(NSPredicate(format: "label == %@", "楼下咖啡馆")).firstMatch
        scrollTo(cafe, in: app)
        XCTAssertTrue(cafe.exists, app.debugDescription)
        let home = titles.matching(NSPredicate(format: "label CONTAINS %@", "回到家")).firstMatch
        scrollTo(home, in: app)
        XCTAssertTrue(home.exists, app.debugDescription)
    }

    func testDailyMapAndTimelineSelection() {
        let app = launch(fixture: "mainland-day")
        app.tabBars.buttons["回顾"].tap()
        let day = app.descendants(matching: .any).matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 10))
        day.tap()
        XCTAssertTrue(app.descendants(matching: .any)["day-metrics"].firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        let preview = app.descendants(matching: .any).matching(identifier: "day-map-preview").firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertGreaterThan(preview.frame.height, 160)
        XCTAssertTrue(app.buttons["展开地图"].isHittable)
        let previewStop = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(previewStop.waitForExistence(timeout: 5), app.debugDescription)
        previewStop.tap()
        XCTAssertFalse(app.navigationBars["当天地图"].exists)
        let reset = app.buttons["显示全天"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        let office = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND NOT (label CONTAINS %@)", "测试办公室", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(office, in: app), app.debugDescription)
        XCTAssertTrue(office.isSelected)
        let chosen = office.label

        app.buttons["展开地图"].tap()
        XCTAssertTrue(app.navigationBars["当天地图"].waitForExistence(timeout: 5))
        let mapCard = app.scrollViews["map-entry-card"]
        XCTAssertEqual(mapCard.buttons.matching(identifier: "timeline-entry").firstMatch.label, chosen)
        let editName = mapCard.buttons["编辑地名"]
        if !editName.isHittable { mapCard.swipeUp() }
        XCTAssertTrue(editName.isHittable, app.debugDescription)
        editName.tap()
        XCTAssertTrue(app.buttons["保存"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["当天地图"].waitForExistence(timeout: 5))
        app.buttons["返回时间线"].tap()
        XCTAssertTrue(office.isSelected, app.debugDescription)
        reset.tap()
        XCTAssertFalse(reset.exists)
        preview.swipeDown()
        XCTAssertFalse(app.navigationBars["当天地图"].exists)
    }

    func testPreviewLetsYouChooseARepeatedStopWithoutLeavingTimeline() {
        let app = launch(fixture: "mainland-day")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let group = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@", "测试之家")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5), app.debugDescription)
        group.tap()
        let visit = app.buttons.matching(identifier: "map-visit-option")
            .matching(NSPredicate(format: "label CONTAINS %@", "08:35")).firstMatch
        XCTAssertTrue(visit.waitForExistence(timeout: 5))
        visit.tap()
        XCTAssertFalse(app.navigationBars["当天地图"].exists)
        let card = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label BEGINSWITH %@ AND NOT label CONTAINS %@",
                                  "08:35", "测试之家", "→")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertTrue(card.isSelected, app.debugDescription)
    }

    func testAdjacentDaysAndTodaySettings() {
        let app = launch(fixture: "day")
        let settings = app.buttons["设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["今天"].tap()

        app.tabBars.buttons["回顾"].tap()
        let journal = app.buttons.matching(identifier: "open-journal").firstMatch
        XCTAssertTrue(journal.waitForExistence(timeout: 5))
        let days = app.buttons.matching(identifier: "review-day")
        XCTAssertTrue(days.firstMatch.waitForExistence(timeout: 5))
        days.firstMatch.tap()
        let previous = app.buttons["前一天"]
        let next = app.buttons["后一天"]
        XCTAssertTrue(previous.waitForExistence(timeout: 5))
        previous.tap()
        XCTAssertTrue(next.isEnabled)
        previous.tap()
        XCTAssertTrue(app.staticTexts["这一天没有行程"].waitForExistence(timeout: 5))
        app.buttons["open-journal"].tap()
        XCTAssertTrue(app.staticTexts["这一天的日记还是空白"].waitForExistence(timeout: 5))
        app.navigationBars["当日日记"].buttons["完成"].tap()
        next.tap()
        XCTAssertTrue(app.descendants(matching: .any)["day-metrics"].firstMatch.waitForExistence(timeout: 5))
    }

    func testHistoryShortcutsAndDayCardAtAccessibilitySize() {
        let app = launch(fixture: "day", largeType: true)
        XCTAssertEqual(app.tabBars.buttons.count, 5)
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.buttons["上一月"].waitForExistence(timeout: 5))
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        scrollTo(day, in: app)
        XCTAssertTrue(day.isHittable, app.debugDescription)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "History on iPhone SE with accessibility text"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        day.tap()
        XCTAssertTrue(app.buttons["展开地图"].waitForExistence(timeout: 5))
        let earlier = app.buttons["前一天"]
        XCTAssertTrue(revealTimelineControl(earlier, in: app), app.debugDescription)
        earlier.tap()
        XCTAssertTrue(app.buttons["后一天"].isEnabled)
    }

    func testPlaysStopAndPhotoVoiceFromTimeline() {
        let app = launch(fixture: "voice-day")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let memo = app.buttons["memo-play"].firstMatch
        XCTAssertTrue(revealTimelineControl(memo, in: app), app.debugDescription)
        memo.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "停止播放")).firstMatch.exists)
        memo.tap()
        let photoVoice = app.buttons["播放照片原声"].firstMatch
        XCTAssertTrue(revealTimelineControl(photoVoice, in: app))
        photoVoice.tap()
        XCTAssertTrue(app.buttons["停止照片原声"].firstMatch.exists)
        XCTAssertFalse(app.navigationBars["照片语音留言"].exists)
    }

    func testStopsOriginalVoiceWhenOpeningAndLeavingFullScreenMap() {
        let app = launch(fixture: "voice-day")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let stay = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@ AND NOT label CONTAINS %@",
                                  "测试之家", "08:00", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(stay, in: app))
        stay.tap()
        let play = app.buttons["memo-play"].firstMatch
        XCTAssertTrue(revealTimelineControl(play, in: app), app.debugDescription)
        play.tap()
        XCTAssertTrue(play.label.contains("停止播放"))
        app.buttons["展开地图"].tap()
        let fullScreenPlay = app.scrollViews["map-entry-card"].buttons["memo-play"].firstMatch
        XCTAssertTrue(fullScreenPlay.waitForExistence(timeout: 5))
        XCTAssertTrue(fullScreenPlay.label.contains("播放原声"))
        if !fullScreenPlay.isHittable { app.scrollViews["map-entry-card"].swipeUp() }
        fullScreenPlay.tap()
        XCTAssertTrue(fullScreenPlay.label.contains("停止播放"))
        app.buttons["返回时间线"].tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        XCTAssertTrue(play.label.contains("播放原声"))
    }

    func testFullScreenMapPresentsOneVoiceErrorAndKeepsNavigationLocal() {
        let app = launch(fixture: "unreadable-stop-voice")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let stay = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@ AND NOT label CONTAINS %@",
                                  "测试之家", "08:00", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(stay, in: app))
        stay.tap()
        app.buttons["展开地图"].tap()
        let card = app.scrollViews["map-entry-card"]
        let play = card.buttons["memo-play"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        if !play.isHittable { card.swipeUp() }
        play.tap()
        let error = app.alerts["语音播放"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        error.buttons["好"].tap()
        XCTAssertTrue(app.navigationBars["当天地图"].exists)
        app.buttons["返回时间线"].tap()
        XCTAssertFalse(error.exists)
    }

    func testSelectedStopActionsFitAtLargestAccessibilitySize() {
        let app = launch(fixture: "day", largeType: true)
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.buttons["上一月"].waitForExistence(timeout: 5))
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        scrollTo(day, in: app)
        XCTAssertTrue(day.isHittable, app.debugDescription)
        day.tap()
        let office = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(office.waitForExistence(timeout: 5), app.debugDescription)
        office.tap()
        let voice = app.buttons["录制原声"].firstMatch
        XCTAssertTrue(revealTimelineControl(voice, in: app), app.debugDescription)
        let more = app.descendants(matching: .any).matching(identifier: "entry-more-actions").firstMatch
        for button in [voice, app.buttons["添加照片"].firstMatch, app.buttons["编辑地名"].firstMatch, more] {
            XCTAssertTrue(button.exists, app.debugDescription)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertLessThanOrEqual(button.frame.maxX, app.frame.maxX)
        }
        XCTAssertFalse(app.buttons["显示全天"].frame.intersects(app.buttons["展开地图"].frame))
    }

    func testFullScreenPreviousVisitOpensAfterClosingMap() {
        let app = launch(fixture: "day")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let office = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT label CONTAINS %@", "测试办公室", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(office, in: app))
        office.tap()
        app.buttons["展开地图"].tap()
        let card = app.scrollViews["map-entry-card"]
        let recall = card.buttons["visit-memory"].firstMatch
        XCTAssertTrue(recall.waitForExistence(timeout: 5))
        if !recall.isHittable { card.swipeUp() }
        recall.tap()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: .now))!
        let identifier = "memory-source-\(Int(yesterday.timeIntervalSince1970))"
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: identifier).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.navigationBars["当天地图"].exists)
    }

    func testCanEditOriginalVoiceReclassifiedAsTrip() {
        let app = launch(fixture: "voice-rebound")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let edit = app.buttons["编辑原声"]
        XCTAssertTrue(revealTimelineControl(edit, in: app), app.debugDescription)
        edit.tap()
        let transcript = app.descendants(matching: .any).matching(identifier: "photo-voice-transcript").firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(transcript.value as? String, "在停留地点录下的原声")
        app.buttons["移除留言"].tap()
        app.buttons["移除原声"].tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed, app.debugDescription)
    }

    private func dismissMemoryReadFailure(_ app: XCUIApplication) {
        let readError = app.alerts["暂时无法读取这一天的文字和照片"]
        XCTAssertTrue(readError.waitForExistence(timeout: 8))
        readError.buttons["关闭"].tap()
    }

    func testOpensSavedVoiceWhenTimelineMemoryReadFails() {
        let app = launch(fixture: "voice-day", failDayRead: true)
        dismissMemoryReadFailure(app)
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        dismissMemoryReadFailure(app)
        let stay = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@ AND NOT label CONTAINS %@",
                                  "测试之家", "08:00", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(stay, in: app), app.debugDescription)
        stay.tap()
        let record = app.buttons["录制原声"]
        XCTAssertTrue(revealTimelineControl(record, in: app), app.debugDescription)
        record.tap()
        XCTAssertTrue(app.buttons["photo-voice-dictate"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["photo-voice-dictate"].label, "重新录音")
        let transcript = app.descendants(matching: .any).matching(identifier: "photo-voice-transcript").firstMatch
        XCTAssertEqual(transcript.value as? String, "在停留地点录下的原声")
    }

    #if targetEnvironment(simulator)
    func testDictationFallbackPreservesTypedNote() {
        XCUIApplication().resetAuthorizationStatus(for: .microphone)
        let app = launch(fixture: "day")
        openTodayMap(app)
        app.buttons.matching(identifier: "today-entry").firstMatch.tap()
        let note = app.buttons.matching(identifier: "entry-note").firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app))
        note.tap()
        let input = app.textViews["这次记录的一句话"]
        input.tap()
        input.typeText("River")
        XCTAssertEqual(input.value as? String, "River")
        app.buttons["note-dictation"].tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.firstMatch.waitForExistence(timeout: 4) {
            let deny = springboard.alerts.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label == %@", "Don", "不允许")).firstMatch
            XCTAssertTrue(deny.exists)
            deny.tap()
        }
        let message = app.staticTexts["note-dictation-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 6))
        XCTAssertTrue(message.label.contains("离线") || message.label.contains("未获授权") || message.label.contains("无法使用麦克风"), message.label)
        XCTAssertTrue(input.waitForExistence(timeout: 4))
        XCTAssertEqual(input.value as? String, "River")
        input.tap()
        input.typeKey(.rightArrow, modifierFlags: .command)
        input.typeText(" walk")
        XCTAssertEqual(input.value as? String, "River walk")
        app.buttons["保存"].tap()
        XCTAssertTrue(note.label.contains("River walk"))
    }
    #endif

    #if targetEnvironment(simulator)
    func testMemorySearchWithoutIndex() {
        let app = launch(fixture: "photo-day", indexed: false)
        openSettings(app)
        let toggle = app.switches["memory-index-enabled"]
        scrollTo(toggle, in: app)
        XCTAssertEqual(toggle.value as? String, "0")
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("风停了")
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(result.label.contains("转过街角"))
        XCTAssertEqual(app.staticTexts["memory-search-method"].label, "记忆搜索 · 原始检索")
    }

    func testMiniCPMIsAnIsolatedDeviceOnlySetting() {
        let app = launch(fixture: "empty")
        openSettings(app)
        let link = app.buttons["MiniCPM5"]
        scrollTo(link, in: app)
        link.tap()
        XCTAssertTrue(app.navigationBars["MiniCPM5"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["请在配备 12 GB 或更多内存的 iPhone 上试用。"].exists)
        XCTAssertFalse(app.buttons["发送"].exists)
        XCTAssertFalse(app.buttons["从文件导入 GGUF 模型"].exists)
        app.navigationBars["MiniCPM5"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
    }

    func testSiriShortcutDiscovery() {
        let app = launch(fixture: "empty")
        openSettings(app)
        app.buttons["随记与 Siri 留言"].tap()
        XCTAssertTrue(app.staticTexts["「嘿 Siri，海马卷卷记录」"].waitForExistence(timeout: 5))
        app.buttons["Siri 没听懂？"].tap()
        let link = app.buttons["siri-shortcuts-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        XCTAssertTrue(shortcuts.wait(for: .runningForeground, timeout: 10))
        let action = shortcuts.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "海马卷卷记录")).firstMatch
        // Shortcuts may show its release notes on the first launch and drop the deep link.
        let releaseNotes = shortcuts.staticTexts.matching(
            NSPredicate(format: "label IN %@", ["“快捷指令”新功能", "What’s New in Shortcuts", "What's New in Shortcuts"])).firstMatch
        if releaseNotes.waitForExistence(timeout: 3) {
            shortcuts.buttons.matching(NSPredicate(format: "label IN %@", ["继续", "Continue"])).firstMatch.tap()
            if !action.waitForExistence(timeout: 3) {
                app.activate()
                link.tap()
                XCTAssertTrue(shortcuts.wait(for: .runningForeground, timeout: 10))
            }
        }
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        let question = shortcuts.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "海马卷卷提问")).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 8))
        let capture = XCTAttachment(screenshot: shortcuts.screenshot())
        capture.name = "海马卷卷快捷指令"
        capture.lifetime = .keepAlways
        add(capture)
        app.activate()
    }
    #endif

    func testSiriQuestionIntentAndConsent() {
        let app = launch(fixture: "siri-question")
        let completed = app.buttons.matching(identifier: "entry-note")
            .matching(NSPredicate(format: "label CONTAINS %@", "合成问答已完成")).firstMatch
        XCTAssertTrue(completed.waitForExistence(timeout: 12))
        openSettings(app)
        let consent = app.switches["siri-memory-questions"]
        XCTAssertTrue(consent.waitForExistence(timeout: 5))
        XCTAssertEqual(consent.value as? String, "0")
        consent.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(consent.value as? String, "1")
        app.buttons["随记与 Siri 留言"].tap()
        XCTAssertTrue(app.staticTexts["「嘿 Siri，海马卷卷记录」"].waitForExistence(timeout: 5))
    }

    func testSiriMemoryOnActiveTrip() {
        let app = launch(fixture: "siri-trip")
        let spoken = app.buttons.matching(identifier: "entry-note").matching(
            NSPredicate(format: "label CONTAINS %@", "河边的花开了")).firstMatch
        XCTAssertTrue(spoken.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "entry-note").count, 1)
        openSettings(app)
        app.buttons["随记与 Siri 留言"].tap()
        let saved = app.buttons["siri-memory"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(saved.label.contains("合成河畔"), saved.label)
        XCTAssertTrue(saved.label.contains("河边的花开了"))
    }

    func testSiriNotesStayTogetherAtHome() {
        let app = launch(fixture: "siri-home")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let group = app.buttons["continuous-home-stay"]
        XCTAssertTrue(revealTimelineControl(group, in: app))
        XCTAssertTrue(group.label.contains("家"))
        XCTAssertEqual(group.value as? String, "已收起")
        XCTAssertEqual(app.buttons.matching(identifier: "continuous-home-stay").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "timeline-entry").count, 0)
        let notes = app.buttons.matching(identifier: "entry-note")
        XCTAssertEqual(notes.count, 2)
        let early = notes.element(boundBy: 0).label
        let late = notes.element(boundBy: 1).label
        XCTAssertTrue(early.contains("阳台浇花") && early.contains("12:25"), early)
        XCTAssertTrue(late.contains("午后读书") && late.contains("13:23"), late)
        XCTAssertTrue(revealTimelineControl(notes.element(boundBy: 1), in: app))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Synthetic home with two Siri notes"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        group.tap()
        let part = app.buttons.matching(identifier: "timeline-entry").firstMatch
        XCTAssertTrue(part.waitForExistence(timeout: 5))
        XCTAssertEqual(notes.count, 2)
        XCTAssertLessThan(notes.element(boundBy: 1).frame.midY, part.frame.midY)
    }

    func testSiriOnlyDayInTodayAndHistory() {
        let app = launch(fixture: "siri-unlocated")
        let note = app.buttons["entry-note"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        XCTAssertTrue(note.label.contains("河边的花开了"))
        XCTAssertFalse(app.staticTexts["today-metrics"].exists)
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons["review-day"]
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        XCTAssertTrue(day.label.contains("河边的花开了"))
        XCTAssertTrue(app.staticTexts["已记录 0 天"].exists)
        let calendarDay = app.buttons.matching(NSPredicate(format: "value == %@", "有 Siri 留言")).firstMatch
        XCTAssertTrue(calendarDay.exists)
        calendarDay.tap()
        XCTAssertTrue(revealTimelineControl(note, in: app))
        note.tap()
        let field = app.textViews["这次记录的一句话"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(" Spring")
        app.buttons["保存"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertTrue(note.label.contains("Spring"), note.label)
        app.tabBars.buttons["今天"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertTrue(note.label.contains("Spring"), note.label)
    }

    func testIndexedSiriHideRestoreAndDelete() {
        checkSiriHideRestoreAndDelete(indexed: true)
    }

    func testSiriHideRestoreAndDelete() {
        checkSiriHideRestoreAndDelete(indexed: false)
    }

    private func checkSiriHideRestoreAndDelete(indexed: Bool) {
        let app = launch(fixture: "siri-unlocated", indexed: indexed)
        let row = app.buttons["entry-note"]
        let menu = app.buttons["siri-note-options"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        menu.tap()
        app.buttons["隐藏留言"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        let hidden = app.buttons["hidden-siri-notes"]
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        hidden.tap()
        XCTAssertTrue(app.staticTexts["河边的花开了"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        XCTAssertFalse(row.exists)
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.staticTexts["还没有记录"].waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("河边")
        XCTAssertTrue(app.staticTexts["没有找到记忆"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        openSettings(app)
        app.buttons["随记与 Siri 留言"].tap()
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["siri-memory"].exists)
        hidden.tap()
        XCTAssertTrue(app.staticTexts["河边的花开了"].waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["恢复显示"].tap()
        XCTAssertTrue(app.staticTexts["没有隐藏的留言"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["siri-memory"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        app.navigationBars.buttons["今天"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["删除留言"].tap()
        app.alerts.buttons["取消"].tap()
        XCTAssertTrue(row.exists)
        menu.tap()
        app.buttons["删除留言"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertFalse(hidden.exists)
    }

    func testSiriHiddenNoteDoesNotAppearInJournal() {
        let app = launch(fixture: "siri-trip")
        let menu = app.buttons["siri-note-options"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        let journal = app.buttons["open-journal"].firstMatch
        journal.tap()
        let text = app.staticTexts["河边的花开了"]
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        app.buttons["完成"].tap()
        menu.tap()
        app.buttons["隐藏留言"].tap()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        journal.tap()
        XCTAssertTrue(app.staticTexts["journal-entry-title"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(text.exists)
    }

    func testSiriHiddenAtHomeAfterRelaunch() {
        let app = launch(fixture: "siri-home")
        func openDay() {
            app.tabBars.buttons["回顾"].tap()
            let day = app.buttons["review-day"]
            XCTAssertTrue(day.waitForExistence(timeout: 8))
            day.tap()
        }
        openDay()
        let firstMenu = app.buttons.matching(identifier: "siri-note-options").firstMatch
        XCTAssertTrue(revealTimelineControl(firstMenu, in: app))
        firstMenu.tap()
        app.buttons["隐藏留言"].tap()
        let hidden = app.buttons["hidden-siri-notes"]
        XCTAssertTrue(hidden.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openDay()
        XCTAssertTrue(revealTimelineControl(hidden, in: app))
        XCTAssertEqual(app.buttons.matching(identifier: "continuous-home-stay").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "entry-note").count, 1)
        XCTAssertTrue(app.buttons["entry-note"].label.contains("午后读书"))
        hidden.tap()
        let list = app.scrollViews["hidden-siri-list"]
        XCTAssertTrue(list.staticTexts["阳台浇花"].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Synthetic hidden Siri notes"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertFalse(list.staticTexts["午后读书"].exists)
        list.buttons["siri-note-options"].tap()
        app.buttons["删除留言"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(list.staticTexts["阳台浇花"].waitForNonExistence(timeout: 5))
        if list.exists {
            XCTAssertTrue(list.staticTexts["没有隐藏的留言"].exists)
            app.buttons["完成"].tap()
        }
        XCTAssertTrue(hidden.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["entry-note"].label.contains("午后读书"))
    }

    func testSiriMemoryWithoutLocation() {
        let app = launch(fixture: "siri-unlocated")
        openSettings(app)
        app.buttons["随记与 Siri 留言"].tap()
        let saved = app.buttons["siri-memory"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(saved.label.contains("未记录位置"))
        saved.tap()
        let field = app.textViews["这次记录的一句话"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "河边的花开了")
        field.tap()
        field.typeText(" Spring")
        app.buttons["保存"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(saved.label.contains("Spring"), saved.label)
        saved.tap()
        app.buttons["清空"].tap()
        app.buttons["保存"].tap()
        app.alerts.buttons["删除"].tap()
        XCTAssertTrue(app.staticTexts["还没有留言"].waitForExistence(timeout: 5))
    }

    func testSiriOnlyDaySearch() {
        let app = launch(fixture: "siri-unlocated")
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("河边")
        let result = app.buttons["memory-search-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.label.contains("Siri 留言"))
        result.tap()
        let note = app.buttons["entry-note"]
        XCTAssertTrue(revealTimelineControl(note, in: app))
        XCTAssertTrue(note.label.contains("河边的花开了"))
    }

    func testCurrentAndLegacyTripNotes() {
        let app = launch(fixture: "legacy-trip-content")
        openTodayMap(app)
        app.buttons.matching(identifier: "today-stop").firstMatch.tap()
        let note = app.buttons.matching(identifier: "entry-note").firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app))
        XCTAssertTrue(note.label.contains("新版停留留言"))
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        app.buttons["当天选项"].tap()
        let legacy = app.buttons["早期保存的留言与照片"]
        XCTAssertTrue(legacy.waitForExistence(timeout: 5))
        legacy.tap()
        let trip = app.buttons.matching(identifier: "timeline-entry").firstMatch
        XCTAssertTrue(revealTimelineControl(trip, in: app))
        trip.tap()
        XCTAssertTrue(revealTimelineControl(note, in: app))
        XCTAssertTrue(note.label.contains("旧版行程留言"))
    }

    func testEditingAfterDayReadFailurePreservesTheNoteAndDraft() {
        let app = launch(fixture: "photo-day", failDayRead: true)
        // Today loads memories before the user opens the map. Handle its alert
        // explicitly, before XCTest treats it as an interruption.
        dismissMemoryReadFailure(app)
        openTodayMap(app)
        let entry = app.buttons.matching(identifier: "today-entry").firstMatch
        entry.tap()
        let note = app.buttons.matching(identifier: "entry-note").firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app))
        note.tap()
        let editor = app.textViews["这次记录的一句话"]
        XCTAssertEqual(editor.value as? String, "未发布的草稿")
        app.buttons["关闭"].tap()

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "LIFEMEM_UI_TEST_FAIL_DAY_READ")
        app.launch()
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        scrollTo(note, in: app)
        XCTAssertTrue(note.isHittable, app.debugDescription)
        XCTAssertTrue(note.label.contains("窗外的树影"))
        note.tap()
        XCTAssertEqual(editor.value as? String, "未发布的草稿")
    }

    func testNoteDraftAndSave() {
        let app = launch(fixture: "day")
        openTodayMap(app)
        app.buttons.matching(identifier: "today-entry").firstMatch.tap()
        let note = app.buttons.matching(identifier: "entry-note").firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app))
        note.tap()
        let input = app.textViews["这次记录的一句话"]
        input.tap()
        input.typeText("River walk")
        app.buttons["关闭"].tap()
        XCTAssertTrue(note.label.contains("草稿"))
        note.tap()
        XCTAssertEqual(input.value as? String, "River walk")
        app.buttons["保存"].tap()
        XCTAssertTrue(note.label.contains("River walk"))
    }

    func testNoteDraftFlushesWhenEnteringBackground() {
        let app = launch(fixture: "day")
        openTodayMap(app)
        let entry = app.buttons.matching(identifier: "today-entry").firstMatch
        entry.tap()
        let note = app.buttons.matching(identifier: "entry-note").firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app))
        note.tap()
        let field = app.textViews["这次记录的一句话"]
        field.tap()
        field.typeText("last word")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.terminate()
        app.launch()
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        let draft = app.buttons["继续编辑草稿"].firstMatch
        scrollTo(draft, in: app)
        XCTAssertTrue(draft.isHittable, app.debugDescription)
        draft.tap()
        XCTAssertEqual(field.value as? String, "last word")
        app.buttons["保存"].tap()
        XCTAssertTrue(note.label.contains("last word"))
    }

    func testMoreIndexedMemories() {
        let app = launch(fixture: "memory-pages", indexed: true)
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("书架")
        let indexed = app.buttons.matching(identifier: "memory-search-result")
            .matching(NSPredicate(format: "value == %@", "索引")).firstMatch
        XCTAssertTrue(indexed.waitForExistence(timeout: 10))
        let more = app.buttons["memory-search-more"]
        for _ in 0..<8 {
            if more.isHittable { break }
            app.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(more.isHittable)
        more.tap()
        let last = app.buttons.matching(identifier: "memory-search-result")
            .matching(NSPredicate(format: "label CONTAINS %@", "书架第21排")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertFalse(more.exists)
        last.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "entry-note").firstMatch.waitForExistence(timeout: 8))
    }

    func testAskMemoryAndOpenSource() {
        let app = launch(fixture: "photo-day", indexed: true)
        app.tabBars.buttons["回顾"].tap()
        let ask = app.buttons["memory-ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 8))
        ask.tap()
        let field = app.textViews["memory-question-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["memory-question-dictate"].label, "说一句")
        app.buttons["键盘输入"].tap()
        field.typeText("我在哪里说过风停了")
        let submit = app.buttons["memory-question-submit"]
        XCTAssertFalse(app.staticTexts["memory-question-answer"].exists)
        submit.tap()
        XCTAssertTrue(app.staticTexts["memory-question-answer"].waitForExistence(timeout: 8))
        let result = app.buttons.matching(identifier: "memory-question-record").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 4))
        XCTAssertTrue(result.label.contains("转过街角"))
        result.tap()
        let selected = app.buttons.matching(identifier: "timeline-entry").matching(NSPredicate(format: "selected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
    }

    func testAskMemoryVoiceShortcutAndKeyboard() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        let mic = app.buttons["memory-ask-voice"]
        XCTAssertTrue(mic.waitForExistence(timeout: 8))
        mic.tap()
        let keyboard = app.buttons["键盘输入"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        let button = app.buttons["memory-question-dictate"]
        XCTAssertTrue(button.label != "说一句" || app.staticTexts["note-dictation-message"].waitForExistence(timeout: 5))
        keyboard.tap()
        let field = app.textViews["memory-question-field"]
        field.typeText("我在哪里说过风停了")
        XCTAssertTrue(app.buttons["memory-question-submit"].isEnabled)
        XCTAssertFalse(app.staticTexts["memory-question-answer"].exists)
        app.buttons["关闭"].tap()
        XCTAssertTrue(mic.waitForExistence(timeout: 5))
        app.buttons["memory-ask"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse((field.value as? String ?? "").contains("风停了"))
    }

    func testAskMemoryInSearchScope() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        app.buttons["memory-scope-places"].tap()
        let place = app.buttons.matching(identifier: "memory-scope-place").firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 5))
        place.tap()
        app.buttons["完成"].firstMatch.tap()
        app.buttons["memory-ask-search"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "memory-question-field").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("去了几次")
        app.buttons["memory-question-submit"].tap()
        let answer = app.staticTexts["memory-question-answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 6))
        XCTAssertTrue(answer.label.contains("次到访记录"))
        app.buttons["memory-question-clear"].tap()
        XCTAssertFalse(answer.exists)
        app.buttons["memory-question-submit"].tap()
        XCTAssertTrue(app.staticTexts["memory-question-status"].waitForExistence(timeout: 4))
    }

    func testIndexedMemoryAndPlaceScope() {
        let app = launch(fixture: "photo-day", indexed: true)
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("风停了")
        let indexed = app.buttons.matching(identifier: "memory-search-result")
            .matching(NSPredicate(format: "value == %@", "索引")).firstMatch
        XCTAssertTrue(indexed.waitForExistence(timeout: 10))
        XCTAssertTrue(indexed.label.contains("转过街角"))
        search.buttons.firstMatch.tap()
        app.buttons["memory-scope-places"].tap()
        let place = app.buttons.matching(identifier: "memory-scope-place").firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 5))
        place.tap()
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "memory-visit-stats")
            .firstMatch.waitForExistence(timeout: 6))
    }

    func testSearchPublishedNoteAndTranscriptText() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("树影")
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.label.contains("窗外的树影"))
        search.buttons.firstMatch.tap()
        search.typeText("风停了")
        let voice = app.buttons.matching(identifier: "memory-search-result")
            .matching(NSPredicate(format: "label CONTAINS %@", "转过街角")).firstMatch
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        search.buttons.firstMatch.tap()
        search.typeText("未发布的草稿")
        XCTAssertTrue(app.staticTexts["没有找到记忆"].waitForExistence(timeout: 5))
    }

    func testIndexedSearchAfterPublishingAnEdit() {
        checkReturningToSearchAfterPublishingAnEdit(indexed: true)
    }

    func testReturningToSearchAfterPublishingAnEdit() {
        checkReturningToSearchAfterPublishingAnEdit(indexed: false)
    }

    private func checkReturningToSearchAfterPublishingAnEdit(indexed: Bool) {
        let app = launch(fixture: "photo-day", indexed: indexed)
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("树影")
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        let note = app.buttons.matching(identifier: "entry-note").matching(NSPredicate(format: "label CONTAINS %@", "树影")).firstMatch
        XCTAssertTrue(revealTimelineControl(note, in: app))
        note.tap()
        XCTAssertEqual(app.textViews["这次记录的一句话"].value as? String, "未发布的草稿")
        app.buttons["保存"].tap()
        app.navigationBars.buttons["回顾"].tap()
        XCTAssertTrue(app.staticTexts["没有找到记忆"].waitForExistence(timeout: 5))
    }

    func testSearchPhotoVoiceAndOpenMatchingEntry() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        app.searchFields.firstMatch.tap()
        app.buttons["有语音"].tap()
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue(result.label.contains("转过街角"))
        result.tap()
        let selected = app.buttons.matching(identifier: "timeline-entry").matching(NSPredicate(format: "selected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        XCTAssertTrue(revealTimelineControl(app.buttons.matching(identifier: "entry-note").firstMatch, in: app))
        XCTAssertTrue(app.buttons.matching(identifier: "entry-note").allElementsBoundByIndex.contains { $0.label.contains("树影") })
    }

    func testJournalSelectionPersistsAndRestrictsSharing() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        app.buttons["open-journal"].tap()
        app.buttons["编辑日记"].tap()
        app.buttons["清空选择"].tap()
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["日记里还没有行程"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["分享日记"].isEnabled)
        app.buttons["选择行程"].tap()
        let home = app.buttons.matching(identifier: "journal-pick-entry").firstMatch
        home.tap()
        app.buttons["保存"].tap()
        app.terminate()
        app.launch()
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        app.buttons["open-journal"].tap()
        let entries = app.staticTexts.matching(identifier: "journal-entry-title")
        XCTAssertTrue(entries.firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries.firstMatch.label.hasSuffix("测试之家"))
        app.buttons["分享日记"].tap()
        let share = app.buttons["journal-system-share"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: share)
        waitForExpectations(timeout: 15)
        XCTAssertTrue(app.buttons["视频"].exists)
        XCTAssertFalse(app.staticTexts["journal-voice-hint"].exists)
        XCTAssertTrue(app.images["日记长图"].exists)
        app.buttons["视频"].tap()
        expectation(for: NSPredicate(format: "enabled == true AND label == %@", "分享视频"), evaluatedWith: share)
        waitForExpectations(timeout: 45)
        XCTAssertFalse(app.staticTexts["journal-voice-hint"].exists)
        share.tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 8), app.debugDescription)
    }

    // Today can briefly display a read-only preview while its archive loads.
    private func openTodayJournal(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let journal = app.buttons["open-journal"]
        XCTAssertTrue(journal.wait(for: \.isEnabled, toEqual: true, timeout: 10), file: file, line: line)
        journal.tap()
        XCTAssertTrue(app.navigationBars["当日日记"].waitForExistence(timeout: 8), file: file, line: line)
    }

    func testDisjointJournalMapKeepsEndpointsAndSelectedVoice() {
        let app = launch(fixture: "journal-three-trips")
        openTodayJournal(app)
        app.buttons["编辑日记"].tap()
        app.buttons["清空选择"].tap()
        let choices = app.buttons.matching(identifier: "journal-pick-entry")
        for (from, to) in [("书店", "球馆"), ("公园", "咖啡馆")] {
            let entry = choices.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", from, to)).firstMatch
            scrollTo(entry, in: app)
            entry.tap()
        }
        app.buttons["保存"].tap()
        app.buttons["分享日记"].tap()
        let map = app.images["日记长图"]
        XCTAssertTrue(map.waitForExistence(timeout: 20))
        let selection = "2 段行程，书店，球馆，公园，咖啡馆，1 段原声"
        XCTAssertEqual(map.value as? String, selection)
        app.buttons["多张图片"].tap()
        let page = app.images["日记第 1 张"]
        XCTAssertTrue(page.waitForExistence(timeout: 20))
        XCTAssertEqual(page.value as? String, selection)
        app.buttons["视频"].tap()
        let send = app.buttons["journal-system-share"]
        expectation(for: NSPredicate(format: "enabled == true AND label == %@", "分享视频"), evaluatedWith: send)
        waitForExpectations(timeout: 75)
        XCTAssertEqual(app.staticTexts["journal-voice-hint"].label, "视频含原声")

    }

    func testDamagedJournalCanBeRebuiltFromEmptySelection() {
        let app = launch(fixture: "damaged-journal")
        openTodayJournal(app)
        let repair = app.buttons["重新选择行程"]
        XCTAssertTrue(repair.waitForExistence(timeout: 5))
        repair.tap()
        XCTAssertTrue(app.buttons["全选"].exists)
        app.buttons["取消"].tap()
        repair.tap()
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["日记里还没有行程"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["分享日记"].isEnabled)
    }

    func testJournalSharesSingleCard() {
        let app = launch(fixture: "photo-day")
        openTodayJournal(app)
        app.buttons["编辑日记"].tap()
        let title = "沿河走回家 · A long walk through the old town and home again"
        let field = app.descendants(matching: .any).matching(identifier: "journal-title-field").firstMatch
        field.tap()
        field.typeText(title)
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
        app.buttons["分享日记"].tap()
        XCTAssertTrue(app.images["日记长图"].waitForExistence(timeout: 15))
        app.buttons["多张图片"].tap()
        let next = app.buttons["下一张"]
        XCTAssertTrue(next.waitForExistence(timeout: 15))
        next.tap()
        XCTAssertTrue(app.images["日记第 2 张"].exists)
        app.buttons["只分享当前这张"].tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 8))
    }

    func testLongImageUsesNextReadableVoicedPhotoOnCover() throws {
        let app = launch(fixture: "journal-cover-order")
        openTodayJournal(app)
        app.buttons["分享日记"].tap()
        let poster = app.images["日记长图"]
        XCTAssertTrue(poster.waitForExistence(timeout: 20))
        // Only the second voiced photo is solid red. Its predecessor has audio but no readable image.
        let sample = try XCTUnwrap(poster.screenshot().image.cgImage)
        let width = 48, height = 64
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(sample, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let red = (0..<(width * height)).filter { bytes[4 * $0] > 200 && bytes[4 * $0 + 1] < 45 && bytes[4 * $0 + 2] < 45 }
        XCTAssertGreaterThan(red.count, 60)
    }

    func testOversizedJournalCanSwitchToCards() {
        let app = launch(fixture: "long-share-day")
        openTodayJournal(app)
        app.buttons["分享日记"].tap()
        let change = app.buttons["改为多张图片"]
        XCTAssertTrue(change.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["journal-system-share"].isEnabled)
        change.tap()
        XCTAssertTrue(app.buttons["下一张"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["journal-system-share"].isEnabled)
    }

    func testJournalRemembersImageFormatAndSharesOneLongImage() {
        let app = launch(fixture: "photo-day")
        func openShare() {
            app.buttons["open-journal"].tap()
            app.buttons["分享日记"].tap()
        }
        openShare()
        let share = app.buttons["journal-system-share"]
        XCTAssertTrue(app.images["日记长图"].waitForExistence(timeout: 20))
        XCTAssertEqual(share.label, "分享长图")
        XCTAssertFalse(app.buttons["下一张"].exists)
        share.tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        openShare()
        app.buttons["多张图片"].tap()
        XCTAssertTrue(app.buttons["下一张"].waitForExistence(timeout: 20))
        app.terminate()
        app.launch()
        openShare()
        XCTAssertTrue(app.buttons["下一张"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["多张图片"].isSelected)
    }

    func testStandaloneVoiceAppearsInHistoryJournalAndExport() {
        let app = launch(fixture: "stop-voice-only")
        app.tabBars.buttons["回顾"].tap()
        let card = app.buttons.matching(identifier: "review-day")
            .matching(NSPredicate(format: "label CONTAINS %@", "在停留地点录下的原声")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 8), app.debugDescription)
        card.tap()
        app.buttons["open-journal"].tap()
        let highlight = app.buttons["journal-highlight"]
        XCTAssertTrue(highlight.waitForExistence(timeout: 5))
        XCTAssertTrue(highlight.label.contains("原声"))
        let memo = app.buttons["journal-stop-voice"].firstMatch
        scrollTo(memo, in: app)
        XCTAssertTrue(memo.isHittable, app.debugDescription)
        let metric = app.descendants(matching: .any).matching(identifier: "journal-cover-metric")
            .matching(NSPredicate(format: "label CONTAINS %@", "语音瞬间")).firstMatch
        XCTAssertTrue(metric.exists)
        app.buttons["分享日记"].tap()
        let hint = app.staticTexts["journal-voice-hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 20))
        XCTAssertEqual(hint.label, "切换到视频可听原声")
        app.buttons["视频"].tap()
        let share = app.buttons["journal-system-share"]
        expectation(for: NSPredicate(format: "enabled == true AND label == %@", "分享视频"), evaluatedWith: share)
        waitForExpectations(timeout: 80)
        XCTAssertEqual(hint.label, "视频含原声")
    }

    func testJournalVoiceMoviePreviewAndShare() {
        let app = launch(fixture: "photo-day")
        openTodayJournal(app)
        app.buttons["分享日记"].tap()
        XCTAssertTrue(app.buttons["视频"].waitForExistence(timeout: 15))
        let hint = app.staticTexts["journal-voice-hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 20))
        XCTAssertEqual(hint.label, "切换到视频可听原声")
        let screen = XCTAttachment(screenshot: app.screenshot())
        screen.name = "Share cards"; screen.lifetime = .keepAlways; add(screen)
        app.buttons["视频"].tap()
        let share = app.buttons["journal-system-share"]
        expectation(for: NSPredicate(format: "enabled == true AND label == %@", "分享视频"), evaluatedWith: share)
        waitForExpectations(timeout: 60)
        XCTAssertEqual(hint.label, "视频含原声")
        share.tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 8), app.debugDescription)
    }

    func testJournalShowsPhotoVoiceAndSavesEditedTranscript() {
        let app = launch(fixture: "photo-day")
        openTodayJournal(app)
        XCTAssertTrue(app.navigationBars["当日日记"].waitForExistence(timeout: 5))
        let cover = XCTAttachment(screenshot: app.screenshot())
        cover.name = "Journal cover"; cover.lifetime = .keepAlways; add(cover)
        let play = app.buttons["memo-play"].firstMatch
        scrollTo(play, in: app)
        XCTAssertTrue(play.isHittable)
        XCTAssertFalse(app.staticTexts["未发布的草稿"].exists)
        play.tap()
        XCTAssertTrue(play.label.contains("停止播放"))
        play.tap()
        let photo = app.buttons["查看照片和语音留言"].firstMatch
        photo.tap()
        XCTAssertTrue(app.navigationBars["照片语音留言"].waitForExistence(timeout: 5))
        let caption = app.descendants(matching: .any).matching(identifier: "photo-voice-transcript").firstMatch
        XCTAssertTrue(caption.waitForExistence(timeout: 5), app.debugDescription)
        caption.tap()
        caption.typeText(" River")
        app.buttons["photo-voice-save"].tap()
        let updated = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "River")).firstMatch
        scrollTo(updated, in: app)
        XCTAssertTrue(updated.exists)
        let page = XCTAttachment(screenshot: app.screenshot())
        page.name = "Journal photo and voice"; page.lifetime = .keepAlways; add(page)
        app.buttons["完成"].tap()
        app.terminate()
        app.launch()
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        XCTAssertTrue(app.buttons["当天选项"].waitForExistence(timeout: 8))
        app.buttons["open-journal"].tap()
        XCTAssertTrue(app.navigationBars["当日日记"].waitForExistence(timeout: 8), app.debugDescription)
        scrollTo(updated, in: app)
        XCTAssertTrue(updated.exists)
    }

    func testArrivalPhotoFollowsDestinationOnlyWhenTripIsIncluded() {
        let app = launch(fixture: "arrival-photo")
        openTodayJournal(app)
        XCTAssertTrue(app.staticTexts["08:10–08:35"].waitForExistence(timeout: 8))
        let play = app.scrollViews["journal-paper"].buttons["memo-play"].firstMatch
        scrollTo(play, in: app)
        XCTAssertTrue(play.isHittable)
        let office = app.staticTexts.matching(identifier: "journal-entry-title")
            .matching(NSPredicate(format: "label == %@", "测试办公室")).firstMatch
        XCTAssertTrue(office.exists)
        XCTAssertLessThan(office.frame.maxY, play.frame.minY)
        app.buttons["编辑日记"].tap()
        app.buttons["清空选择"].tap()
        app.buttons.matching(identifier: "journal-pick-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND NOT label CONTAINS %@", "测试办公室", "→")).firstMatch.tap()
        app.buttons["保存"].tap()
        XCTAssertTrue(app.scrollViews["journal-paper"].waitForExistence(timeout: 5))
        XCTAssertTrue(play.waitForNonExistence(timeout: 5))
        app.buttons["分享日记"].tap()
        let share = app.buttons["journal-system-share"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: share)
        waitForExpectations(timeout: 15)
        XCTAssertTrue(app.buttons["视频"].exists)
        XCTAssertFalse(app.staticTexts["journal-voice-hint"].exists)
    }

    func testFiveMetricsAndOneVoicedPortrait() throws {
        let app = launch(fixture: "health-journal-cover")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        let journal = app.buttons["open-journal"]
        scrollTo(journal, in: app)
        journal.tap()
        let metrics = app.descendants(matching: .any).matching(identifier: "journal-cover-metric")
        XCTAssertEqual(metrics.count, 5)
        let frames = (0..<5).map { metrics.element(boundBy: $0).frame }
        XCTAssertEqual(frames[0].minY, frames[2].minY, accuracy: 1)
        XCTAssertGreaterThan(frames[3].minY, frames[2].minY)
        XCTAssertEqual(frames[3].minY, frames[4].minY, accuracy: 1)
        XCTAssertEqual(frames[3].midX + frames[4].midX, frames[0].midX + frames[2].midX, accuracy: 2)
        app.buttons["分享日记"].tap()
        let longImage = app.images["日记长图"]
        XCTAssertTrue(longImage.waitForExistence(timeout: 20))
        // The fixture's only magenta pixels are the voiced portrait. Read both ends of the exported JPEG.
        let scroll = app.scrollViews.firstMatch
        func magentaCount(in preview: UIImage, topSquare: Bool) throws -> Int {
            let pixel = try XCTUnwrap(preview.cgImage)
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 192,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let height = topSquare ? 48 * preview.size.height / preview.size.width : 48
            ctx.draw(pixel, in: CGRect(x: 0, y: 48 - height, width: 48, height: height))
            let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            return (0..<2304).filter { bytes[4 * $0] > 200 && bytes[4 * $0 + 1] < 60 && bytes[4 * $0 + 2] > 200 }.count
        }
        XCTAssertLessThan(try magentaCount(in: scroll.screenshot().image, topSquare: true), 5)
        scroll.swipeUp()
        scroll.swipeUp()
        XCTAssertGreaterThan(try magentaCount(in: scroll.screenshot().image, topSquare: false), 50)
    }

    func testJournalCoverFitsAtAccessibilitySize() {
        let app = launch(fixture: "journal-large", largeType: true)
        let journal = app.buttons["open-journal"]
        scrollTo(journal, in: app)
        journal.tap()
        let date = app.staticTexts["journal-dateline"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(date.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(date.frame.maxX, app.frame.maxX)
        XCTAssertTrue(app.staticTexts["步行回家的这一天"].exists)
    }

    func testJournalPreservesPortraitAndLoneLandscape() {
        let app = launch(fixture: "photo-composition")
        openTodayJournal(app)
        let paper = app.scrollViews["journal-paper"]
        let photos = paper.buttons.matching(identifier: "查看照片和语音留言")
        let all = paper.buttons["photo-selection-toggle"]
        scrollTo(all, in: app, horizontalOffset: 0.96)
        XCTAssertTrue(all.label.contains("4 张照片"))
        all.tap()
        let portrait = photos.element(boundBy: 0)
        scrollTo(portrait, in: app, horizontalOffset: 0.96)
        XCTAssertEqual(portrait.frame.width / portrait.frame.height, 0.75, accuracy: 0.03)
        let last = photos.element(boundBy: 3)
        scrollTo(last, in: app, horizontalOffset: 0.96)
        XCTAssertEqual(last.frame.width / last.frame.height, 1.5, accuracy: 0.03)
        XCTAssertGreaterThan(last.frame.width, photos.element(boundBy: 1).frame.width * 1.6)
        app.buttons["分享日记"].tap()
        XCTAssertTrue(app.images["日记长图"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["预览包含已收录段落中所有可读取的照片，展开或收起不影响分享范围。"].exists)
    }

    func testJournalPairsPhotosAfterVoice() {
        let app = launch(fixture: "photo-day")
        openTodayJournal(app)
        let paper = app.scrollViews["journal-paper"]
        let photos = paper.buttons.matching(identifier: "查看照片和语音留言")
        let all = paper.buttons["photo-selection-toggle"]
        scrollTo(all, in: app, horizontalOffset: 0.96)
        XCTAssertTrue(all.label.contains("3 张照片"))
        XCTAssertTrue(paper.buttons["memo-play"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertLessThan(photos.count, 3)
        all.tap()
        XCTAssertTrue(all.label.contains("收起照片"))
        let left = photos.element(boundBy: 1)
        let right = photos.element(boundBy: 2)
        paper.swipeUp()
        XCTAssertTrue(right.waitForExistence(timeout: 5))
        XCTAssertTrue(left.isHittable && right.isHittable)
        XCTAssertEqual(left.frame.minY, right.frame.minY, accuracy: 1)
        XCTAssertLessThan(left.frame.maxX, right.frame.minX)
    }

    func testJournalKeepsVoicesWhenSharedAssetIsUnavailable() {
        let app = launch(fixture: "voice-day")
        openTodayJournal(app)
        let controls = app.buttons.matching(identifier: "memo-play")
        let first = controls.element(boundBy: 0)
        let second = controls.element(boundBy: 1)
        scrollTo(second, in: app)
        XCTAssertTrue(first.isHittable && second.isHittable)
        first.tap()
        XCTAssertTrue(first.label.contains("停止播放"))
        XCTAssertTrue(second.label.contains("播放原声"))
        second.tap()
        XCTAssertTrue(second.label.contains("停止播放"))
        XCTAssertTrue(first.label.contains("播放原声"))
    }

    func testEmptyJournalAndRouteWithoutPhotos() {
        let app = launch(fixture: "empty")
        openTodayJournal(app)
        XCTAssertTrue(app.staticTexts["今天的日记还是空白"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.terminate()
        let route = launch(fixture: "day")
        openTodayJournal(route)
        let paper = route.scrollViews["journal-paper"]
        let home = paper.staticTexts.matching(identifier: "journal-entry-title")
            .matching(NSPredicate(format: "label CONTAINS %@", "测试之家")).firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 8), route.debugDescription)
        XCTAssertFalse(paper.buttons["memo-play"].firstMatch.exists)
    }

    func testPhotoOpensItsLocationAndReturnsToEntry() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let photo = app.buttons["查看照片"].firstMatch
        XCTAssertTrue(revealTimelineControl(photo, in: app))
        photo.tap()
        let map = app.buttons["在地图上看拍摄位置"]
        XCTAssertTrue(map.waitForExistence(timeout: 5))
        map.tap()
        XCTAssertTrue(app.navigationBars["当天地图"].waitForExistence(timeout: 8))
        let mapView = app.descendants(matching: .any).matching(identifier: "daily-route-map").firstMatch
        XCTAssertGreaterThan(mapView.frame.height, app.frame.height * 0.32)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "photo-map-pin").firstMatch.waitForExistence(timeout: 4))
        let screen = XCTAttachment(screenshot: app.screenshot())
        screen.name = "Photo location and timeline card"
        screen.lifetime = .keepAlways
        add(screen)
        app.buttons.matching(identifier: "timeline-entry").firstMatch.tap()
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "photo-map-pin").firstMatch.exists)
        app.buttons["返回时间线"].tap()
        let selected = app.buttons.matching(identifier: "timeline-entry").matching(NSPredicate(format: "isSelected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
    }

    func testHidingPhotoLeavesOtherPhotoAndItsRoute() {
        let app = launch(fixture: "photo-day")
        openTodayMap(app)
        app.buttons["today-drawer"].tap()
        let photos = app.buttons.matching(identifier: "查看照片")
        scrollTo(photos.firstMatch, in: app)
        XCTAssertTrue(photos.firstMatch.isHittable, app.debugDescription)
        photos.firstMatch.tap()
        let voice = app.buttons["查看语音留言"]
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        selectPhotoOption("从记录中隐藏", in: app)
        let confirmation = app.alerts["隐藏照片并移除留言？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["取消"].tap()
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        selectPhotoOption("从记录中隐藏", in: app)
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["隐藏并移除留言"].tap()
        let remaining = app.buttons["photo-selection-toggle"]
        XCTAssertTrue(remaining.waitForExistence(timeout: 8))
        XCTAssertTrue(remaining.label.contains("2 张照片"))
        remaining.tap()
        XCTAssertEqual(photos.count, 2)
        photos.firstMatch.tap()
        let map = app.buttons["在地图上看这段记录"]
        XCTAssertTrue(map.waitForExistence(timeout: 5))
        map.tap()
        XCTAssertTrue(app.buttons["显示全天"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["today-drawer"].value as? String, "收起")
    }

    func testTimelineShowsAllPhotosAndReturnsToVoicedSelection() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let all = app.buttons["photo-selection-toggle"]
        let photos = app.buttons.matching(identifier: "查看照片")
        XCTAssertTrue(revealTimelineControl(all, in: app))
        XCTAssertTrue(all.label.contains("3 张照片"))
        // The three saved thumbnails are identical, including a pair taken ten seconds apart.
        let onlyVoice = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            photos.count == 1 && photos.firstMatch.label.contains("原声")
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [onlyVoice], timeout: 20), .completed)
        all.tap()
        XCTAssertEqual(photos.count, 3)
        XCTAssertTrue(all.label.contains("收起照片"))
        all.tap()
        XCTAssertEqual(photos.count, 1)
        XCTAssertTrue(photos.firstMatch.label.contains("原声"))
    }

    func testReviewAnalysisIsOptional() {
        let app = launch(fixture: "photo-day")
        openTodayMap(app)
        openSettings(app)
        let analysis = app.switches["用图像分析精选照片"]
        scrollTo(analysis, in: app)
        XCTAssertEqual(analysis.value as? String, "1")
        analysis.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(analysis.value as? String, "0")
        XCTAssertEqual(app.switches["自动关联当天照片"].value as? String, "0")
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let card = app.buttons.matching(identifier: "review-day").matching(NSPredicate(format: "label CONTAINS %@", "3 张照片")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        openTodayMap(app)
        openSettings(app)
        scrollTo(analysis, in: app)
        XCTAssertEqual(analysis.value as? String, "0")
        app.navigationBars.buttons["今天"].tap()
        app.buttons["today-drawer"].tap()
        let photos = app.buttons.matching(identifier: "查看照片")
        scrollTo(photos.firstMatch, in: app)
        XCTAssertEqual(photos.count, 3)
        XCTAssertFalse(app.buttons["photo-selection-toggle"].exists)
    }

    func testCalendarSuggestionsRequireConfirmation() {
        let app = launch(fixture: "day")
        openSettings(app)
        let enable = app.switches["用日历建议活动名称"]
        scrollTo(enable, in: app)
        XCTAssertEqual(enable.value as? String, "0")
        let control = enable.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
        control.tap()
        app.alerts.buttons["取消"].tap()
        XCTAssertEqual(enable.value as? String, "0")
        control.tap()
        app.alerts.buttons["继续"].tap()
        let picker = app.buttons["calendar-picker"]
        scrollTo(picker, in: app)
        picker.tap()
        app.buttons["测试日历"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        let yesterday = app.buttons.matching(identifier: "review-day").element(boundBy: 1)
        XCTAssertTrue(yesterday.waitForExistence(timeout: 5))
        yesterday.tap()
        let office = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND NOT (label CONTAINS %@)", "测试办公室", "→")).firstMatch
        XCTAssertTrue(revealTimelineControl(office, in: app))
        office.tap()
        let suggestion = app.buttons["calendar-activity"]
        XCTAssertTrue(revealTimelineControl(suggestion, in: app))
        XCTAssertTrue(suggestion.label.contains("是去参加"))
        suggestion.tap()
        app.alerts.buttons["保存"].tap()
        let accepted = app.buttons.matching(identifier: "calendar-activity")
            .matching(NSPredicate(format: "label == %@", "合成读书会")).firstMatch
        XCTAssertTrue(accepted.waitForExistence(timeout: 5))
        openSettings(app)
        scrollTo(enable, in: app)
        control.tap()
        XCTAssertEqual(enable.value as? String, "0")
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(office.waitForExistence(timeout: 5))
        XCTAssertFalse(suggestion.exists)
    }

    func testPhotoConsentAndReturn() {
        let app = launch(fixture: "day")
        openSettings(app)
        let enable = app.switches["自动关联当天照片"]
        scrollTo(enable, in: app)
        XCTAssertTrue(enable.waitForExistence(timeout: 5))
        enable.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(app.alerts["关联当天拍摄的照片？"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "关联视频并精选片段")).firstMatch.exists)
        app.alerts.buttons["取消"].tap()
        XCTAssertTrue(enable.isHittable)
        XCTAssertFalse(app.switches["选中行程时关联当天视频"].exists)
    }

    func testEmptyHistory() {
        let app = launch(fixture: "empty")
        XCTAssertFalse(app.staticTexts["today-metrics"].exists)
        app.tabBars.buttons["回顾"].tap()
        XCTAssertTrue(app.staticTexts["还没有记录"].waitForExistence(timeout: 5))
        openSettings(app)
        scrollTo(app.switches["自动地名"], in: app)
        XCTAssertTrue(app.switches["自动地名"].waitForExistence(timeout: 5))
        app.switches["自动地名"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.switches["自动地名"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(app.alerts["开启自动地名？"].waitForExistence(timeout: 5))
        app.alerts.buttons["取消"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["洞察"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["analytics-empty-state"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["更多分析"].exists)
    }

    func testTwoPointRouteAppearsOnEachSideOfMidnight() {
        let app = launch(fixture: "midnight")
        app.tabBars.buttons["回顾"].tap()
        let days = app.descendants(matching: .any).matching(identifier: "review-day")
        XCTAssertTrue(days.element(boundBy: 1).waitForExistence(timeout: 8))
        for index in 0...1 {
            days.element(boundBy: index).tap()
            let preview = app.descendants(matching: .any).matching(identifier: "day-map-preview").firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
            app.buttons["展开地图"].tap()
            XCTAssertTrue(app.navigationBars["当天地图"].waitForExistence(timeout: 5))
            for name in ["起点", "终点"] {
                let pin = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
                XCTAssertTrue(pin.waitForExistence(timeout: 5), app.debugDescription)
            }
            app.buttons["返回时间线"].tap()
            let walk = app.buttons.matching(identifier: "timeline-entry")
                .matching(NSPredicate(format: "label CONTAINS %@", "步行")).firstMatch
            XCTAssertTrue(revealTimelineControl(walk, in: app), app.debugDescription)
            walk.tap()
            XCTAssertTrue(app.buttons["显示全天"].waitForExistence(timeout: 5))
            app.navigationBars.buttons["回顾"].tap()
        }
    }

    func testAutomaticPlaceNamesAndOptionalPrefetch() {
        let app = launch(fixture: "prefetch")
        app.tabBars.buttons["回顾"].tap()
        let days = app.buttons.matching(identifier: "review-day")
        let labeledDay = days.matching(NSPredicate(format: "label CONTAINS %@", "测试街道附近")).firstMatch
        XCTAssertTrue(labeledDay.waitForExistence(timeout: 8))
        openSettings(app)
        scrollTo(app.switches["提前准备地名"], in: app)
        app.switches["提前准备地名"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.alerts.buttons["开启"].tap()
        app.switches["自动地名"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.terminate()
        app.launch()
        openSettings(app)
        scrollTo(app.switches["自动地名"], in: app)
        XCTAssertTrue(app.switches["自动地名"].waitForExistence(timeout: 5))
        app.switches["自动地名"].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        app.alerts["开启自动地名？"].buttons["开启"].tap()
        scrollTo(app.switches["提前准备地名"], in: app)
        XCTAssertTrue(app.switches["提前准备地名"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testMapsNamesTripsAndPossibleStopsByDefault() {
        let app = launch(fixture: "mapped-visit")
        openTodayMap(app)
        let outbound = app.buttons.matching(identifier: "today-entry")
            .matching(NSPredicate(format: "label CONTAINS %@", "南门街附近 → 花园路附近")).firstMatch
        XCTAssertTrue(outbound.waitForExistence(timeout: 12), app.debugDescription)
        app.tabBars.buttons["回顾"].tap()
        app.buttons.matching(identifier: "review-day").firstMatch.tap()
        let marker = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@", "花园路附近")).firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 5))
        let stop = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "花园路附近", "待确认")).firstMatch
        XCTAssertTrue(revealTimelineControl(stop, in: app), app.debugDescription)
        stop.tap()
        let edit = app.buttons["编辑地名"]
        XCTAssertTrue(revealTimelineControl(edit, in: app))
        edit.tap()
        let name = app.textFields["地点名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "花园路附近")
        name.tap()
        name.typeText("东门")
        app.buttons["保存"].tap()
        let inbound = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@", "花园路附近东门 → 我的终点")).firstMatch
        XCTAssertTrue(revealTimelineControl(inbound, in: app), app.debugDescription)
    }

    func testEmptyReportOmitsUnavailableCharts() {
        let app = launch(fixture: "empty")
        XCTAssertEqual(app.tabBars.buttons.count, 5)
        app.tabBars.buttons["洞察"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["analytics-empty-state"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["analytics-footprint-row"].exists)
        XCTAssertFalse(app.buttons["更多分析"].exists)
        XCTAssertFalse(app.staticTexts["出行趋势"].exists)
        XCTAssertFalse(app.buttons["analytics-weekly-rhythm"].exists)
        XCTAssertFalse(app.staticTexts["总里程"].exists)
        app.buttons["前往今天"].tap()
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 5))

        openSettings(app)
        scrollTo(app.buttons["记录覆盖"], in: app)
        app.buttons["记录覆盖"].tap()
        XCTAssertTrue(app.staticTexts["暂无记录覆盖数据"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["settings-coverage"].exists)
    }

    func testInsightsReturnToRecordedWeek() {
        let app = launch(fixture: "insights-past")
        app.tabBars.buttons["洞察"].tap()
        let latest = app.buttons["查看最近有记录的一周"]
        XCTAssertTrue(latest.waitForExistence(timeout: 10), app.debugDescription)
        latest.tap()
        XCTAssertTrue(app.staticTexts["每日里程"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["按移动时长"].exists)
        XCTAssertTrue(app.buttons["自定义"].isSelected)
        XCTAssertFalse(app.descendants(matching: .any)["analytics-empty-state"].exists)
        app.buttons["近3月"].tap()
        XCTAssertTrue(app.staticTexts["每周里程"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["analytics-sparse-comparison"].exists)
    }

    func testReportPeriodAndRanking() {
        let app = launch(fixture: "day")
        app.tabBars.buttons["回顾"].tap()
        let report = app.buttons["history-week-report"].firstMatch
        scrollTo(report, in: app)
        report.tap()
        XCTAssertTrue(app.staticTexts["出行趋势"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["analytics-ranking"].exists)
        XCTAssertFalse(app.staticTexts["常去地点"].exists)

        app.buttons["自定义"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["analytics-start-date"].firstMatch.exists)
        app.buttons["当月"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["analytics-start-date"].firstMatch.exists)
        app.buttons["近3月"].tap()

        XCTAssertTrue(app.buttons.matching(identifier: "analytics-travel-day").firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.descendants(matching: .any)["analytics-travel-bars"].exists)
        let newPlacesButton = app.buttons["analytics-new-places-button"]
        XCTAssertTrue(newPlacesButton.waitForExistence(timeout: 5), app.debugDescription)
        newPlacesButton.tap()
        let newPlacesSheet = app.navigationBars["首次记录的地点"]
        XCTAssertTrue(newPlacesSheet.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["完成"].tap()
        let sheetClosed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: newPlacesSheet)
        XCTAssertEqual(XCTWaiter.wait(for: [sheetClosed], timeout: 5), .completed, app.debugDescription)

        let footprintRow = app.buttons["analytics-footprint-row"]
        XCTAssertTrue(footprintRow.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(footprintRow.label.contains("最远足迹距家") && footprintRow.label.contains("测试办公室"), app.debugDescription)
        XCTAssertFalse(footprintRow.label.contains("九成"))
        footprintRow.tap()
        XCTAssertTrue(app.navigationBars["测试办公室"].waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.tabBars.buttons["今天"].tap()
        openSettings(app)
        scrollTo(app.buttons["记录覆盖"], in: app)
        app.buttons["记录覆盖"].tap()
        let coverage = app.descendants(matching: .any)["settings-coverage"].firstMatch
        XCTAssertTrue(coverage.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(coverage.isHittable)
        app.buttons["近 30 天"].tap()
        XCTAssertTrue(coverage.waitForExistence(timeout: 5) && coverage.isHittable, app.debugDescription)
        app.buttons["全部"].tap()
        XCTAssertTrue(coverage.waitForExistence(timeout: 5) && coverage.isHittable, app.debugDescription)
    }

    func testInsightsFootprintAndFeaturedDay() {
        let app = launch(fixture: "insights-discoveries", largeType: true)
        app.tabBars.buttons["洞察"].tap()
        app.buttons["近3月"].tap()
        let day = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "最丰富的一天")).firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["analytics-footprint-row"].exists)
        scrollTo(day, in: app)
        XCTAssertTrue(day.label.contains("九成") && day.label.contains("远郊公园"), day.label)
        XCTAssertTrue(day.label.contains("首次记录 2 处"), day.label)
        let history = app.buttons["analytics-excursion-place"]
        scrollTo(history, in: app)
        let combined = XCTAttachment(screenshot: app.screenshot())
        combined.name = "Excursion and featured day"
        combined.lifetime = .keepAlways
        add(combined)
        history.tap()
        XCTAssertTrue(app.navigationBars["远郊公园"].waitForExistence(timeout: 8))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let park = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@", "远郊公园")).firstMatch
        XCTAssertTrue(park.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testInsightsWorkPlacePrompt() {
        let app = launch(fixture: "insights-no-work")
        app.tabBars.buttons["洞察"].tap()

        let workPrompt = app.descendants(matching: .any)["insights-work-prompt"].firstMatch
        XCTAssertTrue(workPrompt.waitForExistence(timeout: 8), app.debugDescription)
        let labelButton = app.buttons["insights-work-prompt-label"]
        let dismissButton = app.buttons["insights-work-prompt-dismiss"]
        XCTAssertTrue(labelButton.isHittable, app.debugDescription)
        XCTAssertTrue(dismissButton.isHittable, app.debugDescription)

        labelButton.tap()
        let namingSheet = app.navigationBars["标注工作地点"]
        XCTAssertTrue(namingSheet.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["取消"].tap()
        let sheetDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: namingSheet)
        XCTAssertEqual(XCTWaiter.wait(for: [sheetDismissed], timeout: 5), .completed, app.debugDescription)

        dismissButton.tap()
        let promptDismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: workPrompt)
        XCTAssertEqual(XCTWaiter.wait(for: [promptDismissed], timeout: 5), .completed, app.debugDescription)
    }

    func testOptionalHealthFindings() {
        checkDaylightFinding(fixture: "health-insights-court")
    }

    func testDaylightFindingWithoutTripsOrWorkouts() {
        checkDaylightFinding(fixture: "health-insights-daylight")
    }

    private func checkDaylightFinding(fixture: String) {
        let app = launch(fixture: fixture)
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        let sleep = app.switches["睡眠回顾"]
        let daylight = app.switches["日照回顾"]
        scrollTo(daylight, in: app)
        XCTAssertEqual(daylight.value as? String, "0")
        daylight.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(daylight.value as? String, "1")
        XCTAssertEqual(sleep.value as? String, "0")
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["洞察"].tap()
        app.buttons["近3月"].tap()
        let finding = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "日照比此前多了20分钟")).firstMatch
        XCTAssertTrue(finding.waitForExistence(timeout: 8), app.debugDescription)
        if fixture == "health-insights-daylight" {
            let empty = app.descendants(matching: .any)["analytics-empty-state"].firstMatch
            XCTAssertTrue(empty.waitForExistence(timeout: 5))
            XCTAssertEqual(empty.label, "这段时间暂无行程或训练记录")
        }
    }

    func testInsightsWeeklyRhythmAndHourlyDetails() {
        let app = launch(fixture: "insights-rhythm")
        app.tabBars.buttons["洞察"].tap()
        app.buttons["近3月"].tap()
        let matrix = app.buttons["analytics-weekly-rhythm"]
        XCTAssertTrue(matrix.waitForExistence(timeout: 12), app.debugDescription)
        scrollTo(matrix, in: app)
        XCTAssertTrue(matrix.label.contains("28 天有记录"), matrix.label)
        let sunday = app.buttons["analytics-rhythm-row-6"]
        scrollTo(sunday, in: app)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Four weeks of synthetic observations"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let monday = app.buttons["analytics-rhythm-row-0"]
        XCTAssertTrue(monday.isHittable, app.debugDescription)
        monday.tap()
        XCTAssertTrue(app.navigationBars["各时段活动"].waitForExistence(timeout: 5), app.debugDescription)
        let filter = app.buttons["analytics-rhythm-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5), app.debugDescription)
        let share = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "在有明确分类的时间里")).firstMatch
        XCTAssertFalse(share.exists)
        XCTAssertTrue(filter.label.contains("周一") || filter.value as? String == "周一", app.debugDescription)
        XCTAssertFalse(app.staticTexts["周二"].exists)
        let hourly = XCTAttachment(screenshot: app.screenshot())
        hourly.name = "Monday detail"
        hourly.lifetime = .keepAlways
        add(hourly)
        let work = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "工作 ·")).firstMatch
        scrollTo(work, in: app)
        XCTAssertTrue(work.isHittable && work.label.contains("09:00"), app.debugDescription)
        app.buttons["完成"].tap()
        XCTAssertTrue(matrix.waitForExistence(timeout: 5))
        if !matrix.isHittable { app.swipeDown() }
        scrollTo(matrix, in: app)
        matrix.tap()
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        XCTAssertTrue(filter.label.contains("全部") || filter.value as? String == "全部", app.debugDescription)
        app.buttons["完成"].tap()
        XCTAssertTrue(matrix.waitForExistence(timeout: 5))
    }

    func testInsightsSparseRhythmWithLargeType() {
        let app = launch(fixture: "insights-rhythm-day", largeType: true)
        app.tabBars.buttons["洞察"].tap()
        app.buttons["近3月"].tap()
        let matrix = app.buttons["analytics-weekly-rhythm"]
        XCTAssertTrue(matrix.waitForExistence(timeout: 10), app.debugDescription)
        scrollTo(matrix, in: app)
        for _ in 0..<4 where matrix.frame.maxY > app.frame.height * 0.85 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.70))
                .press(forDuration: 0.15, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50)))
        }
        XCTAssertTrue(matrix.isHittable && matrix.label.contains("1 天有记录"), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "analytics-rhythm-row-")).count, 1)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Sparse observations at accessibility size"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        matrix.tap()
        XCTAssertTrue(app.navigationBars["各时段活动"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
    }

    func testInsightsWorkoutVenuesAndDailyTravel() {
        let app = launch(fixture: "health-insights-places")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "羽毛球").firstMatch.waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        app.tabBars.buttons["洞察"].tap()
        app.buttons["近3月"].tap()
        let venue = app.buttons["analytics-workout-venue"]
        XCTAssertTrue(venue.waitForExistence(timeout: 8), app.debugDescription)
        scrollTo(venue, in: app)
        XCTAssertTrue(venue.label.contains("星河羽毛球馆") && venue.label.contains("3 次训练"), app.debugDescription)
        XCTAssertTrue(app.staticTexts["有训练记录 3 天 · 无训练记录 3 天"].exists)
        let difference = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "日均离家时长多")).firstMatch
        XCTAssertTrue(difference.exists, app.debugDescription)
        scrollTo(difference, in: app)
        let comparison = XCTAttachment(screenshot: app.screenshot())
        comparison.name = "Training comparison"
        comparison.lifetime = .keepAlways
        add(comparison)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "日均移动里程")).firstMatch.exists)
        venue.tap()
        XCTAssertTrue(app.navigationBars["星河羽毛球馆"].waitForExistence(timeout: 8), app.debugDescription)
        let visits = app.descendants(matching: .any).matching(identifier: "place-visit")
        XCTAssertTrue(visits.firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testInsightsDefaultPeriodAndWorkouts() {
        let app = launch(fixture: "health-insights-court")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["羽毛球"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()

        app.tabBars.buttons["洞察"].tap()
        let threeMonths = app.buttons["近3月"]
        XCTAssertTrue(threeMonths.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["本周"].isSelected)
        XCTAssertFalse(app.descendants(matching: .any)["analytics-empty-state"].exists)
        XCTAssertTrue(app.staticTexts["出行与运动"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["本期只有训练记录，暂无行程可供分析。"].exists)
        XCTAssertFalse(app.staticTexts["总里程"].exists)
        XCTAssertFalse(app.staticTexts["这段时间节奏平稳，没有明显偏离"].exists)
        XCTAssertFalse(app.staticTexts["生活节奏"].exists)
        XCTAssertFalse(app.buttons["analytics-weekly-rhythm"].exists)
        XCTAssertFalse(app.staticTexts["运动日对比"].exists)
        XCTAssertFalse(app.buttons["analytics-workout-venue"].exists)

        let workouts = app.descendants(matching: .any)["analytics-workouts"].firstMatch
        scrollTo(workouts, in: app)
        XCTAssertTrue(app.staticTexts["羽毛球"].waitForExistence(timeout: 5), app.debugDescription)

        let menu = app.buttons["insights-period-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["近 3 个月"].tap()
        XCTAssertTrue(threeMonths.isSelected)

        app.terminate()
        app.launch()
        app.tabBars.buttons["洞察"].tap()
        XCTAssertTrue(app.buttons["近3月"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["近3月"].isSelected)
    }

    func testInsightsShowsHealthReadErrorAndRetries() {
        let app = launch(fixture: "health-insights-retry")
        openHealth(app)
        app.buttons["关联 Apple 健康"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()

        // Only the second read fails. Switching tabs reuses the connected snapshot,
        // then returning to the foreground must read HealthKit again.
        app.tabBars.buttons["洞察"].tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 8), app.debugDescription)
        XCUIDevice.shared.press(.home)
        app.activate()
        let errorText = app.staticTexts["暂时无法读取训练，请稍后再刷新。"]
        XCTAssertTrue(errorText.waitForExistence(timeout: 8), app.debugDescription)
        let retry = app.buttons["重试"]
        scrollTo(retry, in: app)
        XCTAssertTrue(retry.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.staticTexts["本期暂无体能训练"].exists)

        retry.tap()
        XCTAssertTrue(app.staticTexts["户外跑步"].waitForExistence(timeout: 8), app.debugDescription)
    }

    func testDiscardCurrentAndDeleteLegacyUnfinishedRecord() {
        let app = launch(fixture: "unfinished")
        openTodayMap(app)
        let paused = app.staticTexts["已暂停"]
        XCTAssertTrue(paused.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "这条记录尚未结束")).firstMatch.exists)

        openSettings(app)
        scrollTo(app.buttons["管理记录"], in: app)
        app.buttons["管理记录"].tap()
        XCTAssertTrue(app.staticTexts["未结束 · 还没有定位点"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()

        let discard = app.buttons["丢弃这次记录"]
        app.buttons["记录选项"].tap()
        discard.tap()
        let confirmDiscard = app.buttons["丢弃记录"]
        XCTAssertTrue(confirmDiscard.waitForExistence(timeout: 5))
        let cancel = app.buttons["取消"]
        if cancel.exists {
            cancel.tap()
        } else {
            // Some iPhone versions present this as a popover that dismisses on an outside tap.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.15)).tap()
        }
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: confirmDiscard)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        XCTAssertTrue(paused.exists)
        app.buttons["记录选项"].tap()
        discard.tap()
        XCTAssertTrue(confirmDiscard.waitForExistence(timeout: 5))
        confirmDiscard.tap()
        app.buttons["记录选项"].tap()
        XCTAssertTrue(app.buttons["回看当前路线"].waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.15)).tap()

        openSettings(app)
        scrollTo(app.buttons["管理记录"], in: app)
        app.buttons["管理记录"].tap()
        XCTAssertFalse(app.staticTexts["未结束 · 还没有定位点"].exists)
        let unfinished = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "未结束")).firstMatch
        XCTAssertTrue(unfinished.waitForExistence(timeout: 5), app.debugDescription)
        unfinished.swipeLeft()
        app.buttons["删除"].tap()
        app.buttons["删除路线"].tap()
        XCTAssertTrue(app.staticTexts["没有可管理的记录"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        app.navigationBars.buttons["今天"].tap()
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openTodayMap(app)
        XCTAssertTrue(app.buttons["开始记录"].waitForExistence(timeout: 5))
    }

    func testPlaceSuggestionRequiresConfirmation() {
        let app = launch(fixture: "suggestions")
        app.tabBars.buttons["地点"].tap()
        let organizer = app.buttons["organize-places"]
        scrollTo(organizer, in: app)
        organizer.tap()
        let suggestionLink = app.descendants(matching: .any).matching(identifier: "place-suggestion-home").firstMatch
        scrollTo(suggestionLink, in: app)
        XCTAssertTrue(suggestionLink.waitForExistence(timeout: 8), app.debugDescription)
        suggestionLink.tap()
        let confirm = app.buttons["设为家"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        app.buttons["取消"].tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        app.buttons["保存"].tap()
        XCTAssertTrue(app.buttons["编辑地名"].waitForExistence(timeout: 5))
        XCTAssertFalse(confirm.exists)
    }

    func testDamagedPlaceNamesCanBeRebuiltAndSaved() {
        let app = launch(fixture: "damaged-names")
        app.tabBars.buttons["回顾"].tap()
        let day = app.descendants(matching: .any).matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let stay = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@", "停留地点")).firstMatch
        XCTAssertTrue(revealTimelineControl(stay, in: app))
        stay.tap()
        let edit = app.buttons["编辑地名"]
        XCTAssertTrue(revealTimelineControl(edit, in: app))
        edit.tap()

        let rebuild = app.buttons["重建地名文件"]
        XCTAssertTrue(rebuild.waitForExistence(timeout: 5))
        app.buttons["重试读取"].tap()
        XCTAssertTrue(rebuild.exists)
        rebuild.tap()
        let confirm = app.alerts["重建地名文件？"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.buttons["取消"].tap()
        XCTAssertTrue(rebuild.exists)
        rebuild.tap()
        confirm.buttons["重建"].tap()

        let name = app.textFields["地点名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Restored")
        app.buttons["保存"].tap()
        let restored = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "label CONTAINS %@", "Restored")).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
    }

    func testFullScreenMapFromStatsTabReturnsToTimelineSelection() {
        let app = launch(fixture: "day")
        app.tabBars.buttons["回顾"].tap()
        let day = app.buttons.matching(identifier: "review-day").firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        let statsTab = app.buttons["数据"]
        XCTAssertTrue(revealTimelineControl(statsTab, in: app), app.debugDescription)
        statsTab.tap()
        XCTAssertTrue(app.staticTexts["出行方式"].waitForExistence(timeout: 5))
        app.buttons["展开地图"].tap()
        XCTAssertTrue(app.navigationBars["当天地图"].waitForExistence(timeout: 5))
        let office = app.buttons.matching(identifier: "stay-marker")
            .matching(NSPredicate(format: "label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(office.waitForExistence(timeout: 5), app.debugDescription)
        office.tap()
        app.buttons["返回时间线"].tap()
        let selectedRow = app.buttons.matching(identifier: "timeline-entry")
            .matching(NSPredicate(format: "isSelected == true AND label CONTAINS %@", "测试办公室")).firstMatch
        XCTAssertTrue(selectedRow.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(selectedRow.isHittable, app.debugDescription)
    }

    private func expandGap(in app: XCUIApplication) {
        let gap = app.buttons.matching(identifier: "timeline-gap").firstMatch
        XCTAssertTrue(revealTimelineControl(gap, in: app))
        gap.tap()
    }

    private func selectPhotoOption(_ title: String, in app: XCUIApplication) {
        let options = app.buttons["照片选项"]
        let action = app.buttons[title]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        if !action.waitForExistence(timeout: 2) { options.tap() }
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
    }

    private func revealTimelineControl(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        let map = app.descendants(matching: .any).matching(identifier: "day-map-preview").firstMatch
        let tabs = app.tabBars.firstMatch
        for _ in 0..<10 {
            let frame = element.exists ? element.frame : .zero
            let mapBottom = map.exists ? map.frame.maxY + 12 : 0
            let tabTop = tabs.exists ? tabs.frame.minY : app.frame.maxY
            if !frame.isEmpty && element.isHittable && frame.midY > mapBottom && frame.midY < tabTop { return true }
            // Drag along the margin to scroll the timeline outside the interactive map.
            let aboveMap = !frame.isEmpty && frame.midY <= mapBottom
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: aboveMap ? 0.62 : 0.77))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: aboveMap ? 0.77 : 0.62))
            start.press(forDuration: 0.15, thenDragTo: end)
        }
        return false
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, horizontalOffset: Double = 0.5) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: horizontalOffset, dy: 0.73))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: horizontalOffset, dy: 0.49))
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            start.press(forDuration: 0.15, thenDragTo: end)
        }
    }

}

extension XCTestCase {
    // The underlying timeline can expose its own identically named microphone.
    func photoViewerRecordButton(_ app: XCUIApplication) throws -> XCUIElement {
        let candidates = app.buttons.matching(identifier: "给照片录音").allElementsBoundByIndex.filter { $0.isHittable }
        XCTAssertEqual(candidates.count, 1)
        return try XCTUnwrap(candidates.first)
    }

    func launch(fixture: String, failDayRead: Bool = false, largeType: Bool = false, locale: String = "zh_CN",
                indexed: Bool? = nil, dictation: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", locale == "en_US" ? "(en)" : "(zh-Hans)", "-AppleLocale", locale]
        if largeType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launchEnvironment = ["LIFEMEM_UI_TEST_FIXTURE": fixture, "LIFEMEM_UI_TEST_STORAGE_ID": UUID().uuidString]
        if let dictation { app.launchEnvironment["LIFEMEM_UI_TEST_DICTATION"] = dictation }
        if fixture.hasPrefix("health-moment-") { app.launchArguments += ["-readsHealthWorkouts", "YES"] }
        if let indexed { app.launchArguments += ["-memoryIndexEnabled", indexed ? "YES" : "NO"] }
        if failDayRead { app.launchEnvironment["LIFEMEM_UI_TEST_FAIL_DAY_READ"] = "1" }
        app.launch()
        return app
    }
}
