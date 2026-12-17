import XCTest

/// Release checks use one synthetic store per test. Only the audio input and speech
/// service are simulated. The sheets, save paths, search and journal are real.
final class AcceptanceTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private let dictation = "听见山谷回声"
    private let transcript = "石桥下听见了风铃声"

    private func journey() -> XCUIApplication {
        let app = launch(fixture: "health-moment-journey", dictation: dictation)
        XCTAssertTrue(app.buttons["moment-cover"].waitForExistence(timeout: 15))
        return app
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // A budget of one tap. No scrolling, implicit fallback, retries or second action.
    private func singleTap(_ button: XCUIElement, opens destination: XCUIElement, _ operation: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(button.waitForExistence(timeout: 10) && button.isHittable && button.isEnabled,
                      "\(operation)入口应直接可用", file: file, line: line)
        XCTAssertFalse(destination.exists, "\(operation)目标在操作前不应出现", file: file, line: line)
        button.tap()
        XCTAssertTrue(destination.waitForExistence(timeout: 10) && destination.isHittable,
                      "\(operation)应一次点按完成", file: file, line: line)
    }

    private func button(_ app: XCUIApplication, id: String, label: String) -> XCUIElement {
        app.buttons.matching(identifier: id).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    func testOneTapActions() throws {
        let app = journey()
        XCTAssertEqual(app.tabBars.buttons.count, 5)
        let cover = app.buttons["moment-cover"]
        singleTap(app.buttons["open-journal"], opens: app.navigationBars["当日日记"], "打开日记")
        app.buttons["完成"].tap()
        singleTap(cover, opens: app.buttons["照片选项"], "浏览大图")
        XCTAssertFalse(app.buttons["photo-voice-dictate"].exists)
        let photoMic = button(app, id: "photo-voice-dictate", label: "停止录音")
        singleTap(try photoViewerRecordButton(app), opens: photoMic, "大图录音")
        app.buttons["取消"].tap()
        app.buttons["关闭"].tap()
        XCTAssertTrue(cover.waitForExistence(timeout: 8))
        singleTap(app.buttons["给照片录音"].firstMatch, opens: photoMic, "封面录音")
        singleTap(app.buttons["photo-voice-save"], opens: app.buttons["memo-play"].firstMatch, "保存原声")
        let noteMic = button(app, id: "quick-note-dictate", label: "停止听写")
        singleTap(app.tabBars.buttons.element(boundBy: 2), opens: noteMic, "开始随记")
        app.buttons["取消"].tap()
        app.tabBars.buttons["回顾"].tap()
        let askMic = button(app, id: "memory-question-dictate", label: "停止听写")
        singleTap(app.buttons["memory-ask-voice"], opens: askMic, "语音提问")
        XCTAssertFalse(app.staticTexts["memory-question-answer"].exists)
        app.buttons["关闭"].tap()
        XCTAssertTrue(app.tabBars.buttons["回顾"].isSelected)
    }

    func testTypeOverPhotoRecordingWithoutRetappingEditor() {
        let app = journey()
        app.buttons["给照片录音"].firstMatch.tap()
        let stop = button(app, id: "photo-voice-dictate", label: "停止录音")
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        app.buttons["键盘输入"].tap()
        let field = app.textViews["photo-voice-transcript"]
        XCTAssertTrue(field.isEnabled)
        field.typeText("石桥旁的风声")
        app.buttons["photo-voice-save"].tap()
        XCTAssertTrue(app.buttons["memo-play"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["moment-cover"].tap()
        app.buttons["查看语音留言"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "石桥旁的风声")
        XCTAssertEqual(app.buttons["photo-voice-dictate"].label, "重新录音")
    }

    func testVoicePanelConsistency() {
        let app = journey()
        var reference: (width: CGFloat, height: CGFloat, gap: CGFloat)?
        func check(_ name: String, field: String, voice: String, close: String, submit: String, original: Bool = false) {
            let input = app.textViews[field]
            let stop = button(app, id: voice, label: original ? "停止录音" : "停止听写")
            let keyboard = app.buttons["键盘输入"].firstMatch
            let left = app.navigationBars.buttons[close].firstMatch
            let right = app.navigationBars.buttons[submit].firstMatch
            XCTAssertTrue(stop.waitForExistence(timeout: 8), name)
            capture(app, "语音面板 · " + name)
            XCTAssertTrue(input.exists && !input.isEnabled, name)
            for control in [stop, keyboard, left, right] {
                XCTAssertTrue(control.exists && control.isHittable, name)
                XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(control.frame), name)
            }
            XCTAssertLessThan(left.frame.maxX, right.frame.minX)
            XCTAssertLessThan(stop.frame.maxX, keyboard.frame.minX)
            XCTAssertEqual(stop.frame.midY, keyboard.frame.midY, accuracy: 4)
            XCTAssertGreaterThanOrEqual(stop.frame.height, 44)
            XCTAssertGreaterThanOrEqual(keyboard.frame.height, 44)
            let gap = stop.frame.minY - input.frame.maxY
            XCTAssertGreaterThanOrEqual(gap, 0)
            if let reference {
                XCTAssertEqual(input.frame.width, reference.width, accuracy: 16, name)
                XCTAssertEqual(input.frame.height, reference.height, accuracy: 4, name)
                XCTAssertEqual(gap, reference.gap, accuracy: 4, name)
            } else {
                reference = (input.frame.width, input.frame.height, gap)
            }
            keyboard.tap()
            XCTAssertTrue(input.isEnabled)
            // A connected hardware keyboard can hide the software one. Focus must
            // accept typing immediately, without tapping the editor a second time.
            if !original { XCTAssertTrue((input.value as? String ?? "").hasSuffix(dictation), name) }
            input.typeText("OK")
            XCTAssertTrue((input.value as? String ?? "").contains("OK"), name)
            left.tap()
        }

        app.tabBars.buttons.element(boundBy: 2).tap()
        check("随记", field: "quick-note-text", voice: "quick-note-dictate", close: "取消", submit: "quick-note-save")
        app.buttons.matching(identifier: "entry-note").firstMatch.tap()
        let edit = app.buttons["note-dictation"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        check("编辑留言", field: "这次记录的一句话", voice: "note-dictation", close: "关闭", submit: "保存")
        app.tabBars.buttons["回顾"].tap()
        app.buttons["memory-ask-voice"].tap()
        check("提问", field: "memory-question-field", voice: "memory-question-dictate", close: "关闭",
              submit: "memory-question-submit")
        app.tabBars.buttons["今天"].tap()
        app.buttons["给照片录音"].firstMatch.tap()
        check("照片", field: "photo-voice-transcript", voice: "photo-voice-dictate", close: "取消",
              submit: "photo-voice-save", original: true)
        XCTAssertFalse(app.buttons["memo-play"].firstMatch.exists)
    }

    func testContinuousClassificationKeepsPosition() {
        let app = launch(fixture: "classification-queue")
        app.tabBars.buttons["地点"].tap()
        app.buttons["organize-places"].tap()
        let list = app.navigationBars["待分类与建议"]
        XCTAssertTrue(list.waitForExistence(timeout: 8))
        func row(_ i: Int) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "合成地点第\(i)处")).firstMatch
        }
        let current = row(15)
        for _ in 0..<12 {
            if current.exists && current.isHittable && row(16).isHittable { break }
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(current.isHittable && row(16).isHittable)
        let y = current.frame.midY
        current.tap()
        app.buttons["取消"].tap()
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        XCTAssertEqual(current.frame.midY, y, accuracy: 12)
        for i in 15...16 {
            let item = row(i)
            XCTAssertTrue(item.isHittable)
            item.tap()
            app.buttons["place-category"].tap()
            app.buttons["其他"].tap()
            app.buttons["保存"].tap()
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            XCTAssertTrue(item.waitForNonExistence(timeout: 5))
            XCTAssertTrue(row(i + 1).isHittable)
        }
        capture(app, "待分类 · 连续处理两项")
        list.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["地点"].waitForExistence(timeout: 5))
    }

    func testSearchBackKeepsQueryAndFilter() {
        let app = launch(fixture: "photo-day")
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("风停了")
        let filter = app.buttons["有语音"]
        filter.tap()
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        let match = result.label
        XCTAssertTrue(match.contains("转过街角"))
        result.tap()
        XCTAssertTrue(app.buttons["当天选项"].waitForExistence(timeout: 8))
        app.navigationBars.buttons["回顾"].tap()
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertEqual(search.value as? String, "风停了")
        XCTAssertTrue(filter.isSelected)
        XCTAssertEqual(result.label, match)
    }

    func testMemoryJourneyAcrossRelaunch() {
        let app = journey()
        let workout = app.buttons["workout-card"].firstMatch
        XCTAssertTrue(workout.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "workout-card").count, 1)
        let mic = app.buttons["给照片录音"].firstMatch
        mic.tap()
        let stop = button(app, id: "photo-voice-dictate", label: "停止录音")
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        app.buttons["photo-voice-save"].tap()
        XCTAssertTrue(app.buttons["memo-play"].firstMatch.waitForExistence(timeout: 10))
        app.tabBars.buttons.element(boundBy: 2).tap()
        let finish = button(app, id: "quick-note-dictate", label: "停止听写")
        XCTAssertTrue(finish.waitForExistence(timeout: 8))
        finish.tap()
        app.buttons["quick-note-save"].tap()
        let saved = app.buttons.matching(identifier: "entry-note")
            .matching(NSPredicate(format: "label CONTAINS %@", dictation)).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        app.tabBars.buttons["地点"].tap()
        app.buttons["organize-places"].tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "南湖石桥")).firstMatch.tap()
        app.buttons["place-category"].tap()
        app.buttons["其他"].tap()
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["地点已整理完"].waitForExistence(timeout: 5))

        app.terminate()
        app.launchEnvironment["LIFEMEM_UI_TEST_DICTATION"] = "我在哪里说过风铃"
        app.launch()
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertTrue(workout.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["memo-play"].firstMatch.waitForExistence(timeout: 8))
        app.tabBars.buttons["地点"].tap()
        XCTAssertTrue(app.navigationBars["地点"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["organize-places"].exists)
        app.tabBars.buttons["回顾"].tap()
        let search = app.searchFields.firstMatch
        search.tap()
        let result = app.buttons.matching(identifier: "memory-search-result").firstMatch
        for (term, snippet, method) in [("山谷回声", dictation, "索引"), ("风铃", transcript, "索引"), ("铃", transcript, "原始")] {
            search.typeText(term)
            let hit = app.buttons.matching(identifier: "memory-search-result")
                .matching(NSPredicate(format: "label CONTAINS %@ AND value == %@", snippet, method)).firstMatch
            XCTAssertTrue(hit.waitForExistence(timeout: 10), term)
            XCTAssertTrue(result.exists)
            search.buttons.firstMatch.tap()
        }
        app.buttons["关闭"].tap()
        app.buttons["memory-ask-voice"].tap()
        let ask = button(app, id: "memory-question-dictate", label: "停止听写")
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.tap()
        app.buttons["memory-question-submit"].tap()
        let answer = app.buttons.matching(identifier: "memory-question-record").firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 8))
        XCTAssertTrue(answer.label.contains(transcript))
        capture(app, "一天 · 提问与来源")
        app.buttons["关闭"].tap()
        app.tabBars.buttons["今天"].tap()
        app.buttons["open-journal"].tap()
        let paper = app.scrollViews["journal-paper"]
        XCTAssertTrue(paper.waitForExistence(timeout: 10))
        let caption = paper.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", transcript)).firstMatch
        for _ in 0..<6 {
            if caption.isHittable { break }
            paper.swipeUp()
        }
        XCTAssertTrue(caption.isHittable)
        XCTAssertTrue(paper.buttons["memo-play"].firstMatch.exists)
        capture(app, "一天 · 日记照片与原声")
    }
}
